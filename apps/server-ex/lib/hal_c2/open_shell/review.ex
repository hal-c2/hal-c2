defmodule HalC2.OpenShell.Review do
  @moduledoc """
  The sandboxes untrusted code reviews run in (#1412). A review thread's agent runs
  in one OpenShell sandbox of its own, over an exec stream
  (`HalC2.Subprocess.Sandboxed`), never as a program of this machine.

  `open/1` makes it: an OpenShell provider holding the model's API key (the sandbox
  gets the key as OpenShell injects it, never as an environment value), the sandbox
  under `HalC2.OpenShell.Policy.review/1` with its limits, the checkout built inside
  it from a git bundle with its HEAD and merge-base checked, and a broker token for
  the one tool the agent reports through (`HalC2.OpenShell.Broker`). What the thread
  runtimes need is its binding (`binding/1`), kept in memory only: an MC that
  restarts has none, so the thread refuses to run (`refusal/2`) instead of falling
  back to this machine.

  The sandbox goes (`close/2`) on the first report, when the review is stopped,
  discarded or run again, past its time, output or token limit, and on boot
  (`reconcile/0`). It is labelled with when its lease ends, which `reap/2` reads, so
  `hal-c2-service openshell reap` on a timer next to the gateway deletes it even
  while the MC is down (`HalC2.OpenShell.Service`).
  """

  use GenServer

  import Kernel, except: [binding: 1]

  alias HalC2.OpenShell
  alias HalC2.OpenShell.{Broker, Client, Policy, Route, Service}
  alias HalC2.OpenShell.Proto.Openshell.V1, as: Pb
  alias HalC2.Plugins.Host

  require Logger

  @table __MODULE__
  @role_label "halc2.github.io/role"
  @expires_label "halc2.github.io/expires"
  @thread_label "halc2.github.io/thread"
  @home_label "halc2.github.io/home"
  # On the review's own tmpfs (`HalC2.OpenShell.Policy.writable/0`).
  @workdir "/review/src"
  @bundle "/review/review.bundle"
  # The largest bundle one review's host-side git may write, on its way to a
  # sandbox whose tmpfs would not hold it either; tests name their own through
  # the `:code_review_bundle_bytes` application setting.
  @bundle_bytes 10 * 1024 * 1024 * 1024
  # What the review's sandbox may use, asked of the driver and read back before the
  # agent starts (`limited/2`).
  @cpus 2
  @memory_bytes 4 * 1024 * 1024 * 1024
  @limits %{cpu: "2", memory: "4Gi"}
  @ready_ms 300_000
  # How often a setup call is tried while the gateway is too busy to answer it.
  @setup_tries 3
  # How often a deletion off the server is asked for, the wait between two doubling from
  # `:openshell_setup_backoff`: a minute in all.
  @delete_tries 6
  @transient [:deadline_exceeded, :unavailable]
  # How long a thread's end and owner are kept once it ended: its plugin asks why it
  # ended as its turn finishes, and a run stopped before its sandbox was made is
  # refused one, well within this.
  @forget_ms :timer.hours(1)

  # The drivers whose agent can run in a review sandbox, with the API it calls and the
  # requests the policy lets reach it (its model's endpoints alone: the key is the
  # user's, and opens their files and everything else on the API), the provider
  # profile (`profile/1`) and key holding its credential and how that key is sent, and
  # the executables in the review image (`HalC2.OpenShell.Manifest`) the policy lets
  # reach it, and the command that signs it in when it does not read its key from its
  # environment (`sign_in/3`). Every other driver refuses (`refusal/2`).
  @drivers %{
    "claudeAgent" => %{
      host: "api.anthropic.com",
      requests: [
        {"POST", "/v1/messages"},
        {"POST", "/v1/messages/count_tokens"},
        {"GET", "/v1/models"}
      ],
      type: "hal-c2-claude",
      key: "ANTHROPIC_API_KEY",
      auth: {"header", "x-api-key"},
      command: ["claude"],
      login: nil,
      binaries: ["/usr/local/bin/claude"]
    },
    "codex" => %{
      host: "api.openai.com",
      requests: [
        {"POST", "/v1/responses"},
        {"POST", "/v1/responses/compact"},
        {"GET", "/v1/models"}
      ],
      type: "hal-c2-codex",
      key: "OPENAI_API_KEY",
      auth: {"bearer", "authorization"},
      command: ["codex", "app-server"],
      login: ["codex", "login", "--with-api-key"],
      # npm's launcher, which runs the native binary under it: OpenShell matches a
      # connection's binary by its process's ancestors too.
      binaries: ["/usr/bin/codex", "/usr/bin/node"]
    }
  }

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The drivers a review sandbox runs."
  def drivers, do: Map.keys(@drivers)

  @doc "Whether `driver`'s agent can review in a sandbox."
  def supported?(driver), do: Map.has_key?(@drivers, driver)

  @doc """
  Whether a sandboxed review on provider instance `instance` has a way to its model
  (`HalC2.OpenShell.Route`): `:ok`, or `{:error, message}` with the refusal `open/1`
  would give, for a settings page to show before a review fails on it.
  """
  def route(instance) do
    driver = HalC2.Orchestration.driver_for(instance)

    with {:ok, _model} <- model(driver, instance), do: :ok
  end

  @doc """
  The argv `driver`'s agent runs as in the sandbox, from the image's PATH: a host
  path in the instance's settings means nothing there.
  """
  def command(driver), do: @drivers[driver].command

  @doc """
  The argv the agent of sandboxed `turn` on `driver` runs as: `command/1`'s, with
  what routes it through the instance's CLIProxyAPI when the review does
  (`HalC2.OpenShell.Route`).
  """
  def command(%{ids: %{thread: thread_id}}, driver) do
    case binding(thread_id) do
      %{command: command} -> command
      _ -> command(driver)
    end
  end

  @doc """
  The live binding of sandboxed thread `thread_id`, or nil:
  `%{sandbox, workdir, home, mcp, conn, deadline, timeout_seconds, on_limit}`.
  """
  def binding(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:binding, thread_id}) do
      [{_, binding}] -> binding
      _ -> nil
    end
  end

  @doc """
  The plugin that opened or closed the sandbox of `thread_id` first, which alone may
  open or close it from then on, or nil.
  """
  def opener(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:opener, thread_id}) do
      [{_, owner}] -> owner
      _ -> nil
    end
  end

  @doc """
  What `HalC2.Subprocess.start/2` takes as `:sandbox` for a program of `binding`, in
  `environment`.
  """
  def subprocess(binding, environment \\ %{}) do
    %{
      conn: binding.conn,
      name: binding.sandbox,
      workdir: binding.workdir,
      environment:
        %{"HOME" => binding.home, "GIT_CONFIG_NOSYSTEM" => "1"}
        |> Map.merge(Map.get(binding, :environment, %{}))
        |> Map.merge(Map.new(environment)),
      timeout_seconds: max(binding.deadline - now(), 1),
      on_limit: {__MODULE__, :close, [binding.thread_id, "output"]}
    }
  end

  @doc """
  `turn` as its runtime runs it: a sandboxed one (`turn.sandbox`) in its sandbox's
  checkout, whose path replaces the review's checkout on this machine.
  """
  def in_sandbox(%{sandbox: true, ids: %{thread: thread_id}} = turn) do
    case binding(thread_id) do
      %{workdir: dir} -> %{turn | cwd: dir}
      nil -> turn
    end
  end

  def in_sandbox(turn), do: turn

  @doc """
  The `:sandbox` of a program of sandboxed `turn`'s agent (`subprocess/2`), or
  `{:error, message}` once its sandbox is gone.
  """
  def for_turn(%{ids: %{thread: thread_id}}, environment \\ %{}) do
    case binding(thread_id) do
      nil -> {:error, refusal(thread_id, "codex") || ended_text(nil)}
      binding -> {:ok, subprocess(binding, environment)}
    end
  end

  @doc "The broker the agent of sandboxed `turn` reports through, as `HalC2.Mcp.for_agent/2` answers."
  def mcp(%{ids: %{thread: thread_id}}) do
    case binding(thread_id) do
      %{mcp: mcp} -> mcp
      nil -> nil
    end
  end

  @doc """
  Why a turn of sandboxed thread `thread_id` on `driver` cannot run, or nil: the
  driver cannot run in a sandbox, or the thread's sandbox is gone. It never runs on
  this machine instead.
  """
  def refusal(thread_id, driver) do
    cond do
      not supported?(driver) ->
        "This review runs in a sandbox, which #{driver_name(driver)} cannot run in yet. Pick Claude or Codex for reviews."

      binding(thread_id) == nil ->
        ended_text(ended(thread_id)) <> " Run the review again."

      true ->
        nil
    end
  end

  @doc "Why the sandbox of `thread_id` was closed, or nil: `\"time\"`, `\"output\"`, `\"tokens\"`, ..."
  def ended(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:ended, thread_id}) do
      [{_, reason}] -> reason
      _ -> nil
    end
  end

  @doc """
  `ended/1` once the counts already sent to this server (`spent/3`) are settled. A
  turn's end follows its last count, so a budget it went over has ended the sandbox
  by the time its plugin asks why the turn ended. `:unsettled` when the server stays
  too busy to say: a nil then would claim no limit was hit.
  """
  def ended_settled(thread_id, tries \\ 3) do
    server = Process.whereis(__MODULE__)

    if server && server != self() do
      try do
        GenServer.call(server, :settle, 5_000)
        ended(thread_id)
      catch
        # A reason, once there, stays: only a nil can still change.
        :exit, {:timeout, _} ->
          case ended(thread_id) do
            nil when tries > 1 -> ended_settled(thread_id, tries - 1)
            nil -> :unsettled
            reason -> reason
          end

        # The server is gone, and its counts with it.
        :exit, _ ->
          ended(thread_id)
      end
    else
      ended(thread_id)
    end
  end

  @doc "A sentence for why a review's sandbox ended, for its thread and its row."
  def ended_text("time"), do: "The review ran past its time limit and its sandbox was deleted."

  def ended_text("output"),
    do: "The review's agent wrote more output than a review may, and its sandbox was deleted."

  def ended_text("tokens"), do: "The review used up its token budget and its sandbox was deleted."
  def ended_text(_), do: "This review's sandbox is gone."

  @doc """
  Whether this MC can open a review sandbox now: the checks `open/1` makes before
  it asks for a sandbox, and a gateway that answers. A code review that needs a
  sandbox goes to a machine of the cluster that can when this one cannot
  (HalC2Plugins.CodeReview), and Settings names those machines (`machines/1`).
  """
  def ready?, do: machine_status()["ready"]

  @doc """
  `ready?/0` for a settings page: `%{"ready" => true}`, or `%{"ready" => false,
  "reason" => message}`, which says what to do before a review fails on it.
  """
  def machine_status do
    with true <-
           Process.whereis(__MODULE__) != nil ||
             {:error, "Review sandboxes are not running on this MC."},
         :ok <- installed(),
         :ok <- Service.reaped(),
         {:ok, _disk} <- disk(),
         {:ok, conn} <- GenServer.call(__MODULE__, :conn, 10_000),
         {:ok, %{status: :healthy}} <- Client.health(conn, timeout: 3_000) do
      %{"ready" => true}
    else
      {:error, why} when is_binary(why) -> %{"ready" => false, "reason" => why}
      _ -> silent()
    end
  catch
    :exit, _ -> silent()
  end

  defp silent,
    do: %{
      "ready" => false,
      "reason" =>
        "OpenShell's gateway does not answer, so no review sandbox can be made. Settings › Review sandboxes shows what is wrong."
    }

  @doc """
  This machine's name and whether it can open review sandboxes now (`ready?/0`),
  for another machine of the cluster (`machines/1`).
  """
  def readiness, do: %{"machine" => HalC2.Environment.label(), "ready" => ready?()}

  @doc """
  The names of the machines among `nodes` (the connected ones) that can open
  review sandboxes now, as `ask` (`readiness/0` on each, in `timeout` ms) answers. A
  machine that does not answer in time, runs an MC from before `readiness/0`, or has a
  blank label (`HAL_C2_LABEL=""`), which no client could show, is left out.
  """
  def machines(
        nodes \\ Node.list(),
        timeout \\ 5_000,
        ask \\ &:erpc.multicall(&1, __MODULE__, :readiness, [], &2)
      ) do
    nodes
    |> ask.(timeout)
    |> Enum.flat_map(fn
      {:ok, %{"machine" => machine, "ready" => true}} when is_binary(machine) ->
        if String.trim(machine) == "", do: [], else: [String.trim(machine)]

      _ ->
        []
    end)
    |> Enum.sort()
  end

  @doc """
  Opens the sandbox of review thread `thread_id`. `spec`: `%{thread_id,
  instance, clone, head_ref, base_ref, head, merge_base, review, tool, minutes,
  tokens, owner}`: the checkout is made from refs `head_ref` (at `head`) and `base_ref` of
  the git repository at `clone`, and the broker takes one call of plugin tool `tool`
  for `review`. `owner`, a plugin's id, is the only one that may close it
  (`opener/1`); one another owner opened or closed is refused.
  `{:ok, %{sandbox, deadline}}` once the agent can start, or `{:error, message}`
  with nothing left behind; `{:error, %{"message" => message, "lost" => true}}` when
  the sandbox was made and then lost, so a new one may get through. A caller that
  ends before it returns, or exits from within it, leaves nothing either: the review
  process deletes what it made and ends the thread (`handle_info({:DOWN, ...})`).
  """
  def open(%{thread_id: thread_id} = spec) do
    result = opening(spec)
    GenServer.cast(__MODULE__, {:opened, thread_id, self()})
    result
  end

  defp opening(%{thread_id: thread_id} = spec) do
    # The driver its turns run on, from this MC's settings, so a provider with no CLI
    # installed on this machine reviews as one with it does.
    driver = HalC2.Orchestration.driver_for(spec.instance)

    with true <-
           Process.whereis(__MODULE__) != nil ||
             {:error, "Review sandboxes are not running on this MC."},
         :ok <- installed(),
         {:ok, model} <- model(driver, spec.instance, spec.clone),
         :ok <- Service.reaped(),
         {:ok, disk} <- disk(),
         :ok <- GenServer.call(__MODULE__, {:opening, thread_id, Map.get(spec, :owner)}),
         {:ok, conn} <- GenServer.call(__MODULE__, :conn, 30_000),
         {:ok, broker} <- GenServer.call(__MODULE__, :broker, 30_000),
         deadline = now() + trunc(spec.minutes * 60),
         {:ok, token} <-
           GenServer.call(
             __MODULE__,
             {:issue,
              %{
                thread_id: thread_id,
                tool: spec.tool,
                review: spec.review,
                commit: spec.head,
                deadline: deadline
              }}
           ) do
      name = name(thread_id)
      labels = labels(thread_id, deadline)

      {endpoint, agent} = endpoint(driver, model, broker)

      policy =
        Policy.review(%{
          model: Map.merge(endpoint, %{binaries: model.binaries, provider: name}),
          broker: broker,
          tool: spec.tool
        })

      # A provider this attempt could not make is not its to delete: its name may be
      # taken by one it does not own. One whose answer was lost carries the lease
      # label, so the reaper deletes it.
      result =
        with {:made, :ok} <-
               {:made, setup(fn _again -> Client.ensure_profile(conn, profile(model)) end)},
             {:made, :ok} <-
               {:made, setup(&create_provider(conn, name, model, labels, &1))},
             {:ok, _} <-
               setup(
                 &create_sandbox(conn, name, &1,
                   labels: labels,
                   image: OpenShell.Manifest.images().review_workload,
                   policy: policy,
                   limits: @limits,
                   driver_config: disk,
                   providers: [name],
                   environment: %{"HOME" => Policy.home()}
                 )
               ),
             {:filled, :ok} <- {:filled, fill(conn, name, spec, policy, model, deadline)} do
          binding = %{
            thread_id: thread_id,
            sandbox: name,
            workdir: @workdir,
            home: Policy.home(),
            conn: conn,
            deadline: deadline,
            commit: spec.head,
            tokens: spec.tokens,
            command: elem(agent, 0),
            environment: elem(agent, 1),
            # `report`: the server is the broker, with the one tool and none of HAL-C2's.
            mcp: %{url: broker.url, authorization: "Bearer " <> token, report: true}
          }

          with :ok <- GenServer.call(__MODULE__, {:bind, binding}),
               do: {:ok, %{sandbox: name, deadline: deadline}}
        end

      case result do
        {:ok, _} = ok ->
          ok

        {:made, error} ->
          Broker.revoke(thread_id)
          {:error, failure(error)}

        {:filled, error} ->
          Broker.revoke(thread_id)
          remove_for_good(conn, name)

          if lost?(error),
            do: {:error, %{"message" => failure(error), "lost" => true}},
            else: {:error, failure(error)}

        error ->
          Broker.revoke(thread_id)
          remove(conn, name)
          {:error, failure(error)}
      end
    end
  end

  # Everything between the sandbox being made and its agent starting.
  defp fill(conn, name, spec, policy, model, deadline) do
    with :ok <- ready(conn, name, System.monotonic_time(:millisecond) + @ready_ms),
         :ok <- composed(conn, name, policy),
         :ok <- bounded(conn, name),
         :ok <- limited(conn, name),
         :ok <- checkout(conn, name, spec, deadline),
         do: sign_in(conn, name, model)
  end

  @doc """
  Closes the sandbox of `thread_id`: its broker token is revoked and its binding
  goes, and the sandbox and its provider are deleted after the call returns.
  `reason` is kept for `ended/1`. With an `owner`, one that another owner opened or
  closed is refused (`open/1`), and the thread is `owner`'s from then on.
  """
  def close(thread_id, reason \\ nil, owner \\ nil) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:close, thread_id, reason, owner}, 60_000),
      else: :ok
  end

  @doc """
  Adds to what sandboxed thread `thread_id` has spent: `key` names one count of the
  provider's (a message, a thread total) and `tokens` is its latest value, so a count
  reported again is not added twice. Past the thread's budget its sandbox goes.
  """
  def spent(thread_id, key, tokens) when is_integer(tokens) do
    if binding(thread_id), do: GenServer.cast(__MODULE__, {:spent, thread_id, key, tokens})
    :ok
  end

  @doc """
  Deletes every review sandbox and provider of this MC: on boot no binding survives,
  so none of them can be used again.
  """
  def reconcile, do: GenServer.cast(__MODULE__, :reconcile)

  @doc """
  Deletes this home's review sandboxes whose lease ended by `now` (unix seconds), with
  their providers, over `conn`, and any provider past its lease whose sandbox never
  came. Run by `hal-c2-service openshell reap` without the MC. `{:ok, names}` of the
  sandboxes deleted, or, when anything failed, `{:error, {:not_deleted, names,
  failed}}` with the sandboxes deleted anyway and each `{name, reason}` that was not.
  A listing that fails is `{:sandboxes, reason}` or `{:providers, reason}` there, and
  what the other listing found is still deleted: with no sandboxes listed, every
  provider past its lease goes, as its credential matters most.
  """
  def reap(conn, now) do
    sandboxes = Client.list_sandboxes(conn, selector())
    providers = Client.providers(conn, selector())
    names = for {:ok, listed} <- [sandboxes], sandbox <- expired(listed, now), do: sandbox.name
    removed = for name <- names, do: {name, remove(conn, name)}

    # A provider of a sandbox removed above went with it.
    orphans =
      for {:ok, listed} <- [providers],
          %{name: name} <- expired(listed, now),
          name not in names,
          do: {name, attempt(fn -> Client.delete_provider(conn, name) end)}

    unlisted =
      for {kind, {:error, reason}} <- [sandboxes: sandboxes, providers: providers],
          do: {kind, {:error, reason}}

    deleted = for {name, :ok} <- removed, do: name

    case for({name, {:error, reason}} <- unlisted ++ removed ++ orphans, do: {name, reason}) do
      [] -> {:ok, deleted}
      failed -> {:error, {:not_deleted, deleted, failed}}
    end
  end

  @doc "The sandboxes of `sandboxes` whose lease label ended by `now`, or that carry none."
  def expired(sandboxes, now) do
    Enum.filter(sandboxes, fn %{labels: labels} ->
      case Integer.parse(labels[@expires_label] || "") do
        {at, ""} -> at <= now
        _ -> true
      end
    end)
  end

  @doc """
  The labels of thread `thread_id`'s sandbox with its lease ending at `deadline`.
  Beside the MC's owner label (`HalC2.OpenShell.owner_label/0`, which `Client` adds),
  the home label names this HAL-C2 home (`HalC2.OpenShell.instance/0`): two homes
  that share an environment id, as a copied one does, never reap or reconcile each
  other's sandboxes on a gateway they share.
  """
  def labels(thread_id, deadline),
    do: %{
      @role_label => "review",
      @home_label => OpenShell.instance(),
      @thread_label => thread_id,
      @expires_label => to_string(deadline)
    }

  @doc """
  The sandbox (and provider) name of review thread `thread_id`: `review-` and 12 hex
  digits of its hash. OpenShell 0.1.7 refuses a sandbox name longer than
  `HalC2.OpenShell.Client.max_name/0`, which a thread id alone is; the thread label
  carries the id whole.
  """
  def name(thread_id) do
    hash = :crypto.hash(:sha256, String.downcase(thread_id))
    "review-" <> Base.encode16(binary_part(hash, 0, 6), case: :lower)
  end

  # --- server ---------------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    Broker.table()
    # No binding outlives an MC, so whatever review sandbox is left goes.
    reconcile()
    {:ok, %{conn: nil, broker: nil, listener: nil, timers: %{}, spent: %{}, openers: %{}}}
  end

  @impl true
  def handle_call(:settle, _from, state), do: {:reply, :ok, state}

  def handle_call(:conn, _from, %{conn: nil} = state) do
    case Client.connect() do
      {:ok, conn} ->
        {:reply, {:ok, conn}, %{state | conn: conn}}

      {:error, :not_installed} ->
        {:reply, {:error, not_installed()}, state}

      {:error, {:shared_gateway, _} = reason} ->
        {:reply, {:error, why(reason)}, state}

      {:error, reason} ->
        {:reply, {:error, "OpenShell could not be reached: #{inspect(reason)}"}, state}
    end
  end

  def handle_call(:conn, _from, state), do: {:reply, {:ok, state.conn}, state}

  def handle_call(:broker, _from, %{broker: nil} = state) do
    case Broker.listen() do
      {:ok, broker, pid} ->
        {:reply, {:ok, broker}, %{state | broker: broker, listener: pid}}

      {:error, reason} ->
        {:reply, {:error, "The report broker could not start: #{inspect(reason)}"}, state}
    end
  end

  def handle_call(:broker, _from, state), do: {:reply, {:ok, state.broker}, state}

  # Each run has a thread of its own, so a thread closed before or while its sandbox
  # is made (its review stopped) gets none. The caller is watched until its open
  # returns (`{:opened, ...}`), as one that ends first cannot delete what it made.
  def handle_call({:opening, thread_id, owner}, {pid, _tag}, state) do
    cond do
      not claim(thread_id, owner) ->
        {:reply, {:error, theirs(thread_id)}, state}

      :ets.member(@table, {:ended, thread_id}) ->
        {:reply, {:error, "The review was stopped before its sandbox was made."}, state}

      true ->
        ref = Process.monitor(pid)
        {:reply, :ok, put_in(state.openers[ref], {pid, thread_id})}
    end
  end

  # A caller this process does not watch called one that restarted since its opening:
  # an end of its would go unseen and leave its token live, so it gets none (#2139).
  def handle_call({:issue, grant}, {pid, _tag}, state) do
    if {pid, grant.thread_id} in Map.values(state.openers),
      do: {:reply, {:ok, Broker.issue(grant)}, state},
      else: {:reply, {:error, "Review sandboxes restarted while this one was made."}, state}
  end

  def handle_call({:bind, binding}, _from, state) do
    if :ets.member(@table, {:ended, binding.thread_id}),
      do: {:reply, {:error, "The review was stopped while its sandbox was made."}, state},
      else: {:reply, :ok, bind(state, binding)}
  end

  def handle_call({:close, thread_id, reason, owner}, _from, state) do
    if claim(thread_id, owner),
      do: {:reply, :ok, end_sandbox(state, thread_id, reason)},
      else: {:reply, {:error, theirs(thread_id)}, state}
  end

  # The first owner to open or close a thread's sandbox keeps it; nil is the MC's own
  # (the broker, a reap), which may close any.
  defp claim(_thread_id, nil), do: true

  defp claim(thread_id, owner) do
    :ets.insert_new(@table, {{:opener, thread_id}, owner}) or opener(thread_id) == owner
  end

  defp theirs(thread_id), do: "The sandbox of thread #{thread_id} is another plugin's."

  defp bind(state, binding) do
    :ets.insert(@table, {{:binding, binding.thread_id}, binding})
    ms = max(binding.deadline - now(), 0) * 1000
    timer = Process.send_after(self(), {:deadline, binding.thread_id}, ms)
    put_in(state.timers[binding.thread_id], timer)
  end

  @impl true
  def handle_cast({:opened, thread_id, pid}, state) do
    case Enum.find(state.openers, fn {_ref, opener} -> opener == {pid, thread_id} end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{state | openers: Map.delete(state.openers, ref)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_cast({:spent, thread_id, key, tokens}, state) do
    case binding(thread_id) do
      %{tokens: budget} ->
        counts = Map.put(Map.get(state.spent, thread_id, %{}), key, tokens)
        state = put_in(state.spent[thread_id], counts)

        if is_number(budget) and Enum.sum(Map.values(counts)) > budget,
          do: {:noreply, end_sandbox(state, thread_id, "tokens")},
          else: {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  def handle_cast(:reconcile, state) do
    case state.conn || connected() do
      nil ->
        {:noreply, state}

      conn ->
        bound = for {{:binding, _}, b} <- :ets.tab2list(@table), into: MapSet.new(), do: b.sandbox

        # Listed here, before any review opens (their calls wait behind this cast),
        # so only what was left from before is deleted; deleted off the server, as
        # `end_sandbox/3` deletes.
        sandboxes =
          case Client.list_sandboxes(conn, selector()) do
            {:ok, sandboxes} -> for %{name: name} <- sandboxes, name not in bound, do: name
            _ -> []
          end

        providers =
          case Client.list_providers(conn, selector()) do
            {:ok, providers} -> for name <- providers, name not in bound, do: name
            _ -> []
          end

        later(fn ->
          Enum.each(sandboxes, &remove_for_good(conn, &1))
          Enum.each(providers -- sandboxes, &Client.delete_provider(conn, &1))
        end)

        {:noreply, %{state | conn: conn}}
    end
  end

  @impl true
  def handle_info({:deadline, thread_id}, state),
    do: {:noreply, end_sandbox(state, thread_id, "time")}

  # Only an ended thread is forgotten: one opened again since its end was forgotten
  # keeps its owner.
  def handle_info({:forget, thread_id}, state) do
    if :ets.member(@table, {:ended, thread_id}) do
      :ets.delete(@table, {:ended, thread_id})
      :ets.delete(@table, {:opener, thread_id})
    end

    {:noreply, state}
  end

  # The listener went: the next review starts it again.
  def handle_info({:EXIT, pid, _reason}, %{listener: pid} = state),
    do: {:noreply, %{state | broker: nil, listener: nil}}

  # Calls and streams end normally all the time; anything else may be the gRPC
  # connection going, so the next call connects again.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}

  def handle_info({:EXIT, _pid, _reason}, state) do
    if state.conn, do: Client.disconnect(state.conn)
    {:noreply, %{state | conn: nil}}
  end

  # A caller that ended while it opened a sandbox (its run stopped, its plugin
  # restarted): its token goes, and its sandbox and provider. The thread is ended as a
  # close ends it, so no later opening of it makes what this deletion would take.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{openers: openers} = state)
      when is_map_key(openers, ref) do
    {{_pid, thread_id}, openers} = Map.pop(openers, ref)
    state = %{state | openers: openers}

    # One bound, or opened again by another caller since, is not its to delete.
    if binding(thread_id) || Enum.any?(Map.values(openers), &(elem(&1, 1) == thread_id)) do
      {:noreply, state}
    else
      Broker.revoke(thread_id)
      :ets.insert_new(@table, {{:ended, thread_id}, "closed"})
      Process.send_after(self(), {:forget, thread_id}, @forget_ms)

      case state.conn || connected() do
        nil ->
          {:noreply, state}

        conn ->
          later(fn -> remove_for_good(conn, name(thread_id)) end)
          {:noreply, %{state | conn: conn}}
      end
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{conn: conn}) when conn != nil, do: Client.disconnect(conn)
  def terminate(_reason, _state), do: :ok

  # A thread ends once: the first reason is kept, until it is forgotten, and its
  # sandbox, if it was made, goes. One that ends with none, its review's on this
  # machine, costs no call.
  # Deleting runs off the server, since a deletion the gateway only accepted is
  # waited on (`Client.delete_sandbox/3`); one the gateway keeps refusing is left to
  # the reaper.
  defp end_sandbox(state, thread_id, reason) do
    Broker.revoke(thread_id)
    binding = binding(thread_id)
    :ets.delete(@table, {:binding, thread_id})
    :ets.insert_new(@table, {{:ended, thread_id}, reason || "closed"})
    Process.send_after(self(), {:forget, thread_id}, @forget_ms)
    {timer, timers} = Map.pop(state.timers, thread_id)
    if timer, do: Process.cancel_timer(timer)
    if binding, do: later(fn -> remove_for_good(binding.conn, binding.sandbox) end)
    %{state | timers: timers, spent: Map.delete(state.spent, thread_id)}
  end

  defp connected do
    case Client.connect() do
      {:ok, conn} -> conn
      _ -> nil
    end
  end

  # --- making one -------------------------------------------------------------------------

  # The driver's model with the key its provider holds and the route its requests
  # take (`Route.pick/4`): its API's own host, or the CLIProxyAPI plugin's proxy. The
  # provider holds the key under the variable the upstream API's takes either way, so
  # the profile and the sign-in are the same.
  defp model(driver, instance, cwd \\ nil) do
    settings = HalC2.Settings.settings()
    plugin = Host.added_instances(settings, "cliproxyapi")
    runtime = HalC2.OpenShell.state()["driver"]

    with {:ok, model} <- driver_model(driver),
         {:ok, args} <- launch_args(driver, instance, cwd),
         {:ok, route} <-
           Route.pick(
             driver,
             %{
               env: HalC2.Settings.instance_env(instance),
               args: args,
               plugin?:
                 instance in plugin or
                   HalC2.Plugins.ProviderRoutes.routed_by?(instance, "cliproxyapi"),
               proxied: proxied(settings, plugin, driver),
               runtime: runtime
             },
             model.key,
             %{model.key => System.get_env(model.key)}
           ),
         {:ok, route} <- Route.reachable(route, runtime) do
      {:ok, Map.merge(model, %{credentials: %{model.key => route.key}, proxy: route.proxy})}
    end
  end

  # The name of the CLIProxyAPI plugin's instance of `driver` that is on, if there is
  # one (either a plugin-added instance or a local instance routed through it): the
  # way to a review without the upstream API's key.
  defp proxied(settings, plugin, driver) do
    Enum.find_value(plugin, fn id ->
      case get_in(settings, ["providerInstances", id]) do
        %{"driver" => ^driver, "enabled" => false} -> nil
        %{"driver" => ^driver} = entry -> entry["displayName"] || id
        _ -> nil
      end
    end) || proxied_by_route(settings, driver)
  end

  defp proxied_by_route(settings, driver) do
    Enum.find_value(HalC2.Plugins.ProviderRoutes.all(), fn
      {id, %{plugin_id: "cliproxyapi"}} ->
        entry = get_in(settings, ["providerInstances", id])
        entry_driver = (is_map(entry) && entry["driver"]) || id

        cond do
          entry_driver != driver -> nil
          HalC2.Settings.switch(settings, id) == false -> nil
          is_map(entry) -> entry["displayName"] || id
          true -> id
        end

      _ ->
        nil
    end)
  end

  defp driver_model(driver) do
    case @drivers[driver] do
      nil -> {:error, refusal(nil, driver)}
      model -> {:ok, model}
    end
  end

  defp launch_args("codex", instance, cwd) do
    with {:error, why} <- HalC2.Codex.Provider.app_server_args(instance, cwd),
         do: {:error, "This provider's Codex launch arguments cannot be read: #{why}."}
  end

  defp launch_args(_driver, _instance, _cwd), do: {:ok, []}

  # The policy's model endpoint (`Policy.review/1`'s, without binaries and provider)
  # and the agent's `{command, environment}`. A proxy on this machine is reached as the
  # broker is, at the proxy's port alone (`Route.endpoint/2`), and the requests keep
  # its path.
  defp endpoint(driver, %{proxy: nil} = model, _broker),
    do:
      {%{host: model.host, port: 443, requests: model.requests, ips: []}, {command(driver), %{}}}

  defp endpoint(driver, %{proxy: proxy} = model, broker) do
    at = Route.endpoint(proxy, %{host: broker.host, dialed: broker.dialed, ips: broker.ips})
    requests = for {method, path} <- model.requests, do: {method, proxy.prefix <> path}

    {%{host: at.host, port: at.port, requests: requests, ips: at.ips},
     Route.agent(driver, at.url, model.key)}
  end

  # The provider profile a review's API key is held under: the key alone, as the
  # agent's own variable, with no endpoints or binaries of its own. The review's
  # policy binds it to the one endpoint its agent calls (`Policy.review/1`), which
  # OpenShell allows only for a profile that names none, and adds nothing to it.
  defp profile(%{type: id, key: key, auth: {style, header}}) do
    %Pb.ProviderProfile{
      id: id,
      display_name: "HAL-C2 review (#{key})",
      description: "The API key of a HAL-C2 review sandbox's agent.",
      category: :PROVIDER_PROFILE_CATEGORY_AGENT,
      credentials: [
        %Pb.ProviderProfileCredential{
          name: "api_key",
          env_vars: [key],
          required: true,
          auth_style: style,
          header_name: header
        }
      ]
    }
  end

  # A setup call the gateway did not answer in time, or could not take, is tried
  # again after a while, up to `@setup_tries` times: it serialises mutations behind
  # a lock that a slow one holds for the others (#1900), Podman may be making
  # another sandbox's storage (#2543), a stalled gateway drops the command a piece
  # of the checkout went to (#3924), and the connection a piece went on may break
  # (#3990). `step` is told whether an earlier try's answer
  # was lost, which may have landed.
  defp setup(step, tried \\ 0) do
    case step.(tried > 0) do
      {:error, reason} = result ->
        if transient?(reason) and tried + 1 < @setup_tries do
          Process.sleep(
            Application.get_env(:hal_c2, :openshell_setup_backoff, 2_000) * (tried + 1)
          )

          setup(step, tried + 1)
        else
          result
        end

      result ->
        result
    end
  end

  # A gateway too busy to answer, or Podman refusing a sandbox's overlay mount while
  # another sandbox's storage is being set up at the same moment (#2543), or a piece's
  # connection that broke (`Client.write_file/5`), as the next has its own: each clears.
  defp transient?({:broken, _reason}), do: true
  defp transient?(%{status: status}) when status in @transient, do: true

  defp transient?(%{status: :internal, message: message}) when is_binary(message),
    do: message =~ "device or resource busy"

  defp transient?(_reason), do: false

  # A sandbox the gateway no longer has, or whose supervisor it lost ("sandbox is not
  # ready"), or cannot reach, for the upload after `setup/2`'s tries.
  defp lost?({:error, %{status: :not_found}}), do: true

  defp lost?({:error, %{status: :failed_precondition, message: message}})
       when is_binary(message),
       do: message =~ "sandbox is not ready"

  defp lost?({:error, reason}), do: transient?(reason)

  # Again, whatever an earlier try left under the sandbox's name goes first: a create
  # Podman refused may leave the gateway's record, and one whose answer was lost may
  # have made the sandbox. The name is this thread's alone.
  defp create_sandbox(conn, name, again, opts) do
    with :ok <- if(again, do: Client.delete_sandbox(conn, name), else: :ok),
         do: Client.create_sandbox(conn, name, opts)
  end

  # Again, a provider by its name with every label this attempt gives it, its lease
  # to the second included, is the one an earlier try made before its answer was lost.
  # A listing that fails says nothing about whose it is: its error goes to `setup/2`,
  # which tries again if it is transient.
  defp create_provider(conn, name, model, labels, again) do
    case Client.create_provider(conn, name, model.type, model.credentials, labels: labels) do
      {:error, %{status: :already_exists}} = taken when again ->
        with {:ok, names} <- Client.list_providers(conn, labels),
             do: if(name in names, do: :ok, else: taken)

      result ->
        result
    end
  end

  defp ready(conn, name, deadline) do
    case Client.get_sandbox(conn, name) do
      {:ok, %{phase: :ready}} ->
        :ok

      {:ok, %{phase: phase}} when phase in [:error, :completed, :stopped, :deleting] ->
        {:error, "The review sandbox went #{phase} while starting."}

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          # The gateway has no watch for a sandbox becoming ready that the MC uses.
          Process.sleep(1_000)
          ready(conn, name, deadline)
        else
          {:error, "The review sandbox did not start in time."}
        end
    end
  end

  # The policy the gateway composed for the sandbox, which a gateway-wide policy may
  # have widened, is the one asked for.
  defp composed(conn, name, wanted) do
    with {:ok, policy} <- Client.sandbox_policy(conn, name),
         :ok <- Policy.check(policy, wanted) do
      :ok
    else
      {:error, why} when is_binary(why) ->
        {:error, "The review sandbox's policy is wider than asked: #{why}."}

      error ->
        error
    end
  end

  # The review's disk (`Policy.writable/0`): a tmpfs of its size on each path it
  # writes, asked of the gateway's driver. Only OpenShell's Podman and Docker drivers
  # mount them; a gateway on another driver gets no review.
  defp disk do
    case OpenShell.state() do
      %{"driver" => driver} when driver in ~w(podman docker) ->
        mounts =
          for {path, bytes} <- Policy.writable(),
              do: %{"type" => "tmpfs", "target" => path, "size_bytes" => bytes, "mode" => 0o1777}

        {:ok, %{driver => %{"mounts" => mounts}}}

      _ ->
        {:error,
         "Review sandboxes need OpenShell's Podman or Docker driver, the ones that bound a review's disk."}
    end
  end

  # Each path the review writes is the tmpfs asked for, no larger, before anything is
  # put there: a driver that left one out would give the review this machine's disk.
  defp bounded(conn, name) do
    writable = Policy.writable()

    with {:ok, out} <-
           run(conn, name, [
             "stat",
             "-f",
             "-c",
             "%T %b %S",
             "--" | Enum.map(writable, &elem(&1, 0))
           ]) do
      seen = String.split(out, "\n", trim: true)

      if length(seen) == length(writable) and
           Enum.all?(Enum.zip(writable, seen), fn {{_path, bytes}, line} ->
             tmpfs?(line, bytes)
           end),
         do: :ok,
         else:
           {:error,
            "The review sandbox's disk is not bounded: its driver did not mount the tmpfs asked for."}
    end
  end

  # The sandbox's cgroup holds it to the CPU and memory asked for, read from inside it
  # before anything runs there: a runtime that dropped them (a rootless one without
  # the controllers delegated, say) would give the review this machine's CPU and
  # memory. Its cgroup namespace's root is the sandbox's own cgroup. Without the memory
  # controller there is no memory.max at all, and `cat` fails: that is no limit either.
  defp limited(conn, name) do
    case run(conn, name, ["cat", "/sys/fs/cgroup/cpu.max", "/sys/fs/cgroup/memory.max"]) do
      {:ok, out} ->
        if limits?(String.split(out, "\n", trim: true)), do: :ok, else: unlimited()

      # The gateway's answer, which says nothing of the limits.
      {:error, %{status: _}} = error ->
        error

      {:error, _} ->
        unlimited()
    end
  end

  defp unlimited,
    do:
      {:error,
       "The review sandbox's CPU and memory are not limited: its runtime did not apply the #{@cpus} CPUs and #{div(@memory_bytes, 1024 * 1024 * 1024)} GiB asked for."}

  defp limits?([cpu, memory]) do
    with [quota, period] <- String.split(cpu),
         {quota, ""} <- Integer.parse(quota),
         {period, ""} when period > 0 <- Integer.parse(period),
         {memory, ""} <- Integer.parse(String.trim(memory)) do
      quota <= @cpus * period and memory <= @memory_bytes
    else
      _ -> false
    end
  end

  defp limits?(_lines), do: false

  defp tmpfs?(line, bytes) do
    with ["tmpfs", blocks, size] <- String.split(line),
         {blocks, ""} <- Integer.parse(blocks),
         {size, ""} <- Integer.parse(size) do
      blocks * size <= bytes
    else
      _ -> false
    end
  end

  # The checkout is a new repository made from a bundle of the two refs: no remote,
  # no config of the MC's, no hooks, filters or submodules, every tracked file. Its
  # HEAD and merge-base must be the ones the review is of before the agent starts.
  # Its upload has until the review's own time limit, however often it is tried
  # (`setup/2`); each try starts the file over, as a piece whose answer was lost may be
  # in it already. It removes only the directory `bundle/2` made.
  # sobelow_skip ["Traversal.FileModule"]
  defp checkout(conn, name, spec, deadline) do
    script = """
    set -eu
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME=#{Policy.home()}
    mkdir -p #{Policy.home()} #{@workdir}
    cd #{@workdir}
    git init -q
    git config core.hooksPath /dev/null
    git fetch -q --no-tags #{@bundle} +#{spec.head_ref}:refs/heads/review +#{spec.base_ref}:refs/review/base
    git checkout -q --no-recurse-submodules review
    rm -f #{@bundle}
    echo "head $(git rev-parse HEAD)"
    echo "base $(git merge-base HEAD refs/review/base || true)"
    """

    with {:ok, file} <- bundle(spec, max(deadline - now(), 1) * 1000),
         until = System.monotonic_time(:millisecond) + max(deadline - now(), 1) * 1000,
         upload =
           setup(fn _again ->
             Client.write_file(conn, name, @bundle, {:file, file},
               upload_timeout: until - System.monotonic_time(:millisecond)
             )
           end),
         File.rm_rf(Path.dirname(file)),
         :ok <- upload,
         {:ok, out} <- run(conn, name, ["sh", "-c", script]) do
      lines = String.split(out, "\n", trim: true)

      cond do
        "head #{spec.head}" not in lines ->
          {:error, "The checkout in the review sandbox is not at #{spec.head}."}

        sha?(spec.merge_base) and "base #{spec.merge_base}" not in lines ->
          {:error,
           "The checkout in the review sandbox does not have merge-base #{spec.merge_base}."}

        true ->
          :ok
      end
    end
  end

  # `review.bundle`, a git bundle of the review's two refs, in a directory of its own
  # the caller removes. The directory is the MC's temporary one and a unique integer;
  # nothing a client or the agent sends names it. Git runs in the clone as the
  # plugin's own git does (`HalC2.Git.isolated/1`), and has `ms`, the review's own
  # time limit, and a bound on the bundle it may write, before it is given up and
  # killed with what it started; its directory goes with every failure here.
  # sobelow_skip ["Traversal.FileModule"]
  defp bundle(spec, ms) do
    dir = Path.join(System.tmp_dir!(), "hal-c2-review-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, Path.basename(@bundle))
    isolated = HalC2.Git.isolated(spec.clone)

    bundled =
      HalC2.Git.run(spec.clone, ["bundle", "create", "-q", file, spec.head_ref, spec.base_ref],
        env: isolated[:env],
        unset: isolated[:unset],
        timeout: ms,
        max_bytes: 65_536,
        watch: file,
        max_write_bytes: Application.get_env(:hal_c2, :code_review_bundle_bytes, @bundle_bytes),
        stop_children: {__MODULE__, dir}
      )

    case bundled do
      {:ok, %{status: 0}} ->
        {:ok, file}

      failed ->
        File.rm_rf(dir)
        {:error, "The review's checkout could not be bundled: #{bundle_error(failed)}"}
    end
  end

  defp bundle_error({:ok, %{out: out, err: err}}), do: String.trim(out <> err)
  defp bundle_error({:error, reason}) when is_binary(reason), do: reason

  defp sha?(value),
    do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, value)

  # Codex's app-server reads its key from its login only, never its environment, so
  # it signs in with what OpenShell put in the sandbox's environment for the
  # provider: a placeholder, which the proxy swaps for the key on the model's
  # requests. The login is in the review's home, on its tmpfs.
  defp sign_in(_conn, _name, %{login: nil}), do: :ok

  defp sign_in(conn, name, %{login: login, key: key}) do
    environment = %{"HOME" => Policy.home()}

    # Each failure names its step and never the placeholder: the next OpenShell or
    # agent version is most likely to break here, and the log is where to see how.
    with {:printenv, {:ok, out}} <-
           {:printenv, run(conn, name, ["printenv", key], environment: environment)},
         {:placeholder, placeholder} when placeholder != "" <- {:placeholder, String.trim(out)},
         {:login, {:ok, _}} <-
           {:login, run(conn, name, login, environment: environment, input: placeholder <> "\n")} do
      :ok
    else
      {:placeholder, _} ->
        sign_in_failed(name, "#{key} is empty in the sandbox's environment")

      {step, {:error, reason} = error} ->
        failed = sign_in_failed(name, "#{step} failed: #{inspect(reason)}")
        if lost?(error), do: error, else: failed
    end
  end

  defp sign_in_failed(name, why) do
    Logger.warning("openshell: review #{name} could not sign in its agent: #{why}")
    {:error, "The review's agent could not sign in in its sandbox."}
  end

  # A command run to its end in the sandbox, given `opts[:input]` on its stdin:
  # `{:ok, stdout}` when it exits 0.
  defp run(conn, name, argv, opts \\ []) do
    exec_opts = [timeout_seconds: 600, environment: Keyword.get(opts, :environment, %{})]

    with {:ok, exec} <- Client.exec(conn, name, argv, exec_opts) do
      case Keyword.fetch(opts, :input) do
        {:ok, input} ->
          with :ok <- HalC2.OpenShell.Exec.send_stdin(exec, input),
               :ok <- HalC2.OpenShell.Exec.close_stdin(exec) do
            collect(exec, [])
          else
            error ->
              HalC2.OpenShell.Exec.cancel(exec)
              error
          end

        :error ->
          collect(exec, [])
      end
    end
  end

  defp collect(exec, out) do
    receive do
      {:openshell_exec, ^exec, {:stdout, data}} ->
        collect(exec, [out, data])

      {:openshell_exec, ^exec, {:stderr, _}} ->
        collect(exec, out)

      {:openshell_exec, ^exec, {:exit, 0}} ->
        {:ok, IO.iodata_to_binary(out)}

      {:openshell_exec, ^exec, {:exit, code}} ->
        {:error, "The checkout in the review sandbox failed (exit #{code})."}

      {:openshell_exec, ^exec, {:error, reason}} ->
        {:error, reason}
    after
      660_000 ->
        HalC2.OpenShell.Exec.cancel(exec)
        {:error, "The checkout in the review sandbox did not finish."}
    end
  end

  # Deletes off the server, linked to it: the connection is the review process's, so a
  # deletion ends with it, and what is left is the reaper's or the next boot's. It ends
  # normally whatever its calls did, as any other end reads as the connection going.
  defp later(fun) do
    Task.start_link(fn ->
      try do
        fun.()
      catch
        :exit, reason ->
          Logger.info("openshell: a deletion ended early: #{inspect(reason)}")

        kind, reason ->
          Logger.error(
            "openshell: a deletion failed: " <> Exception.format(kind, reason, __STACKTRACE__)
          )
      end
    end)
  end

  # `:ok` once sandbox `name` and its provider are both gone, or the first error.
  # The provider is tried even when the sandbox is not, as its credential matters most.
  defp remove(conn, name) do
    results = [
      sandbox: attempt(fn -> Client.delete_sandbox(conn, name) end),
      provider: attempt(fn -> Client.delete_provider(conn, name) end)
    ]

    for {what, {:error, reason}} <- results,
        do: Logger.warning("openshell: deleting #{what} #{name} failed: #{inspect(reason)}")

    Enum.find(Keyword.values(results), :ok, &(&1 != :ok))
  end

  # `remove/2`, asked again a while later while the gateway refuses it: it does so while
  # an earlier operation on the sandbox is still under way, the agent's own included,
  # and the reaper deletes nothing before its lease ends.
  defp remove_for_good(conn, name, tried \\ 1) do
    case remove(conn, name) do
      {:error, %{status: _}} when tried < @delete_tries ->
        backoff = Application.get_env(:hal_c2, :openshell_setup_backoff, 2_000)
        Process.sleep(backoff * 2 ** (tried - 1))
        remove_for_good(conn, name, tried + 1)

      result ->
        result
    end
  end

  # One deletion's result, an exit or raise of its call included, so the next is tried.
  defp attempt(fun) do
    fun.()
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp failure({:error, reason}), do: why(reason)
  defp failure(other), do: inspect(other)

  @doc """
  A sentence for why OpenShell would not make, fill or run a review's sandbox, for
  its row: the review fails with it, and nothing runs outside the sandbox.
  """
  def why(message) when is_binary(message), do: message

  def why(:not_owned),
    do: "The review's sandbox is not one this MC made, so nothing was run in it."

  def why(:timeout), do: "The review's checkout did not reach its sandbox in time."

  # OpenShell 0.1.7 ends a command it has no room to queue more input for with exit
  # status 74 and, on purpose, nothing on stderr.
  def why({:upload_failed, 74, ""}),
    do:
      "OpenShell refused to take the review's checkout into its sandbox. Starting the review again may get through."

  def why({:upload_failed, code, stderr}) do
    case String.trim(stderr) do
      "" ->
        "The review's checkout could not be put in its sandbox: its command exited #{code}."

      out ->
        "The review's checkout could not be put in its sandbox: its command exited #{code}: #{out}"
    end
  end

  def why({:read, reason}),
    do: "The review's checkout could not be read for its sandbox: #{:file.format_error(reason)}."

  def why({:broken, _reason}),
    do:
      "The connection to OpenShell broke while the review's checkout went into its sandbox. Starting the review again may get through."

  def why({:profile_differs, id}),
    do:
      "OpenShell's provider profile #{id} is not the one HAL-C2 makes, so the review's API key was not given to it. Delete that profile from the gateway and HAL-C2 makes its own."

  def why({:profile_refused, id, messages}),
    do: "OpenShell would not take HAL-C2's provider profile #{id}: #{Enum.join(messages, "; ")}"

  def why({:shared_gateway, _environments}),
    do:
      "This MC's OpenShell gateway holds another HAL-C2 environment's sandboxes, so it makes no review sandbox. Give each environment a gateway of its own."

  # A gateway that did not answer, which setup tries again first (#1900).
  def why(%{status: status, message: message}) when status in @transient,
    do: "OpenShell did not answer (#{message}). Starting the review again may get through."

  # The gateway's cap on the mutations it remembers, a day each (#1883).
  def why(%{message: message} = reason) when is_binary(message) do
    cond do
      message =~ "durable mutation admission limit" ->
        "The review hit OpenShell's request limit; this clears within a day."

      # Podman's storage was busy with another sandbox's, past `setup/2`'s tries.
      transient?(reason) ->
        "OpenShell could not make the review sandbox while another was being made (#{message}). Starting the review again may get through."

      true ->
        "OpenShell refused the review sandbox: #{message}"
    end
  end

  def why(reason), do: "OpenShell refused the review sandbox: #{inspect(reason)}"

  # Asked before the reaper: an MC without OpenShell needs `install`, which brings the
  # reaper too. Any other trouble with the endpoint is the connection's to report.
  defp installed do
    case OpenShell.endpoint() do
      {:error, :not_installed} -> {:error, not_installed()}
      _ -> :ok
    end
  end

  defp not_installed,
    do:
      "Code reviews run in an OpenShell sandbox, and OpenShell is not installed on this MC. Install it from Settings › Review sandboxes, or run `hal-c2-service openshell install`."

  defp driver_name("claudeAgent"), do: "Claude"
  defp driver_name("codex"), do: "Codex"
  defp driver_name(nil), do: "this agent"
  defp driver_name(driver), do: driver

  defp now, do: System.os_time(:second)

  # This home's review sandboxes and providers: what reap and reconcile list.
  defp selector, do: %{@role_label => "review", @home_label => OpenShell.instance()}

  @doc false
  def role_label, do: @role_label
  @doc false
  def home_label, do: @home_label
  @doc false
  def expires_label, do: @expires_label
  @doc false
  def owner, do: OpenShell.owner()
end

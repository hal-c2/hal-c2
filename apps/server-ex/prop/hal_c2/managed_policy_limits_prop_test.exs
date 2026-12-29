defmodule HalC2.ManagedPolicyLimitsPropTest do
  @moduledoc """
  The limits of a machine's managed policy (`HalC2.ManagedPolicy.Limits`).

  A state machine over one thread: the user switches its permission mode, sends messages,
  resumes its queue and starts a message from it by hand, its turns end, and the MC
  restarts under a policy with another cap, or without one. Whatever the order:

  - No turn reaches its provider while the thread's mode is above the cap. The provider's
    start is held at `:prepare_hook`, the last step before its runtime is asked.
  - The thread keeps the mode the user left it in. A switch above the cap is refused, and
    one to the mode it is in already never is.
  - A message to a thread above the cap is refused and leaves nothing behind. One taken
    before stays in its place in the queue, and a turn the restart cut off before its
    provider was asked goes back to the front of it. A restart holds the queue until the
    user resumes it or sends again, as it does without a policy, and under one that asks
    them to switch down first.
  - A new thread above the cap is not made.

  And two laws of the policy over the provider settings (`HalC2.ManagedPolicy.Providers`):
  what a client reads and writes back as it was leaves the user's own document as it was,
  and whatever it writes, the policy's fields read the same after as before.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{ManagedPolicy, Orchestration, StreamState}
  alias HalC2.ManagedPolicy.Providers
  alias HalC2.Orchestration.Recovery
  alias HalC2.Test.Policy

  @moduletag timeout: :infinity

  @thread "t1"
  @modes ~w(approval-required auto-accept-edits auto full-access)
  @names %{
    "approval-required" => "Supervised",
    "auto-accept-edits" => "Auto-accept edits",
    "auto" => "Auto",
    "full-access" => "Full access"
  }

  property "a thread above the policy's cap starts nothing and loses nothing",
    numtests: HalC2.Prop.numtests(60),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("policy-limits")
            HalC2.Prop.put_env(:prepare_hook, {__MODULE__, :reached_provider, [self()]})
            Process.put(:home, home)
            Process.delete(:provider)
            start(nil)
            {:ok, _} = create(@thread, "full-access")

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            under(nil)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # active: the message whose turn is at its provider; queue: those waiting, in order;
  # held: whether they wait for the user; ended: those whose turn is over; made: the other
  # threads.
  def initial_state do
    %{
      mode: "full-access",
      cap: nil,
      active: nil,
      queue: [],
      held: false,
      ended: [],
      next: 1,
      made: []
    }
  end

  def command(state) do
    frequency(
      waiting(state.queue) ++
        [
          {5, {:call, __MODULE__, :send_message, ["m#{state.next}"]}},
          {4, {:call, __MODULE__, :switch, [elements(@modes)]}},
          {4, {:call, __MODULE__, :restart, [elements([nil | @modes])]}},
          {3, {:call, __MODULE__, :finish, []}},
          {1, {:call, __MODULE__, :resume, []}},
          {1, {:call, __MODULE__, :make, ["other-#{length(state.made)}", elements(@modes)]}}
        ]
    )
  end

  defp waiting([]), do: []

  defp waiting(queue),
    do: [
      {4, {:call, __MODULE__, :start_queued, [elements(queue)]}},
      {3, {:call, __MODULE__, :resume, []}}
    ]

  def precondition(state, {:call, _, :finish, _}), do: state.active != nil
  def precondition(state, {:call, _, :start_queued, [msg]}), do: msg in state.queue
  def precondition(_state, _call), do: true

  # The user's message frees a held queue, and starts ahead of what it freed.
  def next_state(state, _result, {:call, _, :send_message, [msg]}) do
    state = %{state | next: state.next + 1}

    cond do
      over?(state) -> state
      state.active -> %{state | queue: state.queue ++ [msg], held: false}
      true -> %{state | active: msg, held: false}
    end
  end

  def next_state(state, _result, {:call, _, :switch, [mode]}),
    do: if(refused_switch?(state, mode), do: state, else: go_on(%{state | mode: mode}))

  def next_state(state, _result, {:call, _, :restart, [cap]}),
    do: %{
      state
      | cap: cap,
        active: nil,
        queue: List.wrap(state.active) ++ state.queue,
        held: true
    }

  def next_state(state, _result, {:call, _, :resume, _}),
    do: if(over?(state), do: state, else: go_on(%{state | held: false}))

  # One started by hand leaves the others as they are.
  def next_state(state, _result, {:call, _, :start_queued, [msg]}) do
    if state.active || over?(state),
      do: state,
      else: %{state | active: msg, queue: List.delete(state.queue, msg)}
  end

  def next_state(state, _result, {:call, _, :finish, _}),
    do: go_on(%{state | active: nil, ended: [state.active | state.ended]})

  def next_state(state, _result, {:call, _, :make, [id, mode]}),
    do: if(above?(mode, state.cap), do: state, else: %{state | made: [id | state.made]})

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :send_message, _} = call, result),
    do: answered?(result, over?(state) && turn_refusal(state)) and holds?(state, call, result)

  def postcondition(state, {:call, _, :switch, [mode]} = call, result),
    do:
      answered?(result, refused_switch?(state, mode) && refusal(state)) and
        holds?(state, call, result)

  def postcondition(state, {:call, _, :resume, _} = call, result),
    do: answered?(result, over?(state) && turn_refusal(state)) and holds?(state, call, result)

  # While another turn runs a queued message cannot be started, cap or no cap.
  def postcondition(state, {:call, _, :start_queued, _} = call, result) do
    answered? =
      if state.active,
        do: match?({:error, _}, result),
        else: answered?(result, over?(state) && turn_refusal(state))

    answered? and holds?(state, call, result)
  end

  def postcondition(state, {:call, _, :make, [id, mode]} = call, result) do
    above = above?(mode, state.cap)

    answered?(result, above && refusal(state)) and
      StreamState.list(stream(id), "thread") == [] == above and holds?(state, call, result)
  end

  def postcondition(state, call, result), do: holds?(state, call, result)

  defp answered?(result, false), do: match?({:ok, _}, result)
  defp answered?(result, message), do: result == {:error, message}

  # The first waiting message starts whenever nothing runs, nobody holds it and the cap
  # allows it.
  defp go_on(%{active: nil, held: false, queue: [next | rest]} = state),
    do: if(over?(state), do: state, else: %{state | active: next, queue: rest})

  defp go_on(state), do: state

  defp over?(state), do: above?(state.mode, state.cap)
  defp refused_switch?(state, mode), do: mode != state.mode and above?(mode, state.cap)

  defp above?(_mode, nil), do: false
  defp above?(mode, cap), do: rank(mode) > rank(cap)
  defp rank(mode), do: Enum.find_index(@modes, &(&1 == mode))

  defp refusal(state), do: "Acme limits threads to #{@names[state.cap]}."
  defp turn_refusal(state), do: refusal(state) <> " Switch this thread's mode to continue."

  # The thread is the model's after the call, and what is at the provider got there in a
  # mode the cap allows.
  defp holds?(state, call, result) do
    expected = next_state(state, result, call)
    thread = StreamState.get(stream(), "thread")[@thread]
    runs = StreamState.list(stream(), "run")
    of = fn statuses -> for run <- runs, run["status"] in statuses, do: run end

    queued = ["queued"] |> of.() |> Enum.sort_by(&{&1["queuePosition"], &1["ordinal"]})
    active = of.(~w(preparing starting running))

    thread["runtimeMode"] == expected.mode and
      Enum.map(queued, & &1["userMessageId"]) == expected.queue and
      Enum.all?(queued, &(&1["queueHeld"] == true == expected.held)) and
      Enum.map(active, & &1["userMessageId"]) == List.wrap(expected.active) and
      length(runs) == length(queued) + length(active) + length(expected.ended) and
      asked?(expected)
  end

  defp asked?(%{active: nil}), do: Process.get(:provider) == nil

  defp asked?(%{active: msg}) do
    {_pid, asked, mode, cap} = Process.get(:provider)
    asked == msg and not above?(mode, cap)
  end

  # --- commands -------------------------------------------------------------------

  def send_message(msg) do
    called(%{
      "type" => "message.dispatch",
      "messageId" => msg,
      "text" => "Show #{msg}",
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => "queue_after_active"}
    })
  end

  def switch(mode), do: called(%{"type" => "thread.runtime-mode.set", "runtimeMode" => mode})
  def resume, do: called(%{"type" => "queue.resume"})
  def start_queued(msg), do: called(%{"type" => "queued-run.start", "runId" => run_id(msg)})
  def make(id, mode), do: create(id, mode)

  # The turn at the provider ends, here by failing, and the queue goes on. Its caller is
  # answered before the process that ended it is done.
  def finish do
    {pid, _msg, _mode, _cap} = Process.delete(:provider)
    ref = Process.monitor(pid)
    send(pid, :finish)
    gone(pid, ref)
    settled(Process.delete(:starter))
  end

  # The MC goes with everything that was calling it, and comes back under the policy the
  # machine has by then.
  def restart(cap) do
    Process.delete(:provider)

    if starter = Process.delete(:starter) do
      {pid, ref} = starter
      Process.exit(pid, :kill)
      gone(pid, ref)
    end

    start(cap)
    Recovery.settle(@thread)
    called(fn -> Orchestration.start_next(@thread) end)
  end

  # `:prepare_hook`: the turn passed everything that could refuse it.
  def reached_provider(test, thread_id) do
    state = stream(thread_id)
    run = Enum.find(StreamState.list(state, "run"), &(&1["status"] in ~w(starting running)))
    mode = StreamState.get(state, "thread")[thread_id]["runtimeMode"]
    cap = ManagedPolicy.Limits.max_mode()
    send(test, {:provider, {self(), run["userMessageId"], mode, cap}})

    receive do
      :finish -> throw(:finished)
    after
      60_000 -> throw(:never_finished)
    end
  end

  # A call that starts a turn returns once that turn is over. So each has a process of its
  # own, and is done here once a turn is at its provider.
  defp called(%{} = command),
    do: called(fn -> Orchestration.dispatch(Map.put(command, "threadId", @thread)) end)

  defp called(call) do
    caller = spawn_monitor(fn -> exit({:answer, call.()}) end)
    if Process.get(:provider), do: answer(caller), else: settled(caller)
  end

  # What the caller got, if it is done, once a turn is at its provider or nothing is left
  # that could take one there: a turn's end starts the next from `HalC2.Streams.Tasks`.
  defp settled(caller, result \\ {:ok, :started}) do
    tasks = for pid <- Task.Supervisor.children(HalC2.Streams.Tasks), do: monitored(pid)

    case List.wrap(caller) ++ tasks do
      [] ->
        result

      [{pid, ref} | _] = left ->
        receive do
          {:provider, asked} ->
            Process.put(:provider, asked)
            if caller, do: Process.put(:starter, caller)
            for {_, ref} <- tasks, do: Process.demonitor(ref, [:flush])
            result

          {:DOWN, ^ref, :process, ^pid, reason} ->
            for {_, ref} <- left -- [caller], do: Process.demonitor(ref, [:flush])

            case reason do
              {:answer, answer} -> settled(nil, answer)
              _ when caller == nil -> settled(nil, result)
              _ -> {:exit, reason}
            end
        after
          10_000 -> raise "neither an answer nor a turn at its provider"
        end
    end
  end

  defp answer({pid, ref}) do
    receive do
      {:DOWN, ^ref, :process, ^pid, {:answer, result}} -> result
    after
      10_000 -> raise "no answer"
    end
  end

  defp gone(pid, ref) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      10_000 -> raise "it is still there"
    end
  end

  defp monitored(pid), do: {pid, Process.monitor(pid)}

  # Starting the services stops the ones that run.
  defp start(cap) do
    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(Process.get(:home), "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Effects,
      {Registry, keys: :unique, name: HalC2.Codex.Registry}
    ])

    under(cap)
  end

  defp under(nil) do
    Policy.remove()
    :ok = ManagedPolicy.load()
  end

  defp under(cap) do
    limits = %{"maxRuntimeMode" => cap}
    Policy.write(Process.get(:home), Policy.document(%{}, %{"limits" => limits}))
    :ok = ManagedPolicy.load()
  end

  defp create(id, mode) do
    Orchestration.dispatch(%{
      "type" => "thread.create",
      "threadId" => id,
      "projectId" => "project-1",
      "title" => "Cart totals",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => mode,
      "interactionMode" => "default"
    })
  end

  defp run_id(msg) do
    Enum.find_value(
      StreamState.list(stream(), "run"),
      &(&1["userMessageId"] == msg && &1["id"])
    )
  end

  defp stream(id \\ @thread), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

  # --- the policy over the provider settings ----------------------------------------

  property "what a client read under a policy and wrote back leaves the user's own settings",
    numtests: HalC2.Prop.numtests(400),
    max_size: 20 do
    forall {limits, own} <- {limits(), settings()} do
      shown = Providers.overlay(own, limits)
      kept = Providers.written(shown, own, limits)

      {:ok, document} = kept

      (in_order(document) == in_order(own) and Providers.overlay(shown, limits) == shown)
      |> when_fail(IO.inspect(%{limits: limits, own: own, shown: shown, kept: kept}))
    end
  end

  # The order of an instance's variables means nothing.
  defp in_order(%{"providerInstances" => instances} = settings) do
    sorted =
      Map.new(instances, fn
        {id, %{"environment" => rows} = entry} ->
          {id, %{entry | "environment" => Enum.sort(rows)}}

        other ->
          other
      end)

    %{settings | "providerInstances" => sorted}
  end

  defp in_order(settings), do: settings

  property "whatever a client writes, what the policy sets reads the same",
    numtests: HalC2.Prop.numtests(400),
    max_size: 20 do
    forall {limits, own, sent} <- {limits(), settings(), settings()} do
      case Providers.written(sent, own, limits) do
        {:error, path, _message} ->
          is_binary(path)

        {:ok, kept} ->
          for {id, entry} <- Providers.overlay(kept, limits)["providerInstances"] || %{},
              reduce: true do
            same? -> same? and fixed?(id, entry, limits)
          end
      end
      |> when_fail(IO.inspect(%{limits: limits, own: own, sent: sent}))
    end
  end

  # What starts `entry` is the policy's: the pin, or nothing under a cap that pins nothing.
  defp fixed?(id, entry, limits) do
    pin = limits["providers"]["instances"][entry["driver"] || id] || %{}
    cap? = limits["maxRuntimeMode"] != nil
    config = entry["config"] || %{}
    variables = for row <- entry["environment"] || [], do: {row["name"], row["value"]}
    pinned = for row <- pin["environment"] || [], do: {row["name"], row["value"]}

    cond do
      cap? ->
        config["binaryPath"] == pin["binaryPath"] and
          config["launchArgs"] == pin["launchArgs"] and Enum.sort(variables) == Enum.sort(pinned)

      pin["locked"] ->
        Enum.all?(~w(binaryPath launchArgs), &(pin[&1] in [nil, config[&1]])) and
          pinned -- variables == [] and
          Enum.count(variables, fn {name, _} -> List.keymember?(pinned, name, 0) end) ==
            length(pinned)

      true ->
        true
    end
  end

  defp limits do
    let {mode, pins} <- {oneof([nil | @modes]), some(~w(codex claudeAgent), pin())} do
      %{"providers" => %{"instances" => pins}}
      |> then(&if mode, do: Map.put(&1, "maxRuntimeMode", mode), else: &1)
    end
  end

  defp pin do
    let {locked, fields, rows} <-
          {boolean(), some(~w(binaryPath launchArgs), elements(~w(/opt/acme --acme))), rows()} do
      Map.merge(fields, %{
        "locked" => locked,
        "environment" => Enum.map(rows, &Map.take(&1, ~w(name value)))
      })
    end
  end

  # Entries only the user writes: a map or a list there is never empty, as a client that
  # clears one takes it out.
  defp settings do
    let {shared, instances} <-
          {some(~w(codex claudeAgent), config()),
           some(~w(codex claudeAgent codex-work claude-work), entry())} do
      Map.reject(
        %{
          "providers" => Map.reject(shared, fn {_, config} -> config == %{} end),
          "providerInstances" =>
            Map.new(instances, fn {id, entry} -> {id, Map.put(entry, "driver", driver(id))} end)
        },
        fn {_, entries} -> entries == %{} end
      )
    end
  end

  defp driver("claude" <> _), do: "claudeAgent"
  defp driver("codex" <> _), do: "codex"

  defp entry do
    let {config, rows, enabled} <- {config(), rows(), boolean()} do
      Map.reject(
        %{"config" => config, "environment" => rows, "enabled" => enabled},
        fn {_, value} -> value in [%{}, []] end
      )
    end
  end

  defp config,
    do: some(~w(binaryPath launchArgs homePath customModels), elements(~w(/opt/acme --mine /me)))

  defp rows do
    let rows <- some(~w(ANTHROPIC_BASE_URL CODEX_HOME DEBUG), elements(~w(one two))) do
      for {name, value} <- Enum.sort(rows),
          do: %{"name" => name, "value" => value, "sensitive" => false}
    end
  end

  # A map with some of `keys`, each with a value of its own.
  defp some(keys, value) do
    let picked <- for(key <- keys, do: {boolean(), key, value}) do
      for {true, key, value} <- picked, into: %{}, do: {key, value}
    end
  end
end

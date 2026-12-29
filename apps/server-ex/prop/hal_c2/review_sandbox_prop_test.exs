defmodule HalC2.ReviewSandboxPropTest do
  @moduledoc """
  `HalC2.ReviewSandbox` as a state machine: review sandboxes are opened for threads by
  owning plugins (across built-in and `acpRegistry` drivers), queried by turns
  (`for_turn/1`) and by the CLIProxyAPI reverse proxy (`lookup_gateway/1`), spend tokens
  across main and subagent keys (`spent/3`) and model calls (`charged/3`), and are closed
  explicitly or before opening.

  After every step:

  - ownership is sticky: the first plugin to open or close a thread owns it, and another
    plugin's open or close is refused;
  - `for_turn/1` is strictly fail-closed: it succeeds only while the thread has an open
    binding matching both driver and instance, and returns `{:error, _}` when missing,
    closed, over budget, or mismatched (including `acpRegistry` instances where the turn's
    driver is the raw ACP agent id);
  - every open binding mints a live per-review CLIProxyAPI gateway token resolvable via
    `lookup_gateway/1`, and closing (explicitly or by token budget) revokes that token
    immediately;
  - at most 16 model calls of a review are open at once (`watch_gateway/2`): the next is
    `:busy`, one that ends makes room for one, a closed review lets none in and tells the
    open ones, and a replaced lease's calls take no room of the new one's;
  - `report_tool?/2` names the tool whose taken report closes the review only while that
    review is open, and only the one it was opened with;
  - closing a thread before it is opened latches it closed so a later `open/1` fails;
  - `spent/3` replaces each key's count, zero included (a late subagent count lowers a
    result's remainder), `charged/3` adds up the gateway's calls, and the sandbox closes
    with reason `"tokens"` as soon as the keys' sum, or the calls' when more, exceeds the
    thread's token budget;
  - what a review adds to its home and scratch folder since it opened closes it with
    `"storage"` once past the limit, what cannot be measured closes it with
    `"unmeasured"`, and a measurement of a lease since replaced or
    closed changes nothing, nor does a charge for one of its model calls.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.Proxy
  alias HalC2.ReviewSandbox

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @threads ["p-t1", "p-t2"]
  @owners ["code-review", "other-plugin"]
  @providers [
    {"claudeAgent", "claudeAgent"},
    {"codex", "codex"},
    {"antigravity", "antigravity"},
    {"acpRegistry", "gemini"}
  ]
  @spend_keys ["main", "sub-1"]
  # Fills are far enough from the limit that a folder's own blocks do not matter.
  @storage_kib 250
  @max_model_calls 16

  property "review sandbox leases, ownership, gateway tokens, and token budgets stay fail-closed",
    numtests: HalC2.Prop.numtests(25) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # -- State machine model -------------------------------------------------------

  def initial_state do
    %{
      run_id: nil,
      threads: %{}
    }
  end

  defp thread_state(state, thread) do
    Map.get(state.threads, thread, %{
      status: :none,
      owner: nil,
      driver: nil,
      instance: nil,
      tokens: 0,
      spent: %{},
      filled: 0,
      calls: 0,
      ended: nil,
      had_token: false
    })
  end

  def command(_state) do
    oneof([
      {:call, __MODULE__, :do_open,
       [oneof(@threads), oneof(@owners), oneof(@providers), oneof([0, 500, 1_000])]},
      {:call, __MODULE__, :do_for_turn, [oneof(@threads), oneof(@providers)]},
      {:call, __MODULE__, :do_lookup_gateway, [oneof(@threads)]},
      {:call, __MODULE__, :do_spent,
       [oneof(@threads), oneof(@spend_keys), oneof([0, 100, 300, 600, 1_000])]},
      {:call, __MODULE__, :do_charged, [oneof(@threads), oneof([0, 100, 300, 600])]},
      {:call, __MODULE__, :do_fill,
       [oneof(@threads), oneof([:home, :scratch]), oneof([100, 200])]},
      {:call, __MODULE__, :do_unmeasured, [oneof(@threads)]},
      {:call, __MODULE__, :do_late_measurement, [oneof(@threads)]},
      {:call, __MODULE__, :do_late_charge, [oneof(@threads)]},
      {:call, __MODULE__, :do_model_calls, [oneof(@threads), oneof([1, 12, 20])]},
      {:call, __MODULE__, :do_end_model_call, [oneof(@threads), oneof([:end, :kill])]},
      {:call, __MODULE__, :do_report_tool, [oneof(@threads), oneof(@owners)]},
      {:call, __MODULE__, :do_close,
       [oneof(@threads), oneof([nil, "done", "time", "reported"]), oneof(@owners)]}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :do_open, [thread, owner, {driver, instance}, tokens]}) do
    t = thread_state(state, thread)

    cond do
      t.owner != nil and t.owner != owner ->
        state

      t.status == :closed ->
        state

      true ->
        next_t = %{
          status: :open,
          owner: t.owner || owner,
          driver: driver,
          instance: instance,
          tokens: tokens,
          spent: %{},
          filled: 0,
          calls: 0,
          ended: t.ended,
          had_token: true
        }

        %{state | threads: Map.put(state.threads, thread, next_t)}
    end
  end

  def next_state(state, _res, {:call, _, spend, [thread | _]} = call)
      when spend in [:do_spent, :do_charged] do
    t = thread_state(state, thread)

    case spending(t, call) do
      nil ->
        state

      spent ->
        next_t =
          if total(spent) > t.tokens do
            %{t | status: :closed, spent: %{}, ended: t.ended || "tokens"}
          else
            %{t | spent: spent}
          end

        %{state | threads: Map.put(state.threads, thread, next_t)}
    end
  end

  def next_state(state, _res, {:call, _, :do_unmeasured, [thread]}) do
    case thread_state(state, thread) do
      %{status: :open} = t ->
        t = %{t | status: :closed, spent: %{}, ended: t.ended || "unmeasured"}
        %{state | threads: Map.put(state.threads, thread, t)}

      _ ->
        state
    end
  end

  def next_state(state, _res, {:call, _, :do_fill, [thread, _place, kib]}) do
    case thread_state(state, thread) do
      %{status: :open} = t ->
        t = %{t | filled: t.filled + kib}

        t =
          if t.filled > @storage_kib,
            do: %{t | status: :closed, spent: %{}, ended: t.ended || "storage"},
            else: t

        %{state | threads: Map.put(state.threads, thread, t)}

      _ ->
        state
    end
  end

  def next_state(state, _res, {:call, _, :do_model_calls, [thread, n]}) do
    case thread_state(state, thread) do
      %{status: :open} = t ->
        t = %{t | calls: min(t.calls + n, @max_model_calls)}
        %{state | threads: Map.put(state.threads, thread, t)}

      _ ->
        state
    end
  end

  def next_state(state, _res, {:call, _, :do_end_model_call, [thread, _how]}) do
    case thread_state(state, thread) do
      %{status: :open, calls: calls} = t when calls > 0 ->
        %{state | threads: Map.put(state.threads, thread, %{t | calls: calls - 1})}

      _ ->
        state
    end
  end

  def next_state(state, _res, {:call, _, :do_close, [thread, reason, owner]}) do
    t = thread_state(state, thread)

    if t.owner != nil and t.owner != owner do
      state
    else
      next_ended =
        if is_nil(t.ended) and is_binary(reason) and reason != "", do: reason, else: t.ended

      next_t = %{
        t
        | status: :closed,
          owner: t.owner || owner,
          spent: %{},
          ended: next_ended
      }

      %{state | threads: Map.put(state.threads, thread, next_t)}
    end
  end

  def next_state(state, _res, _call), do: state

  # What an open, budgeted thread has spent after `call`, or nil when it counts nothing.
  defp spending(%{status: :open, tokens: limit} = t, call) when limit > 0 do
    case call do
      {:call, _, :do_spent, [_thread, key, count]} -> Map.put(t.spent, key, count)
      {:call, _, :do_charged, [_thread, 0]} -> nil
      {:call, _, :do_charged, [_thread, n]} -> Map.update(t.spent, :calls, n, &(&1 + n))
    end
  end

  defp spending(_t, _call), do: nil

  defp total(spent) do
    {calls, counts} = Map.pop(spent, :calls, 0)
    max(calls, counts |> Map.values() |> Enum.sum())
  end

  # -- Postconditions ------------------------------------------------------------

  def postcondition(
        state,
        {:call, _, :do_open, [thread, owner, {driver, instance}, _tokens]},
        res
      ) do
    t = thread_state(state, thread)

    cond do
      t.owner != nil and t.owner != owner ->
        match?({:error, _}, res)

      t.status == :closed ->
        match?({:error, _}, res)

      true ->
        case res do
          {:ok, %{sandbox: "agent:os:" <> _, token: token, home: home}} ->
            is_binary(token) and token != "" and is_binary(home) and File.dir?(home) and
              match?(%{driver: ^driver, instance: ^instance}, ReviewSandbox.binding(tid(thread)))

          _ ->
            false
        end
    end
  end

  def postcondition(state, {:call, _, :do_for_turn, [thread, {driver, instance}]}, res) do
    t = thread_state(state, thread)

    if t.status == :open and t.driver == driver and t.instance == instance do
      match?({:ok, %{review: true, provider: ^driver}}, res)
    else
      match?({:error, _}, res)
    end
  end

  def postcondition(state, {:call, _, :do_lookup_gateway, [thread]}, res) do
    t = thread_state(state, thread)

    case {t.status, t.had_token} do
      {:open, true} ->
        match?({:ok, %{base: "http://127.0.0.1:8317", key: "prop-test-key"}}, res)

      {_, true} ->
        res == :error

      _ ->
        res == :no_token
    end
  end

  def postcondition(state, {:call, _, spend, [thread | _]} = call, ended_after)
      when spend in [:do_spent, :do_charged] do
    t = thread_state(state, thread)

    case spending(t, call) do
      nil ->
        true

      spent ->
        if total(spent) > t.tokens do
          ended_after == (t.ended || "tokens") and ReviewSandbox.binding(tid(thread)) == nil and
            token_revoked?(thread)
        else
          ended_after == t.ended and ReviewSandbox.binding(tid(thread)) != nil
        end
    end
  end

  def postcondition(state, {:call, _, :do_unmeasured, [thread]}, ended_after) do
    case thread_state(state, thread) do
      %{status: :open} = t ->
        ended_after == (t.ended || "unmeasured") and
          ReviewSandbox.binding(tid(thread)) == nil and token_revoked?(thread)

      t ->
        ended_after == t.ended and ReviewSandbox.binding(tid(thread)) == nil
    end
  end

  def postcondition(state, {:call, _, :do_fill, [thread, _place, kib]}, ended_after) do
    case thread_state(state, thread) do
      %{status: :open, filled: filled} = t when filled + kib > @storage_kib ->
        ended_after == (t.ended || "storage") and
          ReviewSandbox.binding(tid(thread)) == nil and token_revoked?(thread)

      t ->
        ended_after == t.ended and
          ReviewSandbox.binding(tid(thread)) != nil == (t.status == :open)
    end
  end

  def postcondition(state, {:call, _, late, [thread]}, ended_after)
      when late in [:do_late_measurement, :do_late_charge] do
    t = thread_state(state, thread)

    ended_after == t.ended and
      ReviewSandbox.binding(tid(thread)) != nil == (t.status == :open)
  end

  def postcondition(state, {:call, _, :do_model_calls, [thread, n]}, res) do
    case thread_state(state, thread) do
      %{status: :open, calls: calls} ->
        room = min(n, @max_model_calls - calls)
        res == List.duplicate(:ok, room) ++ List.duplicate(:busy, n - room)

      %{had_token: true} ->
        Enum.all?(res, &(&1 == :closed))

      _ ->
        res == :no_token
    end
  end

  def postcondition(state, {:call, _, :do_end_model_call, [thread, _how]}, res) do
    t = thread_state(state, thread)
    res == if(t.status == :open and t.calls > 0, do: :ended, else: :none)
  end

  def postcondition(state, {:call, _, :do_report_tool, [thread, owner]}, res) do
    t = thread_state(state, thread)
    res == (t.status == :open and t.owner == owner)
  end

  def postcondition(state, {:call, _, :do_close, [thread, _reason, owner]}, res) do
    t = thread_state(state, thread)

    if t.owner != nil and t.owner != owner do
      match?({:error, _}, res)
    else
      res == :ok and ReviewSandbox.binding(tid(thread)) == nil and token_revoked?(thread)
    end
  end

  # -- Real system calls ---------------------------------------------------------

  def do_open(thread, owner, {driver, instance}, tokens) do
    thread_id = tid(thread)

    case ReviewSandbox.open(%{
           thread_id: thread_id,
           owner: owner,
           driver: driver,
           instance: instance,
           tier: "os",
           checkout: ctx(:checkout),
           clone: ctx(:clone),
           minutes: 10,
           tokens: tokens,
           tool: "#{owner}_report"
         }) do
      {:ok, info} ->
        binding = ReviewSandbox.binding(thread_id)
        if binding, do: put_token(thread, binding.gateway_token)

        {:ok,
         Map.merge(info, %{
           token: binding && binding.gateway_token,
           home: binding && binding.review_home
         })}

      other ->
        other
    end
  end

  def do_for_turn(thread, {driver, instance}) do
    # Mirror Orchestration.driver_for/1: for acpRegistry agents, turn.ids.driver is the raw agent id.
    turn_driver = if driver == "acpRegistry", do: instance, else: driver

    ReviewSandbox.for_turn(%{
      ids: %{thread: tid(thread), driver: turn_driver, instance: instance}
    })
  end

  def do_lookup_gateway(thread) do
    case get_token(thread) do
      nil -> :no_token
      token -> ReviewSandbox.lookup_gateway(token)
    end
  end

  def do_spent(thread, key, count) do
    thread_id = tid(thread)
    :ok = ReviewSandbox.spent(thread_id, key, count)
    ReviewSandbox.ended_settled(thread_id)
  end

  def do_charged(thread, tokens) do
    thread_id = tid(thread)
    :ok = ReviewSandbox.charged(thread_id, get_token(thread) || "never-opened", tokens)
    ReviewSandbox.ended_settled(thread_id)
  end

  # The measurement the server's own timer asks for, asked for now. While the folder is
  # unreadable there is none, rather than one without what is in it.
  def do_fill(thread, place, kib) do
    thread_id = tid(thread)

    with %{spec: spec, filled: filled} = binding <- ReviewSandbox.binding(thread_id) do
      dir = if place == :home, do: binding.review_home, else: HalC2.Scratch.thread_dir(thread_id)
      dir = Path.join(dir, "filled-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "file"), :crypto.strong_rand_bytes(kib * 1024))
      File.chmod!(dir, 0o000)
      unread = catch_error(ReviewSandbox.Storage.exceeded(spec, filled))
      File.chmod!(dir, 0o700)
      %RuntimeError{message: "du could not read all" <> _} = unread
      exceeded = ReviewSandbox.Storage.exceeded(spec, filled)
      send(ReviewSandbox, {:measured, thread_id, binding.gateway_token, exceeded, 0})
    end

    ReviewSandbox.ended_settled(thread_id)
  end

  # What the server hears once its tries to measure the open lease are used up.
  def do_unmeasured(thread) do
    thread_id = tid(thread)

    with %{gateway_token: token} <- ReviewSandbox.binding(thread_id),
         do: send(ReviewSandbox, {:measured, thread_id, token, "unmeasured", 0})

    ReviewSandbox.ended_settled(thread_id)
  end

  # Measurements of the thread's leases before its open one, arriving after all.
  def do_late_measurement(thread) do
    thread_id = tid(thread)

    for token <- replaced(thread),
        do: send(ReviewSandbox, {:measured, thread_id, token, "storage", 0})

    ReviewSandbox.ended_settled(thread_id)
  end

  # The same of their model calls, each past any budget here.
  def do_late_charge(thread) do
    thread_id = tid(thread)
    for token <- replaced(thread), do: :ok = ReviewSandbox.charged(thread_id, token, 1_001)
    ReviewSandbox.ended_settled(thread_id)
  end

  # The gateway tokens of the thread's leases before its open one.
  defp replaced(thread) do
    current = ReviewSandbox.binding(tid(thread))
    List.delete(Map.get(ctx(:minted), thread, []), current && current.gateway_token)
  end

  # `n` gateway requests, one after the other; each that is let in stays open in a process
  # of its own until `do_end_model_call/1` or its review's close ends it.
  def do_model_calls(thread, n) do
    case get_token(thread) do
      nil -> :no_token
      token -> for _ <- 1..n, do: open_model_call(thread, token)
    end
  end

  defp open_model_call(thread, token) do
    thread_id = tid(thread)
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        answer = ReviewSandbox.watch_gateway(token, thread_id)
        send(test, {self(), answer})

        if answer == :ok do
          receive do
            :end -> ReviewSandbox.unwatch_gateway(thread_id)
            {:review_sandbox_closed, ^thread_id} -> :ok
          end
        end
      end)

    receive do
      {^pid, :ok} ->
        put_ctx(:open_calls, &[{thread, token, pid, ref} | &1])
        :ok

      {^pid, refused} ->
        receive do: ({:DOWN, ^ref, _, _, _} -> refused)

      {:DOWN, ^ref, _, _, reason} ->
        {:crashed, reason}
    end
  end

  # Ends one open call of the thread's lease, if it has one: it takes its watch back, or is
  # killed before it can. A closed review's calls were told, so they are over.
  def do_end_model_call(thread, how) do
    current = ReviewSandbox.binding(tid(thread))
    token = current && current.gateway_token
    calls = Enum.filter(ctx(:open_calls), &(elem(&1, 0) == thread))

    case {current, Enum.find(calls, &(elem(&1, 1) == token))} do
      {nil, _} ->
        put_ctx(:open_calls, &(&1 -- calls))
        if Enum.all?(calls, &over?/1), do: :none, else: :never_told

      {_, nil} ->
        :none

      {_, {_, _, pid, _} = call} ->
        if how == :kill, do: Process.exit(pid, :kill), else: send(pid, :end)
        put_ctx(:open_calls, &List.delete(&1, call))
        if over?(call), do: :ended, else: :still_open
    end
  end

  defp over?({_thread, _token, _pid, ref}) do
    receive do
      {:DOWN, ^ref, _, _, _} -> true
    after
      5_000 -> false
    end
  end

  def do_report_tool(thread, owner),
    do: ReviewSandbox.report_tool?(tid(thread), "#{owner}_report")

  def do_close(thread, reason, owner) do
    ReviewSandbox.close(tid(thread), reason, owner)
  end

  # -- Per-case setup / teardown -------------------------------------------------

  # The services start under the case's own supervisor, and `end_case/0` stops them and
  # puts every setting back however far this got.
  defp begin_case do
    tmp = HalC2.Prop.scratch_home("review-sandbox")
    run_id = "prop-rs-#{System.unique_integer([:positive])}"
    checkout = Path.join(tmp, "checkout")
    clone = Path.join(tmp, "clone.git")

    Process.put(:review_sandbox_prop_ctx, %{
      run_id: run_id,
      tmp: tmp,
      checkout: checkout,
      clone: clone,
      tokens: %{},
      minted: %{},
      open_calls: []
    })

    File.mkdir_p!(checkout)
    File.mkdir_p!(clone)

    HalC2.Prop.put_env(:review_sandbox_proxy, %{
      base: "http://127.0.0.1:8317",
      key: "prop-test-key"
    })

    HalC2.Prop.put_env(:review_sandbox_storage, %{bytes: @storage_kib * 1024, free: 0})

    # A Codex review reads its instance's launch arguments and the profile they name: none
    # of this machine's.
    HalC2.Prop.put_system_env("HAL_C2_CODEX_LAUNCH_ARGS", nil)
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(tmp, "codex"))

    # A Linux machine with bubblewrap and socat, whatever this one has: the lease never
    # runs them, and the namespace probe runs `true`.
    HalC2.Prop.put_env(:os_type, {:unix, :linux})
    HalC2.Prop.put_env(:bwrap_paths, %{"bwrap" => "/bin/true", "socat" => "/bin/true"})

    HalC2.Prop.start_services([HalC2.Settings, Proxy, ReviewSandbox])

    # "gemini" is a configured `acpRegistry` instance, as a registry agent is in settings.
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "gemini" => %{
              "driver" => "acpRegistry",
              "enabled" => true,
              "config" => %{"agentId" => "gemini"}
            }
          }
        },
        version
      )
  end

  defp end_case do
    ctx = Process.delete(:review_sandbox_prop_ctx)

    try do
      if ctx && Process.whereis(ReviewSandbox) do
        for thread <- @threads do
          tid = "#{ctx.run_id}-#{thread}"
          _ = ReviewSandbox.close(tid, nil, nil)
          _ = Proxy.close_thread(tid)
        end

        for {_, _, pid, _} <- ctx.open_calls, do: Process.exit(pid, :kill)
      end
    after
      HalC2.Prop.stop_services()
      if ctx, do: File.rm_rf(ctx.tmp)
    end
  end

  defp ctx(key), do: Process.get(:review_sandbox_prop_ctx) |> Map.fetch!(key)

  defp put_ctx(key, update) do
    ctx = Process.get(:review_sandbox_prop_ctx)
    Process.put(:review_sandbox_prop_ctx, Map.update!(ctx, key, update))
  end

  defp tid(thread), do: "#{ctx(:run_id)}-#{thread}"

  defp put_token(thread, token) do
    c = Process.get(:review_sandbox_prop_ctx)
    minted = Map.update(c.minted, thread, [token], &[token | &1])
    tokens = Map.put(c.tokens, thread, token)
    Process.put(:review_sandbox_prop_ctx, %{c | tokens: tokens, minted: minted})
  end

  # A closed review's gateway token, if it had one, no longer resolves.
  defp token_revoked?(thread) do
    case get_token(thread) do
      nil -> true
      token -> ReviewSandbox.lookup_gateway(token) == :error
    end
  end

  defp get_token(thread) do
    c = Process.get(:review_sandbox_prop_ctx)
    Map.get(c.tokens, thread)
  end
end

defmodule HalC2.ReviewSandboxPropTest do
  @moduledoc """
  `HalC2.ReviewSandbox` as a state machine: review sandboxes are opened for threads by
  owning plugins (across built-in and `acpRegistry` drivers), queried by turns
  (`for_turn/1`) and by the CLIProxyAPI reverse proxy (`lookup_gateway/1`), spend tokens
  across main and subagent keys (`spent/3`) and model calls (`charged/2`), and are closed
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
  - closing a thread before it is opened latches it closed so a later `open/1` fails;
  - `spent/3` replaces each key's count, zero included (a late subagent count lowers a
    result's remainder), `charged/2` adds up the gateway's calls, and the sandbox closes
    with reason `"tokens"` as soon as the keys' sum, or the calls' when more, exceeds the
    thread's token budget.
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
      {:call, __MODULE__, :do_close,
       [oneof(@threads), oneof([nil, "done", "time"]), oneof(@owners)]}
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
          ended_after == (t.ended || "tokens") and ReviewSandbox.binding(tid(thread)) == nil
        else
          ended_after == t.ended and ReviewSandbox.binding(tid(thread)) != nil
        end
    end
  end

  def postcondition(state, {:call, _, :do_close, [thread, _reason, owner]}, res) do
    t = thread_state(state, thread)

    if t.owner != nil and t.owner != owner do
      match?({:error, _}, res)
    else
      res == :ok and ReviewSandbox.binding(tid(thread)) == nil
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
           tokens: tokens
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
    :ok = ReviewSandbox.charged(thread_id, tokens)
    ReviewSandbox.ended_settled(thread_id)
  end

  def do_close(thread, reason, owner) do
    ReviewSandbox.close(tid(thread), reason, owner)
  end

  # -- Per-case setup / teardown -------------------------------------------------

  defp begin_case do
    tmp = HalC2.Prop.scratch_home("review-sandbox")
    HalC2.Prop.start_services([HalC2.Settings])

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

    if Process.whereis(Proxy) == nil, do: {:ok, _} = Proxy.start_link()
    if Process.whereis(ReviewSandbox) == nil, do: {:ok, _} = ReviewSandbox.start_link()

    run_id = "prop-rs-#{System.unique_integer([:positive])}"
    checkout = Path.join(tmp, "checkout")
    clone = Path.join(tmp, "clone.git")
    File.mkdir_p!(checkout)
    File.mkdir_p!(clone)

    prev_proxy = Application.get_env(:hal_c2, :review_sandbox_proxy)
    prev_paths = Application.get_env(:hal_c2, :bwrap_paths)
    prev_os = Application.get_env(:hal_c2, :os_type)

    Application.put_env(:hal_c2, :review_sandbox_proxy, %{
      base: "http://127.0.0.1:8317",
      key: "prop-test-key"
    })

    # A Linux machine with bubblewrap and socat, whatever this one has: the lease never
    # runs them, and the namespace probe runs `true`.
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    Application.put_env(:hal_c2, :bwrap_paths, %{"bwrap" => "/bin/true", "socat" => "/bin/true"})

    Process.put(:review_sandbox_prop_ctx, %{
      run_id: run_id,
      tmp: tmp,
      checkout: checkout,
      clone: clone,
      tokens: %{},
      prev_proxy: prev_proxy,
      prev_paths: prev_paths,
      prev_os: prev_os
    })
  end

  defp end_case do
    case Process.delete(:review_sandbox_prop_ctx) do
      nil ->
        :ok

      ctx ->
        for thread <- @threads do
          tid = "#{ctx.run_id}-#{thread}"
          _ = ReviewSandbox.close(tid, nil, nil)
          _ = Proxy.close_thread(tid)
        end

        restore_env(:review_sandbox_proxy, ctx.prev_proxy)
        restore_env(:bwrap_paths, ctx.prev_paths)
        restore_env(:os_type, ctx.prev_os)
        HalC2.Prop.stop_services()
        File.rm_rf(ctx.tmp)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:hal_c2, key)
  defp restore_env(key, val), do: Application.put_env(:hal_c2, key, val)

  defp ctx(key), do: Process.get(:review_sandbox_prop_ctx) |> Map.fetch!(key)
  defp tid(thread), do: "#{ctx(:run_id)}-#{thread}"

  defp put_token(thread, token) do
    c = Process.get(:review_sandbox_prop_ctx)
    Process.put(:review_sandbox_prop_ctx, %{c | tokens: Map.put(c.tokens, thread, token)})
  end

  defp get_token(thread) do
    c = Process.get(:review_sandbox_prop_ctx)
    Map.get(c.tokens, thread)
  end
end

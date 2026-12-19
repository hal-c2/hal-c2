defmodule HalC2.ProviderUsageLimitsPropTest do
  @moduledoc """
  `HalC2.ProviderUsageLimits` against a model of the windows it publishes per
  instance. Probes read the fake provider CLIs, whose windows are the
  constants the unit test asserts; the promise modelled here is the routing
  between probes: a turn's sparse update or Claude event merges by window id
  into its own instance only (keeping a known reset or duration the update
  omits), a probe redraws exactly its instance, an `unsupported` instance is
  frozen against turn updates while its neighbours are not, the overage
  bucket takes each instance's own probed name, and a hot upgrade from the
  single-name state keeps that name for the built-in instance only. A cast
  in the pre-instance shape (queued across that upgrade) is the built-in's.
  A turn's reading that arrives while a check is under way is newer than what
  that check returns, so it lands on top of the check's windows (upstream #18723).

  A sandboxed review's agent (#1412) runs on its sandbox's API key: what its runtime
  hears of its quota, in a turn or between turns, changes no instance's windows.

  Plugins hear once each time another account signs in to an instance, never on a
  sign-out, the same account's plan changing, or the first account seen since the
  service started (restarts included). Another API key behind the same account is
  another account (#2326).

  A redemption runs against its own instance's CLI: a failed one keeps that
  instance's idempotency key for its retry, whatever the other instance does
  meanwhile, a finished one starts the next attempt on a new key, and only a
  finished one reads that instance's limits again.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.Claude
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)

  @codex ~w(codex codex-work)
  @claude ~w(claudeAgent claude-work)
  @instances @codex ++ @claude

  # An instance no probe reads, for the accounts `account/1` says a probe saw.
  @other "codex-other"
  @accounts %{
    a: %{"type" => "chatgpt", "email" => "a@example.com"},
    a_pro: %{"type" => "chatgpt", "email" => "a@example.com", "label" => "Pro"},
    b: %{"type" => "chatgpt", "email" => "b@example.com"},
    api_key: %{"type" => "apiKey", "label" => "OpenAI API Key"},
    key_one: %{"type" => "apiKey", "label" => "Claude API Key"},
    key_two: %{"type" => "apiKey", "label" => "Claude API Key"},
    signed_out: %{"status" => "unauthenticated", "message" => "Sign in."}
  }

  # The Claude API keys behind the accounts that report one (#2326): the same published
  # account, told apart by the key's hash.
  @keys %{key_one: "sk-ant-one", key_two: "sk-ant-two"}

  @epoch "2026-09-21T14:13:20.000Z"

  # What the fakes' probes publish, as {usedPercent, resetsAt, windowDurationMins}
  # by window id (the unit test pins the full shaping). The second account of
  # each driver is in settings (see `setup/0`), so every instance is probed and
  # no entry is swept as a missing provider's.
  @baseline %{
    "codex" => %{
      "primary" => {42.0, "2026-09-21T14:13:20.000Z", 300},
      "secondary" => {10.5, "2026-09-27T09:06:40.000Z", 10_080}
    },
    "claudeAgent" => %{
      "five_hour" => {30.0, "2026-09-24T15:00:00.123Z", 300},
      "seven_day" => {55.5, nil, 10_080},
      "seven_day_fable_1" => {12.0, "2026-09-30T00:00:00.000Z", 10_080}
    }
  }
  @driver %{
    "codex" => "codex",
    "codex-work" => "codex",
    "claudeAgent" => "claudeAgent",
    "claude-work" => "claudeAgent"
  }

  setup_all do
    HalC2.Prop.trap_real_clis(
      codex_command: ["python3", @fake_codex],
      claude_command: ["python3", @fake_claude]
    )
  end

  # The failed-check marker over any run of turn readings and checks, through the pure
  # `merge/3` and `after_probe/2` the service publishes with: a failed check with no
  # earlier reading is marked, a turn's reading shows its window yet leaves the mark, and
  # only a check that succeeds clears it. A failed check after a good one keeps that one.
  property "a failed check stays marked through turn readings until a check succeeds" do
    forall steps <-
             list(
               oneof([
                 {:reading, oneof(~w(primary secondary)), integer(0, 100)},
                 :check_fails,
                 {:check_ok, integer(0, 100)}
               ])
             ) do
      {published, marked?} =
        Enum.reduce(steps, {nil, false}, fn
          {:reading, id, used}, {published, marked?} ->
            window = %{"id" => id, "kind" => "session", "usedPercent" => used}
            {Limits.merge(published, [window], "t"), marked?}

          :check_fails, {published, marked?} ->
            failed = Limits.unavailable("t", "probeFailed")

            if published == nil or Map.has_key?(published, "unavailable"),
              do: {Limits.after_probe(published, failed), true},
              else: {Limits.after_probe(published, failed), marked?}

          {:check_ok, used}, {published, _marked?} ->
            ok =
              Limits.limits("t", [
                %{"id" => "primary", "kind" => "session", "usedPercent" => used}
              ])

            {Limits.after_probe(published, ok), false}
        end)

      published == nil or Map.has_key?(published, "unavailable") == marked?
    end
  end

  # A reading then a failed check still shows the reading, and repeating an unchanged
  # reading under the marker publishes the very same limits (nothing to push).
  property "readings under a failed-check marker survive failed checks and repeat silently" do
    forall {used, repeats, message} <-
             {integer(0, 100), integer(1, 4), oneof([nil, "Codex exited.", "Codex timed out."])} do
      failed = Limits.unavailable("t0", "probeFailed")
      window = %{"id" => "primary", "kind" => "session", "usedPercent" => used}
      shown = Limits.merge(Limits.after_probe(nil, failed), [window], "t1")

      repeated =
        Enum.reduce(1..repeats, shown, fn n, acc -> Limits.merge(acc, [window], "t#{n + 1}") end)

      later = Limits.unavailable("t9", "probeFailed", message)
      after_failed = Limits.after_probe(repeated, later)

      # The windows stay, and the marker is the newer check's own.
      repeated == shown and
        after_failed == Map.put(shown, "unavailable", later["unavailable"]) and
        [%{"usedPercent" => used}] == Enum.map(shown["windows"], &Map.take(&1, ["usedPercent"]))
    end
  end

  property "each instance keeps its own windows across updates, probes and upgrades",
    numtests: HalC2.Prop.numtests(50),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("provider-usage-limits")
    # A refused redemption leaves the fake's windows at their baseline.
    System.put_env("FAKE_CODEX_CONSUME_OUTCOME", "noCredit")
    System.put_env("FAKE_CODEX_CONSUME_LOG", Path.join(home, "consumed-codex"))
    System.put_env("FAKE_CODEX_CONSUME_FAIL", Path.join(home, "consume-fails"))
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])
    HalC2.Prop.start_services([Settings, Limits])

    {:ok, _} =
      Settings.put(
        %{
          "providerInstances" => %{
            "codex-work" => %{
              "driver" => "codex",
              "enabled" => true,
              "displayName" => "Work",
              "environment" => [
                %{
                  "name" => "FAKE_CODEX_CONSUME_LOG",
                  "value" => Path.join(home, "consumed-codex-work")
                }
              ]
            },
            "claude-work" => %{
              "driver" => "claudeAgent",
              "enabled" => true,
              "displayName" => "Work"
            }
          }
        },
        0
      )

    # Waits for the probes of every instance.
    :ok = Limits.refresh(nil)

    # As a second Claude account's probe would leave its bucket name.
    :sys.replace_state(Limits, fn state ->
      %{state | claude_names: %{"claudeAgent" => "Fable 1", "claude-work" => "Opus 2"}}
    end)
  end

  defp teardown do
    if Process.whereis(HalC2.Plugins) == self(), do: Process.unregister(HalC2.Plugins)
    HalC2.Prop.stop_services()

    for var <-
          ~w(FAKE_CODEX_ACCOUNT FAKE_CODEX_CONSUME_OUTCOME FAKE_CODEX_CONSUME_LOG FAKE_CODEX_CONSUME_FAIL),
        do: System.delete_env(var)
  end

  # --- model ------------------------------------------------------------------

  # windows: instance => window id => {usedPercent, resetsAt, mins}; names: the
  # overage bucket name each Claude instance's probe saw; frozen: instances a
  # probe found unsupported, whose turn updates are ignored; pending: the Codex
  # instances whose last redemption failed, so their next one retries its key.
  def initial_state do
    %{
      windows: Map.new(@instances, fn instance -> {instance, @baseline[@driver[instance]]} end),
      names: %{"claudeAgent" => "Fable 1", "claude-work" => "Opus 2"},
      frozen: MapSet.new(),
      pending: MapSet.new(),
      # The last account signed in to @other since the service started, as plugins
      # compare the next one with (`HalC2.Plugins.provider_account/1`).
      signed_in: nil
    }
  end

  def command(_state) do
    frequency([
      {5,
       {:call, __MODULE__, :update,
        [oneof(@codex), oneof(~w(primary secondary)), integer(0, 120), boolean(), boolean()]}},
      {5,
       {:call, __MODULE__, :claude_event,
        [
          oneof(@claude),
          oneof(~w(five_hour seven_day seven_day_overage_included)),
          integer(0, 100)
        ]}},
      {1,
       {:call, __MODULE__, :legacy_claude_event,
        [oneof(~w(five_hour seven_day seven_day_overage_included)), integer(0, 100)]}},
      {2, {:call, __MODULE__, :probe, [oneof(@instances)]}},
      {2,
       {:call, __MODULE__, :claude_event_during_probe,
        [oneof(@instances), oneof(@claude), oneof(~w(five_hour seven_day)), integer(0, 100)]}},
      {1, {:call, __MODULE__, :unsupported_probe, []}},
      {2, {:call, __MODULE__, :consume, [oneof(@codex), boolean()]}},
      {1, {:call, __MODULE__, :code_change_old, []}},
      {2,
       {:call, __MODULE__, :sandboxed_report, [oneof(@instances), integer(0, 100), boolean()]}},
      {4, {:call, __MODULE__, :read, []}},
      {4, {:call, __MODULE__, :account, [oneof(Map.keys(@accounts))]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :update, [instance, id, percent, resets?, mins?]}) do
    window = {norm(min(max(percent, 0), 100)), if(resets?, do: @epoch), if(mins?, do: 300)}
    merge_window(state, instance, id, window)
  end

  def next_state(state, _result, {:call, _, :claude_event, [instance, type, percent]}) do
    used = norm(percent / 100 * 100)

    case type do
      "five_hour" ->
        merge_window(state, instance, "five_hour", {used, @epoch, 300})

      "seven_day" ->
        merge_window(state, instance, "seven_day", {used, @epoch, 10_080})

      "seven_day_overage_included" ->
        case state.names[instance] do
          nil ->
            state

          name ->
            merge_window(state, instance, "seven_day_" <> slug(name), {used, @epoch, 10_080})
        end
    end
  end

  def next_state(state, result, {:call, mod, :legacy_claude_event, [type, percent]}),
    do: next_state(state, result, {:call, mod, :claude_event, ["claudeAgent", type, percent]})

  def next_state(state, _result, {:call, _, :probe, [instance]}), do: probed(state, instance)

  # The check returns first; the reading taken while it ran is the newer and stays.
  def next_state(
        state,
        result,
        {:call, mod, :claude_event_during_probe, [checked, instance, type, percent]}
      ),
      do:
        state
        |> probed(checked)
        |> next_state(result, {:call, mod, :claude_event, [instance, type, percent]})

  def next_state(state, _result, {:call, _, :consume, [instance, true]}),
    do: Map.update!(state, :pending, &MapSet.put(&1, instance))

  def next_state(state, _result, {:call, _, :consume, [instance, false]}) do
    state
    |> Map.update!(:pending, &MapSet.delete(&1, instance))
    |> probed(instance)
  end

  def next_state(state, _result, {:call, _, :unsupported_probe, []}) do
    state
    |> put_in([:windows, "codex"], %{})
    |> Map.update!(:frozen, &MapSet.put(&1, "codex"))
  end

  def next_state(state, _result, {:call, _, :code_change_old, []}),
    do: %{
      state
      | names: %{"claudeAgent" => "Fable 1"},
        pending: MapSet.intersection(state.pending, MapSet.new(["codex"]))
    }

  # Plugins hear of another account, never of a sign-out or the first one seen.
  def next_state(state, _result, {:call, _, :account, [name]}),
    do: %{state | signed_in: identity(name) || state.signed_in}

  # A restart probes every instance again and forgets the accounts and the keys of
  # failed redemptions with the rest of its state.
  def next_state(state, _result, {:call, _, :restart, []}) do
    probed = Enum.reduce(@instances, state, &probed(&2, &1))
    %{probed | pending: MapSet.new(), signed_in: nil}
  end

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :read, _}, view), do: view == state.windows

  # The attempt lands in its own instance's log, as the pending key or as a new one.
  def postcondition(state, {:call, _, :consume, [instance, fail?]}, {reply, before, later}) do
    retried? = instance in state.pending

    reply_ok =
      if fail?,
        do: match?({:error, %{"instanceId" => ^instance}}, reply),
        else: reply == {:ok, %{"outcome" => "noCredit"}}

    reply_ok and length(later) == length(before) + 1 and
      if(retried?,
        do: List.last(later) == List.last(before),
        else: List.last(later) not in before
      )
  end

  def postcondition(state, {:call, _, :account, [name]}, heard) do
    who = identity(name)
    heard == if(who != nil and state.signed_in not in [nil, who], do: 1, else: 0)
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp identity(:signed_out), do: nil
  defp identity(:api_key), do: :api_key
  defp identity(name) when name in [:key_one, :key_two], do: {:api_key, name}
  defp identity(name) when name in [:a, :a_pro], do: "a@example.com"
  defp identity(:b), do: "b@example.com"

  defp probed(state, instance) do
    state
    |> put_in([:windows, instance], @baseline[@driver[instance]])
    |> Map.update!(:frozen, &MapSet.delete(&1, instance))
    |> then(fn state ->
      # A probe names its overage bucket again: the fake always sees Fable 1.
      if instance in @claude,
        do: put_in(state.names[instance], "Fable 1"),
        else: state
    end)
  end

  # A sparse update upserts by id and keeps a known reset or duration it omits;
  # a frozen (unsupported) instance's windows do not move.
  defp merge_window(state, instance, id, {used, resets, mins}) do
    if instance in state.frozen do
      state
    else
      existing = state.windows[instance][id]
      {_used, old_resets, old_mins} = existing || {nil, nil, nil}
      window = {used, resets || old_resets, mins || old_mins}
      put_in(state.windows[instance][id], window)
    end
  end

  defp slug(name), do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_")
  defp norm(number), do: Float.round(number * 1.0, 6)

  # --- calls --------------------------------------------------------------------

  def update(instance, id, percent, resets?, mins?) do
    window =
      %{
        "id" => id,
        "kind" => if(id == "primary", do: "session", else: "weekly"),
        "label" => if(id == "primary", do: "Session", else: "Weekly"),
        "usedPercent" => percent
      }
      |> Limits.put_present("resetsAt", if(resets?, do: @epoch))
      |> Limits.put_present("windowDurationMins", if(mins?, do: 300))

    Limits.update(instance, [window])
    settle()
  end

  def claude_event(instance, type, percent) do
    Limits.claude_event(instance, %{
      "rateLimitType" => type,
      "utilization" => percent / 100,
      "resetsAt" => 1_790_000_000
    })

    settle()
  end

  # A sandboxed review's runtime hearing of its quota, in its turn or after it.
  def sandboxed_report(instance, percent, in_turn?) do
    ids = %{instance: instance}

    {:noreply, _} =
      case @driver[instance] do
        "codex" ->
          HalC2.Codex.ThreadRuntime.handle_info(
            {:json_rpc, nil,
             {:notification, "account/rateLimits/updated",
              %{
                "rateLimits" => %{
                  "limitId" => "codex",
                  "primary" => %{"usedPercent" => percent, "windowDurationMins" => 300}
                }
              }}},
            if(in_turn?,
              do: %{instance: instance, turn: %{sandbox: true, ids: ids}, v: 0},
              else: %{instance: instance, turn: nil, sandboxed: true, v: 0}
            )
          )

        "claudeAgent" ->
          HalC2.Claude.ThreadRuntime.handle_info(
            {:claude, nil,
             {:message,
              %{
                "type" => "rate_limit_event",
                "rate_limit_info" => %{
                  "rateLimitType" => "five_hour",
                  "utilization" => percent / 100,
                  "resetsAt" => 1_790_000_000
                }
              }}},
            claude_runtime(
              if(in_turn?,
                do: %{turn: %{sandbox: true, ids: ids}},
                else: %{last_ids: ids, launch: %{sandbox: true}}
              )
            )
          )
      end

    settle()
  end

  # A Claude runtime's own fresh state (`init/1`) with `fields` over it, so the stand-in
  # carries every field the runtime reads (#2906 added `:interrupted`).
  defp claude_runtime(fields) do
    {:ok, state} = HalC2.Claude.ThreadRuntime.init("thread-usage-limits-prop")
    Map.merge(state, fields)
  end

  # The cast `claude_event/1` sent before instances were routed; one can sit
  # in the mailbox across the upgrade that replaces it.
  def legacy_claude_event(type, percent) do
    GenServer.cast(Limits, {
      :claude_event,
      %{"rateLimitType" => type, "utilization" => percent / 100, "resetsAt" => 1_790_000_000}
    })

    settle()
  end

  def probe(instance), do: Limits.refresh([instance])

  # A check of `checked` is under way when a turn reports Claude's limits on `instance`.
  def claude_event_during_probe(checked, instance, type, percent) do
    request = :gen_server.send_request(Limits, {:refresh, [checked]})

    Limits.claude_event(instance, %{
      "rateLimitType" => type,
      "utilization" => percent / 100,
      "resetsAt" => 1_790_000_000
    })

    {:reply, reply} = :gen_server.wait_response(request, :infinity)
    settle()
    reply
  end

  # An account a probe saw for @other, which no probe reads; answers how many times
  # plugins heard of it. The test process stands in for the plugin host, so every cast
  # to it is here once the service answers `:sys.get_state/1`.
  def account(name) do
    unless Process.whereis(HalC2.Plugins), do: Process.register(self(), HalC2.Plugins)
    key = @keys[name] && Claude.key(@accounts[name], %{"ANTHROPIC_API_KEY" => @keys[name]})
    Limits.remember_account(@other, @accounts[name], key)
    :sys.get_state(Limits)
    heard(0)
  end

  defp heard(count) do
    receive do
      {:"$gen_cast", {:provider_account, @other}} -> heard(count + 1)
      {:"$gen_cast", {:provider_account, _}} -> heard(count)
    after
      0 -> count
    end
  end

  def restart do
    HalC2.Prop.restart_service(Limits)
    Limits.refresh(nil)
  end

  def unsupported_probe do
    System.put_env("FAKE_CODEX_ACCOUNT", "apiKey")
    result = Limits.refresh(["codex"])
    System.delete_env("FAKE_CODEX_ACCOUNT")
    result
  end

  # Redeems on `instance`, failing once if asked; {reply, its log before, after}.
  def consume(instance, fail?) do
    if fail?, do: File.write!(System.get_env("FAKE_CODEX_CONSUME_FAIL"), "")
    before = consumed(instance)
    reply = Limits.consume_reset_credit(%{"instanceId" => instance})
    {reply, before, consumed(instance)}
  end

  defp consumed(instance) do
    path = Path.join(Application.get_env(:hal_c2, :home), "consumed-#{instance}")

    case File.read(path) do
      {:ok, log} -> String.split(log)
      {:error, :enoent} -> []
    end
  end

  # What a hot upgrade meets from before bucket names and pending redemptions
  # were per instance: one of each, which `code_change/3` keeps for the built-in
  # instance only.
  def code_change_old do
    pid = Process.whereis(Limits)

    :sys.replace_state(pid, fn state ->
      {keys, state} = Map.pop(state, :redeem_keys)
      state |> Map.put(:claude_names, "Fable 1") |> Map.put(:redeem_key, keys["codex"])
    end)

    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, Limits, nil, :hot)
    :ok = :sys.resume(pid)
    settle()
  end

  def read, do: Map.new(@instances, fn instance -> {instance, view(Limits.get(instance))} end)

  # Casts are handled before this call returns.
  defp settle do
    _ = :sys.get_state(Limits)
    :ok
  end

  defp view(nil), do: %{}

  defp view(limits) do
    Map.new(limits["windows"] || [], fn window ->
      {window["id"],
       {norm(window["usedPercent"]), window["resetsAt"], window["windowDurationMins"]}}
    end)
  end
end

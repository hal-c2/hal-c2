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

  A reset credit is spent at most once each time it is asked for. A redemption runs
  against its own instance's account: one whose answer was lost keeps its idempotency
  key for the next time it is asked for, whatever other redemptions do meanwhile and
  across restarts, one in the middle of the attempt included. An answered one starts the
  next attempt on a new key, and only an answered one reads that instance's limits
  again. Requests made at once are one attempt with one answer. Nothing is asked of the
  provider that no request asked for. Claude's credits are counted on the provider's side
  too (`HalC2.Test.FakeClaudeCredits`).

  A check that fails keeps the last good windows, but not the ones read for a Codex
  workspace the saved login has left since (upstream #17711). Each instance is published
  with the workspace its last good check was signed in to, as a hash that is the same on
  every MC, and with none once no account with an email is.

  A failed check of a Claude shows the account of the last good one, as last known, while
  the config folder, sign-in variables and organization it was read under stand. Under any
  others that account and its windows are gone and the failure shows (#1372). An account a
  version that recorded none of these left is kept.

  A turn that fails at its usage limit has its instance read again, and marks its model as
  stopped until the reset the provider named, whatever that check says. The mark goes with
  a completed turn on that model, another account signing in, a redeemed reset, changed
  settings of the instance and a restart, and with nothing else.

  Muse's limits are only what its threads were told: the newest observation stands whatever
  order they arrive in, checks of the others leave it alone, and changed settings or a
  restart forget it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.Claude
  alias HalC2.Settings
  alias HalC2.Test.FakeClaudeCredits

  @moduletag timeout: :infinity

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)

  # Only bounds a hang: longer than any redemption here takes.
  @answer_wait 60_000

  @codex ~w(codex codex-work)
  @claude ~w(claudeAgent claude-work)
  @instances @codex ++ @claude

  # Told, never read (`HalC2.ProviderUsageLimits.Muse`).
  @muse "muse"
  @models ~w(m1 m2)

  # What the Codex login is for: "personal" but while a check says otherwise.
  @workspaces ~w(personal business)
  @stop_reset "2099-01-01T00:00:00Z"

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

  # A server cannot start inside a case, so one serves them all and `setup/0` banks anew.
  setup_all do
    dir = Path.expand("../../tmp/prop/claude-credits-#{System.pid()}", __DIR__)
    HalC2.PersistentTerm.put(__MODULE__, FakeClaudeCredits.start(dir, []))
    FakeClaudeCredits.stop()

    on_exit(fn ->
      :persistent_term.erase(__MODULE__)
      File.rm_rf!(dir)
    end)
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
    forall(cmds <- commands(__MODULE__), do: holds?(cmds))
  end

  # The same model over the few commands that make, end and outlive a stop or a Muse
  # report: among all of them, one seldom meets the settings change that forgets it.
  property "a stop and a told limit last until what ends them",
    numtests: HalC2.Prop.numtests(25),
    max_size: 40 do
    forall(
      cmds <- commands(__MODULE__, Map.put(initial_state(), :only, :told)),
      do: holds?(cmds)
    )
  end

  defp holds?(cmds) do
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

  defp setup do
    home = HalC2.Prop.scratch_home("provider-usage-limits")
    # A refused redemption leaves the fake's windows at their baseline.
    System.put_env("FAKE_CODEX_CONSUME_OUTCOME", "noCredit")
    System.put_env("FAKE_CODEX_CONSUME_LOG", Path.join(home, "consumed-codex"))
    System.put_env("FAKE_CODEX_CONSUME_FAIL", Path.join(home, "consume-fails"))
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])
    System.put_env("CODEX_HOME", home)
    System.put_env("FAKE_CODEX_WORKSPACE", "personal")
    sign_in_to("personal")
    FakeClaudeCredits.bank(fake(), home, banked())
    # Killed where it stands, as a crash would, also in the middle of an attempt.
    HalC2.Prop.start_services([Settings, Supervisor.child_spec(Limits, shutdown: :brutal_kill)])

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{@muse => %{"enabled" => true}},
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
        elem(Settings.get(), 1)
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
    FakeClaudeCredits.stop()

    for var <-
          ~w(CODEX_HOME FAKE_CODEX_WORKSPACE FAKE_CODEX_ACCOUNT FAKE_CODEX_CONSUME_OUTCOME
             FAKE_CODEX_CONSUME_LOG FAKE_CODEX_CONSUME_FAIL),
        do: System.delete_env(var)
  end

  defp fake, do: :persistent_term.get(__MODULE__)

  # Two kinds of reset that refill nothing, so using one leaves the fake's windows as they
  # are.
  @banked %{"g1" => 2, "g2" => 1}
  defp banked do
    for {id, kind} <- [{"g1", "full"}, {"g2", "fable"}],
        do: id |> FakeClaudeCredits.grant(kind, @banked[id]) |> Map.put("clears", [])
  end

  # --- model ------------------------------------------------------------------

  # windows: instance => window id => {usedPercent, resetsAt, mins}; names: the
  # overage bucket name each Claude instance's probe saw; frozen: instances a
  # probe found unsupported, whose turn updates are ignored; pending: the Codex
  # instances whose last redemption failed, so their next one retries its key;
  # banked: Claude's resets left on the account, offered: those the last check of
  # claudeAgent found; unanswered: the resets asked for whose answer never came, and
  # whether the account counted them; read_for: the workspace each Codex
  # instance's windows are known to be of; workspaces: the one it is published with; accounts: the setup each Claude
  # instance's account was read under (:same, or :unknown to an older version), nil without
  # one; failed: how its last check failed, `:kept` or `{:lost, setup}`; stopped: the
  # `{instance, model}` whose turn last stopped at a limit with a known reset; login: what
  # the last check found codex signed in with; observed: when the newest Muse report is of.
  def initial_state do
    %{
      windows:
        @instances
        |> Map.new(fn instance -> {instance, @baseline[@driver[instance]]} end)
        |> Map.put(@muse, %{}),
      names: %{"claudeAgent" => "Fable 1", "claude-work" => "Opus 2"},
      frozen: MapSet.new(),
      pending: MapSet.new(),
      banked: @banked,
      offered: Map.keys(@banked),
      unanswered: %{},
      read_for: Map.new(@codex, &{&1, "personal"}),
      workspaces: Map.new(@codex, &{&1, "personal"}),
      accounts: Map.new(@claude, &{&1, :same}),
      failed: %{},
      stopped: MapSet.new(),
      login: :chatgpt,
      observed: 0,
      # The last account signed in to @other since the service started, as plugins
      # compare the next one with (`HalC2.Plugins.provider_account/1`).
      signed_in: nil
    }
  end

  def command(%{only: :told}) do
    frequency([
      {4,
       {:call, __MODULE__, :limit_reached,
        [oneof(["codex-work", "claude-work"]), oneof(@models), true, 1]}},
      {1,
       {:call, __MODULE__, :turn_completed,
        [oneof(["codex-work", "claude-work"]), oneof(@models)]}},
      {4,
       {:call, __MODULE__, :muse_event,
        [integer(1, 6), oneof([nil, integer(0, 100)]), integer(0, 100)]}},
      {3, {:call, __MODULE__, :change_settings, [oneof(["codex-work", "claude-work", @muse])]}},
      {1, {:call, __MODULE__, :restart, []}},
      {4, {:call, __MODULE__, :stops, []}},
      {4, {:call, __MODULE__, :read, []}}
    ])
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
      {3, {:call, __MODULE__, :failing_probe, [oneof(@codex), oneof(@workspaces)]}},
      {2, {:call, __MODULE__, :probe_signed_in_to, [oneof(@codex), oneof(@workspaces)]}},
      {4, {:call, __MODULE__, :workspaces, []}},
      {4,
       {:call, __MODULE__, :failing_claude_probe,
        [oneof(@claude), oneof([:same, :same, :home, :key, :organization])]}},
      {4, {:call, __MODULE__, :shown, []}},
      {3, {:call, __MODULE__, :consume, [oneof(@codex), boolean(), integer(1, 3)]}},
      {4,
       {:call, __MODULE__, :use_claude_reset,
        [
          oneof([nil | Map.keys(@banked)]),
          oneof([:answered, :lost, :refused, :killed]),
          integer(1, 2)
        ]}},
      {1, {:call, __MODULE__, :code_change_old, []}},
      {2,
       {:call, __MODULE__, :sandboxed_report, [oneof(@instances), integer(0, 100), boolean()]}},
      {4, {:call, __MODULE__, :read, []}},
      {4, {:call, __MODULE__, :account, [oneof(Map.keys(@accounts))]}},
      {4,
       {:call, __MODULE__, :limit_reached,
        [oneof(@instances), oneof(@models), boolean(), integer(1, 3)]}},
      {2, {:call, __MODULE__, :turn_completed, [oneof(@instances), oneof(@models)]}},
      {4, {:call, __MODULE__, :stops, []}},
      {4,
       {:call, __MODULE__, :muse_event,
        [integer(1, 6), oneof([nil, integer(0, 100)]), oneof([nil, integer(0, 100)])]}},
      {1, {:call, __MODULE__, :change_settings, [oneof(["codex-work", "claude-work", @muse])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  # The versions that upgrade is from never used a Claude reset.
  def precondition(state, {:call, _, :code_change_old, []}), do: state.unanswered == %{}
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

  def next_state(state, _result, {:call, _, :consume, [instance, true, _count]}),
    do: Map.update!(state, :pending, &MapSet.put(&1, instance))

  def next_state(state, _result, {:call, _, :consume, [instance, false, _count]}) do
    state
    |> Map.update!(:pending, &MapSet.delete(&1, instance))
    |> probed(instance)
  end

  def next_state(state, result, {:call, mod, :use_claude_reset, [named, how, _count]}) do
    grant = grant(state, named)

    case how do
      _ when grant == nil ->
        state

      :refused ->
        put_in(state.unanswered[grant], state.unanswered[grant] || false)

      :lost ->
        state |> counted(grant) |> put_in([:unanswered, grant], true)

      :killed ->
        state
        |> counted(grant)
        |> put_in([:unanswered, grant], true)
        |> next_state(result, {:call, mod, :restart, []})

      :answered ->
        state
        |> counted(grant)
        |> Map.update!(:unanswered, &Map.delete(&1, grant))
        |> forget_stops("claudeAgent")
        |> probed("claudeAgent")
    end
  end

  def next_state(state, _result, {:call, _, :unsupported_probe, []}) do
    state
    |> put_in([:windows, "codex"], %{})
    |> put_in([:workspaces, "codex"], nil)
    |> Map.update!(:frozen, &MapSet.put(&1, "codex"))
    |> login(:api_key)
  end

  # The stop is marked before the check, whose account may be another one.
  def next_state(state, _result, {:call, _, :limit_reached, [instance, model, resets?, _count]}) do
    state =
      if resets?, do: update_in(state.stopped, &MapSet.put(&1, {instance, model})), else: state

    probed(state, instance)
  end

  def next_state(state, _result, {:call, _, :turn_completed, [instance, model]}),
    do: update_in(state.stopped, &MapSet.delete(&1, {instance, model}))

  def next_state(state, _result, {:call, _, :muse_event, [observed, session, weekly]}) do
    if observed < state.observed or {session, weekly} == {nil, nil} do
      state
    else
      state = %{state | observed: observed}

      state =
        if session,
          do: merge_window(state, @muse, "session", {norm(session), nil, 300}),
          else: state

      if weekly,
        do: merge_window(state, @muse, "weekly", {norm(weekly), @epoch, 10_080}),
        else: state
    end
  end

  def next_state(state, _result, {:call, _, :change_settings, [@muse]}),
    do: %{state | observed: 0, windows: %{state.windows | @muse => %{}}}

  def next_state(state, _result, {:call, _, :change_settings, [instance]}),
    do: state |> forget_stops(instance) |> probed(instance)

  # A failed check keeps the windows, but not those of a workspace the login has left. That
  # is told once: what turns report from then on is the new workspace's.
  def next_state(state, _result, {:call, _, :failing_probe, [instance, workspace]}) do
    state = Map.update!(state, :frozen, &MapSet.delete(&1, instance))

    if state.read_for[instance] in [nil, workspace] do
      state
    else
      state
      |> put_in([:windows, instance], %{})
      |> put_in([:read_for, instance], nil)
    end
  end

  def next_state(state, _result, {:call, _, :probe_signed_in_to, [instance, workspace]}) do
    state
    |> probed(instance)
    |> put_in([:read_for, instance], workspace)
    |> put_in([:workspaces, instance], workspace)
  end

  def next_state(state, _result, {:call, _, :failing_claude_probe, [instance, setup]}) do
    cond do
      state.accounts[instance] in [setup, :unknown] ->
        put_in(state.failed[instance], :kept)

      state.failed[instance] == {:lost, setup} ->
        state

      true ->
        state = if instance == "claudeAgent", do: %{state | offered: []}, else: state

        state
        |> put_in([:windows, instance], %{})
        |> put_in([:accounts, instance], nil)
        |> put_in([:failed, instance], {:lost, setup})
        |> Map.update!(:names, &Map.delete(&1, instance))
    end
  end

  def next_state(state, _result, {:call, _, :code_change_old, []}),
    do: %{
      state
      | names: %{"claudeAgent" => "Fable 1"},
        accounts: Map.new(state.accounts, fn {id, setup} -> {id, setup && :unknown} end),
        failed: %{},
        pending: MapSet.intersection(state.pending, MapSet.new(["codex"]))
    }

  # Plugins hear of another account, never of a sign-out or the first one seen.
  def next_state(state, _result, {:call, _, :account, [name]}),
    do: %{state | signed_in: identity(name) || state.signed_in}

  # A restart probes every instance again and forgets the accounts with the rest of its
  # state, but not the keys of redemptions without an answer.
  def next_state(state, _result, {:call, _, :restart, []}) do
    probed = Enum.reduce(@instances, state, &probed(&2, &1))

    %{
      probed
      | signed_in: nil,
        stopped: MapSet.new(),
        observed: 0,
        windows: %{probed.windows | @muse => %{}}
    }
  end

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :read, _}, view), do: view == state.windows

  def postcondition(state, {:call, _, :workspaces, _}, published) do
    claude = Map.new(@claude, &{&1, if(state.accounts[&1], do: "org-private")})

    published ==
      state.workspaces
      |> Map.merge(claude)
      |> Map.new(fn {instance, workspace} -> {instance, Limits.workspace_id(workspace)} end)
  end

  def postcondition(state, {:call, _, :stops, _}, {stopped, windows}),
    do: stopped == state.stopped and windows == MapSet.size(stopped)

  def postcondition(state, {:call, _, :shown, _}, shown) do
    shown ==
      Map.new(@claude, fn instance ->
        failure =
          case state.failed[instance] do
            {:lost, _setup} -> :lost
            other -> other
          end

        {instance, {state.accounts[instance] != nil, failure}}
      end)
  end

  # The attempt lands in its own instance's log once, as the pending key or as a new one,
  # and everyone who asked hears the same.
  def postcondition(
        state,
        {:call, _, :consume, [instance, fail?, count]},
        {replies, before, later}
      ) do
    retried? = instance in state.pending

    reply_ok =
      if fail?,
        do: match?({:error, %{"instanceId" => ^instance}}, hd(replies)),
        else: hd(replies) == {:ok, %{"outcome" => "noCredit"}}

    reply_ok and replies == List.duplicate(hd(replies), count) and
      length(later) == length(before) + 1 and
      if(retried?,
        do: List.last(later) == List.last(before),
        else: List.last(later) not in before
      )
  end

  # One claim at most, for the reset meant and under the key it was last asked with, and
  # the account counts each request a user made once.
  def postcondition(
        state,
        {:call, _, :use_claude_reset, [named, how, count]} = call,
        {replies, before, later, spent}
      ) do
    grant = grant(state, named)
    retried? = Map.has_key?(state.unanswered, grant)

    claimed_ok =
      case Enum.drop(later, length(before)) do
        [] -> grant == nil
        [{^grant, key}] when retried? -> key == before |> Map.new() |> Map.get(grant)
        [{^grant, key}] -> key not in Enum.map(before, &elem(&1, 1))
        _ -> false
      end

    reply_ok =
      if grant != nil and how == :answered,
        do: hd(replies) == {:ok, %{"outcome" => "reset"}},
        else: match?({:error, %{"instanceId" => "claudeAgent"}}, hd(replies))

    banked = next_state(state, nil, call).banked

    claimed_ok and reply_ok and replies == List.duplicate(hd(replies), count) and
      Enum.all?(@banked, fn {id, left} -> Enum.count(spent, &(&1 == id)) == left - banked[id] end)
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

  # The reset a request means: the one it names, if it can still be used or was asked for
  # before, else one without an answer yet, else the next one offered.
  defp grant(state, nil),
    do: Enum.min(Map.keys(state.unanswered), fn -> List.first(state.offered) end)

  defp grant(state, named),
    do: if(named in state.offered or Map.has_key?(state.unanswered, named), do: named)

  # The account counts an attempt the first time it arrives.
  defp counted(state, grant),
    do: if(state.unanswered[grant], do: state, else: update_in(state.banked[grant], &(&1 - 1)))

  defp probed(%{} = state, "claudeAgent" = instance) do
    offered = for {id, left} <- Enum.sort(state.banked), left > 0, do: id
    redrawn(%{state | offered: offered}, instance)
  end

  defp probed(state, instance) when instance in @codex do
    state = if instance == "codex", do: login(state, :chatgpt), else: state

    state
    |> put_in([:read_for, instance], "personal")
    |> put_in([:workspaces, instance], "personal")
    |> redrawn(instance)
  end

  defp probed(state, instance), do: redrawn(state, instance)

  # Another account signed in to codex: turns stopped on the one before it.
  defp login(%{login: login} = state, login), do: state
  defp login(state, login), do: %{state | login: login} |> forget_stops("codex")

  defp forget_stops(state, instance),
    do: update_in(state.stopped, &MapSet.reject(&1, fn {id, _model} -> id == instance end))

  defp redrawn(state, instance) do
    state
    |> put_in([:windows, instance], @baseline[@driver[instance]])
    |> Map.update!(:frozen, &MapSet.delete(&1, instance))
    |> then(fn state ->
      # A probe names its overage bucket again: the fake always sees Fable 1.
      if instance in @claude do
        state
        |> put_in([:names, instance], "Fable 1")
        |> put_in([:accounts, instance], :same)
        |> Map.update!(:failed, &Map.delete(&1, instance))
      else
        state
      end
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

  # `count` turns of `model` stopped at the limit before the service hears of the first.
  def limit_reached(instance, model, resets?, count) do
    :ok = :sys.suspend(Limits)
    for _ <- 1..count, do: Limits.limit_reached(instance, model, if(resets?, do: @stop_reset))
    :ok = :sys.resume(Limits)
    settle()
  end

  def turn_completed(instance, model) do
    Limits.turn_completed(instance, model)
    settle()
  end

  # The models marked as stopped, and how many such windows `Limits.windows/0` lists.
  def stops do
    stopped = for id <- @instances, model <- @models, Limits.stopped(id, model), do: {id, model}
    {MapSet.new(stopped), Enum.count(Limits.windows(), &(&1["id"] == "stopped"))}
  end

  # What a Muse thread's CLI tells of the account, observed at `observed`.
  def muse_event(observed, session, weekly) do
    {:ok, reset, _} = DateTime.from_iso8601(@epoch)

    Limits.muse_event(@muse, %{
      "observedAtMs" => observed,
      "tier" => "Muse Pro",
      "window" => session && %{"usedPercent" => session, "windowDurationMins" => 300},
      "weekly" =>
        weekly &&
          %{"usedPercent" => weekly, "resetsAtMs" => DateTime.to_unix(reset, :millisecond)}
    })

    settle()
  end

  # Another binary for Muse, another variable for the rest: read again where one can be.
  def change_settings(instance) do
    {settings, version} = Settings.get()
    changed = Integer.to_string(System.unique_integer([:positive]))

    settings =
      if instance == @muse,
        do: put_in(settings, ["providers", @muse, "binaryPath"], "/nowhere/" <> changed),
        else:
          update_in(settings, ["providerInstances", instance, "environment"], fn environment ->
            [%{"name" => "PROP_CHANGED", "value" => changed} | List.wrap(environment)]
            |> Enum.uniq_by(& &1["name"])
          end)

    {:ok, _} = Settings.put(settings, version)
    settle()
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

  # A check that Codex answers while its login is for `workspace`.
  def probe_signed_in_to(instance, workspace) do
    sign_in_to(workspace)
    System.put_env("FAKE_CODEX_WORKSPACE", workspace)
    result = Limits.refresh([instance])
    System.put_env("FAKE_CODEX_WORKSPACE", "personal")
    sign_in_to("personal")
    result
  end

  # The `workspaceId` each account is published with.
  def workspaces do
    settle()

    Map.new(@instances, fn instance ->
      entry = %{"instanceId" => instance, "auth" => %{"status" => "authenticated"}}
      {instance, Limits.put(entry)["auth"]["workspaceId"]}
    end)
  end

  # A check that Codex fails while its login is for `workspace`.
  def failing_probe(instance, workspace) do
    sign_in_to(workspace)
    Application.put_env(:hal_c2, :codex_command, ["false"])
    result = Limits.refresh([instance])
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    sign_in_to("personal")
    result
  end

  # A check Claude ends before it says who is signed in, under a setup changed in one way.
  def failing_claude_probe(instance, setup) do
    login = System.fetch_env!("CLAUDE_CONFIG_DIR")
    account = Path.join(login, ".claude.json")
    saved = File.read!(account)

    case setup do
      :same -> :ok
      :home -> System.put_env("CLAUDE_CONFIG_DIR", login <> "-other")
      :key -> System.put_env("ANTHROPIC_API_KEY", "sk-ant-other")
      :organization -> File.write!(account, ~s({"oauthAccount": {"organizationUuid": "other"}}))
    end

    System.put_env("FAKE_CLAUDE_EXIT_AT_START", "no account")
    result = Limits.refresh([instance])
    settle()
    System.delete_env("FAKE_CLAUDE_EXIT_AT_START")
    System.delete_env("ANTHROPIC_API_KEY")
    System.put_env("CLAUDE_CONFIG_DIR", login)
    File.write!(account, saved)
    result
  end

  # Whether each Claude shows an account, and what it says of its last check.
  def shown do
    settle()

    Map.new(@claude, fn instance ->
      entry =
        Limits.put(%{
          "instanceId" => instance,
          "status" => "ready",
          "auth" => %{"status" => "authenticated"}
        })

      failure =
        case entry["message"] do
          nil -> nil
          "Claude's last status check failed." <> _ -> :kept
          "Claude Agent CLI failed" <> _ -> :lost
        end

      {instance, {entry["auth"]["email"] == "me@example.com", failure}}
    end)
  end

  defp sign_in_to(workspace) do
    path = Path.join(System.fetch_env!("CODEX_HOME"), "auth.json")
    File.write!(path, JSON.encode!(%{"tokens" => %{"account_id" => workspace}}))
  end

  # Redeems on `instance` for `count` clients at once, failing once if asked;
  # {replies, its log before, after}.
  def consume(instance, fail?, count) do
    if fail?, do: File.write!(System.get_env("FAKE_CODEX_CONSUME_FAIL"), "")
    before = consumed(instance)
    replies = Task.await_many(ask_at_once(%{"instanceId" => instance}, count), :infinity)
    {replies, before, consumed(instance)}
  end

  # Uses the Claude reset `named` (nil for whichever comes next) for `count` clients at
  # once: `:lost` is counted and its answer lost, `:refused` is turned down uncounted, and
  # `:killed` has the service die once Anthropic has the request, before its answer.
  # {replies, claims before, after, resets counted so far}.
  def use_claude_reset(named, how, count) do
    fake = fake()
    before = FakeClaudeCredits.claims(fake)
    FakeClaudeCredits.answer(fake, %{lost: [:lost], refused: [{429, %{}}]}[how] || [])
    if how == :killed, do: FakeClaudeCredits.hold(fake, self())

    input = Limits.put_present(%{"instanceId" => "claudeAgent"}, "creditId", named)
    tasks = [%{ref: first} | _] = ask_at_once(input, count)

    # Without a reset to use nothing is claimed, and the answer comes at once.
    if how == :killed do
      receive do
        {:claim, handler} -> kill_during_claim(handler)
        {^first, _reply} = answered -> requeue(first, answered)
      after
        @answer_wait -> raise "no claim reached Anthropic, and no answer came"
      end
    end

    replies = Task.await_many(tasks, :infinity)
    FakeClaudeCredits.answer(fake, [])
    FakeClaudeCredits.hold(fake, nil)
    {replies, before, FakeClaudeCredits.claims(fake), FakeClaudeCredits.spent(fake)}
  end

  # Puts a task's answer back for `Task.await_many/2`, ahead of the task's end.
  defp requeue(ref, answered) do
    receive do
      {:DOWN, ^ref, _, _, _} = down ->
        send(self(), answered)
        send(self(), down)
    after
      @answer_wait -> raise "an answered request did not end"
    end
  end

  defp kill_during_claim(handler) do
    HalC2.Prop.restart_service(Limits, fn ->
      send(handler, :go)

      receive do
        {:claimed, ^handler} -> :ok
      after
        @answer_wait -> raise "the claim was not settled"
      end
    end)

    Limits.refresh(nil)
  end

  # Requests that are all waiting before the service handles the first.
  defp ask_at_once(input, count) do
    :ok = :sys.suspend(Limits)
    tasks = for _ <- 1..count, do: Task.async(fn -> Limits.consume_reset_credit(input) end)
    await_queued(Process.whereis(Limits), count)
    :ok = :sys.resume(Limits)
    tasks
  end

  defp await_queued(pid, count) do
    {:messages, messages} = Process.info(pid, :messages)

    unless Enum.count(messages, &match?({:"$gen_call", _, {:redeem, _, _, _, _}}, &1)) == count do
      Process.sleep(1)
      await_queued(pid, count)
    end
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
      # Nor did it record what a Claude account was read under, or that a check failed.
      for key <- [:checked, :failed], do: :ets.match_delete(Limits, {{key, :_}, :_})
      {keys, state} = state |> Map.drop([:redeemed, :probed_at]) |> Map.pop(:redeem_keys)
      state |> Map.put(:claude_names, "Fable 1") |> Map.put(:redeem_key, keys[{"codex", nil}])
    end)

    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, Limits, nil, :hot)
    :ok = :sys.resume(pid)
    settle()
  end

  def read,
    do: Map.new([@muse | @instances], fn instance -> {instance, view(Limits.get(instance))} end)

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

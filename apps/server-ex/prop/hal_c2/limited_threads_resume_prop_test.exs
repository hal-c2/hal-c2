defmodule HalC2.LimitedThreadsResumePropTest do
  @moduledoc """
  A state machine over limit recovery (`HalC2.Orchestration.LimitRecovery`) for a
  delegated task's subagent on Claude, on the fake CLI in `test/support/fake_claude.py`:
  the subagent stops on a usage limit that resets in an hour; the user turns
  auto-resume and snoozing for limited threads on and off; the thread that delegated
  it is archived, settled or deleted, and unarchived or unsettled again, and the service
  that settles the subagents of such a thread (`HalC2.Orchestration.Settlement`) sweeps
  while the subagent waits for its resume; the recovery
  sweep runs now or just after the reset; the MC stops after a sweep sent the resume
  and before the agent started it (its start held at the provider turn's start
  effect, as the MC records the run in that moment); the user cancels the resume at
  the reset after a sweep decided on it and before it dispatched it; the user snoozes the
  subagent, or makes a choice for its stop, after a sweep decided to arm it and before it
  dispatched that; the user switches
  the subagent between two agents; the user chooses to resume or snooze until the
  reset, naming one option or both; the user snoozes the subagent until a time of their
  own past the reset, or wakes it by unsnoozing, pinning or settling and unsettling it;
  and the MC restarts.

  The promise: the settings never arm the subagent while its caller is archived,
  settled or deleted (upstream #30363, #27951), and otherwise arm it as they say; a
  resume armed before the caller was put away still goes out, and a caller brought back
  has it armed, as the subagent does not settle while either is to come. Each automatic resume
  reaches the agent exactly once, across restarts too: one cut off by a restart is
  sent again once on start-up, and one the agent had started is not (upstream #31292).
  A resume cancelled before it was dispatched is refused and never reaches the agent
  (#3609). A choice holds for the agent it was made for: only that agent resumes, and
  an update that leaves an option out keeps it only while the subagent is on that agent
  (#3680). The subagent is snoozed until the reset exactly while the choice that stands
  says so, so no wake time outlives its choice. A wake ends the choice's snooze for good,
  and so does a snooze to another time, which only the user's own choice to snooze until
  the reset moves and which a resume waits out: the settings arm a stop snoozed by hand
  without snoozing it. They never replace a choice of the user's, one made since the sweep
  decided to arm the stop included.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{LimitRecovery, Recovery, Settlement}

  @moduletag timeout: :infinity

  @caller "lt-caller"
  @sub "lt-subagent"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @continue "Continue where you left off."
  @agents ["claudeAgent", "claude-work"]
  @selection %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
  @active ~w(preparing queued starting running waiting)

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a limited subagent is armed only for a caller still in use, and each resume reaches its agent once",
    numtests: HalC2.Prop.numtests(100),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            # A case that failed while the MC stopped must not leave it so.
            Recovery.leaving(false)
            stop_runtime()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("limited-threads")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    prompts = Path.join(home, "prompts.log")
    Process.put(:prompts, prompts)
    Process.delete(:reset_ms)

    HalC2.Prop.put_env(:claude_command, [
      "env",
      "FAKE_CLAUDE_PROMPT_LOG=#{prompts}",
      "python3",
      "-u",
      @fake_claude
    ])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "claude-work" => %{"driver" => "claudeAgent", "enabled" => true}
          }
        },
        0
      )

    for tid <- [@caller, @sub] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => tid,
          "projectId" => "project-1",
          "title" => tid,
          "modelSelection" => @selection,
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "worktreePath" => work
        })
    end

    # A client's thread.create names no lineage; delegate_task's child has this one.
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @caller}

    {:ok, _} =
      HalC2.Streams.commit(@sub, :thread, [{"thread", @sub, %{"s" => %{"lineage" => lineage}}}])

    :ok = HalC2.Streams.subscribe(@sub, self(), nil)
    :ok
  end

  # --- model ----------------------------------------------------------------------

  # caller: :live, :archived, :settled or :deleted. auto, snooze: the settings.
  # limited: the subagent's latest run stopped on the limit and no resume went out for
  # it. agent: the one the subagent is on. armed: nil, or the choice made for that stop
  # (`auto`: whether it resumes at the reset, `snooze`: whether it is snoozed until then,
  # `agent`: the one it was made for). wake: what the subagent is snoozed until, nil,
  # :reset or :hand (the user's own time, past the reset). sent: the automatic resumes
  # that went out, each of which reaches the agent once.
  def initial_state,
    do: %{
      caller: :live,
      auto: false,
      snooze: false,
      limited: false,
      agent: hd(@agents),
      armed: nil,
      wake: nil,
      sent: 0
    }

  # Weighted toward the states that matter: a resume due at the reset is the only place
  # `cut_off` and `cancel_between` apply, and getting there takes a limit, auto-resume
  # on, and a sweep that arms it. So an unlimited subagent is limited soon, a limited
  # one gets auto-resume turned on and swept at `:now` to arm it, and once armed to
  # resume the reset sweep's interruptions (`cancel_between`, `cut_off`) dominate. The
  # rest stay reachable at a lower weight, and a put-away caller is still brought back.
  # A choice made for the agent switched away from is where leaving an option out
  # matters, so an armed subagent is switched, and then mostly given a new choice. So is
  # a choice whose snooze the user ended, so a snoozed subagent is woken or moved often.
  # A stop snoozed by hand before the settings arm it is where they must yield, so an
  # unarmed one is snoozed often and seldom woken, and acted on as the sweep arms it.
  # The caller is put away mostly while a resume or a wake is to come, and the service
  # that settles its subagents then mostly sweeps, as only then must it leave this one.
  def command(state) do
    frequency(
      [
        {if(state.limited, do: 1, else: 8), {:call, __MODULE__, :limit, []}},
        {if(state.limited and not (state.auto and state.caller == :live), do: 8, else: 1),
         {:call, __MODULE__, :settings, [frequency([{4, true}, {1, false}]), boolean()]}},
        {if(armable?(state), do: 10, else: 2), {:call, __MODULE__, :sweep, [:now]}},
        {if(expect(state, :reset) == :resume, do: 2, else: 1),
         {:call, __MODULE__, :sweep, [:reset]}},
        {1, {:call, __MODULE__, :restart, []}},
        {if(state.limited and state.armed != nil and not switched?(state), do: 5, else: 1),
         {:call, __MODULE__, :switch, [other(state.agent)]}},
        {if(state.wake == nil or state.armed == nil, do: 1, else: 5),
         {:call, __MODULE__, :wake, [oneof([:unsnooze, :pin, :settle])]}},
        {cond do
           state.limited and state.armed == nil and state.wake == nil -> 5
           state.wake == :reset -> 2
           true -> 1
         end, {:call, __MODULE__, :snooze_by_hand, []}}
      ] ++
        if(armable?(state),
          do: [{4, {:call, __MODULE__, :act_between, [oneof([:snooze_by_hand, choice()])]}}],
          else: []
        ) ++
        if(state.limited,
          do: [
            {cond do
               switched?(state) -> 14
               state.armed != nil and state.wake != :reset -> 6
               true -> 3
             end, {:call, __MODULE__, :choose, [choice()]}}
          ],
          else: []
        ) ++
        if(state.caller == :live,
          do: [
            {if(followed?(%{state | caller: :settled}), do: 8, else: 1),
             {:call, __MODULE__, :put_away, [oneof([:archive, :settle, :delete])]}}
          ],
          else: []
        ) ++
        if(state.caller in [:archived, :settled],
          do: [{3, {:call, __MODULE__, :bring_back, []}}],
          else: []
        ) ++
        if(followed?(state), do: [{12, {:call, __MODULE__, :follow, []}}], else: []) ++
        if(expect(state, :reset) == :resume,
          do: [
            {8, {:call, __MODULE__, :cancel_between, []}},
            {4, {:call, __MODULE__, :cut_off, []}}
          ],
          else: []
        )
    )
  end

  # A limited, unarmed subagent that the settings would arm on a sweep now.
  defp armable?(state),
    do: match?({:arm, _, _}, expect(state, :now))

  # The caller was put away, and the stop still waits for its reset: armed to resume or
  # snoozed until then, or left for the settings to arm.
  defp followed?(%{limited: true, caller: caller} = state) when caller != :live do
    if state.armed,
      do: (state.armed.auto and not switched?(state)) or state.wake != nil,
      else: state.auto or state.snooze
  end

  defp followed?(_state), do: false

  # At least one of the two options, each on or off.
  defp choice do
    oneof(
      for auto <- [true, false, nil],
          snooze <- [true, false, nil],
          auto != nil or snooze != nil do
        for {option, on?} <- [{"autoResume", auto}, {"snooze", snooze}], on? != nil, into: %{} do
          {option, on?}
        end
      end
    )
  end

  defp other(agent), do: hd(@agents -- [agent])

  # The standing choice was made for the agent the subagent has since left.
  defp switched?(state), do: state.armed != nil and state.armed.agent != state.agent

  def precondition(state, {:call, _, :switch, [agent]}), do: state.agent != agent
  def precondition(state, {:call, _, :choose, [_]}), do: state.limited
  def precondition(state, {:call, _, :put_away, [_]}), do: state.caller == :live
  def precondition(state, {:call, _, :bring_back, []}), do: state.caller in [:archived, :settled]
  def precondition(state, {:call, _, :follow, []}), do: followed?(state)
  def precondition(state, {:call, _, :cut_off, []}), do: expect(state, :reset) == :resume

  def precondition(state, {:call, _, :cancel_between, []}),
    do: expect(state, :reset) == :resume

  def precondition(state, {:call, _, :act_between, [_]}), do: armable?(state)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :limit, []}),
    do: %{state | limited: true, armed: nil, wake: nil}

  def next_state(state, _result, {:call, _, :settings, [auto, snooze]}),
    do: %{state | auto: auto, snooze: snooze}

  def next_state(state, _result, {:call, _, :put_away, [how]}),
    do: %{state | caller: %{archive: :archived, settle: :settled, delete: :deleted}[how]}

  def next_state(state, _result, {:call, _, :bring_back, []}), do: %{state | caller: :live}

  def next_state(state, _result, {:call, _, :sweep, [at]}) do
    case expect(state, at) do
      {:arm, auto, snooze} -> armed_by_settings(state, auto, snooze)
      :resume -> resumed(state)
      nil -> state
    end
  end

  def next_state(state, _result, {:call, _, :cut_off, []}), do: resumed(state)

  def next_state(state, _result, {:call, _, :cancel_between, []}),
    do: next_state(state, nil, {:call, __MODULE__, :choose, [%{"autoResume" => false}]})

  # The arm lands on what the user did first: a choice of theirs stands as it is.
  def next_state(state, _result, {:call, _, :act_between, [act]}) do
    {:arm, auto, snooze} = expect(state, :now)
    acted = next_state(state, nil, act_call(act))
    if acted.armed, do: acted, else: armed_by_settings(acted, auto, snooze)
  end

  def next_state(state, _result, {:call, _, :switch, [agent]}), do: %{state | agent: agent}

  def next_state(state, _result, {:call, _, :wake, [_how]}), do: snoozed(state, nil)
  def next_state(state, _result, {:call, _, :snooze_by_hand, []}), do: snoozed(state, :hand)

  # An option left out keeps the choice made for the agent the subagent is still on.
  def next_state(state, _result, {:call, _, :choose, [choice]}) do
    kept =
      if state.armed == nil or switched?(state),
        do: %{auto: false, snooze: false},
        else: state.armed

    armed(
      state,
      Map.get(choice, "autoResume", kept.auto),
      Map.get(choice, "snooze", kept.snooze)
    )
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: state
  def next_state(state, _result, {:call, _, :follow, []}), do: state

  # A choice sets the wake time to the reset or clears the one a choice set, and leaves
  # the user's own be.
  defp armed(state, auto, snooze) do
    wake = if snooze, do: :reset, else: if(state.wake == :hand, do: :hand)
    %{state | armed: %{auto: auto, snooze: snooze, agent: state.agent}, wake: wake}
  end

  # The settings leave a snooze of the user's own running and add none to it.
  defp armed_by_settings(state, auto, snooze),
    do: armed(state, auto, snooze and state.wake != :hand)

  defp act_call(:snooze_by_hand), do: {:call, __MODULE__, :snooze_by_hand, []}
  defp act_call(choice), do: {:call, __MODULE__, :choose, [choice]}

  # The user woke the subagent, or snoozed it until a time of their own: the snooze the
  # standing choice asked for is over, and its resume stands.
  defp snoozed(state, wake),
    do: %{state | wake: wake, armed: state.armed && %{state.armed | snooze: false}}

  defp resumed(state), do: %{state | limited: false, wake: nil, sent: state.sent + 1}

  # What a sweep at `at` does for the subagent. The settings arm an unarmed stop, but
  # not for a caller put away; past the reset only auto-resume arms, and a stop armed to
  # resume resumes, whatever became of its caller since, while the subagent is on the
  # agent it was armed for and not snoozed past the reset.
  defp expect(%{limited: false}, _at), do: nil

  defp expect(%{armed: nil} = state, at) do
    snooze = state.snooze and at == :now

    if (state.auto or snooze) and state.caller == :live,
      do: {:arm, state.auto, snooze}
  end

  defp expect(%{wake: :hand}, :reset), do: nil
  defp expect(%{armed: %{auto: true, agent: agent}, agent: agent}, :reset), do: :resume
  defp expect(_state, _at), do: nil

  # Every command answers how many resumes the subagent's timeline shows and its agent
  # got, the choice that stands for its stop, and what it is snoozed until; a sweep also
  # what it did for the subagent.
  def postcondition(state, {:call, _, :sweep, [at]} = call, seen) do
    expected = expect(state, at)
    seen.commands == List.wrap(expected) and seen?(next_state(state, nil, call), seen)
  end

  # The cancel that committed after the sweep decided wins: its resume is refused.
  def postcondition(state, {:call, _, :cancel_between, []} = call, seen) do
    seen.decided == :resume and seen.answer == {:error, "limit-resume-withdrawn"} and
      seen?(next_state(state, nil, call), seen)
  end

  def postcondition(state, {:call, _, :act_between, [_]} = call, seen) do
    seen.decided == expect(state, :now) and seen.answer == :ok and
      seen?(next_state(state, nil, call), seen)
  end

  def postcondition(state, {:call, _, :follow, []}, seen),
    do: not seen.settled and seen?(state, seen)

  def postcondition(state, call, seen), do: seen?(next_state(state, nil, call), seen)

  defp seen?(state, seen) do
    choice = if state.limited and state.armed, do: {state.armed.auto, state.armed.snooze}

    seen.sent == state.sent and seen.prompts == state.sent and seen.choice == choice and
      seen.wake == state.wake
  end

  # --- commands ---------------------------------------------------------------------

  # The subagent stops on a limit that resets in an hour, on whichever agent it is on.
  def limit do
    reset = System.system_time(:second) + 3600
    Process.put(:reset_ms, reset * 1000)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @sub,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => "usage limit until #{reset}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    settled()
    observed()
  end

  def settings(auto, snooze) do
    {settings, version} = HalC2.Settings.get()
    change = %{"autoResumeLimitedThreads" => auto, "snoozeLimitedThreads" => snooze}
    {:ok, _} = HalC2.Settings.put(Map.merge(settings, change), version)

    observed()
  end

  def switch(agent) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider.switch",
        "threadId" => @sub,
        "modelSelection" => %{@selection | "instanceId" => agent}
      })

    observed()
  end

  # The user wakes the subagent; settling it ends its snooze too, and unsettling brings it
  # back with the same stop.
  def wake(how) do
    types =
      %{
        unsnooze: ["thread.unsnooze"],
        pin: ["thread.pin"],
        settle: ["thread.settle", "thread.unsettle"]
      }[how]

    for type <- types,
        do: {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => @sub})

    observed()
  end

  # Three hours on: past the reset of any limit so far.
  def snooze_by_hand do
    until = HalC2.Projection.JS.iso(clock(:now) + 3 * 3_600_000)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.snooze",
        "threadId" => @sub,
        "snoozedUntil" => until
      })

    observed()
  end

  # The user's choice for the stop the thread shows, as a client sends it: only the
  # options it names.
  def choose(choice) do
    shell = HalC2.Projection.Shell.thread_shell(current(@sub))
    stop = %{"runId" => shell["latestRunId"], "resetAt" => shell["usageLimitResetAt"]}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => @sub,
        "limitRecovery" => Map.merge(stop, choice)
      })

    observed()
  end

  def put_away(how) do
    {:ok, _} =
      Orchestration.dispatch(%{"type" => "thread.#{how}", "threadId" => @caller})

    observed()
  end

  def bring_back do
    caller = StreamState.get(current(@caller), "thread")[@caller]
    type = if caller["archivedAt"], do: "thread.unarchive", else: "thread.unsettle"
    {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => @caller})
    observed()
  end

  # One sweep of the service that settles a put away caller's subagents. It runs for this
  # alone, as it would settle one with nothing to come.
  def follow do
    flush_rows()
    :ok = GenServer.call(HalC2.Shell, :sync)
    {:ok, service} = Settlement.start_link(interval: nil)
    :ok = Settlement.sweep()
    :ok = GenServer.stop(service)
    observed()
  end

  def sweep(at) do
    commands = sweep_at(at)
    settled()
    Map.put(observed(), :commands, Enum.map(commands, &summary/1))
  end

  # A sweep past the reset sends the resume, and the MC stops as the agent is about to
  # start it: the run is recorded, the provider never got it. The next boot sends it.
  def cut_off do
    HalC2.Prop.put_env(:effects_hook, {__MODULE__, :hold_start, [self()]})
    # The clock comes from this process: the sweeper's dictionary has no reset.
    clock = clock(:reset)
    {sweeper, ref} = spawn_monitor(fn -> sweep_at(clock) end)

    held =
      receive do
        {:start_held, held} -> held
      after
        @wait_ms -> raise "the resume's start was never tried"
      end

    Recovery.leaving(true)
    Process.exit(held, :kill)
    Process.exit(sweeper, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the sweeper outlived its kill"
    end

    HalC2.Prop.put_env(:effects_hook, nil)
    boot()
  end

  # A sweep past the reset decides on the resume (`LimitRecovery.decide/3`); the user
  # cancels the resume at the reset; then the sweep dispatches what it decided.
  def cancel_between do
    decided = LimitRecovery.decide(@sub, clock(:reset))
    choose(%{"autoResume" => false})

    answer =
      case decided && Orchestration.dispatch(decided) do
        {:error, %{"code" => code}} -> {:error, code}
        other -> other
      end

    settled()
    Map.merge(observed(), %{decided: decided && summary(decided), answer: answer})
  end

  # A sweep now decides to arm the stop; the user snoozes the subagent or makes a choice of
  # their own; then the sweep dispatches the arm.
  def act_between(act) do
    flush_rows()
    decided = LimitRecovery.decide(@sub, clock(:now))
    {:call, _, name, args} = act_call(act)
    apply(__MODULE__, name, args)
    answer = with {:ok, _} <- decided && Orchestration.dispatch(decided), do: :ok
    Map.merge(observed(), %{decided: decided && summary(decided), answer: answer})
  end

  def restart do
    Recovery.leaving(true)
    boot()
  end

  # The MC stops and starts again: Claude's process goes, the streams come back from
  # the store, and boot recovery settles and continues what was left.
  defp boot do
    stop_runtime()
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
    HalC2.Prop.restart_service(HalC2.Orchestration.TurnWatch)
    HalC2.Prop.restart_service(HalC2.Streams)
    _ = :sys.get_state(HalC2.Shell)
    :ok = HalC2.Streams.subscribe(@sub, self(), nil)
    Recovery.run()
    Recovery.continue()
    settled()
    observed()
  end

  # The `:effects_hook` holding the subagent's turn start until the MC stops.
  def hold_start(driver, :execute, %{"type" => "provider-turn.start", "threadId" => @sub}) do
    send(driver, {:start_held, self()})

    receive do
      :never -> :ok
    after
      @wait_ms * 4 -> exit(:held_too_long)
    end
  end

  def hold_start(_driver, _stage, _record), do: :ok

  # --- the real side ----------------------------------------------------------------

  defp sweep_at(at) when is_atom(at), do: sweep_at(clock(at))

  defp sweep_at(clock) do
    flush_rows()
    for %{"threadId" => @sub} = command <- LimitRecovery.sweep(clock), do: command
  end

  # The recovery reads the caller, and finds limited threads, by their sidebar rows.
  defp flush_rows, do: for(tid <- [@caller, @sub], do: HalC2.Streams.flush_shell(tid))

  # Now, or a minute past the latest limit's reset.
  defp clock(:now), do: System.system_time(:millisecond)
  defp clock(:reset), do: (Process.get(:reset_ms) || clock(:now)) + 60_000

  defp summary(%{"type" => "thread.metadata.update", "limitRecovery" => recovery}),
    do: {:arm, recovery["autoResume"], recovery["snooze"]}

  defp summary(%{"type" => "message.dispatch", "text" => @continue}), do: :resume
  defp summary(command), do: command["type"]

  # The resumes the subagent's timeline shows, those its agent got (a prompt may hand
  # over what the other agent did first), the choice that stands for its latest run, and
  # what it is snoozed until.
  defp observed do
    sent =
      current(@sub)
      |> StreamState.list("message")
      |> Enum.count(&(&1["role"] == "user" and &1["text"] == @continue))

    prompts =
      case File.read(Process.get(:prompts)) do
        {:ok, log} ->
          log
          |> String.split("\n", trim: true)
          |> Enum.count(&String.ends_with?(JSON.decode!(&1), @continue))

        {:error, _} ->
          0
      end

    shell = HalC2.Projection.Shell.thread_shell(current(@sub))
    recovery = shell["limitRecovery"]

    choice =
      if recovery && recovery["runId"] == shell["latestRunId"],
        do: {recovery["autoResume"], recovery["snooze"]}

    until = HalC2.Projection.JS.epoch_ms(shell["snoozedUntil"])

    wake =
      cond do
        until == nil -> nil
        until == Process.get(:reset_ms) -> :reset
        true -> :hand
      end

    settled = shell["settledOverride"] == "settled"
    %{sent: sent, prompts: prompts, choice: choice, wake: wake, settled: settled}
  end

  # Until the subagent has nothing running or queued.
  defp settled(deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    runs = StreamState.list(current(@sub), "run")

    if Enum.any?(runs, &(&1["status"] in @active)) do
      receive do
        {:hal_c2_stream, @sub, _} -> settled(deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "the subagent never settled: #{inspect(Enum.map(runs, & &1["status"]))}"
      end
    else
      :ok
    end
  end

  defp stop_runtime do
    case Registry.lookup(HalC2.Claude.Registry, @sub) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        GenServer.stop(pid, :shutdown)
        assert_receive {:DOWN, ^ref, :process, _, _}, @wait_ms

      [] ->
        :ok
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end

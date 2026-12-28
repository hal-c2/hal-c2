defmodule HalC2.ClaudeSessionPropTest do
  @moduledoc """
  A state machine over the turns of one Claude thread (`HalC2.Claude.ThreadRuntime`)
  on the fake CLI in `test/support/fake_claude.py`: turns on one model or another
  (Opus 4.6 and 4.5, which run an effort and take fast mode, or Haiku 4.5, which takes
  neither), with fast mode on, off or unset, that say hello, leave a subagent and a command
  running in the background, put Claude's own session in plan mode (EnterPlanMode), or
  ask which mode the session runs in, compact the conversation (`/compact`), fail once
  Claude has started them, or that Claude acknowledges without ever starting a turn
  for; and the user stopping the thread between turns. Every resumed process first runs
  a turn of its own, reporting a background task the previous one left behind. Each process is handed HAL-C2's MCP
  server over stdin when the thread's project lets agents reach the browser (a choice
  made per run, opposite to the environment's, so a turn that read the environment's
  would launch differently from the next), which Claude takes or refuses
  (`HalC2.Claude.Session`), and a turn can ask which tools it has. A turn on a new process can find Claude slow to
  answer about that server, so its message is held: meanwhile the MC can go down and
  the next one adopt the process (it runs durable), and the user can stop the turn,
  until Claude answers. Between turns Claude's settings in the project can turn
  bypassing permissions off, and Auto mode with it, the MC can let go of the thread's
  runtime, as on a restart, and, with no Claude process up, Claude can lose what the
  session's transcript held (its messages, or the whole file), as when it went down
  before saving a prompt, or the thread can be left to resume it at a message Claude
  cannot resume at (a subagent's).

  The promise: the process up takes a turn's model and fast mode live
  (`HalC2.Claude.LiveSettings`), except a model without an effort after one with:
  dropping the effort needs a new process. A turn that needs one while background work
  runs is refused, and the work and its Claude process are kept; any other turn runs,
  on the same process when it takes the selection live, so the work survives it,
  unless Claude started the turn and it failed: that ends the work and keeps the
  process. Stopping between turns ends the background work with its process, and so
  does the MC letting go of the runtime: no subagent of the thread is left running
  (Upstream #36569). Claude's process exiting between turns ends that work too, and so
  does the user force stopping a later turn on the same process, which kills the
  runtime: the subagents read as interrupted, not running and not failed
  (hal-c2#3319). Settling a thread whose runtime died (killed, never running its
  terminate) ends the work it left listed (hal-c2#3504), and the work an import's
  source listed on the thread's provider thread with it (hal-c2#3521); when that list
  is all the thread has left, the work in its native subagents' child threads is no
  run's of its to end, and runs on. When the work it ended is what the thread's last
  run completed leaving, the settle leaves the agent a note naming it: the next prompt
  carries it, ahead of any history, and goes on carrying it until Claude starts a turn
  for one, as history does; no prompt after that does. A turn that could not start and
  a `/compact` leave it to the one after. No other prompt has a note: not after a
  settle that ended only an import's list, or work an earlier run left. Plan
  mode Claude entered itself lasts one turn: the next one runs in the thread's mode. A
  prompt Claude acknowledges but never starts a turn for fails, keeps the process, and
  keeps no room in the conversation for an answer that is not coming (#1735), unless
  Claude answered a turn of its own in that run, or began to, or an MC from before
  answers were recorded (v12) left that turn running for this one to adopt.
  A turn Claude runs by itself never ends the user's: each turn ends on its own result,
  and `/compact` once its compaction is in. A `/compact` before any turn has started
  Claude's session has nothing to compact, and is refused without starting Claude.
  Every user message reaches Claude, whether its process took HAL-C2's server or
  refused it, and the process has HAL-C2's tools exactly when the project let it have
  them and it took them; the thread's first turn honours the project as every later
  one does (#1452), so the second does not relaunch Claude and end its background work. A held
  message reaches Claude once it answers, across an MC that went down meanwhile, and a
  stop sent while it is held ends its turn as interrupted. A Full access turn runs in
  bypass mode, in Auto when Claude's settings turn bypass off, and in the default
  mode when they turn Auto off too: each turn reads them again. The message of a turn
  refused for background work reaches Claude with the next turn's, before it; a
  `/compact` reaches Claude as the command alone, and leaves them for the turn after;
  a refused one is not passed on. A new process resumes the thread's session, unless
  that session lost its transcript, Claude cannot resume it where the thread asks, or
  its last prompt handed the thread over unconfirmed: then it starts a new one, handed the whole thread, which the next
  process resumes. The MC looks for a session's transcript where Claude keeps it, in a
  config dir given absolute or relative to the folder Claude runs in.

  Between turns the `claude` binary can also go missing: a turn that needs a new
  process for it then fails before it begins, saying the provider could not
  start, and starts nothing; one that reuses the process up runs on as it
  would. Its message reached no Claude, so it reaches Claude with the next turn's,
  before it, as a refused turn's does (Upstream #16287): the user wrote it in the
  thread, and Claude answering as if it was never said would be answering another
  conversation. Restoring the binary lets turns start again.

  Between turns the user can also mark the thread's project trusted or untrusted (it
  begins untrusted). Every process launches under the project's trust as it is then,
  loading the project's Claude settings only when trusted, so a turn after a change
  runs on a new process, which ends the background work the old one ran. The
  project's trust can also become unreadable for a while (#1965): a live process then
  keeps the trust it launched with, and one that starts meanwhile starts untrusted.

  A turn that a Claude Code mod holds on its terminal pane, which only Claude Code's own
  terminal can show, fails naming the mod and stops its process, with the background work
  that ran there; the next turn resumes the conversation in a new one (upstream #24320).

  A turn's usage (`turnTokenUsage`, `HalC2.Claude.TurnUsage`) adds what every result in
  it reports: each part a steer cut short, the turn of its own a resumed process ran
  first, and the last, also when several steers reach Claude at once, each cutting a part
  short: the turn goes on to its last answer then too. It is counted once, across an MC that goes down in the turn too,
  and is complete only once the turn completed with all of it counted: partial while the
  turn runs, when Claude's process dies or the user stops it before the last result, and
  when an MC from before the parts were counted (v14) left the turn running.

  A reply the first steer cut off, streaming or reported as far as it got, ends
  interrupted, however the turn ends (upstream #34597). One reported to an MC from before
  that was kept, which this one adopted since, reads as completed.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Claude.ThreadRuntime
  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity

  @tid "claude-session-thread"
  @models ~w(claude-opus-4-6 claude-opus-4-5 claude-haiku-4-5)
  # Models without an effort, whose launch drops fast mode too (`HalC2.Claude.Provider.launch/3`).
  @effortless ~w(claude-haiku-4-5)
  @texts %{
    hello: "hello",
    background: "survey in the background",
    enter_plan: "enter plan mode yourself",
    which_mode: "which mode",
    compact: "/compact",
    never_start: "never start a turn",
    never_start_streaming: "never start a turn, mid-answer",
    start_failing: "start a turn, then fail",
    mod_pane: "mod pane run: rm -r build",
    which_tools: "which tools",
    halfway: "answer halfway",
    streaming: "stream halfway",
    waiting: "wait for me"
  }
  # How a turn that is steered opens: at work without a word, partway through an answer
  # Claude reported as far as it got, or streaming one.
  @openings [:waiting, :halfway, :streaming]
  # What a prompt says first after a settle ended the work a `:background` turn left.
  @note """
  <server_restart>
  The process you ran in stopped after your last turn, which ended the background work \
  it had left running: the subagent "Survey the repo", the command `npm run build`. \
  None of it is running now; start again what you still need.
  </server_restart>

  """
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000

  # Every Claude this run starts is the fake: the command is set for the whole module,
  # not per case (the Shell's provider reads run in the gaps between cases, and fell
  # back to `claude` on the PATH, #2347). A `claude` on the PATH that records its call
  # and fails stands behind it, and a run that reaches it fails here.
  setup_all do
    dir = Path.join(HalC2.Prop.scratch_home_for_module("claude-path"), "bin")
    called = Path.join(dir, "called")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "claude"), "#!/bin/sh\necho \"$@\" >> '#{called}'\nexit 1\n")
    File.chmod!(Path.join(dir, "claude"), 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> path)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.delete_env(:hal_c2, :claude_command)
      if File.exists?(called), do: flunk("the real claude ran: #{File.read!(called)}")
    end)
  end

  property "a Claude thread keeps its background work across the turns it allows",
    numtests: HalC2.Prop.numtests(20),
    max_size: 20 do
    forall {relative?, access} <- {boolean(), boolean()} do
      forall cmds <- commands(__MODULE__, %{initial_state() | access: access}) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start(relative?, access)
              {history, state, result} = run_commands(__MODULE__, cmds)
              stop_case()

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            end,
            fn -> %{access: access, relative: relative?, cmds: cmds} end
          )
        end
      end
    end
  end

  # The counterexample of #1735, run whole every time rather than when PropEr draws
  # it: with background work running, three prompts Claude never starts a turn for
  # (the last handing over a refused turn, unconfirmed) must not use up the
  # conversation's room, so the next turn runs with the history sent again. The
  # commands are the issue's turns 2 to 8, renumbered from 1 (its 7 sent nothing); its
  # refused turn 5 changed the model, which Claude now takes live, so it drops the
  # effort instead.
  test "prompts Claude never starts leave room for the history to go again" do
    start(false, true)

    try do
      assert %{status: "completed", background: true} =
               turn(1, "claude-opus-4-6", :unset, :background)

      assert %{status: "failed", background: true} =
               turn(2, "claude-opus-4-6", false, :never_start)

      assert %{status: "failed", background: true} =
               turn(3, "claude-opus-4-6", :unset, :never_start)

      assert %{status: "failed", background: true, sent: []} =
               turn(4, "claude-haiku-4-5", :unset, :which_tools)

      assert %{status: "failed", background: true, handed: true} =
               turn(5, "claude-opus-4-6", false, :never_start)

      seen = turn(6, "claude-opus-4-6", false, :which_mode)
      assert seen.status == "completed"
      assert seen.reply == "mode bypassPermissions"
      assert seen.background
      assert [sent] = seen.sent
      assert sent =~ "which tools"
      assert String.ends_with?(sent, "\n\n" <> @texts[:which_mode])

      never_started =
        @tid
        |> current()
        |> StreamState.list("run")
        |> Enum.count(&(&1["turnNeverStarted"] == true))

      assert never_started == 3
    after
      stop_case()
    end
  end

  # The counterexample of #1736's review, checked by the model on every run: a turn
  # Claude started that fails ends the background work, so the next turn can move to
  # a model that needs a new process.
  test "a started turn that fails ends the background work" do
    start(false, true)

    try do
      commands =
        for {{model, text}, n} <-
              Enum.with_index(
                [
                  {"claude-opus-4-6", :background},
                  {"claude-opus-4-6", :start_failing},
                  {"claude-haiku-4-5", :hello}
                ],
                1
              ),
            do: {:set, {:var, n}, {:call, __MODULE__, :turn, [n, model, true, text]}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # hal-c2#3319, checked by the model on every run, rare as PropEr draws it: background
  # work Force stop cuts off, and then work Claude's process exiting between turns cuts
  # off, reads as interrupted.
  test "background work cut off by Force stop or an exit reads as interrupted" do
    start(false, true)

    try do
      calls = [
        {:turn, [1, "claude-opus-4-6", true, :background]},
        {:force_stop, [2, "claude-opus-4-6", true]},
        {:turn, [3, "claude-opus-4-6", true, :background]},
        {:exit_between_turns, []}
      ]

      commands =
        for {{name, args}, n} <- Enum.with_index(calls, 1),
            do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # hal-c2#3504, checked by the model on every run, rare as PropEr draws it: a runtime
  # killed with background work running leaves none listed once the user settles the
  # thread, and the next turn's work is listed as its own.
  test "settling a thread whose runtime died ends the work it left" do
    start(false, true)

    try do
      calls = [
        {:turn, [1, "claude-opus-4-6", true, :background]},
        {:die_and_settle, [false]},
        {:turn, [2, "claude-opus-4-6", true, :background]},
        {:stop, []}
      ]

      commands =
        for {{name, args}, n} <- Enum.with_index(calls, 1),
            do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # hal-c2#3521, as rare: an imported thread's roster, its source's background work,
  # ends with the session the user settles, and the next turn's work is its own.
  test "settling a thread ends the background work its import listed" do
    start(false, true)

    try do
      calls = [
        {:turn, [1, "claude-opus-4-6", true, :background]},
        {:die_and_settle, [true]},
        {:turn, [2, "claude-opus-4-6", true, :background]},
        {:stop, []}
      ]

      commands =
        for {{name, args}, n} <- Enum.with_index(calls, 1),
            do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # A settle that ends nothing but an import's list leaves the child threads of the
  # thread's native subagents be: work a later run resumed there is its own.
  test "settling a thread whose import listed its only work leaves its subagents' threads be" do
    start(false, true)

    try do
      calls = [
        {:turn, [1, "claude-opus-4-6", true, :hello]},
        {:die_and_settle, [:alone]},
        {:turn, [2, "claude-opus-4-6", true, :background]},
        {:stop, []}
      ]

      commands =
        for {{name, args}, n} <- Enum.with_index(calls, 1),
            do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # What becomes of the note a settle leaves, checked by the model on every run, rare as
  # PropEr draws it: each turn list follows a settle that ended a turn's work.
  for {name, calls} <- [
        {"a turn that could not start leaves the settle's note to the next, and only it",
         [{:break_command, [true]}, :hello, {:break_command, [false]}, :which_mode, :hello]},
        {"a compaction leaves the settle's note to the next turn, and only it",
         [:compact, :which_mode, :hello]},
        {"a compaction that could not start leaves the settle's note to the next turn",
         [{:break_command, [true]}, :compact, {:break_command, [false]}, :which_mode]},
        {"a prompt Claude never starts has its settle's note sent again, once",
         [:never_start, :which_mode, :hello]},
        {"a prompt that cannot start after one Claude never started keeps the note",
         [
           :never_start,
           {:trust, [true]},
           {:break_command, [true]},
           :hello,
           {:break_command, [false]},
           :which_mode,
           :hello
         ]},
        {"a new session handed the thread hears the settle's note too",
         [{:lose, [:file]}, :which_mode, :hello]},
        {"a turn that fails once started has taken the settle's note",
         [:start_failing, :which_mode]},
        {"a held prompt carries the settle's note",
         [{:held_turn, [:n, "claude-opus-4-6", true, :hello]}, {:release, [:held]}, :hello]},
        {"a prompt that asks for its tools after the settle's note is answered",
         [{:held_turn, [:n, "claude-opus-4-6", true, :which_tools]}, {:release, [:held]}]},
        {"a held prompt Claude never starts leaves the settle's note to the next",
         [
           {:held_turn, [:n, "claude-opus-4-6", true, :never_start]},
           {:release, [:held]},
           :which_mode,
           :hello
         ]},
        {"a held prompt the user stops has taken the settle's note",
         [
           {:held_turn, [:n, "claude-opus-4-6", true, :halfway]},
           {:interrupt, []},
           {:release, [:held]},
           :which_mode
         ]}
      ] do
    test name do
      walk([:background, {:die_and_settle, [false]} | unquote(Macro.escape(calls))])
    end
  end

  # The note names what the thread's last run left: a settle that ends work an earlier
  # run left has none.
  test "a settle that ends an earlier run's work leaves no note" do
    walk([:background, :hello, {:die_and_settle, [false]}, :which_mode])
    walk([:background, :never_start, {:die_and_settle, [false]}, :which_mode])
  end

  # Checked by the model on every run, rare as PropEr draws it: the MC refused a turn on
  # a model Claude cannot take live, for the work a process ran that the change of trust
  # was to replace anyway, and the process went on under the project's old trust.
  for {name, before, after_work} <- [
        {"a project marked untrusted", [trust: [true]], [trust: [false]]},
        {"a project marked trusted", [], [trust: [true]]},
        {"a process started while the trust could not be read",
         [trust: [true], unreadable: [true]], [unreadable: [false]]}
      ] do
    test "#{name} replaces the process its work runs in, whatever model is next" do
      walk(
        unquote(before) ++
          [:background | unquote(after_work)] ++
          [{:turn, [:n, "claude-haiku-4-5", true, :hello]}]
      )
    end
  end

  # Runs `calls` against the model on a thread of its own: an atom is a turn that says
  # it, `:n` the next turn's number and `:held` the held one's.
  defp walk(calls) do
    start(false, true)

    try do
      {calls, _n} =
        Enum.map_reduce(calls, 1, fn
          text, n when is_atom(text) -> {{:turn, [n, "claude-opus-4-6", true, text]}, n + 1}
          {name, [:n | args]}, n -> {{name, [n | args]}, n + 1}
          {name, [:held]}, n -> {{name, [n - 1]}, n}
          call, n -> {call, n}
        end)

      commands =
        for {{name, args}, i} <- Enum.with_index(calls, 1),
            do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # Checked by the model on every run (upstream #24320): the next turn resumes the
  # conversation in a new process, whether the pane's was up before its turn or not.
  test "a turn held on a mod's terminal pane fails and stops its process" do
    walk([:background, :mod_pane, :which_mode, {:let_go, []}, :mod_pane, :hello])
    walk([:mod_pane, :hello])
  end

  # Checked by the model on every run, however PropEr draws the steers and the ending.
  for how <- [:result, :quick, :exit, :stop, :current, :older] do
    test "a steered turn counts every part's usage once (#{how})" do
      parts = [{100, 2000, 300, 40, 10}, {7, 5000, 60, 20, 5}, {3, 9000, 1, 600, 200}]

      walk([
        :hello,
        {:steered, [:n, "claude-opus-4-6", true, :waiting, parts, unquote(how)]},
        :which_mode,
        {:let_go, []},
        {:steered, [:n, "claude-opus-4-6", true, :waiting, parts, unquote(how)]},
        :hello
      ])
    end
  end

  # A thread's first process is still starting when its run does.
  test "steers sent at once wait for a thread's first process" do
    parts = [{718, 1453, 250, 3331, 3382}, {2419, 304, 2526, 1043, 4290}]
    walk([{:steered, [:n, "claude-haiku-4-5", false, :waiting, parts, :quick]}])
  end

  for how <- [:result, :quick, :exit, :stop, :current, :older],
      opening <- [:halfway, :streaming] do
    test "a steer marks the reply it cut off as interrupted (#{opening}, #{how})" do
      parts = [{100, 2000, 300, 40, 10}, {7, 5000, 60, 20, 5}]

      walk([
        {:steered, [:n, "claude-opus-4-6", true, unquote(opening), parts, unquote(how)]},
        :hello
      ])
    end
  end

  # The upgrade found on #1736, checked by the model on every run: a prompt an older
  # MC left unstarted may have been answered, however often it is adopted since.
  test "a prompt an older MC left keeps room for an answer" do
    start(false, true)

    try do
      calls = [
        {:held_turn, [1, "claude-opus-4-6", false, :never_start]},
        {:adopt, [:older]},
        {:adopt, [:current]},
        {:release, [1]}
      ]

      commands =
        for {{name, args}, n} <- Enum.with_index(calls, 1),
            do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

      {history, state, result} = run_commands(__MODULE__, commands)
      assert result == :ok, HalC2.Prop.report(commands, history, state, result)
    after
      stop_case()
    end
  end

  # What a case leaves behind: its services and the fake's environment.
  defp stop_case do
    HalC2.Prop.stop_services()
    System.delete_env("FAKE_CLAUDE_ORPHANED")
    System.delete_env("FAKE_CLAUDE_MCP_REFUSE")
    System.delete_env("FAKE_CLAUDE_MCP_HOLD")
    HalC2.Test.ClaudeEnv.own_folder()
    System.delete_env("FAKE_CLAUDE_INPUT_LOG")
    Enum.each(~w(FAKE_SESSIONS FAKE_CLAUDE_TRACE FAKE_CLAUDE_USAGE), &System.delete_env/1)
    Application.put_env(:hal_c2, :durable_programs, false)
    Application.delete_env(:hal_c2, :claude_interrupt_timeout_ms)
    Application.delete_env(:hal_c2, :trust_store)
  end

  # Claude's config dir is given absolute, or relative, as Claude takes it: from the
  # folder it runs in, where the MC must look for its transcripts too (#1363 review).
  defp start(relative?, access) do
    home = HalC2.Prop.scratch_home("claude-session")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    # Claude's own settings are the scratch home's, never the user's (`policy/1`).
    config = Path.join(home, "claude")
    File.mkdir_p!(config)
    System.put_env("CLAUDE_CONFIG_DIR", if(relative?, do: "../claude", else: config))
    Process.put(:work, work)
    # Every message Claude reads, one JSON string a line (`sent/1`).
    System.put_env("FAKE_CLAUDE_INPUT_LOG", Path.join(home, "input.log"))
    # The fake keeps transcripts as Claude does, in that home, and traces its argv.
    System.put_env("FAKE_SESSIONS", "1")
    System.put_env("FAKE_CLAUDE_TRACE", Path.join(home, "claude-trace.jsonl"))
    # Each answer reports its usage, as Claude's do: without, the handoff's room counts
    # every turn's reserve as spent and soon refuses the history refused turns leave.
    System.put_env("FAKE_CLAUDE_USAGE", "1")
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])
    # Durable, so a process outlives the MC that started it (`adopt/0`).
    Application.put_env(:hal_c2, :durable_programs, true)
    # A stopped turn is Claude's to end: no settling it while its message is held.
    Application.put_env(:hal_c2, :claude_interrupt_timeout_ms, 600_000)
    System.put_env("FAKE_CLAUDE_ORPHANED", "task-agent-1")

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
      HalC2.Settings,
      HalC2.Mcp
    ])

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        settings
        |> Map.put("enableAgentBrowserAccess", not access)
        |> Map.put("projectSettingsOverrides", %{
          "project-1" => %{"enableAgentBrowserAccess" => access}
        }),
        version
      )

    # Untrusted, as a project begins (`trust/1`).
    {:ok, %{"trusted" => false}} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "project-1",
        "workspaceRoot" => work
      })

    HalC2.Streams.flush_shell("project-1")
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => hd(@models)},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # launch: the selection the thread's Claude process runs ({model, fast mode on},
  #   `selection/2`), or nil before the first turn; broken: whether the `claude`
  #   binary is missing, so a turn with no process up fails before it begins; session:
  #   whether that process is up; background: whether work it left running in the
  #   background still runs; refusing: whether a process started now refuses HAL-C2's
  #   server; tools: whether the thread's process took it; held: the turn whose message
  #   waits on Claude's answer about the server (%{n, text, interrupted, older,
  #   handed}), or nil; policy: what Claude's settings turn off (`policy/1`); access:
  #   whether the thread's project lets agents reach HAL-C2's server
  #   (`HalC2.Mcp.agent_access/1`); missed: the texts of turns refused, or that could
  #   not start, since a message last reached Claude, oldest first; lost: whether the
  #   session's transcript lost what it held; marked: whether the last prompt handed the
  #   thread over and Claude never started it; trusted: whether the project is trusted;
  #   launched_trusted: whether the thread's process launched trusted; unreadable:
  #   whether the project's trust cannot be read now (`unreadable/1`); said: whether
  #   the thread holds a message no Claude took, from a turn that could not start before
  #   any did; left: whether the thread's last run completed leaving background work;
  #   note: whether a settle ended such work and no turn Claude started has carried the
  #   note about it; n: a counter.
  def initial_state,
    do: %{
      launch: nil,
      said: false,
      broken: false,
      trusted: false,
      launched_trusted: false,
      unreadable: false,
      session: false,
      background: false,
      refusing: false,
      tools: false,
      held: nil,
      policy: :allowed,
      access: true,
      missed: [],
      lost: false,
      marked: false,
      left: false,
      note: false,
      n: 1
    }

  @turn_texts Map.keys(@texts) -- [:halfway, :streaming, :waiting]
  @unstarted [:never_start, :never_start_streaming]
  # Texts whose turn fails. None is refused: the next message would quote it to the fake.
  @failing [:start_failing | @unstarted]
  @full_access_modes %{allowed: "bypassPermissions", no_bypass: "auto", no_auto: "default"}
  @held_texts [:hello, :which_tools, :halfway, :never_start]

  # A change of trust shows only on a later turn that would otherwise reuse the
  # process, so while one is up trust changes are drawn often, mostly to the other
  # value, and turns mostly keep the selection the process runs.
  def command(%{held: nil, n: n} = state) do
    frequency([
      {6, {:call, __MODULE__, :turn, [n, model(state), fast(state), oneof(@turn_texts)]}},
      {1, {:call, __MODULE__, :stop, []}},
      {1, {:call, __MODULE__, :refuse_tools, [boolean()]}},
      {1, {:call, __MODULE__, :policy, [oneof([:allowed, :no_bypass, :no_auto])]}},
      {if(state.session, do: 4, else: 1),
       {:call, __MODULE__, :trust, [frequency([{3, not state.trusted}, {1, state.trusted}])]}},
      {1, {:call, __MODULE__, :unreadable, [boolean()]}},
      {1, {:call, __MODULE__, :break_command, [boolean()]}},
      {2,
       {:call, __MODULE__, :held_turn,
        [n, oneof(@models), oneof([:unset, false, true]), oneof(@held_texts)]}},
      {2, {:call, __MODULE__, :let_go, []}},
      {2,
       {:call, __MODULE__, :steered,
        [n, model(state), fast(state), oneof(@openings), parts(), ending()]}},
      {2, {:call, __MODULE__, :lose, [oneof([:messages, :file, :head])]}}
      | cut_off(state)
    ])
  end

  def command(%{held: %{text: :halfway, interrupted: false}}),
    do:
      frequency([
        {2, {:call, __MODULE__, :interrupt, []}},
        {1, {:call, __MODULE__, :adopt, [oneof([:current, :older])]}}
      ])

  def command(%{held: held}),
    do:
      frequency([
        {2, {:call, __MODULE__, :release, [held.n]}},
        {1, {:call, __MODULE__, :adopt, [oneof([:current, :older])]}}
      ])

  # The tokens each part of a steered turn reports: input, cache reads and writes, output
  # and thinking.
  defp parts do
    count = integer(0, 5000)
    part = {integer(1, 5000), count, count, count, count}
    let(more <- oneof([[part], [part, part]]), do: [part | more])
  end

  # How a reply the first steer cut off ends; `:waiting` wrote none. An older MC did not keep
  # which reply was the last, for the steer after it went down.
  defp cut_status(:waiting, _parts, _how), do: nil
  defp cut_status(:halfway, [_, _], :older), do: "completed"
  defp cut_status(_opening, _parts, _how), do: "interrupted"

  defp ending, do: oneof([:result, :quick, :exit, :stop, :current, :older])

  # What cuts off background work while it runs is drawn often then, rare as it is.
  # Force stop runs a turn on the selection the process up runs, so it reuses it.
  defp cut_off(%{session: true, background: true, launch: {model, fast}, n: n}),
    do: [
      {4, {:call, __MODULE__, :exit_between_turns, []}},
      {4, {:call, __MODULE__, :force_stop, [n, model, fast]}},
      {4, {:call, __MODULE__, :die_and_settle, [boolean()]}}
    ]

  defp cut_off(%{session: true}), do: [{1, {:call, __MODULE__, :die_and_settle, [:alone]}}]
  defp cut_off(_state), do: []

  defp model(%{launch: {model, _fast}}), do: frequency([{2, model}, {1, oneof(@models)}])
  defp model(_state), do: oneof(@models)

  defp fast(%{launch: {_model, true}}), do: frequency([{2, true}, {1, oneof([:unset, false])}])
  defp fast(%{launch: {_model, false}}), do: frequency([{2, oneof([:unset, false])}, {1, true}])
  defp fast(_state), do: oneof([:unset, false, true])

  # A held turn starts a new process; one half-answered runs until it is stopped. The
  # fake answers a message by what it finds in it, so a refused "never start a turn"
  # would fail every turn that carries it, and a held turn's answer is checked whole.
  # Only a process handed HAL-C2's server is asked about it, so only one can hold. One
  # that hands the thread over is a first session after a turn that could not start
  # (`said`) or none.
  def precondition(%{held: nil} = state, {:call, _, :held_turn, [_n, model, fast, _text]}),
    do:
      state.access and not reused?(state, model, fast) and not refused?(state, model, fast) and
        state.missed == [] and not state.marked and not state.lost and not state.broken

  # How `/compact` meets a session that has to start over is not modelled. The fake finds
  # a mod's pane at the start of a message only, so nothing goes before that one.
  def precondition(%{held: nil} = state, {:call, _, :turn, [_n, model, fast, text]}),
    do:
      not (refused?(state, model, fast) and text in @failing) and
        not (text == :compact and (state.marked or state.lost)) and
        not (text == :mod_pane and (history?(state, text) or state.note))

  # The MC lets go of an idle runtime only; a transcript is lost with no process up,
  # and only one Claude wrote: not that of a new session it never started.
  def precondition(%{held: nil} = state, {:call, _, :let_go, []}), do: state.session

  # Force stop and an exit between turns cut off background work the process runs. The
  # turn force stopped carries no refused messages: the fake would answer those first.
  def precondition(%{held: nil} = state, {:call, _, :exit_between_turns, []}),
    do: state.session and state.background

  # A thread the user settles has its background work cut off by a runtime that died,
  # or, `:alone`, none but what its import listed.
  def precondition(%{held: nil} = state, {:call, _, :die_and_settle, [:alone]}),
    do: state.session and not state.background

  def precondition(%{held: nil} = state, {:call, _, :die_and_settle, [_imported]}),
    do: state.session and state.background

  def precondition(%{held: nil} = state, {:call, _, :force_stop, [_n, model, fast]}),
    do:
      state.session and state.background and reused?(state, model, fast) and
        state.missed == [] and not state.marked

  # A steered turn's own text starts it: no refused message, handoff or `/compact`. What a
  # stop does to earlier background work is not modelled.
  def precondition(
        %{held: nil} = state,
        {:call, _, :steered, [_n, model, fast, _opening, _parts, how]}
      ),
      do:
        not (how == :stop and state.background) and state.missed == [] and not state.marked and
          not state.lost and
          not refused?(state, model, fast) and not unstartable?(state, model, fast)

  def precondition(%{held: nil} = state, {:call, _, :lose, [_]}),
    do: state.launch != nil and not state.session and not state.lost and not state.marked

  def precondition(%{held: nil}, {:call, _, name, _}),
    do: name in [:turn, :stop, :refuse_tools, :policy, :trust, :unreadable, :break_command]

  def precondition(%{held: held}, {:call, _, :release, [n]}),
    do: held.n == n and (held.text != :halfway or held.interrupted)

  def precondition(%{held: held}, {:call, _, :interrupt, []}),
    do: held.text == :halfway and not held.interrupted

  def precondition(%{held: %{}}, {:call, _, name, _}), do: name == :adopt

  def next_state(state, _result, {:call, _, :turn, [_n, model, fast, text]}) do
    # A turn that did not run is the thread's last run all the same, and left no work.
    state = %{state | n: state.n + 1, left: false}

    cond do
      # A refused `/compact` is not quoted to the next turn: it would compact nothing.
      refused?(state, model, fast) and text == :compact ->
        state

      refused?(state, model, fast) ->
        %{state | missed: state.missed ++ [text]}

      empty_compact?(state, text) ->
        state

      # Nothing starts and nothing runs: the turn is over, failed, before any Claude
      # heard of it. A process up for another selection is stopped first, ending the
      # work it ran. Its message stays in the thread: a first session is handed it
      # with the rest, and a session Claude already has is sent it with the next
      # turn's, as a refused turn's. A `/compact` is not passed on.
      unstartable?(state, model, fast) ->
        %{
          state
          | session: false,
            background: false,
            missed:
              if(state.launch != nil and text != :compact,
                do: state.missed ++ [text],
                else: state.missed
              ),
            said: state.said or text != :compact
        }

      # The turn ends with its process, and the work that one ran.
      text == :mod_pane ->
        %{ran(state, model, fast, text) | session: false, background: false}

      true ->
        ran(state, model, fast, text)
    end
  end

  def next_state(state, _result, {:call, _, :refuse_tools, [refusing]}),
    do: %{state | refusing: refusing}

  def next_state(state, _result, {:call, _, :policy, [policy]}), do: %{state | policy: policy}
  def next_state(state, _result, {:call, _, :trust, [trusted]}), do: %{state | trusted: trusted}

  def next_state(state, _result, {:call, _, :unreadable, [unreadable]}),
    do: %{state | unreadable: unreadable}

  def next_state(state, _result, {:call, _, :break_command, [broken]}),
    do: %{state | broken: broken}

  def next_state(state, _result, {:call, _, :let_go, []}),
    do: %{state | session: false, background: false}

  def next_state(state, _result, {:call, _, :exit_between_turns, []}),
    do: %{state | session: false, background: false}

  def next_state(state, _result, {:call, _, :die_and_settle, [_imported]}),
    do: %{
      state
      | session: false,
        background: false,
        left: false,
        note: state.note or (state.background and state.left)
    }

  def next_state(state, _result, {:call, _, :force_stop, [_n, _model, _fast]}),
    do: %{state | n: state.n + 1, session: false, background: false}

  # A turn whose process exits ends the work the process ran.
  def next_state(state, _result, {:call, _, :steered, [_n, model, fast, _opening, _parts, how]}) do
    state = ran(%{state | n: state.n + 1}, model, fast, :hello)

    if how == :exit, do: %{state | session: false, background: false}, else: state
  end

  def next_state(state, _result, {:call, _, :lose, [_]}), do: %{state | lost: true}

  def next_state(state, _result, {:call, _, :held_turn, [n, model, fast, text]}),
    do: %{
      state
      | n: state.n + 1,
        launch: selection(model, fast),
        launched_trusted: launch_trust(state),
        session: true,
        # A new process: one up before ends with the work it ran.
        background: false,
        left: false,
        tools: takes_tools?(state),
        held: %{
          n: n,
          text: text,
          interrupted: false,
          older: false,
          handed: handed?(state) or state.note
        }
    }

  # A held turn handed the thread, or a note, that Claude never started leaves the handoff
  # unconfirmed, as any turn's does (`marks?/2`): the next turn is handed it again.
  def next_state(
        %{held: %{text: :never_start, handed: true}} = state,
        _result,
        {:call, _, :release, [_n]}
      ),
      do: %{state | held: nil, marked: true, missed: state.missed ++ [:never_start]}

  def next_state(state, _result, {:call, _, :release, [_n]}),
    do: %{state | held: nil, note: false}

  def next_state(state, _result, {:call, _, :interrupt, []}),
    do: put_in(state.held.interrupted, true)

  # What an older MC did not record stays unknown through a later adoption.
  def next_state(state, _result, {:call, _, :adopt, [from]}),
    do: put_in(state.held.older, state.held.older or from == :older)

  def next_state(%{background: true} = state, _result, {:call, _, :stop, []}),
    do: %{state | session: false, background: false}

  def next_state(state, _result, {:call, _, :stop, []}), do: state

  defp ran(state, model, fast, text),
    do: %{
      state
      | launch: selection(model, fast),
        launched_trusted:
          if(reused?(state, model, fast), do: state.launched_trusted, else: launch_trust(state)),
        session: true,
        # A refused turn's message reaches Claude as history, context and not a request,
        # so only the turn's own text starts work. A started turn that fails ends it, as
        # does a new process for a change of trust.
        background:
          text != :start_failing and
            ((state.background and not retrusted?(state)) or text == :background),
        tools: if(reused?(state, model, fast), do: state.tools, else: takes_tools?(state)),
        missed: missed(state, text),
        lost: false,
        marked: marks?(state, text),
        left: text == :background,
        note: state.note and text in [:compact | @unstarted]
    }

  # A turn handed history or a note that Claude never started leaves the handoff
  # unconfirmed: the next turn is handed it again, its own message too.
  defp marks?(state, text),
    do: (history?(state, text) or state.note) and text in @unstarted

  defp missed(state, text) do
    cond do
      text == :compact -> state.missed
      marks?(state, text) -> state.missed ++ [text]
      true -> []
    end
  end

  # A turn runs on the same process when the process takes its selection live, and no
  # handoff went unconfirmed, or background work keeps the conversation it went to.
  defp reused?(state, model, _fast),
    do:
      state.session and live?(state, model) and not retrusted?(state) and
        not starts_over?(state)

  # The selection a process runs: fast mode off and unset are one, and a model without
  # an effort drops fast mode.
  defp selection(model, fast), do: {model, fast == true and model not in @effortless}

  # Whether the process up takes a turn on `model` live (`HalC2.Claude.LiveSettings`):
  # it changes model, effort and fast mode, but cannot drop the effort it runs.
  defp live?(%{launch: {running, _fast}}, model),
    do: running in @effortless or model not in @effortless

  defp live?(_state, _model), do: false

  # Whether the thread's process launched under other trust than the project has now.
  # Trust that cannot be read is no change: the process keeps its own.
  defp retrusted?(state),
    do: state.session and not state.unreadable and state.launched_trusted != state.trusted

  # The trust a process started now launches under: the project's, or none while it
  # cannot be read.
  defp launch_trust(state), do: state.trusted and not state.unreadable

  # Whether a process started now has HAL-C2's tools: handed them, and not refusing them.
  defp takes_tools?(state), do: state.access and not state.refusing

  # An unconfirmed handoff starts a new session, handed the whole thread, unless
  # background work runs in the conversation: what it may lack goes into it again.
  defp starts_over?(state), do: state.marked and not state.background

  # A process that needs restarting for the project's trust ends its background work
  # whatever the turn picks, so only a pick that alone needs a new process is refused.
  defp refused?(state, model, _fast),
    do: state.background and not live?(state, model) and not retrusted?(state)

  # No turn has started Claude's session yet, and the thread holds nothing to hand one,
  # so it has no conversation to compact.
  defp empty_compact?(state, text),
    do: text == :compact and state.launch == nil and not state.said

  # The binary is missing and the turn needs a new process for it: the turn fails
  # before it begins. One that reuses the process up runs on it, as it would.
  defp unstartable?(state, model, fast), do: state.broken and not reused?(state, model, fast)

  # Whether a turn's Claude starts a new session rather than resume one.
  defp fresh?(state),
    do: state.launch == nil or starts_over?(state) or (state.lost and not state.session)

  # Whether it is handed the thread: a new session after earlier turns.
  defp handed?(state), do: fresh?(state) and (state.launch != nil or state.said)

  # Whether history goes before its text: the whole thread, or the refused turns'.
  defp history?(state, text), do: handed?(state) or (text != :compact and state.missed != [])

  def postcondition(state, {:call, _, :turn, [_n, model, fast, text]} = call, seen) do
    cond do
      refused?(state, model, fast) ->
        seen.status == "failed" and seen.reused and seen.background and seen.sent == []

      empty_compact?(state, text) ->
        seen.status == "failed" and not seen.background and seen.compactions == 0

      # A process up for another selection (a retrust) is stopped first, ending its
      # background work, as next_state says.
      unstartable?(state, model, fast) ->
        seen.status == "failed" and seen.sent == [] and seen.starts == [] and
          seen.background == next_state(state, seen, call).background and
          is_binary(seen.failure) and
          seen.failure =~ "could not start"

      text in @unstarted ->
        seen.status == "failed" and started?(state, model, fast, text, seen) and
          seen.never_started == (text == :never_start and seen.reply == nil) and
          seen.background == next_state(state, seen, call).background and
          sent?(state, text, seen.sent)

      # A turn Claude started is never recorded as one it did not, however it fails,
      # and one that fails ends the background work.
      text == :start_failing ->
        seen.status == "failed" and not seen.never_started and
          started?(state, model, fast, text, seen) and
          not seen.background and
          sent?(state, text, seen.sent)

      # Nobody here can answer a mod's terminal pane: the turn fails naming the mod, and
      # its process is gone, whether it was up before the turn or started for it.
      text == :mod_pane ->
        seen.status == "failed" and not seen.never_started and
          seen.failure =~ ~s(mod "blast-radius") and not seen.reused and
          started?(state, model, fast, text, %{seen | reused: seen.starts == []}) and
          not seen.background and session() == nil and
          sent?(state, text, seen.sent)

      # The fake answers what it finds first in a message, so one that carries refused
      # messages is checked by what reached Claude, not by its answer.
      text != :compact and state.missed != [] ->
        seen.status == "completed" and started?(state, model, fast, text, seen) and
          seen.background == next_state(state, seen, call).background and
          sent?(state, text, seen.sent)

      true ->
        # A turn ends on its own answer, not on the one a turn of Claude's own gave.
        seen.status == "completed" and started?(state, model, fast, text, seen) and
          seen.background == next_state(state, seen, call).background and
          (text != :which_mode or seen.reply == "mode #{@full_access_modes[state.policy]}") and
          (text != :hello or seen.reply == "Hello from claude") and
          (text != :which_tools or
             seen.reply ==
               if(next_state(state, seen, call).tools,
                 do: "tools: hal-c2",
                 else: "tools: none"
               )) and
          seen.compactions == if(text == :compact, do: 1, else: 0) and
          (text == :compact or usage?(state, model, fast, seen)) and
          seen.usage["hasSubagents"] == (text == :background) and
          sent?(state, text, seen.sent)
    end
  end

  def postcondition(state, {:call, _, :stop, []}, seen),
    do: seen == %{stopped: state.background, background: false}

  def postcondition(_state, {:call, _, :refuse_tools, [_]}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :policy, [_]}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :trust, [_]}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :unreadable, [_]}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :break_command, [_]}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :let_go, []}, seen), do: seen == %{running: []}

  # The background subagents it cut off read as interrupted, never running or failed
  # (hal-c2#3319).
  def postcondition(_state, {:call, _, :exit_between_turns, []}, seen),
    do: interrupted?(seen.ended)

  # Settling releases the dead runtime's session, which ends the work it left listed
  # (hal-c2#3504), and what an import listed on its provider thread (hal-c2#3521),
  # but the work a later run resumed in a native subagent's thread.
  def postcondition(_state, {:call, _, :die_and_settle, [_imported]}, seen),
    do: seen == %{listed: [], running: [], roster: [], children: []}

  def postcondition(_state, {:call, _, :force_stop, _}, seen),
    do: seen.status == "interrupted" and interrupted?(seen.ended)

  def postcondition(state, {:call, _, :steered, [_n, model, fast, opening, parts, how]}, seen) do
    # A process that resumes the session first reports in a turn of its own.
    own = if reused?(state, model, fast) or fresh?(state), do: [], else: [{1000, 0, 0, 50, 0}]

    status = Map.new([:result, :quick, :current, :older], &{&1, "completed"})
    status = Map.get(status, how, if(how == :stop, do: "interrupted", else: "failed"))
    # Claude died before it reported the last part; an older MC did not count the parts
    # that ended before it went down, all but the last two.
    counted =
      case how do
        :exit -> own ++ Enum.drop(parts, -1)
        :older -> Enum.take(parts, -2)
        _ -> own ++ parts
      end

    seen.status == status and Enum.all?(seen.running, &(&1 == "partial")) and
      seen.usage["usageStatus"] ==
        if(how in [:result, :quick, :current], do: "complete", else: "partial") and
      seen.usage["hasSubagents"] == false and counts(seen.usage) == total(counted) and
      seen.cut == cut_status(opening, parts, how)
  end

  def postcondition(_state, {:call, _, :lose, [_]}, _seen), do: true

  # Nothing reaches Claude before it has answered about the server.
  def postcondition(_state, {:call, _, :held_turn, _}, seen),
    do: seen == %{status: "running", held: true}

  def postcondition(%{held: held} = state, {:call, _, :release, [_n]}, seen) do
    cond do
      held.interrupted ->
        seen.status == "interrupted"

      held.text == :never_start ->
        seen.status == "failed" and seen.never_started == not held.older and
          match?([_], seen.sent) and
          noted?(state.note, hd(seen.sent))

      true ->
        seen.status == "completed" and match?([_], seen.sent) and
          noted?(state.note, hd(seen.sent)) and
          seen.reply ==
            if(held.text == :hello,
              do: "Hello from claude",
              else: if(state.tools, do: "tools: hal-c2", else: "tools: none")
            )
    end
  end

  def postcondition(_state, {:call, _, :interrupt, []}, seen),
    do: seen == %{stopped: true, held: true}

  def postcondition(_state, {:call, _, :adopt, [_]}, seen),
    do: seen == %{adopted: :ok, held: true}

  @counts ~w(inputTokens cachedInputTokens cacheCreationTokens outputTokens reasoningTokens)
  defp counts(usage), do: Enum.map(@counts, &(usage[&1] || 0))

  # What the parts a turn's results reported add up to, as `counts/1` lists it.
  defp total(parts) do
    Enum.reduce(parts, [0, 0, 0, 0, 0], fn {uncached, read, written, output, thinking}, sums ->
      [uncached + read + written, read, written, output, min(output, thinking)]
      |> Enum.zip_with(sums, &+/2)
    end)
  end

  # A turn that completed without a steer counts its one result, or with it that of the
  # turn of its own a resumed process ran first.
  defp usage?(state, model, fast, seen) do
    results = if reused?(state, model, fast) or fresh?(state), do: 1, else: 2

    seen.usage["usageStatus"] == "complete" and
      counts(seen.usage) == [1000 * results, 0, 0, 50 * results, 0]
  end

  defp interrupted?(statuses), do: statuses != [] and Enum.all?(statuses, &(&1 == "interrupted"))

  # What reached Claude for a turn that ran: its text, after those of the turns refused
  # before it, oldest first, and the thread's history when handed it, all after the
  # note a settle left; a `/compact` alone.
  defp sent?(state, text, [sent]) do
    own = @texts[text]
    due? = state.note and text != :compact
    words = if due?, do: String.replace_prefix(sent, @note, ""), else: sent

    noted?(due?, sent) and words?(state, text, own, words)
  end

  defp sent?(_state, _text, _sent), do: false

  defp words?(state, text, own, sent) do
    if not history?(state, text),
      do: sent == own,
      else:
        String.ends_with?(sent, "\n\n" <> own) and
          ordered?(String.replace_suffix(sent, own, ""), Enum.map(state.missed, &@texts[&1]))
  end

  # The note goes first, whole and once, when it is due, and not at all when it is not.
  defp noted?(true, sent),
    do: String.starts_with?(sent, @note) and length(String.split(sent, "<server_restart>")) == 2

  defp noted?(false, sent), do: not String.contains?(sent, "<server_restart>")

  defp ordered?(_sent, []), do: true

  defp ordered?(sent, [text | rest]) do
    case String.split(sent, text, parts: 2) do
      [_, after_text] -> ordered?(after_text, rest)
      _ -> false
    end
  end

  # A new process starts a new session when `fresh?/1`, else resumes the thread's own,
  # loading the project's settings only when the project is trusted; and history goes
  # before the text only as `history?/2` says.
  defp started?(state, model, fast, text, seen) do
    reused = reused?(state, model, fast)

    seen.reused == reused and seen.handed == history?(state, text) and
      if reused,
        do: seen.starts == [],
        else:
          seen.starts != [] and
            resumed(List.last(seen.starts)) ==
              if(fresh?(state), do: nil, else: seen.native) and
            deferred?(List.last(seen.starts)) == not launch_trust(state)
  end

  defp deferred?(argv),
    do: ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1, :discard)

  defp resumed(argv) do
    case Enum.drop_while(argv, &(&1 != "--resume")) do
      ["--resume", id | _] -> id
      _ -> nil
    end
  end

  # --- commands -------------------------------------------------------------------

  # Sends a message on a selection and waits for its run to end: how it ended, whether
  # the thread's Claude process is the one before, whether background work runs, and
  # what Claude said.
  def turn(n, model, fast, text) do
    before = current(@tid)
    runs = MapSet.new(StreamState.list(before, "run"), & &1["id"])
    session = session()
    read = read_lines()
    traced = length(trace())
    native = native(before)

    dispatch(n, model, fast, text)
    run = await_run(runs, System.monotonic_time(:millisecond) + @wait_ms)
    state = current(@tid)
    new = Enum.drop(trace(), traced)
    sent = sent(read)

    %{
      status: run["status"],
      failure: run["failure"],
      reused: session != nil and session() == session,
      background: background?(),
      reply: reply(state, run),
      never_started: run["turnNeverStarted"] == true,
      usage: usage(state, run),
      compactions: Enum.count(items(state, run), &(&1["type"] == "compaction")),
      sent: sent,
      starts: for(%{"argv" => argv} <- new, do: argv),
      handed: Enum.any?(sent, &(&1 =~ "<conversation_history>")),
      native: native
    }
  end

  # A turn that opens as `opening` says and is steered between each two of `parts`, each
  # part reporting its tokens, that ends as `how` says: on Claude's last result, on the exit of its process or the user's
  # stop before it, or on the last result after an MC adopted the turn in its second
  # part (`adopt/1`). `running` is its usage's status after each steer; none when they are
  # `:quick`, all sent before Claude reads the first.
  # `cut` is how the reply it opened with ends, nil when it wrote none.
  def steered(n, model, fast, opening, [first | steers], how) do
    runs = ended_runs()
    {session, native} = {session(), native(current(@tid))}
    dispatch(n, model, fast, @texts[opening] <> ", " <> spending(first))
    %{"id" => id} = await(&Enum.find(started(&1), fn run -> run["id"] not in runs end), "no run")

    # The run starts before a new process has: a steer waits until that process has taken
    # its prompt, in a new session, or until one that resumes the session has reported its
    # own turn.
    if session == nil or session() != session do
      await(
        &(usage(&1, %{"id" => id}) || if(native(&1) != native, do: native(&1))),
        "Claude never took the prompt"
      )

      %{"argv" => argv} = Enum.find(Enum.reverse(trace()), & &1["argv"])
      if resumed(argv), do: await(&usage(&1, %{"id" => id}), "its own turn went uncounted")
    end

    # The last steer is answered at once, unless the turn ends another way.
    last = length(steers)

    if how == :quick, do: signal_claude("-STOP")

    running =
      for {part, i} <- Enum.with_index(steers, 1) do
        before = usage(current(@tid), %{"id" => id})
        open = if i < last or how in [:exit, :stop], do: "and keep going, ", else: ""

        # An MC adopts the turn before its last steer. The one that goes down has read the
        # half answer: one that had not would leave it to the next, which then knows it.
        if i == last and how in [:current, :older] do
          if opening == :halfway, do: await(&cut(&1, %{"id" => id}), "no half answer")
          adopt(how)
        end

        steer("m#{n}-#{i}", id, open <> spending(part))

        if open != "" and how != :quick do
          usage = fn state -> usage(state, %{"id" => id}) end

          await(&if(usage.(&1) != before, do: usage.(&1)), "the part went uncounted")[
            "usageStatus"
          ]
        else
          "partial"
        end
      end

    case how do
      :exit -> kill_claude()
      :quick -> signal_claude("-CONT")
      :stop -> :ok = ThreadRuntime.interrupt(@tid, nil)
      _ -> :ok
    end

    run = await_run(runs, System.monotonic_time(:millisecond) + @wait_ms)
    state = current(@tid)

    cut = cut(state, run)
    %{status: run["status"], usage: usage(state, run), running: running, cut: cut["status"]}
  end

  # The reply the run's turn opened with, partway through.
  defp cut(state, run) do
    Enum.find(
      items(state, run),
      &(&1["type"] == "assistant_message" and &1["text"] =~ "Half an answer")
    )
  end

  defp started(state),
    do: Enum.filter(StreamState.list(state, "run"), &(&1["status"] == "running"))

  defp spending({uncached, read, written, output, thinking}),
    do:
      "spending #{uncached} in, #{read} read, #{written} written, #{output} out, " <>
        "#{thinking} thinking"

  defp steer(message, run, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => message,
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run}
      })
  end

  # The usage the run's provider turn records.
  defp usage(state, run) do
    attempts =
      for %{"id" => id} = attempt <- StreamState.list(state, "run-attempt"),
          attempt["runId"] == run["id"],
          do: id

    state
    |> StreamState.list("provider-turn")
    |> Enum.find_value(&(&1["runAttemptId"] in attempts and &1["turnTokenUsage"]))
  end

  # The messages Claude read since `read` lines of its input log.
  defp sent(read) do
    case File.read(System.fetch_env!("FAKE_CLAUDE_INPUT_LOG")) do
      {:ok, log} ->
        log |> HalC2.Test.Jsonl.lines() |> Enum.drop(read) |> Enum.map(&Jason.decode!/1)

      {:error, :enoent} ->
        []
    end
  end

  defp read_lines do
    case File.read(System.fetch_env!("FAKE_CLAUDE_INPUT_LOG")) do
      {:ok, log} -> length(HalC2.Test.Jsonl.lines(log))
      {:error, :enoent} -> 0
    end
  end

  defp dispatch(n, model, fast, text) do
    options = if fast == :unset, do: [], else: [%{"id" => "fastMode", "value" => fast}]

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => @texts[text] || text,
        "attachments" => [],
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => model,
          "options" => options
        },
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  defp items(state, run) do
    for item <- Enum.sort_by(StreamState.list(state, "turn-item"), & &1["ordinal"]),
        item["runId"] == run["id"],
        do: item
  end

  defp reply(state, run),
    do:
      List.last(
        for %{"type" => "assistant_message"} = item <- items(state, run), do: item["text"]
      )

  defp release_file(n), do: Path.join(Application.fetch_env!(:hal_c2, :home), "release-#{n}")

  # Claude's settings in the project: nothing turned off, bypassing permissions, or
  # bypassing and Auto mode.
  def policy(policy) do
    path = Path.join([Process.get(:work), ".claude", "settings.local.json"])
    File.mkdir_p!(Path.dirname(path))
    off = %{"permissions" => %{"disableBypassPermissionsMode" => "disable"}}

    settings =
      case policy do
        :allowed -> %{}
        :no_bypass -> off
        :no_auto -> Map.put(off, "disableAutoMode", "disable")
      end

    File.write!(path, Jason.encode!(settings))
  end

  # Another client marks the thread's project trusted or untrusted.
  def trust(trusted) do
    {:ok, %{"trusted" => ^trusted}} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "project-1",
        "trusted" => trusted
      })

    HalC2.Streams.flush_shell("project-1")
    :ok
  end

  # The project's trust cannot be read, or can again: it is read from a store that is
  # not running (`HalC2.Projects.trust/1`), while every other read and write goes on.
  def unreadable(true), do: Application.put_env(:hal_c2, :trust_store, :"unreadable-trust-store")
  def unreadable(false), do: Application.delete_env(:hal_c2, :trust_store)

  # Whether the `claude` a turn would start is missing: a name no PATH entry carries.
  def break_command(true),
    do: Application.put_env(:hal_c2, :claude_command, ["hal-c2-no-such-claude"])

  def break_command(false),
    do: Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])

  # Whether the next Claude process refuses the MCP servers it is handed.
  def refuse_tools(true), do: System.put_env("FAKE_CLAUDE_MCP_REFUSE", "1")
  def refuse_tools(false), do: System.delete_env("FAKE_CLAUDE_MCP_REFUSE")

  # A turn on a new process whose answer about HAL-C2's server waits on a file:
  # returns once its message is held.
  def held_turn(n, model, fast, text) do
    System.put_env("FAKE_CLAUDE_MCP_HOLD", release_file(n))
    # The turn the user stops starts on a process with nothing of its own to report:
    # the fake would run that report to its result before it read the stop, where
    # Claude stops the turn it is running. Nor does one Claude never starts, so that
    # whether it was answered is down to who left it running.
    if text in [:halfway, :never_start], do: System.put_env("FAKE_CLAUDE_ORPHANED", "")
    runs = ended_runs()
    dispatch(n, model, fast, text)
    held = await_held(System.monotonic_time(:millisecond) + @wait_ms)
    System.delete_env("FAKE_CLAUDE_MCP_HOLD")
    System.put_env("FAKE_CLAUDE_ORPHANED", "task-agent-1")
    run = Enum.find(StreamState.list(current(@tid), "run"), &(not MapSet.member?(runs, &1["id"])))
    %{status: run["status"], held: held}
  end

  # Claude answers about the server: the held turn runs, and ends.
  def release(n) do
    runs = ended_runs()
    read = read_lines()
    File.write!(release_file(n), "")
    run = await_run(runs, System.monotonic_time(:millisecond) + @wait_ms)

    %{
      status: run["status"],
      reply: reply(current(@tid), run),
      sent: sent(read),
      never_started: run["turnNeverStarted"] == true
    }
  end

  # The MC goes down with the message held, and the next one adopts the process: one
  # `:older` saved the turn as v12 did, without whether it was answered.
  def adopt(from) do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    session = Process.monitor(:sys.get_state(runtime).session)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)

    receive do
      {:DOWN, ^session, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the session outlived its runtime"
    end

    Recovery.leaving(false)
    survivor = saved_by(from, Map.fetch!(Durable.survivors_peek(), @tid))
    %{adopted: ThreadRuntime.adopt(@tid, survivor), held: held?()}
  end

  defp saved_by(:current, survivor), do: survivor

  defp saved_by(:older, survivor),
    do:
      update_in(survivor.snapshot.state, fn state ->
        %{state | v: 12, turn: Map.drop(state.turn, [:answered, :spent, :reply])}
      end)

  # The user stops the turn whose message is held.
  def interrupt do
    stopped = ThreadRuntime.interrupt(@tid, nil) == :ok
    %{stopped: stopped, held: held?()}
  end

  # The MC lets go of the thread's runtime between turns, as IdleSessions or a
  # release does, background work or not: the subagents it leaves still running.
  def let_go do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    ref = Process.monitor(pid)
    :ok = GenServer.call(pid, :release)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime was not let go of"
    end

    running =
      for %{"status" => status} = subagent <- StreamState.list(current(@tid), "subagent"),
          status in ["running", "waiting"],
          do: subagent["id"]

    %{running: running}
  end

  # Claude's process exits between turns, killed, with background work it ran still
  # running: how the subagents it ran ended.
  def exit_between_turns do
    running = running_subagents()
    kill_claude()
    %{ended: settled(running)}
  end

  defp kill_claude, do: signal_claude("-9")

  defp signal_claude(signal) do
    [pid | _] = for %{"argv" => _, "pid" => pid} <- Enum.reverse(trace()), do: pid
    {_, 0} = System.cmd("kill", [signal, to_string(pid)])
  end

  # Claude's runtime dies without its terminate/2 (killed) while the background work
  # it ran still runs, so nothing ended that work, and the user settles the thread:
  # what the thread still lists and marks running. An `imported` thread's provider
  # thread also lists work its import's source ran (`pendingBackgroundTasks`), as a
  # thread imported from a previous server whose session ran background work does.
  # One `:alone` had nothing running but that, while a native subagent's thread runs
  # work a later run resumed there: `children` is that work if the settle ended it.
  def die_and_settle(imported) do
    if imported, do: import_roster()
    resumed = if imported == :alone, do: [resumed_child()], else: []
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    # The release reads the sidebar row, which has long caught up with the turn's end.
    HalC2.Streams.flush_shell(@tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime did not die"
    end

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => @tid})
    HalC2.Streams.flush_shell(@tid)
    {"thread", row} = HalC2.Shell.row(node(), @tid)

    running =
      for %{"type" => type, "status" => status} = item <-
            StreamState.list(current(@tid), "turn-item"),
          type in ~w(command_execution subagent) and status in ~w(pending running waiting),
          do: item["id"]

    roster =
      for thread <- StreamState.list(current(@tid), "provider-thread"),
          task <- thread["pendingBackgroundTasks"] || [],
          do: task["taskId"]

    children =
      for {child, item} <- resumed,
          StreamState.get(current(child), "turn-item")[item]["status"] != "running",
          do: item

    %{listed: row["runningBackgroundTasks"], running: running, roster: roster, children: children}
  end

  # A native subagent done in the thread, whose own thread runs work a later run
  # resumed it for: `{child thread, item}`.
  defp resumed_child do
    n = System.unique_integer([:positive])
    child = "#{@tid}-resumed-#{n}"
    item = "resumed-work-#{n}"

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [
        {"subagent", "resumed-#{n}",
         %{
           "s" => %{
             "id" => "resumed-#{n}",
             "origin" => "provider_native",
             "status" => "completed",
             "childThreadId" => child
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"turn-item", item, %{"s" => %{"id" => item, "threadId" => child, "status" => "running"}}}
      ])

    {child, item}
  end

  defp import_roster do
    roster = [
      %{"taskId" => "src-agent", "taskType" => "local_agent", "description" => "Survey"},
      %{"taskId" => "src-bash", "taskType" => "local_bash", "description" => "npm run dev"}
    ]

    {:ok, _} =
      HalC2.Streams.transact(@tid, :thread, fn state ->
        changes =
          for thread <- StreamState.list(state, "provider-thread"),
              change =
                Orchestration.upsert(
                  state,
                  "provider-thread",
                  thread["id"],
                  &Map.put(&1, "pendingBackgroundTasks", roster)
                ),
              change != nil,
              do: change

        {changes, {:ok, changes}}
      end)
  end

  # The user force stops a turn Claude holds open on the process up while background
  # work an earlier turn left still runs on it: the MC kills the runtime and its
  # process. How the turn and the subagents ended.
  def force_stop(n, model, fast) do
    running = running_subagents()
    runs = MapSet.new(StreamState.list(current(@tid), "run"), & &1["id"])
    dispatch(n, model, fast, :waiting)

    %{"id" => run_id} =
      await(
        fn state ->
          Enum.find(
            StreamState.list(state, "run"),
            &(not MapSet.member?(runs, &1["id"]) and &1["status"] == "running")
          )
        end,
        "the turn never ran"
      )

    # Force stop ends the work itself: `TurnWatch`, which would end it with the runtime
    # it saw go, no longer watches the run. It must still answer, since Force stop asks
    # it which runtimes there are (hal-c2#3652).
    HalC2.Orchestration.TurnWatch.release(run_id)
    false = HalC2.Orchestration.TurnWatch.driven?(run_id)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.force-stop",
        "threadId" => @tid,
        "runId" => run_id
      })

    run =
      await(
        fn state ->
          Enum.find(
            StreamState.list(state, "run"),
            &(&1["id"] == run_id and &1["status"] in ["completed", "failed", "interrupted"])
          )
        end,
        "the turn never ended"
      )

    %{status: run["status"], ended: settled(running)}
  end

  defp running_subagents do
    for %{"status" => status} = subagent <- StreamState.list(current(@tid), "subagent"),
        status in ["running", "waiting"],
        do: subagent["id"]
  end

  # Until none of the subagents `ids` runs: how each ended.
  defp settled(ids) do
    await(
      fn state ->
        ended =
          for %{"id" => id} = subagent <- StreamState.list(state, "subagent"),
              id in ids,
              do: subagent["status"]

        if not Enum.any?(ended, &(&1 in ["running", "waiting"])), do: ended
      end,
      "the subagents were left running"
    )
  end

  # Until `fun` finds what it looks for in the thread's stream, re-read on each change.
  defp await(fun, what, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    case fun.(current(@tid)) do
      nil ->
        receive do
          {:hal_c2_stream, @tid, _} -> await(fun, what, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> raise what
        end

      found ->
        found
    end
  end

  # Claude loses what the thread's session saved: its messages, or the transcript; or
  # the thread resumes it at a message Claude cannot resume at, a subagent's, with the
  # transcript kept.
  def lose(:head) do
    :ok =
      HalC2.Streams.transact(@tid, :thread, fn stream ->
        [id] = Map.keys(stream.entities["provider-thread"])
        ref = HalC2.Orchestration.Entities.provider_ref("sub-uuid-1", "claudeAgent")

        {[
           Orchestration.upsert(
             stream,
             "provider-thread",
             id,
             &Map.put(&1, "nativeConversationHeadRef", ref)
           )
         ], :ok}
      end)
  end

  def lose(what) do
    path =
      HalC2.PortableSessions.claude_transcript(
        "claudeAgent",
        native(current(@tid)),
        Process.get(:work)
      )

    case what do
      :file ->
        File.rm!(path)

      :messages ->
        kept = path |> File.stream!() |> Enum.reject(&(JSON.decode!(&1)["type"] == "user"))
        File.write!(path, kept)
    end
  end

  # The user stops the thread between turns.
  def stop do
    stopped = HalC2.Claude.ThreadRuntime.interrupt(@tid, nil) == :ok
    %{stopped: stopped, background: background?()}
  end

  # --- the runtime ------------------------------------------------------------------

  defp runtime do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> if Process.alive?(pid), do: :sys.get_state(pid)
      [] -> nil
    end
  end

  defp session do
    case runtime() do
      %{session: session} when is_pid(session) -> if Process.alive?(session), do: session
      _ -> nil
    end
  end

  # Whether the thread's Claude session holds a message for Claude's answer.
  defp held? do
    case session() do
      nil -> false
      session -> :sys.get_state(session).held != []
    end
  end

  # Until the runtime has a turn and its session holds the turn's message.
  defp await_held(deadline) do
    case runtime() do
      %{turn: turn} when turn != nil ->
        held?()

      _ ->
        receive do
          {:hal_c2_stream, @tid, _} -> await_held(deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> raise "the turn never started"
        end
    end
  end

  defp ended_runs do
    for run <- StreamState.list(current(@tid), "run"),
        run["status"] in ["completed", "failed", "interrupted"],
        into: MapSet.new(),
        do: run["id"]
  end

  defp background? do
    case runtime() do
      %{work: work} -> Enum.any?(work, fn {_, work} -> work.background end)
      nil -> false
    end
  end

  # Until a run not in `runs` has ended; the runtime has handled its end by then.
  defp await_run(runs, deadline) do
    run =
      current(@tid)
      |> StreamState.list("run")
      |> Enum.find(
        &(not MapSet.member?(runs, &1["id"]) and
            &1["status"] in ["completed", "failed", "interrupted"])
      )

    if run do
      runtime()
      run
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_run(runs, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "the turn never ended"
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))

  defp native(state) do
    state
    |> StreamState.list("provider-thread")
    |> Enum.find_value(&get_in(&1, ["nativeThreadRef", "nativeId"]))
  end

  # What the fake was started with and sent, oldest first.
  defp trace do
    case File.read(System.fetch_env!("FAKE_CLAUDE_TRACE")) do
      {:ok, text} -> HalC2.Test.Jsonl.decode(text)
      {:error, :enoent} -> []
    end
  end
end

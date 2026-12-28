defmodule HalC2.ResumePropTest do
  @moduledoc """
  Resume (`message.dispatch` with `manualContinuationOfRunId`, `HalC2.Orchestration`)
  against a model of one thread's runs, on one provider each case: the user sends turns
  that finish or keep working, stops a working one, and asks to go on with one of them
  with nothing new to say.

  The promise: on a provider that goes on with stopped turns
  (`Entities.resumes?/2`: Claude, Codex and OpenCode 1), a resume is taken exactly when it names
  the thread's latest run and that was stopped after the provider took it up. It then
  starts one more run, whose turn reaches the provider with no input, and shows no
  message of the user's. On one that cannot (Grok, OpenCode 2), and on any
  provider otherwise, a resume is refused and changes nothing.

  On Claude, a subagent left running can start background work of its own between
  turns, which a stop ends with its turn. A resume while that work runs would take a
  new process and end it, so its run fails before reaching Claude: no input is sent,
  and the process and the work stay as they were.

  The turns run on the fakes in `test/support` (`fake_codex.py`, `fake_claude.py`,
  `fake_acp.py`), which keep a turn saying "wait" open and end one with no input at once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "provider-resume"
  @support Path.expand("../../test/support", __DIR__)
  @models %{
    "codex" => "gpt-5.4",
    "claudeAgent" => "sonnet",
    "opencode" => "default",
    # OpenCode 2 is an `opencode` instance too, whose agent reports a 2.
    "opencode-2" => "default",
    "grok" => "default"
  }
  @resumes ["claudeAgent", "codex", "opencode"]
  @wait_ms 10_000

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a stopped turn resumes with no input where the provider can, and nothing else resumes",
    numtests: HalC2.Prop.numtests(40),
    max_size: 10 do
    forall cmds <- let(driver <- driver(), do: commands(__MODULE__, initial_state(driver))) do
      [{:init, %{driver: driver}} | _] = cmds

      trap_exit do
        {history, state, result} =
          try do
            start(driver)
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate([driver | command_names(cmds)])
      end
    end
  end

  # Claude, with the most ways to refuse a resume, is drawn twice as often.
  defp driver,
    do:
      frequency([
        {2, "claudeAgent"} | for(d <- Map.keys(@models), d != "claudeAgent", do: {1, d})
      ])

  defp start(driver) do
    home = HalC2.Prop.scratch_home("provider-resume")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    fake = &["python3", "-u", Path.join(@support, &1)]
    Process.put(:driver, driver)
    Process.put(:home, home)
    HalC2.Prop.put_system_env("FAKE_CODEX_INPUT_LOG", Path.join(home, "codex-inputs.jsonl"))
    HalC2.Prop.put_system_env("FAKE_CLAUDE_TRACE", Path.join(home, "claude-trace.jsonl"))
    HalC2.Prop.put_system_env("FAKE_ACP_LOG", Path.join(home, "acp-requests.log"))
    # Claude resumes from the transcript it keeps in its config directory.
    HalC2.Prop.put_system_env("FAKE_SESSIONS", "1")
    HalC2.Prop.put_system_env("CLAUDE_CONFIG_DIR", Path.join(home, "claude"))

    if driver == "opencode-2",
      do: HalC2.Prop.put_system_env("FAKE_ACP_VERSION", "2.2.0")

    HalC2.Prop.put_env(:codex_command, fake.("fake_codex.py"))
    HalC2.Prop.put_env(:claude_command, fake.("fake_claude.py"))

    HalC2.Prop.put_env(:acp_commands, %{
      "opencode" => fake.("fake_acp.py"),
      "grok" => fake.("fake_acp.py")
    })

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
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

    # What an earlier case's fake agent told about itself is probed again.
    for id <- ["opencode", "grok"], do: HalC2.Acp.forget(id)

    if instance() == "opencode" do
      {:ok, _} =
        HalC2.Settings.update(&Map.put(&1, "providers", %{"opencode" => %{"enabled" => true}}))

      :ok = HalC2.Acp.reload("opencode")
      true = is_binary(HalC2.Acp.version("opencode"))
    end

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => driver,
        "modelSelection" => selection(),
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # --- model ---------------------------------------------------------------------
  #
  # The provider, the thread's runs' statuses, oldest first, and how many of its user
  # messages carry text.

  def initial_state, do: initial_state("codex")

  def initial_state(driver),
    do: %{driver: driver, runs: [], said: 0, next: 1, background: false}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :send, [state.next, oneof([:works, :works, :finishes])]}},
        {3, {:call, __MODULE__, :resume, [state.next, named(state)]}}
      ] ++
        if(running?(state), do: [{8, {:call, __MODULE__, :stop, []}}], else: []) ++
        if(background?(state),
          do: [{background_weight(state), {:call, __MODULE__, :background, [state.next]}}],
          else: []
        )
    )
  end

  # The run a resume names, by its place: mostly the latest.
  defp named(%{runs: []}), do: :unknown

  defp named(%{runs: runs}),
    do:
      frequency([
        {6, length(runs) - 1},
        {2, integer(0, length(runs) - 1)},
        {1, :unknown}
      ])

  # A message sent while a turn works would steer it; the model sends between turns.
  def precondition(state, {:call, _, :send, _}), do: not running?(state)
  def precondition(state, {:call, _, :stop, []}), do: running?(state)
  def precondition(state, {:call, _, :background, _}), do: background?(state)

  # Shrinking can take away the run a resume names.
  def precondition(state, {:call, _, :resume, [_, run]}),
    do: run == :unknown or run < length(state.runs)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :send, [_, how]}),
    do: %{
      state
      | runs: state.runs ++ [if(how == :works, do: "running", else: "completed")],
        said: state.said + 1,
        next: state.next + 1
    }

  # A stop ends the background work with the stopped turn.
  def next_state(state, _result, {:call, _, :stop, []}),
    do: %{state | runs: List.replace_at(state.runs, -1, "interrupted"), background: false}

  def next_state(state, _result, {:call, _, :background, _}),
    do: %{state | background: true, next: state.next + 1}

  def next_state(state, _result, {:call, _, :resume, [_, run]}) do
    cond do
      resumable?(state, run) and state.background ->
        %{state | runs: state.runs ++ ["failed"], next: state.next + 1}

      resumable?(state, run) ->
        %{state | runs: state.runs ++ ["completed"], next: state.next + 1}

      true ->
        %{state | next: state.next + 1}
    end
  end

  defp running?(state), do: List.last(state.runs) == "running"

  defp resumable?(state, run),
    do:
      state.driver in @resumes and run == length(state.runs) - 1 and
        List.last(state.runs) == "interrupted"

  # Mostly drawn after a stop, where a resume can then meet the work.
  defp background_weight(state), do: if(List.last(state.runs) == "interrupted", do: 10, else: 2)

  # Claude's process is up between turns once it took one. One piece of work at a time
  # is enough for a resume to meet.
  defp background?(state),
    do:
      state.driver == "claudeAgent" and state.runs != [] and not running?(state) and
        not state.background

  def postcondition(state, {:call, _, :resume, [_, run]} = call, result) do
    after_call = next_state(state, result, call)

    match?({:ok, _}, result) == resumable?(state, run) and observed() == after_call.runs and
      said() == after_call.said and
      cond do
        # Refused for the background work: nothing reached Claude, and its process and
        # the work it runs are as they were.
        resumable?(state, run) and state.background ->
          List.last(inputs()) != [] and Process.get(:kept_session) == true and
            background_running?()

        resumable?(state, run) ->
          List.last(inputs()) == []

        true ->
          true
      end
  end

  def postcondition(state, {:call, _, :background, _}, result),
    do: result == :ok and observed() == state.runs

  def postcondition(state, call, result),
    do: observed() == next_state(state, result, call).runs

  # --- commands ------------------------------------------------------------------

  # Sends a turn and waits until the provider took it up, then until it ended when it
  # finishes.
  def send(n, how) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => if(how == :works, do: working(), else: "say done"),
        "attachments" => [],
        "modelSelection" => selection(),
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn ->
      case List.last(runs()) do
        %{"status" => "running", "startedAt" => started} -> how == :works and started != nil
        %{"status" => "completed"} -> how == :finishes
        _ -> false
      end
    end)
  end

  def stop do
    [%{"id" => run}] = Enum.filter(runs(), &(&1["status"] == "running"))

    {:ok, _} =
      Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid, "runId" => run})

    await_until(fn -> List.last(runs())["status"] == "interrupted" end)
  end

  # A subagent Claude still runs reports a command it started in the background, as
  # its own (sidechain) message between the MC's turns.
  def background(n) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    session = :sys.get_state(pid).session

    Kernel.send(
      pid,
      {:claude, session,
       {:message,
        %{
          "type" => "assistant",
          "parent_tool_use_id" => "agent-gone",
          "message" => %{
            "id" => "m-bg-#{n}",
            "role" => "assistant",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "bash-bg-#{n}",
                "name" => "Bash",
                "input" => %{"command" => "npm run watch", "run_in_background" => true}
              }
            ]
          }
        }}}
    )

    await_until(fn -> "bash-bg-#{n}" in background_commands() end)
  end

  def resume(n, run) do
    before = length(runs())
    id = if run == :unknown, do: "run-unknown", else: Enum.at(runs(), run)["id"]
    session = claude_session()

    case Orchestration.dispatch(%{
           "type" => "message.dispatch",
           "threadId" => @tid,
           "messageId" => "resume-#{n}",
           "text" => "",
           "attachments" => [],
           "manualContinuationOfRunId" => id
         }) do
      {:ok, _} = ok ->
        await_until(fn ->
          length(runs()) > before and List.last(runs())["status"] in ["completed", "failed"]
        end)

        Process.put(
          :kept_session,
          session != nil and claude_session() == session and Process.alive?(session)
        )

        ok

      refused ->
        refused
    end
  end

  # --- observation ---------------------------------------------------------------

  defp runs, do: state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
  defp observed, do: Enum.map(runs(), & &1["status"])

  defp said,
    do:
      Enum.count(
        StreamState.list(state(), "message"),
        &(&1["role"] == "user" and &1["text"] != "")
      )

  defp claude_session do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> :sys.get_state(pid).session
      [] -> nil
    end
  end

  # The tool ids of the commands Claude's subagents started in the background, still
  # running.
  defp background_commands,
    do:
      for(
        %{"type" => "command_execution", "status" => "running"} = item <-
          StreamState.list(state(), "turn-item"),
        id = get_in(item, ["nativeItemRef", "nativeId"]),
        is_binary(id) and String.starts_with?(id, "bash-bg-"),
        do: id
      )

  defp background_running?, do: background_commands() != []

  defp selection,
    do: %{"instanceId" => instance(), "model" => @models[Process.get(:driver)]}

  defp instance, do: String.replace_suffix(Process.get(:driver), "-2", "")

  # A turn the provider takes up and keeps working on until it is stopped.
  defp working,
    do:
      if(Process.get(:driver) == "claudeAgent", do: "start and wait for it", else: "wait for it")

  # What each turn the provider took up was sent: Codex's turn input, the content of
  # Claude's user messages, OpenCode's prompts.
  defp inputs do
    case Process.get(:driver) do
      "codex" ->
        log("codex-inputs.jsonl")

      "claudeAgent" ->
        for %{"in" => %{"type" => "user"} = m} <- log("claude-trace.jsonl"),
            do: m["message"]["content"]

      _ ->
        for %{"method" => "session/prompt", "params" => p} <- log("acp-requests.log"),
            do: p["prompt"]
    end
  end

  defp log(name) do
    case File.read(Path.join(Process.get(:home), name)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp state, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  # Wakes on the stream's own commits; what it waited for never happening is the
  # failure the postcondition then shows, so it returns rather than raises.
  defp await_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end
end

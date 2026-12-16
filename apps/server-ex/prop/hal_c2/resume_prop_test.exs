defmodule HalC2.ResumePropTest do
  @moduledoc """
  `run.resume` (`HalC2.Orchestration`) against a model of one thread's runs, on one
  provider each case: the user sends turns that finish or keep working, stops a
  working one, and asks to resume the thread with nothing new to say.

  The promise: on a provider that resumes stopped turns (`Entities.resumes?/1`: Codex,
  Claude, OpenCode), a resume is taken exactly when the thread's latest run was stopped
  after the provider took it up and nothing is running. It then starts one more run,
  whose turn reaches the provider with no input, and shows no message of the user's.
  On one that cannot (Grok, as every other ACP agent), and on any provider otherwise,
  a resume is refused and changes nothing.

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
    "grok" => "default"
  }
  @resumes ["codex", "claudeAgent", "opencode"]
  @wait_ms 10_000

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a stopped turn resumes with no input where the provider can, and nothing else resumes",
    numtests: HalC2.Prop.numtests(40),
    max_size: 10 do
    forall {driver, cmds} <-
             (let driver <- oneof(Map.keys(@models)) do
                {driver, commands(__MODULE__, initial_state(driver))}
              end) do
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

  defp start(driver) do
    home = HalC2.Prop.scratch_home("provider-resume")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    fake = &["python3", "-u", Path.join(@support, &1)]
    Process.put(:driver, driver)
    Process.put(:home, home)
    HalC2.Prop.put_system_env("FAKE_CODEX_INPUT_LOG", Path.join(home, "codex-inputs.jsonl"))
    HalC2.Prop.put_system_env("FAKE_CLAUDE_TRACE", Path.join(home, "claude-trace.jsonl"))
    HalC2.Prop.put_system_env("FAKE_ACP_LOG", Path.join(home, "acp-requests.log"))
    # Claude resumes from the transcript it keeps in its config directory.
    HalC2.Prop.put_system_env("FAKE_SESSIONS", "1")
    HalC2.Prop.put_system_env("CLAUDE_CONFIG_DIR", Path.join(home, "claude"))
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
  def initial_state(driver), do: %{driver: driver, runs: [], said: 0, next: 1}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :send, [state.next, oneof([:works, :works, :finishes])]}},
        {2, {:call, __MODULE__, :resume, [state.next]}}
      ] ++ if(running?(state), do: [{8, {:call, __MODULE__, :stop, []}}], else: [])
    )
  end

  # A message sent while a turn works would steer it; the model sends between turns.
  def precondition(state, {:call, _, :send, _}), do: not running?(state)
  def precondition(state, {:call, _, :stop, []}), do: running?(state)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :send, [_, how]}),
    do: %{
      state
      | runs: state.runs ++ [if(how == :works, do: "running", else: "completed")],
        said: state.said + 1,
        next: state.next + 1
    }

  def next_state(state, _result, {:call, _, :stop, []}),
    do: %{state | runs: List.replace_at(state.runs, -1, "interrupted")}

  def next_state(state, _result, {:call, _, :resume, _}) do
    if resumable?(state),
      do: %{state | runs: state.runs ++ ["completed"], next: state.next + 1},
      else: %{state | next: state.next + 1}
  end

  defp running?(state), do: List.last(state.runs) == "running"
  defp resumable?(state), do: state.driver in @resumes and List.last(state.runs) == "interrupted"

  def postcondition(state, {:call, _, :resume, _} = call, result) do
    after_call = next_state(state, result, call)

    match?({:ok, _}, result) == resumable?(state) and observed() == after_call.runs and
      said() == after_call.said and
      (not resumable?(state) or List.last(inputs()) == [])
  end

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

  def resume(n) do
    before = length(runs())

    case Orchestration.dispatch(%{
           "type" => "run.resume",
           "commandId" => "resume-#{n}",
           "threadId" => @tid
         }) do
      {:ok, _} = ok ->
        await_until(fn ->
          length(runs()) > before and List.last(runs())["status"] == "completed"
        end)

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

  defp selection,
    do: %{"instanceId" => Process.get(:driver), "model" => @models[Process.get(:driver)]}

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

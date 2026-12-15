defmodule HalC2.CodexResumePropTest do
  @moduledoc """
  `run.resume` (`HalC2.Orchestration`) against a model of one Codex thread's runs:
  the user sends turns that finish or keep working, stops a working one, and asks
  to resume the thread with nothing new to say.

  The promise: a resume is taken exactly when the thread's latest run was stopped
  after Codex took it up and nothing is running. It then starts one more run, whose
  turn reaches Codex with no input, and shows no message of the user's. Any other
  resume is refused and changes nothing.

  The turns run on the fake app-server in `test/support/fake_codex.py`, which keeps a
  turn saying "wait" open and ends one with no input at once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-resume"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @wait_ms 10_000

  property "a stopped Codex turn resumes with no input, and nothing else resumes",
    numtests: HalC2.Prop.numtests(20),
    max_size: 10 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        {history, state, result} =
          try do
            start()
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-resume")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    inputs = Path.join(home, "codex-inputs.jsonl")
    Process.put(:inputs, inputs)
    HalC2.Prop.put_system_env("FAKE_CODEX_INPUT_LOG", inputs)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])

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

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # --- model ---------------------------------------------------------------------
  #
  # The thread's runs' statuses, oldest first, and how many of its user messages
  # carry text.

  def initial_state, do: %{runs: [], said: 0, next: 1}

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
  defp resumable?(state), do: List.last(state.runs) == "interrupted"

  def postcondition(state, {:call, _, :resume, _} = call, result) do
    after_call = next_state(state, result, call)

    match?({:ok, _}, result) == resumable?(state) and observed() == after_call.runs and
      said() == after_call.said and
      (not resumable?(state) or List.last(inputs()) == [])
  end

  def postcondition(state, call, result),
    do: observed() == next_state(state, result, call).runs

  # --- commands ------------------------------------------------------------------

  # Sends a turn and waits until Codex took it up, then until it ended when it finishes.
  def send(n, how) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => if(how == :works, do: "wait for it", else: "say done"),
        "attachments" => [],
        "modelSelection" => @selection,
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

  defp inputs do
    case File.read(Process.get(:inputs)) do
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

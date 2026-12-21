defmodule HalC2.CodexMcpAppResumePropTest do
  @moduledoc """
  An MCP app's requests to a Codex thread Codex has unloaded
  (`HalC2.Codex.McpApps`, `HalC2.Codex.ThreadRuntime.mcp_resume/1`). Codex may unload
  the native thread hosting an app at any point between the app's requests; the app
  then lists tools, calls one or reads a resource.

  The promise: every request succeeds without the user asking twice. A request that
  finds the thread unloaded resumes it once, without its turns, and is sent again; a
  request to a loaded thread resumes nothing.

  Runs on the fake app-server (`test/support/fake_codex.py`): a "thread-unloaded" file
  in the thread's worktree makes its `mcpServer/*` requests fail as Codex's do for an
  unloaded thread, and `thread/resume` removes it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.McpApps
  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-app-resume-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000

  property "an app's request to an unloaded Codex thread resumes it once and succeeds",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        started = start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()
        Application.delete_env(:hal_c2, :codex_command)
        System.delete_env("FAKE_CODEX_TRACE")

        (started == :ok and result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> when_fail(IO.puts("started as #{inspect(started)}"))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- model: whether Codex has the thread loaded, and the resumes the MC sent -------

  def initial_state, do: %{unloaded: false, resumes: 0}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :unload, []}},
      {3, {:call, __MODULE__, :call_tool, []}},
      {2, {:call, __MODULE__, :read_resource, []}},
      {2, {:call, __MODULE__, :list_tools, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :unload, []}), do: %{state | unloaded: true}

  def next_state(state, _result, {:call, _, _request, []}),
    do: %{state | unloaded: false, resumes: state.resumes + if(state.unloaded, do: 1, else: 0)}

  def postcondition(state, {:call, _, :unload, []}, _result), do: resumes() == state.resumes

  def postcondition(state, {:call, _, request, []} = call, result) do
    after_call = next_state(state, result, call)

    answered?(request, result) and not File.exists?(unloaded_path()) and
      resumes() == after_call.resumes
  end

  defp answered?(:call_tool, result), do: match?({:ok, %{"structuredContent" => _}}, result)
  defp answered?(:read_resource, result), do: match?({:ok, %{"contents" => [_ | _]}}, result)
  defp answered?(:list_tools, result), do: match?({:ok, [_ | _]}, result)

  # --- what the commands do ------------------------------------------------------------

  def unload do
    File.write!(unloaded_path(), "")
    :ok
  end

  def call_tool do
    with {:ok, session} <- McpApps.session(@tid),
         do: McpApps.call_tool(session, "weather", "get_forecast", %{"city" => "Oslo"})
  end

  def read_resource do
    with {:ok, session} <- McpApps.session(@tid),
         do: McpApps.read_resource(session, "weather", "ui://weather/forecast.html")
  end

  def list_tools do
    with {:ok, session} <- McpApps.session(@tid), do: McpApps.list_tools(session, "weather")
  end

  # The thread/resume requests that loaded an app's thread again (excludeTurns), as the
  # fake read them.
  defp resumes do
    Process.get(:trace)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.count(
      &match?(
        %{"in" => %{"method" => "thread/resume", "params" => %{"excludeTurns" => true}}},
        &1
      )
    )
  end

  defp unloaded_path, do: Path.join(Process.get(:work), "thread-unloaded")

  # A Codex thread whose first turn returned an MCP app, its run settled.
  defp start do
    home = HalC2.Prop.scratch_home("codex-mcp-app-resume")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Process.put(:work, work)
    trace = Path.join(home, "codex.log")
    Process.put(:trace, trace)
    System.put_env("FAKE_CODEX_TRACE", trace)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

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
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "show the mcp app",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn ->
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
      runs = StreamState.list(state, "run")

      Enum.any?(runs, &(&1["status"] == "completed")) and
        Enum.any?(StreamState.list(state, "turn-item"), &match?(%{"mcpApp" => %{}}, &1))
    end)
  end

  # Wakes on the stream's own commits.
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

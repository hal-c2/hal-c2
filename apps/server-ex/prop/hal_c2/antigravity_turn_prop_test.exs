defmodule HalC2.AntigravityTurnPropTest do
  @moduledoc """
  A state machine over one long Antigravity turn (`HalC2.Acp.ThreadRuntime`,
  `HalC2.Acp.Antigravity.Reads`): Antigravity announces reads of a few files, asks HAL-C2
  for one of them (one of the files is missing, so it is refused), and reports reads
  completed or failed, in any order and as often as it likes.

  The promise: a read HAL-C2 served is completed and stays so whatever is reported of it
  later, a served file completes exactly one read of it (the oldest still open, else the
  oldest reported failed), and every other read is as Antigravity last reported it.

  The turn runs on the scripted fake in `test/support/fake_acp_scripted.py`, which holds
  it; the test hands the runtime what Antigravity's connection would.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "antigravity-turn-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @wait_ms 10_000
  @files ~w(a.ts b.ts)
  @missing "missing.ts"

  property "a read HAL-C2 served stays completed, and the others are as Antigravity reports",
    numtests: HalC2.Prop.numtests(12),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("antigravity")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------

  # reads: `{n, file, status, served?}` in the order they were announced.
  def initial_state, do: %{reads: []}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :read, [length(state.reads) + 1, file()]}},
        {4, {:call, __MODULE__, :ask, [file()]}}
      ] ++
        if(state.reads != [],
          do: [
            {5,
             {:call, __MODULE__, :report,
              [oneof(numbers(state)), oneof(~w(in_progress completed failed))]}}
          ],
          else: []
        )
    )
  end

  defp file, do: oneof(@files ++ [@missing])
  defp numbers(state), do: Enum.map(state.reads, &elem(&1, 0))

  def precondition(state, {:call, _, :read, [n, _]}), do: n == length(state.reads) + 1
  def precondition(state, {:call, _, :report, [n, _]}), do: n in numbers(state)
  def precondition(_state, {:call, _, :ask, _}), do: true

  def next_state(state, _result, {:call, _, :read, [n, file]}),
    do: %{state | reads: state.reads ++ [{n, file, "running", false}]}

  # A read that ended does not open again.
  def next_state(state, _result, {:call, _, :report, [_, "in_progress"]}), do: state

  def next_state(state, _result, {:call, _, :report, [n, status]}) do
    reads =
      Enum.map(state.reads, fn
        {^n, file, _, false} -> {n, file, status, false}
        read -> read
      end)

    %{state | reads: reads}
  end

  def next_state(state, _result, {:call, _, :ask, [@missing]}), do: state

  def next_state(state, _result, {:call, _, :ask, [file]}) do
    of = fn status -> Enum.find(state.reads, &match?({_, ^file, ^status, false}, &1)) end

    case of.("running") || of.("failed") do
      {n, _, _, _} = read ->
        at = Enum.find_index(state.reads, &(&1 == read))
        %{state | reads: List.replace_at(state.reads, at, {n, file, "completed", true})}

      nil ->
        state
    end
  end

  def postcondition(state, call, seen),
    do:
      seen ==
        Enum.map(next_state(state, nil, call).reads, fn {n, _, status, _} -> {n, status} end)

  # --- commands ------------------------------------------------------------------

  def read(n, file) do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "read-#{n}",
      "title" => "Read #{file}",
      "kind" => "read",
      "status" => "in_progress",
      "locations" => [%{"path" => Path.join(work(), file)}]
    })
  end

  def report(n, status) do
    update(%{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "read-#{n}",
      "status" => status
    })
  end

  def ask(file), do: agent({:request, "ask", "fs/read_text_file", %{"path" => file}})

  # --- the real side ---------------------------------------------------------------

  defp update(update) do
    {_, state} = runtime()

    agent(
      {:notification, "session/update", %{"sessionId" => state.session_id, "update" => update}}
    )
  end

  defp agent(message) do
    {pid, state} = runtime()
    send(pid, {:json_rpc, state.conn, message})
    seen(:sys.get_state(pid))
  end

  # Each read's status in the thread, by number.
  defp seen(state) do
    items = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid)) |> StreamState.get("turn-item")

    for({"read-" <> n, %{id: id}} <- state.items, do: {String.to_integer(n), items[id]["status"]})
    |> Enum.sort()
  end

  defp work, do: Path.join(Application.fetch_env!(:hal_c2, :home), "work")

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    {pid, :sys.get_state(pid)}
  end

  defp await_turn do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         %{prompt: true} <- :sys.get_state(pid) do
      :ok
    else
      _ ->
        receive do
          {:hal_c2_stream, @tid, _} -> await_turn()
        after
          @wait_ms -> raise "the turn did not start"
        end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("antigravity-turn")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    for file <- @files, do: File.write!(Path.join(work, file), "#{file}\n")
    {:ok, _} = Application.ensure_all_started(:erlexec)

    fake = Path.join(home, "fake")
    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{
        "googleAuth" => true,
        "turns" => [%{"match" => "work", "steps" => [%{"waitFile" => "release"}]}]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    registries =
      for name <- [
            HalC2.Codex.Registry,
            HalC2.Claude.Registry,
            HalC2.Acp.Registry,
            HalC2.Pi.Registry
          ],
          do: Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch,
        HalC2.Mcp
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Settings,
          HalC2.Acp.UrlAuth
        ]
    )

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity turn",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "work",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_turn()
  end
end

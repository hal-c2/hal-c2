defmodule HalC2.LaunchPropTest do
  @moduledoc """
  A state machine over launching threads into a new worktree
  (`HalC2.Orchestration.launch_thread/1`), as a client does that retries a launch
  after a dropped connection: the same launch again later, or a retry that lands
  while the first is still in the MC, at any of the stream calls the launch makes.

  The model is which threads have been launched. After each launch the thread
  exists; the launch that made it (the first, or a retry that overtook it) reports it
  new, and every other one reports it resumed; and the thread has one user message
  and one run, which waits for its worktree (it has the workspace-preparation item),
  whichever launch got there first.

  A launch that asks for a branch git cannot make beside an existing one, or for a
  worktree in a folder outside git, is refused and leaves nothing: no thread, so a later
  launch of it is new, and no branch. One retried after its thread was made is answered
  with the thread, whatever has come in its way since.

  The server that prepares the worktrees can crash, and launches land while it is down or
  coming back. Nothing it held is left waiting: once it has gone, no run is preparing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag :capture_log

  @threads ~w(l1 l2)
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a launch into a new worktree, however retried, has one waiting run",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("launch")
            # No commits, so the worktree is never added: each run waits, then fails,
            # and no turn ever starts in it.
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            branch(work, "taken")
            branch(work, "deep/er")
            notes = Path.join(home, "notes")
            File.mkdir_p!(notes)
            Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              {Registry, keys: :unique, name: HalC2.Codex.Registry},
              {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
              setup_server()
            ])

            for {id, root} <- [{"demo", work}, {"notes", notes}] do
              {:ok, _} =
                HalC2.Projects.mutate(%{
                  "type" => "project.create",
                  "projectId" => id,
                  "title" => id,
                  "workspaceRoot" => root
                })

              HalC2.Streams.flush_shell(id)
            end

            :sys.get_state(HalC2.Shell)

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :streams_hook)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # launched: the threads launched so far.
  def initial_state, do: %{launched: MapSet.new()}

  # `retry_at`: the stream call of the launch at which a retry of it lands, or nil.
  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :launch, [oneof(@threads), oneof([nil | Enum.to_list(1..6)])]}},
      {3,
       {:call, __MODULE__, :launch_blocked,
        [oneof(@threads), oneof([{"demo", "taken/x"}, {"demo", "deep"}, {"notes", "free"}])]}},
      {2,
       {:call, __MODULE__, :launch_down, [oneof(@threads), oneof([nil | Enum.to_list(1..6)])]}},
      {2, {:call, __MODULE__, :crash_setup, []}},
      {1, {:call, __MODULE__, :reuse_without_id, [oneof([:absent, nil, ""])]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :launch, [tid, _]}),
    do: %{state | launched: MapSet.put(state.launched, tid)}

  def next_state(state, _result, {:call, _, :launch_blocked, _}), do: state

  def next_state(state, _result, {:call, _, :launch_down, [tid, _]}),
    do: %{state | launched: MapSet.put(state.launched, tid)}

  def next_state(state, _result, {:call, _, :crash_setup, _}), do: state
  def next_state(state, _result, {:call, _, :reuse_without_id, _}), do: state

  def postcondition(state, {:call, _, :launch_blocked, [tid, {project, branch}]}, result) do
    {reply, before, now} = result

    expected =
      cond do
        MapSet.member?(state.launched, tid) -> "resumed"
        project == "notes" -> "is not a git repository"
        branch == "deep" -> ~s("deep/er")
        true -> ~s("taken")
      end

    answered? =
      case reply do
        {:ok, %{"resumed" => true, "threadId" => ^tid}} -> expected == "resumed"
        {:error, message} -> expected != "resumed" and message =~ expected
        _ -> false
      end

    unless answered? and before == now,
      do: IO.puts("blocked launch #{tid}: #{inspect({reply, before, now})}")

    answered? and before == now
  end

  def postcondition(_state, {:call, _, :crash_setup, _}, preparing), do: none_waits?(preparing)

  # Answered as any launch, and its run does not wait for a setup nobody started.
  def postcondition(state, {:call, _, :launch_down, args}, {launched, preparing}),
    do:
      postcondition(state, {:call, __MODULE__, :launch, args}, launched) and
        none_waits?(preparing)

  # A reuse launch that names no thread is refused and changes nothing.
  def postcondition(_state, {:call, _, :reuse_without_id, _}, {reply, before, now}) do
    ok? =
      reply == {:error, "Reusing an existing thread requires a thread id."} and before == now

    unless ok?,
      do:
        IO.puts(
          "reuse without id: #{inspect(reply)} before=#{inspect(before)} now=#{inspect(now)}"
        )

    ok?
  end

  def postcondition(state, {:call, _, :launch, [tid, _]}, {launch, retry, projection}) do
    # The one launch that made the thread reports it new: the first launch of the
    # thread, or its retry when that got there first.
    replies = Enum.reject([launch, retry], &is_nil/1)
    new = if MapSet.member?(state.launched, tid), do: 0, else: 1

    checks = [
      replies: Enum.all?(replies, &match?({:ok, %{"threadId" => ^tid}}, &1)),
      new: Enum.count(replies, &match?({:ok, %{"resumed" => false}}, &1)) == new,
      projection: projection == %{messages: 1, runs: 1, waited: true}
    ]

    failed = for {name, false} <- checks, do: name

    unless failed == [],
      do:
        IO.puts(
          "launch #{tid}: #{inspect(failed)} launch=#{inspect(launch)} retry=#{inspect(retry)} " <>
            inspect(projection)
        )

    failed == []
  end

  defp none_waits?(preparing) do
    unless preparing == [], do: IO.puts("left preparing: #{inspect(preparing)}")
    preparing == []
  end

  # --- the real thing -------------------------------------------------------------

  # Under a supervisor of its own, which starts it again after a crash as the MC's does.
  defp setup_server do
    %{
      id: HalC2.WorktreeSetup,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [[HalC2.WorktreeSetup], [strategy: :one_for_one, max_restarts: 1_000]]}
    }
  end

  # Crashes the server, whatever it is preparing, and answers the threads left with a
  # preparing run once it has gone. One still coming back from the last crash holds none.
  def crash_setup do
    if pid = Process.whereis(HalC2.WorktreeSetup), do: GenServer.stop(pid, :crash)
    preparing()
  catch
    :exit, _ -> preparing()
  end

  def launch_down(tid, retry_at) do
    crash_setup()
    HalC2.Prop.stop_service(HalC2.WorktreeSetup)
    launched = launch(tid, retry_at)
    preparing = preparing()
    HalC2.Prop.start_service(HalC2.WorktreeSetup)
    {launched, preparing}
  end

  defp preparing do
    for tid <- @threads,
        run <- StreamState.list(HalC2.Streams.state(tid), "run"),
        run["status"] == "preparing",
        do: tid
  end

  def reuse_without_id(id) do
    input = %{
      "projectId" => "demo",
      "title" => "Launched",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "reuseExistingThread" => true,
      "initialMessage" => %{"messageId" => "msg-reuse", "text" => "Hello", "attachments" => []}
    }

    input = if id == :absent, do: input, else: Map.put(input, "threadId", id)
    before = Map.new(@threads, &{&1, projection(&1)})
    reply = HalC2.Orchestration.launch_thread(input)
    {reply, before, Map.new(@threads, &{&1, projection(&1)})}
  end

  # What the launch may leave: the threads' own content and the repository's branches.
  def launch_blocked(tid, {project, branch}) do
    left = fn ->
      {Map.new(@threads, &{&1, {thread?(&1), projection(&1)}}), branches()}
    end

    before = left.()

    reply =
      HalC2.Orchestration.launch_thread(%{
        "commandId" => "launch-#{tid}",
        "threadId" => tid,
        "projectId" => project,
        "title" => "Launched",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main", "branch" => branch},
        "initialMessage" => %{"messageId" => "msg-#{tid}", "text" => "Hello", "attachments" => []}
      })

    {reply, before, left.()}
  end

  # A branch of a commit of its own: the checkout's own branch stays without one.
  defp branch(root, name) do
    git = fn args ->
      {out, 0} = System.cmd("git", args, cd: root, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
      String.trim(out)
    end

    tree = git.(~w(hash-object -t tree -w /dev/null))
    commit = git.(~w(-c user.name=t -c user.email=t@t commit-tree -m init) ++ [tree])
    git.(["branch", name, commit])
  end

  defp thread?(tid), do: StreamState.get(HalC2.Streams.state(tid), "thread")[tid] != nil

  defp branches do
    {"project", %{"workspaceRoot" => root}} = HalC2.Shell.row(node(), "demo")
    {out, 0} = System.cmd("git", ~w[for-each-ref --format=%(refname) refs/heads], cd: root)
    out
  end

  def launch(tid, retry_at) do
    input = %{
      "commandId" => "launch-#{tid}",
      "threadId" => tid,
      "projectId" => "demo",
      "title" => "Launched",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
      "initialMessage" => %{"messageId" => "msg-#{tid}", "text" => "Hello", "attachments" => []}
    }

    if retry_at do
      Process.put(:retry, {input, retry_at})
      Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :retry, []})
    end

    launch = HalC2.Orchestration.launch_thread(input)
    Application.delete_env(:hal_c2, :streams_hook)
    Process.delete(:retry)
    {launch, Process.delete(:retried), projection(tid)}
  end

  # Called by the stream hook before each stream call: the `n`th call on the launched
  # thread's stream retries the launch, in the launch's own process.
  def retry(:ensured, stream_id) do
    case Process.get(:retry) do
      {%{"threadId" => ^stream_id} = input, 1} ->
        Process.delete(:retry)
        Process.put(:retried, HalC2.Orchestration.launch_thread(input))

      {%{"threadId" => ^stream_id} = input, n} ->
        Process.put(:retry, {input, n - 1})

      _ ->
        :ok
    end
  end

  def retry(_stage, _stream_id), do: :ok

  defp projection(tid) do
    state = HalC2.Streams.state(tid)
    runs = StreamState.list(state, "run")
    items = StreamState.get(state, "turn-item")

    %{
      messages: state |> StreamState.list("message") |> Enum.count(&(&1["role"] == "user")),
      runs: length(runs),
      waited: Enum.all?(runs, &Map.has_key?(items, "turn-item:workspace-preparation:#{&1["id"]}"))
    }
  end
end

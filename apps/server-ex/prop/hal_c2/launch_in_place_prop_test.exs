defmodule HalC2.LaunchInPlacePropTest do
  @moduledoc """
  A state machine over launching threads that work in their project's own checkout
  (`HalC2.Orchestration.launch_thread/1` with a root workspace and a first message),
  as an agent's `hal_c2_thread_launch` and `create_threads` do, while the provider is
  turned off and on for the project, the launch is retried, and a first message
  names an upload that never arrived.

  The model is which threads have been launched and whether Codex is on. A launch
  of a new thread is one commit holding the thread and its run, so no client ever
  sees the thread without its run; a launch whose first message is refused leaves
  no thread; a retry of a launch that made its thread answers it resumed, and the
  thread keeps one user message and one run.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @threads ~w(p1 p2)
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a launch in place commits its thread with its run, or nothing",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("launch-in-place")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              {Registry, keys: :unique, name: HalC2.Codex.Registry},
              {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
            ])

            {:ok, _} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "demo",
                "title" => "demo",
                "workspaceRoot" => work
              })

            HalC2.Streams.flush_shell("demo")
            :sys.get_state(HalC2.Shell)

            {history, state, result} = run_commands(__MODULE__, cmds)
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

  # --- model ----------------------------------------------------------------------

  # launched: the threads launched so far; on: whether Codex is on for the project.
  def initial_state, do: %{launched: MapSet.new(), on: true}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :launch, [oneof(@threads)]}},
      {2, {:call, __MODULE__, :launch_missing_upload, [oneof(@threads)]}},
      {2, {:call, __MODULE__, :switch, [boolean()]}}
    ])
  end

  # A retry of a launch carries the same first message, so one naming a missing upload
  # is only a new thread's.
  def precondition(state, {:call, _, :launch_missing_upload, [tid]}),
    do: not MapSet.member?(state.launched, tid)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :launch, [tid]}) do
    if state.on or MapSet.member?(state.launched, tid),
      do: %{state | launched: MapSet.put(state.launched, tid)},
      else: state
  end

  def next_state(state, _result, {:call, _, :launch_missing_upload, _}), do: state
  def next_state(state, _result, {:call, _, :switch, [on]}), do: %{state | on: on}

  def postcondition(_state, {:call, _, :switch, _}, result), do: result == :ok

  def postcondition(_state, {:call, _, :launch_missing_upload, [tid]}, {reply, _first, now}) do
    check("missing upload #{tid}", match?({:error, _}, reply) and now == :none, reply, now)
  end

  def postcondition(state, {:call, _, :launch, [tid]}, {reply, first, now}) do
    cond do
      MapSet.member?(state.launched, tid) ->
        check(
          "retry #{tid}",
          match?({:ok, %{"threadId" => ^tid, "resumed" => true}}, reply) and
            now == %{messages: 1, runs: 1},
          reply,
          now
        )

      state.on ->
        check(
          "launch #{tid}",
          match?({:ok, %{"threadId" => ^tid, "resumed" => false}}, reply) and
            now == %{messages: 1, runs: 1} and "thread" in first and "run" in first,
          reply,
          {first, now}
        )

      true ->
        check("launch #{tid} while off", match?({:error, _}, reply) and now == :none, reply, now)
    end
  end

  defp check(what, ok?, reply, seen) do
    unless ok?, do: IO.puts("#{what}: #{inspect(reply)} #{inspect(seen)}")
    ok?
  end

  # --- the real thing -------------------------------------------------------------

  def switch(on) do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        put_in(
          settings,
          [
            Access.key("projectSettingsOverrides", %{}),
            Access.key("demo", %{}),
            Access.key("providerInstances", %{}),
            "codex"
          ],
          %{"enabled" => on}
        )
      end)

    :ok
  end

  def launch(tid), do: launch(tid, [])

  def launch_missing_upload(tid) do
    launch(tid, [
      %{"type" => "file", "id" => "pending-never-#{tid}", "name" => "gone.txt", "sizeBytes" => 1}
    ])
  end

  # Launches `tid` in place, and returns the reply, the kinds of entity in the first
  # commit to the thread's stream when the launch made it (else []), and the thread's
  # user messages and runs, or :none when there is no thread.
  defp launch(tid, attachments) do
    new? = thread(tid) == nil
    if new?, do: :ok = HalC2.Streams.subscribe(tid, self(), nil)

    reply =
      HalC2.Orchestration.launch_thread(%{
        "commandId" => "launch-#{tid}",
        "threadId" => tid,
        "projectId" => "demo",
        "title" => "Launched",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"},
        "initialMessage" => %{
          "messageId" => "msg-#{tid}",
          "text" => "Hello",
          "attachments" => attachments
        }
      })

    first =
      if new? do
        first = if match?({:ok, _}, reply), do: first_commit(tid), else: []
        HalC2.Streams.unsubscribe(tid, self())
        first
      else
        []
      end

    {reply, first, projection(tid)}
  end

  defp first_commit(tid) do
    receive do
      {:hal_c2_stream, ^tid, {:events, [_ | _] = events}} -> Enum.map(events, & &1.kind)
      {:hal_c2_stream, ^tid, {:events, [_ | _] = events, _}} -> Enum.map(events, & &1.kind)
    after
      5_000 -> [:never_committed]
    end
  end

  defp thread(tid), do: StreamState.get(HalC2.Streams.state(tid), "thread")[tid]

  defp projection(tid) do
    state = HalC2.Streams.state(tid)

    if StreamState.get(state, "thread")[tid] == nil do
      :none
    else
      %{
        messages: state |> StreamState.list("message") |> Enum.count(&(&1["role"] == "user")),
        runs: length(StreamState.list(state, "run"))
      }
    end
  end
end

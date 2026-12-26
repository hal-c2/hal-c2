defmodule HalC2.McpReachPropTest do
  @moduledoc """
  What an agent's tools (`HalC2.Mcp.Tools.call/3`) reach of the threads of two projects,
  whatever became of the threads in between, against a model of the rules:

  - a caller changes (messages, renames) a thread of any project while it is running and
    the thread's modes are no broader than its own, and reads any;
  - a plugin's sandboxed agent, a worker it delegated to, and an agent outside any thread
    that was given a project reach threads of their own project only, bar what
    `hal_c2_thread_read` reads;
  - a plugin's thread, or a worker of one, is changed only from its own project;
  - a deleted thread is reached by nobody;
  - a pull request tool acts on the caller's own thread only.

  A call the rules allow lands on the thread it names, once, and nowhere else; one they
  refuse changes no thread at all.

  No provider runs: a run is only its record, and a message is sent to queue behind one.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Mcp.Tools
  alias HalC2.StreamState

  @moduletag timeout: :infinity

  # "a-worker" is a task delegated by "a-1", which works under its parent's plugin.
  @projects %{"a-1" => "p-a", "a-2" => "p-a", "a-worker" => "p-a", "b-1" => "p-b", "b-2" => "p-b"}
  @parents %{"a-worker" => "a-1"}
  @threads Map.keys(@projects)
  # Narrowest first. An agent outside any thread has one of `@ceilings`.
  @modes ~w(approval-required auto-accept-edits auto full-access)
  @ceilings HalC2.Mcp.access_ceilings()
  @url "https://github.com/acme/app/pull/7"

  property "an agent's tools reach what the rules say and nothing else",
    numtests: HalC2.Prop.numtests(150),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("mcp-reach")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Mcp
            ])

            for id <- @threads, do: create(id)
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

  # --- the model -------------------------------------------------------------------

  # thread => whether a run of it is going, its modes, the plugin it was started by
  # (nil, `:plugin`, or `:sandboxed`), and whether it was deleted.
  def initial_state,
    do:
      Map.new(@threads, fn id ->
        {id, %{running: true, runtime: "auto", plan: false, plugin: nil, deleted: false}}
      end)

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :run, [thread(), boolean()]}},
      {4, {:call, __MODULE__, :modes, [thread(), oneof(@modes), weighted(3)]}},
      {2, {:call, __MODULE__, :plugin, [thread(), oneof([nil, :plugin, :sandboxed])]}},
      {1, {:call, __MODULE__, :delete, [thread()]}},
      {10, {:call, __MODULE__, :send, [caller(), thread()]}},
      {8, {:call, __MODULE__, :rename, [thread(), thread()]}},
      {4, {:call, __MODULE__, :look, [caller(), thread()]}},
      {4, {:call, __MODULE__, :configuration, [thread(), thread()]}},
      {4, {:call, __MODULE__, :link, [thread(), thread()]}}
    ])
  end

  defp thread, do: oneof(@threads)
  defp weighted(n), do: frequency([{n, false}, {1, true}])

  # A thread's agent, or one outside any thread with its project (or none) and ceiling.
  defp caller,
    do: frequency([{4, thread()}, {1, {:outside, oneof([nil, "p-a", "p-b"]), oneof(@ceilings)}}])

  def precondition(state, {:call, _, name, [who, target]})
      when name in [:send, :rename, :look, :configuration, :link],
      do: caller?(state, who) and (name != :send or queues?(state, who, target))

  def precondition(state, {:call, _, _, [id | _]}), do: not state[id].deleted

  defp caller?(_state, {:outside, _, _}), do: true
  defp caller?(state, id), do: not state[id].deleted

  # A message to a thread with nothing running would start its provider.
  defp queues?(state, who, target),
    do: state[target].running or not allowed?(state, :change, who, target)

  def next_state(state, _result, {:call, _, :run, [id, running?]}),
    do: put_in(state[id].running, running?)

  def next_state(state, _result, {:call, _, :modes, [id, runtime, plan?]}),
    do: Map.update!(state, id, &%{&1 | runtime: runtime, plan: plan?})

  def next_state(state, _result, {:call, _, :plugin, [id, plugin]}),
    do: put_in(state[id].plugin, plugin)

  def next_state(state, _result, {:call, _, :delete, [id]}), do: put_in(state[id].deleted, true)
  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, name, [who, target]}, {answer, changed})
      when name in [:send, :rename],
      do: landed?(allowed?(state, :change, who, target), name, target, answer, changed)

  def postcondition(state, {:call, _, :link, [who, target]}, {answer, changed}),
    do: landed?(who == target and not state[target].deleted, :link, target, answer, changed)

  def postcondition(state, {:call, _, :look, [who, target]}, {answer, changed}),
    do: changed == [] and answer == allowed?(state, :look, who, target)

  def postcondition(state, {:call, _, :configuration, [who, target]}, {answer, changed}),
    do: changed == [] and answer == allowed?(state, :read, who, target)

  def postcondition(_state, _call, result), do: result == :ok

  defp landed?(true, name, target, answer, changed),
    do: answer == true and changed == [{target, name}]

  defp landed?(false, _name, _target, answer, changed), do: answer == false and changed == []

  defp allowed?(state, access, who, target) do
    not state[target].deleted and
      case access do
        :look ->
          true

        :read ->
          near?(state, who, target)

        :change ->
          near?(state, who, target) and free?(state, who, target) and may?(state, who, target)
      end
  end

  # Whether the caller's reach extends to the thread's project.
  defp near?(_state, {:outside, project, _}, target), do: project in [nil, @projects[target]]

  defp near?(state, id, target),
    do: @projects[id] == @projects[target] or mark(state, id) != :sandboxed

  # Whether no plugin keeps the thread to callers of its project. An agent outside any
  # thread with no project reaches it as it always did.
  defp free?(_state, {:outside, _, _}, _target), do: true

  defp free?(state, id, target),
    do: @projects[id] == @projects[target] or mark(state, target) == nil

  defp mark(state, id), do: state[id].plugin || (@parents[id] && mark(state, @parents[id]))

  # Whether the caller runs, in modes no narrower than the thread's.
  defp may?(state, {:outside, _, access}, target), do: rank(state[target].runtime) <= rank(access)

  defp may?(state, id, target) do
    %{running: running?, runtime: runtime, plan: plan?} = state[id]

    running? and rank(state[target].runtime) <= rank(runtime) and
      (state[target].plan or not plan?)
  end

  defp rank(mode), do: Enum.find_index(@modes, &(&1 == mode))

  # --- the real thing ----------------------------------------------------------------

  defp create(id) do
    lineage =
      if parent = @parents[id],
        do: %{"parentThreadId" => parent, "relationshipToParent" => "subagent"},
        else: %{}

    commit(id, "thread", id, %{
      "id" => id,
      "projectId" => @projects[id],
      "title" => "Thread",
      "providerInstanceId" => "codex",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "auto",
      "interactionMode" => "default",
      "lineage" => lineage,
      "archivedAt" => nil,
      "deletedAt" => nil
    })

    run(id, true)
  end

  def run(id, running?) do
    status = if running?, do: "running", else: "completed"
    commit(id, "run", "run-#{id}", %{"id" => "run-#{id}", "ordinal" => 1, "status" => status})
  end

  def modes(id, runtime, plan?) do
    mode = if plan?, do: "plan", else: "default"
    commit(id, "thread", id, %{"runtimeMode" => runtime, "interactionMode" => mode})
  end

  def plugin(id, nil), do: commit(id, "thread", id, %{"plugin" => nil})

  def plugin(id, kind) do
    mark = %{"id" => "notes", "kind" => "run", "sandboxed" => kind == :sandboxed}
    commit(id, "thread", id, %{"plugin" => mark})
  end

  def delete(id),
    do: commit(id, "thread", id, %{"deletedAt" => HalC2.Orchestration.Entities.now()})

  # The sidebar row is what the tools read, so it is there before the next call.
  defp commit(id, kind, entity, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{kind, entity, %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell(id)
  end

  def send(who, target),
    do: call(who, "hal_c2_thread_send", target, %{"message" => "hi", "mode" => "queue"})

  def rename(who, target) do
    title = "Title #{System.unique_integer([:positive])}"
    call(who, "hal_c2_thread_update", target, %{"action" => "rename", "title" => title})
  end

  def look(who, target), do: call(who, "hal_c2_thread_read", target, %{})
  def configuration(who, target), do: call(who, "hal_c2_thread_configuration", target, %{})

  # Linked anew each time, so that one which lands shows.
  def link(who, target) do
    commit(target, "thread", target, %{"pullRequests" => []})
    call(who, "link_pull_request", target, %{"url" => @url})
  end

  # Whether the tool did it, and what changed of which threads.
  defp call(who, tool, target, args) do
    before = Map.new(@threads, &{&1, shown(&1)})
    answer = Tools.call(tool, Map.put(args, "threadId", target), auth(who))

    changed =
      for id <- @threads, {what, now} <- shown(id), now != before[id][what], do: {id, what}

    {match?({:ok, _}, answer), changed}
  end

  defp shown(id) do
    state = HalC2.Streams.state(id)
    thread = StreamState.get(state, "thread")[id]

    %{
      send: length(StreamState.list(state, "message")),
      rename: thread["title"],
      link: Enum.map(thread["pullRequests"] || [], & &1["number"])
    }
  end

  defp auth({:outside, project, access}),
    do: %{thread_id: nil, project_id: project, access: access, instance: nil}

  defp auth(id), do: %{thread_id: id, instance: "codex", capabilities: MapSet.new(), plugin: nil}
end

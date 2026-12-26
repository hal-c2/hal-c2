defmodule HalC2.PullRequestSyncProjectsPropTest do
  @moduledoc """
  A state machine over three threads in two projects and the two pull requests they may
  link, against `HalC2.PullRequests.Sync` with a reader that answers each project its own:
  links, a thread's links stored with the repository's name written another way, what a
  project's checkout is told of a pull request changing (open, closed a moment ago, one
  the host does not have, a read that fails), requests, sweeps, the 15 minutes between
  slow reads passing, and the Sync process restarting. The model keeps what each thread's
  link last showed and what each project was last told, and checks that:

  - a read asks for a pull request once through each project with a link that is due,
    however many of the project's threads link it, and writes the answer to that
    project's links alone (upstream #18854);
  - what one project is told, or that its read failed, changes nothing of when the other
    one reads the same pull request;
  - a pull request a project is told does not exist is left alone there for 15 minutes,
    though its links show it open or were never read (upstream #17800), and then read
    again; a request reads it at once, and an answer brings its links back to the sweep;
  - a read that failed is made again by the next sweep, one asked for included;
  - all of it holds however each link and each request writes the repository's name, and
    whether the request knows the host: one pull request is one read a project, and a
    request finds every link to it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @threads %{"t1" => "one", "t2" => "one", "t3" => "two"}
  @projects ~w(one two)
  @numbers [1, 2]
  @answers [:open, :open, :closed, :missing, :missing, :failed]
  @slow 15 * 60_000
  # One repository, as links, pages and remotes write it.
  @spellings ["acme/shop", "Acme/Shop", "Acm%65/shop"]
  # The host a request names; nil when it does not know it.
  @hosts ["bitbucket.org", nil]

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "each project reads a pull request for itself",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-sync-projects")

            {history, state, result} =
              try do
                {:ok, host} = Agent.start(fn -> %{answers: initial_state().host, asked: []} end)
                Process.put({__MODULE__, :host}, host)
                HalC2.Prop.put_env(:pull_request_reader, &read_host(host, &1))

                HalC2.Prop.start_services([
                  {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
                  HalC2.Settings,
                  HalC2.Streams,
                  HalC2.Shell,
                  {HalC2.PullRequests.Sync, interval: nil}
                ])

                threads!(home)
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                HalC2.Prop.restore_env()
                if host = Process.delete({__MODULE__, :host}), do: Agent.stop(host)
              end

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

  # shown: %{{thread, number} => :unread | :open | :closed}, what the thread's link shows;
  # host: %{{project, number} => what that project is told now}; and by {project, number},
  # read: :fresh or :stale (15 minutes passed) since the last answer, absent before one;
  # absent: those last told it does not exist; requested: those asked for and not answered.
  def initial_state,
    do: %{
      shown: %{},
      host: for(project <- @projects, n <- @numbers, into: %{}, do: {{project, n}, :open}),
      read: %{},
      absent: MapSet.new(),
      requested: MapSet.new()
    }

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :link, [oneof(Map.keys(@threads)), oneof(@numbers)]}},
      {3, {:call, __MODULE__, :respell, [oneof(Map.keys(@threads)), oneof(@spellings)]}},
      {5, {:call, __MODULE__, :host_says, [oneof(@projects), oneof(@numbers), oneof(@answers)]}},
      {6, {:call, __MODULE__, :sweep, []}},
      {3, {:call, __MODULE__, :request, [oneof(@numbers), oneof(@spellings), oneof(@hosts)]}},
      {2, {:call, __MODULE__, :minutes_pass, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(state, {:call, _, :link, [thread, n]}),
    do: not Map.has_key?(state.shown, {thread, n})

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: elem(step(state, call), 0)

  def postcondition(state, call, result) do
    {after_call, asked} = step(state, call)
    result == {asked, after_call.shown}
  end

  # The state after a command, and the reads it makes, `{project, number}` each, in order.
  defp step(state, {:call, _, :link, [thread, n]}),
    do: reads(put_in(state.shown[{thread, n}], :unread), [{@threads[thread], n}], true)

  defp step(state, {:call, _, :host_says, [project, n, answer]}),
    do: {put_in(state.host[{project, n}], answer), []}

  defp step(state, {:call, _, :sweep, []}),
    do: reads(state, Enum.filter(groups(state), &due?(state, &1)), false)

  defp step(state, {:call, _, :respell, [_thread, _spelling]}), do: {state, []}

  defp step(state, {:call, _, :request, [n, _spelling, _host]}),
    do: reads(state, Enum.filter(groups(state), &match?({_, ^n}, &1)), true)

  defp step(state, {:call, _, :minutes_pass, []}),
    do: {%{state | read: Map.new(state.read, fn {group, _} -> {group, :stale} end)}, []}

  defp step(state, {:call, _, :restart, []}),
    do: {%{state | read: %{}, absent: MapSet.new(), requested: MapSet.new()}, []}

  defp groups(state),
    do: state.shown |> Enum.map(fn {{t, n}, _} -> {@threads[t], n} end) |> Enum.uniq()

  defp due?(state, group) do
    links = for {{t, n}, shown} <- state.shown, {@threads[t], n} == group, do: shown

    group in state.requested or
      (not (group in state.absent and state.read[group] == :fresh) and
         (:unread in links or :open in links or state.read[group] != :fresh))
  end

  defp reads(state, groups, asked?) do
    state =
      if asked?,
        do: %{state | requested: MapSet.union(state.requested, MapSet.new(groups))},
        else: state

    {Enum.reduce(groups, state, &told(&2, &1, state.host[&1])), Enum.sort(groups)}
  end

  defp told(state, _group, :failed), do: state

  defp told(state, group, :missing),
    do: %{answered(state, group) | absent: MapSet.put(state.absent, group)}

  defp told(state, group, answer) do
    shown =
      Map.new(state.shown, fn {{t, n} = link, shown} ->
        {link, if({@threads[t], n} == group, do: answer, else: shown)}
      end)

    %{answered(state, group) | shown: shown, absent: MapSet.delete(state.absent, group)}
  end

  defp answered(state, group),
    do: %{
      state
      | read: Map.put(state.read, group, :fresh),
        requested: MapSet.delete(state.requested, group)
    }

  # --- the real side --------------------------------------------------------------

  def link(thread, n) do
    asked(fn ->
      {:ok, %{"linked" => true}} =
        HalC2.Orchestration.dispatch(
          Map.merge(ref(n), %{
            "type" => "thread.pull-request.link",
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => thread,
            "url" => "https://bitbucket.org/acme/shop/pull-requests/#{n}",
            "source" => "manual"
          })
        )
    end)
  end

  # The thread's links are stored as they were but for how the repository is written, as an
  # MC from before `HalC2.RepositoryKey` left them.
  def respell(thread, spelling) do
    asked(fn ->
      links = for link <- links(thread), do: Map.put(link, "repository", spelling)

      {:ok, _} =
        HalC2.Streams.commit(thread, :thread, [
          {"thread", thread, %{"s" => %{"pullRequests" => links}}}
        ])
    end)
  end

  def host_says(project, n, answer),
    do: asked(fn -> Agent.update(host(), &put_in(&1.answers[{project, n}], answer)) end)

  def sweep, do: asked(fn -> :ok = HalC2.PullRequests.Sync.sweep() end)

  def request(n, spelling, host) do
    ref = %{ref(n) | "repository" => spelling, "host" => host}
    asked(fn -> HalC2.PullRequests.Sync.request(ref) end)
  end

  # The time since the last read of every pull request passes 15 minutes.
  def minutes_pass do
    asked(fn ->
      long_ago = System.system_time(:millisecond) - @slow - 1

      :sys.replace_state(HalC2.PullRequests.Sync, fn state ->
        %{state | last_synced: Map.new(state.last_synced, fn {key, _} -> {key, long_ago} end)}
      end)
    end)
  end

  def restart, do: asked(fn -> HalC2.Prop.restart_service(HalC2.PullRequests.Sync) end)

  defp ref(n), do: %{"host" => "bitbucket.org", "repository" => "acme/shop", "number" => n}

  defp host, do: Process.get({__MODULE__, :host})

  # The projects and their threads, on the sidebar.
  defp threads!(home) do
    for project <- @projects do
      root = Path.join(home, project)
      File.mkdir_p!(root)

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => project,
          "title" => project,
          "workspaceRoot" => root
        })
    end

    for {thread, project} <- @threads do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => project,
          "title" => thread,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default"
        })
    end

    settle()
  end

  # What `fun` had the host asked, `{project, number}` a read, in order, and what each
  # link shows once it is done.
  defp asked(fun) do
    Agent.update(host(), &%{&1 | asked: []})
    fun.()
    settle()

    shown =
      for {thread, _} <- @threads,
          link <- links(thread),
          into: %{} do
        state = link["snapshot"]["state"]
        {{thread, link["number"]}, if(state, do: String.to_existing_atom(state), else: :unread)}
      end

    {host() |> Agent.get(& &1.asked) |> Enum.sort(), shown}
  end

  defp links(thread) do
    HalC2.Streams.state(thread)
    |> HalC2.StreamState.get("thread")
    |> Map.fetch!(thread)
    |> HalC2.Projection.PullRequests.stored()
  end

  # Brings the sidebar rows up to date and lets Sync handle what that told it, and the
  # read that follows (a message it sends itself), whose writes change the rows again.
  defp settle do
    for _ <- 1..2 do
      for {thread, _} <- @threads, do: HalC2.Streams.flush_shell(thread)
      :sys.get_state(HalC2.Shell)
      for _ <- 1..3, do: :sys.get_state(HalC2.PullRequests.Sync)
    end
  end

  # `:pull_request_reader`: each ref answered as its project is told now.
  defp read_host(host, refs) do
    answers =
      Agent.get_and_update(host, fn state ->
        asked = Enum.map(refs, &{&1["projectId"], &1["number"]})
        {state.answers, %{state | asked: asked ++ state.asked}}
      end)

    Map.new(refs, &{&1, answer(answers[{&1["projectId"], &1["number"]}])})
  end

  defp answer(:missing), do: {:error, :not_found}
  defp answer(:failed), do: {:error, :failed}

  defp answer(state) do
    now = HalC2.Orchestration.Entities.now()

    %{
      "state" => Atom.to_string(state),
      "title" => "PR",
      "headBranch" => "feature",
      "baseBranch" => "main",
      "isDraft" => false,
      "updatedAt" => now,
      "closedAt" => if(state == :closed, do: now),
      "mergedAt" => nil
    }
  end
end

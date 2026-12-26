defmodule HalC2.ProjectClonesPropTest do
  @moduledoc """
  `HalC2.ProjectClones` against a model of what a clone promises, with real `git`
  cloning a local repository through gates (`HalC2.Test.CloneGate`) the property holds
  and releases, one at the fetch and one at the checkout of the last file: a clone
  runs until it is let on, finish or fail, is cancelled, retried, or its project
  deleted; git reports progress; the user puts files of their own in a clone's folder
  at any time; and threads are started in its project. A cancel can also be slow: the
  killed git is reported late (its Exile process is suspended, as for a git stuck in
  a filesystem call) while a helper it started outlives it (a held gate,
  `CloneGate.hold/1`), and meanwhile threads are started in the clone's project and
  other clones go on; none of it waits on that cancel. And git can leave a helper
  behind (`CloneGate.leave_helper/2`), in a session of its own, that outlives it until
  the property ends it, and writes files. While one at work in the clone's folder lives
  nothing of the clone's is taken away, whatever the user does, and no git is started in
  that folder: a retry is refused, and so is a new clone, once the clone was forgotten or
  its project deleted. One at work elsewhere, as an ssh or credential daemon, changes
  nothing.

  The invariant under all of it is about the user's files: after every step each
  folder holds exactly what the model says, the user's files always and of the
  clone's only what git wrote and has not been taken away. Cancelling, deleting the
  project or retrying takes away the clone's `.git` and what it checked out, and
  nothing else; a finished checkout is never taken away. Nothing outside the clones'
  folders is touched. (git's own cleanup of a fetch that failed empties the folder,
  the user's files included; the model says so. A failed checkout git leaves.)

  Two folders and fresh project ids keep clones colliding on a folder: a second
  clone into a folder another clone holds is refused, as is one into a folder with
  files, and a retry into a folder the user has since put files in.

  The MC also restarts, with clones running or not, and forgets them all: a running git
  is killed, and projects, files and helpers stay. Projects are moved to the other folder,
  also while their clone goes on in the one it was started in. A clone into the empty
  folder of a project is that project's, under its id, with no second project for the
  folder, unless the project has threads or a clone of its own that is not done; and when
  the project moves away just as the clone is about to be its (`start_moved/3`), it is
  neither's. A clone that is refused changes nothing: after every step each project has
  the folder and the trust the model says, and only the clones not done keep threads out.

  The folder the clones' folders are in stands in for a Windows drive, which refuses to be
  made even though it is there: the MC never tries to make it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProjectClones
  alias HalC2.Test.CloneGate

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @slots ["a", "b"]
  # What git has written once it holds at the checkout of zz.txt, and once done.
  @partial [".git", ".gitattributes", "README.md", "src"]
  @checkout @partial ++ ["zz.txt"]
  @files %{
    ".gitattributes" => "zz.txt filter=gate\n",
    "README.md" => "shop\n",
    "src/app.txt" => "app\n",
    "src/lib/util.txt" => "util\n",
    "zz.txt" => "last\n"
  }
  @lines [
    {"remote: Counting objects:  40% (4/10)", "counting"},
    {"Receiving objects:  45% (45/100)", "receiving"},
    {"Resolving deltas: 100% (3/3), done.", "resolving"},
    {"Updating files:  80% (8/10)", "checkout"}
  ]

  property "a clone never touches files it did not write",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project-clones")
            root = Path.join(home, "fs")
            File.mkdir_p!(root)
            File.write!(Path.join(root, "outside.txt"), "not a clone's")
            Process.put(:root, root)
            port = CloneGate.listen()
            Process.put(:port, port)
            Process.put(:bare, CloneGate.repo(Path.join(home, "repos"), @files))

            unset =
              CloneGate.git_config(%{
                "protocol.ext.allow" => "always",
                # A busy disk can hold an fsync for longer than a gate is waited for.
                "core.fsync" => "none",
                "filter.gate.smudge" => CloneGate.smudge(port, "@cwd"),
                "filter.gate.required" => "true"
              })

            drain()

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              ProjectClones
            ])

            {:ok, _} = ProjectClones.subscribe(self())
            trace = trace_making(root)
            {history, state, result} = run_commands(__MODULE__, cmds)

            # Stops every git still running before the services go.
            for {id, %{phase: :stopping}} <- state.clones, do: let_go(id)

            for {id, %{phase: :running}} <- state.clones,
                do: ProjectClones.cancel(%{"projectId" => id})

            for {{:helper, id}, _} <- Process.get(), do: stop_helper(id)
            HalC2.Prop.stop_services()
            :trace.session_destroy(trace)
            CloneGate.stop()
            unset.()
            drain()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # clones: id => %{phase: :running | :stopping | :done | :failed | :cancelled |
  # :forgotten | :deleted, slot, stage: :fetch | :checkout}, the gate a running clone is
  # held at; a stopping one is being cancelled, its git killed but not reported yet, and
  # a forgotten one is a project whose clone the MC restarted since.
  # projects: id => %{slot, trusted}, the folder each project not deleted has now, which
  # can be another than its clone's; with_threads: the ids of those that have threads.
  # helpers: id => {:folder, slot} | :elsewhere, where a helper that project's git left
  # still works.
  # made: the folders that exist; user: slot => the user's and helpers' files in it;
  # wrote: slot => what of the clone's is in it.
  def initial_state,
    do: %{
      next: 1,
      clones: %{},
      projects: %{},
      with_threads: MapSet.new(),
      helpers: %{},
      made: MapSet.new(),
      user: Map.new(@slots, &{&1, []}),
      wrote: Map.new(@slots, &{&1, []}),
      files: 0,
      threads: 0
    }

  def command(state) do
    ids = Map.keys(state.clones)
    at = fn stage -> for {id, %{phase: :running, stage: ^stage}} <- state.clones, do: id end
    running = at.(:fetch) ++ at.(:checkout)
    stopping = for {id, %{phase: :stopping}} <- state.clones, do: id
    settled = ids -- stopping
    # Steered to a clone into the folder a forgotten one left empty.
    left = Enum.any?(state.clones, fn {_, c} -> c.phase in [:failed, :cancelled] end)
    restarts = if left, do: 6, else: 1
    reusable = for slot <- @slots, owner(state, slot), start_outcome(state, slot) == :ok, do: slot
    held_up = for slot <- @slots, match?({:helper, _}, start_outcome(state, slot)), do: slot
    helpers = Map.keys(state.helpers)
    in_use = for slot <- @slots, match?({:in_use, _}, start_outcome(state, slot)), do: slot
    projects = Map.keys(state.projects)
    # Steered to a project that leaves its clone, or its finished checkout, behind.
    movable =
      for id <- projects,
          slot <- @slots,
          state.projects[id].slot != slot and owner(state, slot) == nil,
          do: {id, slot}

    leaving = for slot <- reusable, to <- @slots -- [slot], !owner(state, to), do: {slot, to}
    writers = for {id, {:folder, _}} <- state.helpers, do: id
    # Steered to a helper in the folder of a clone whose fetch failed, which git empties,
    # and on to that clone being forgotten or deleted.
    beside = for id <- at.(:fetch), state.helpers[id] == {:folder, slot(state, id)}, do: id

    emptied =
      for id <- writers,
          phase(state, id) == :failed,
          slot = slot(state, id),
          state.helpers[id] == {:folder, slot},
          state.user[slot] == [] and state.wrote[slot] == [],
          do: id

    always = [
      {2, {:call, __MODULE__, :start, ["p#{state.next}", oneof(@slots)]}},
      {1, {:call, __MODULE__, :user_writes, [oneof(@slots), "u#{state.files + 1}"]}}
    ]

    some = fn weight, list, call ->
      if list == [], do: [], else: [{weight, oneof(Enum.map(list, call))}]
    end

    frequency(
      always ++
        some.(1, running, &{:call, __MODULE__, :progress, [&1, oneof(@lines)]}) ++
        some.(3, at.(:fetch), &{:call, __MODULE__, :checkout, [&1]}) ++
        some.(3, at.(:checkout), &{:call, __MODULE__, :finish, [&1]}) ++
        some.(3, at.(:checkout), &{:call, __MODULE__, :slow_cancel, [&1]}) ++
        some.(1, stopping, &{:call, __MODULE__, :let_go, [&1]}) ++
        some.(3, stopping, &{:call, __MODULE__, :thread_create, [&1, "t#{state.threads + 1}"]}) ++
        some.(2, running, &{:call, __MODULE__, :fail, [&1]}) ++
        some.(12, beside, &{:call, __MODULE__, :fail, [&1]}) ++
        some.(6, emptied, &{:call, __MODULE__, :delete, [&1]}) ++
        some.(3, emptied, &{:call, __MODULE__, :retry, [&1]}) ++
        if(restartable?(state), do: [{restarts, {:call, __MODULE__, :restart, []}}], else: []) ++
        some.(8, reusable, &{:call, __MODULE__, :start, ["p#{state.next}", &1]}) ++
        some.(16, held_up, &{:call, __MODULE__, :start, ["p#{state.next}", &1]}) ++
        some.(12, in_use, &{:call, __MODULE__, :start, ["p#{state.next}", &1]}) ++
        some.(5, movable, fn {id, slot} -> {:call, __MODULE__, :move, [id, slot]} end) ++
        some.(1, projects, &{:call, __MODULE__, :move, [&1, oneof(@slots)]}) ++
        some.(2, projects, &{:call, __MODULE__, :trust, [&1]}) ++
        some.(8, leaving, fn {slot, to} ->
          {:call, __MODULE__, :start_moved, ["p#{state.next}", slot, to]}
        end) ++
        some.(
          4,
          at.(:fetch) -- helpers,
          &{:call, __MODULE__, :leave_helper, [&1, frequency([{3, :folder}, {1, :elsewhere}])]}
        ) ++
        some.(
          2,
          at.(:checkout) -- helpers,
          &{:call, __MODULE__, :leave_helper, [&1, oneof([:folder, :elsewhere])]}
        ) ++
        some.(2, helpers, &{:call, __MODULE__, :end_helper, [&1]}) ++
        some.(1, writers, &{:call, __MODULE__, :helper_writes, [&1, "u#{state.files + 1}"]}) ++
        some.(2, settled, &{:call, __MODULE__, :cancel, [&1]}) ++
        some.(2, settled, &{:call, __MODULE__, :retry, [&1]}) ++
        some.(2, settled, &{:call, __MODULE__, :delete, [&1]}) ++
        some.(2, ids, &{:call, __MODULE__, :thread_create, [&1, "t#{state.threads + 1}"]})
    )
  end

  def precondition(state, {:call, _, :start, [id, _]}), do: id == "p#{state.next}"
  def precondition(state, {:call, _, :restart, []}), do: restartable?(state)

  def precondition(state, {:call, _, :start_moved, [id, slot, to]}),
    do:
      id == "p#{state.next}" and owner(state, slot) != nil and
        start_outcome(state, slot) == :ok and owner(state, to) == nil

  def precondition(state, {:call, _, :move, [id, _]}), do: Map.has_key?(state.projects, id)
  def precondition(state, {:call, _, :trust, [id]}), do: Map.has_key?(state.projects, id)
  def precondition(state, {:call, _, :user_writes, [_, name]}), do: name == "u#{state.files + 1}"

  def precondition(state, {:call, _, command, [id | _]}) when command in [:progress, :fail],
    do: phase(state, id) == :running

  def precondition(state, {:call, _, :checkout, [id]}),
    do: phase(state, id) == :running and state.clones[id].stage == :fetch

  def precondition(state, {:call, _, command, [id]}) when command in [:finish, :slow_cancel],
    do: phase(state, id) == :running and state.clones[id].stage == :checkout

  def precondition(state, {:call, _, :let_go, [id]}), do: phase(state, id) == :stopping

  def precondition(state, {:call, _, :leave_helper, [id, _]}),
    do: phase(state, id) == :running and not Map.has_key?(state.helpers, id)

  def precondition(state, {:call, _, :end_helper, [id]}), do: Map.has_key?(state.helpers, id)

  def precondition(state, {:call, _, :helper_writes, [id, name]}),
    do: match?({:folder, _}, state.helpers[id]) and name == "u#{state.files + 1}"

  # A stopping clone's cancel is under way; nothing else stops it.
  def precondition(state, {:call, _, :delete, [id]}),
    do: phase(state, id) not in [nil, :stopping, :deleted]

  def precondition(state, {:call, _, command, [id]}) when command in [:cancel, :retry],
    do: Map.has_key?(state.clones, id) and phase(state, id) != :stopping

  def precondition(state, {:call, _, :thread_create, [id, name]}),
    do: phase(state, id) not in [nil, :deleted] and name == "t#{state.threads + 1}"

  def precondition(state, {:call, _, _, [id]}), do: Map.has_key?(state.clones, id)

  def next_state(state, _result, {:call, _, :start, [id, slot]}) do
    state = %{state | next: state.next + 1}

    case start_outcome(state, slot) do
      :ok ->
        id = owner(state, slot) || id

        # What the project holds is about to change, so its trust is asked for again.
        %{
          state
          | clones: Map.put(state.clones, id, %{phase: :running, slot: slot, stage: :fetch}),
            projects: Map.put(state.projects, id, %{slot: slot, trusted: false})
        }
        |> made(slot)
        |> wrote(slot, [".git"])

      _refused ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :start_moved, [_, slot, to]}) do
    %{state | next: state.next + 1}
    |> put_in([:projects, owner(state, slot), :slot], to)
  end

  def next_state(state, _result, {:call, _, :move, [id, slot]}) do
    if owner(state, slot) in [nil, id],
      do: put_in(state.projects[id].slot, slot),
      else: state
  end

  def next_state(state, _result, {:call, _, :trust, [id]}),
    do: put_in(state.projects[id].trusted, true)

  def next_state(state, _result, {:call, _, :restart, []}) do
    clones =
      Map.new(state.clones, fn {id, clone} ->
        {id, if(clone.phase == :deleted, do: clone, else: %{clone | phase: :forgotten})}
      end)

    %{state | clones: clones}
  end

  def next_state(state, result, {:call, _, :helper_writes, [id, name]}) do
    {:folder, slot} = state.helpers[id]
    next_state(state, result, {:call, __MODULE__, :user_writes, [slot, name]})
  end

  def next_state(state, _result, {:call, _, :user_writes, [slot, name]}) do
    %{state | files: state.files + 1, user: Map.update!(state.user, slot, &[name | &1])}
    |> made(slot)
  end

  def next_state(state, _result, {:call, _, :progress, _}), do: state

  def next_state(state, _result, {:call, _, :checkout, [id]}) do
    state
    |> put_in([:clones, id, :stage], :checkout)
    |> wrote(slot(state, id), @partial)
  end

  def next_state(state, _result, {:call, _, :finish, [id]}),
    do: state |> phase(id, :done) |> wrote(slot(state, id), @checkout)

  # git empties the folder of a clone whose fetch failed, the user's files included;
  # a failed checkout it leaves as it was.
  def next_state(state, _result, {:call, _, :fail, [id]}) do
    slot = slot(state, id)
    state = phase(state, id, :failed)

    if state.clones[id].stage == :fetch,
      do: %{state | user: Map.put(state.user, slot, [])} |> wrote(slot, []),
      else: state
  end

  def next_state(state, _result, {:call, _, :slow_cancel, [id]}), do: phase(state, id, :stopping)

  def next_state(state, _result, {:call, _, :let_go, [id]}),
    do: state |> phase(id, :cancelled) |> taken_away(id)

  def next_state(state, _result, {:call, _, :leave_helper, [id, where]}),
    do: put_in(state.helpers[id], if(where == :folder, do: {where, slot(state, id)}, else: where))

  def next_state(state, _result, {:call, _, :end_helper, [id]}),
    do: %{state | helpers: Map.delete(state.helpers, id)}

  def next_state(state, _result, {:call, _, :cancel, [id]}) do
    if phase(state, id) == :running,
      do: state |> phase(id, :cancelled) |> taken_away(id),
      else: state
  end

  # A retry takes away what the failed clone left, then starts again if nothing else is
  # there; with a helper still at work in the folder it does neither.
  def next_state(state, _result, {:call, _, :retry, [id]}) do
    slot = slot(state, id)

    case retry_outcome(state, id) do
      :applied ->
        state
        |> put_in([:clones, id], %{phase: :running, slot: slot, stage: :fetch})
        |> wrote(slot, [".git"])

      :user_files ->
        wrote(state, slot, [])

      _nothing_or_helper ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :delete, [id]}) do
    kept = phase(state, id) in [:done, :forgotten]
    state = if kept, do: state, else: taken_away(state, id)
    phase(%{state | projects: Map.delete(state.projects, id)}, id, :deleted)
  end

  def next_state(state, _result, {:call, _, :thread_create, [id, _]}) do
    state = %{state | threads: state.threads + 1}

    if phase(state, id) in [:done, :forgotten],
      do: %{state | with_threads: MapSet.put(state.with_threads, id)},
      else: state
  end

  def postcondition(state, call, {result, listing}) do
    after_call = next_state(state, result, call)
    listing == expected_listing(after_call) and answer?(state, call, result)
  end

  defp answer?(state, {:call, _, :start, [id, slot]}, result) do
    case start_outcome(state, slot) do
      :ok -> result == {:held, owner(state, slot) || id, 1}
      {:helper, helper} -> result == {:helper, helper}
      {:in_use, owner} -> result == {:in_use, owner}
      :claimed -> result == {:error, "A clone into this destination is already in progress."}
      :not_empty -> result == {:error, "Destination path already exists and is not empty."}
    end
  end

  defp answer?(state, {:call, _, :start_moved, [_, slot, _]}, result) do
    moved = "Project #{owner(state, slot)} has just moved to another folder."
    match?({:error, error} when is_binary(error), result) and elem(result, 1) =~ moved
  end

  defp answer?(state, {:call, _, :move, [id, slot]}, result) do
    if owner(state, slot) in [nil, id], do: result == :ok, else: match?({:error, _}, result)
  end

  defp answer?(_state, {:call, _, :trust, _}, result), do: result == :ok
  defp answer?(_state, {:call, _, :restart, _}, result), do: result == []
  defp answer?(_state, {:call, _, :user_writes, _}, result), do: result == :ok

  # git's own lines from before it got to its gate may still be on their way.
  defp answer?(_state, {:call, _, :progress, _}, result),
    do: match?({"running", stage} when stage in ~w(counting receiving resolving checkout), result)

  defp answer?(_state, {:call, _, :checkout, _}, result), do: result == :held
  defp answer?(_state, {:call, _, :finish, _}, result), do: result == "done"

  defp answer?(_state, {:call, _, :fail, _}, result),
    do: match?({"failed", error} when is_binary(error), result) and elem(result, 1) =~ "denied"

  defp answer?(_state, {:call, _, :slow_cancel, _}, result), do: result == :stopping

  defp answer?(_state, {:call, _, :let_go, _}, result),
    do: result == {true, {:ok, %{"applied" => true}}}

  defp answer?(_state, {:call, _, command, _}, result)
       when command in [:leave_helper, :end_helper, :helper_writes],
       do: result == :ok

  defp answer?(state, {:call, _, :cancel, [id]}, result),
    do: result == {:ok, %{"applied" => phase(state, id) == :running}}

  defp answer?(state, {:call, _, :retry, [id]}, result) do
    case retry_outcome(state, id) do
      :applied ->
        result == :held

      :user_files ->
        result == {:error, "Destination path contains files that are not from the clone."}

      {:helper, helper} ->
        result == {:helper, helper}

      :nothing ->
        result == {:ok, %{"applied" => false}}
    end
  end

  defp answer?(_state, {:call, _, :delete, _}, result), do: result == :gone

  defp answer?(state, {:call, _, :thread_create, [id, _]}, result) do
    case phase(state, id) do
      p when p in [:running, :stopping] ->
        result == {:error, "The repository is still being cloned."}

      p when p in [:failed, :cancelled] ->
        result == {:error, "The repository was not cloned. Retry the clone first."}

      p when p in [:done, :forgotten] ->
        match?({:ok, _}, result)
    end
  end

  defp start_outcome(state, slot) do
    cond do
      Enum.any?(state.clones, fn {_, c} ->
        c.slot == slot and c.phase in [:running, :stopping, :failed, :cancelled]
      end) ->
        :claimed

      state.user[slot] != [] or state.wrote[slot] != [] ->
        :not_empty

      helper = at_work(state, slot) ->
        helper

      owner = owner(state, slot) ->
        if MapSet.member?(state.with_threads, owner) or
             phase(state, owner) in [:running, :stopping, :failed, :cancelled],
           do: {:in_use, owner},
           else: :ok

      true ->
        :ok
    end
  end

  # The project whose folder it is.
  defp owner(state, slot) do
    Enum.find_value(state.projects, fn {id, project} -> if project.slot == slot, do: id end)
  end

  defp restartable?(state),
    do:
      state.clones != %{} and
        not Enum.any?(state.clones, fn {_, clone} -> clone.phase == :stopping end)

  defp retry_outcome(state, id) do
    helper = at_work(state, slot(state, id))

    cond do
      phase(state, id) not in [:failed, :cancelled] -> :nothing
      helper -> helper
      state.user[slot(state, id)] != [] -> :user_files
      true -> :applied
    end
  end

  # What each folder holds: the user's files and what of the clone's is left.
  # `nil` for a folder never made.
  defp expected_listing(state) do
    folders =
      Map.new(@slots, fn slot ->
        if MapSet.member?(state.made, slot),
          do: {slot, Enum.sort(state.user[slot] ++ state.wrote[slot])},
          else: {slot, nil}
      end)

    unfinished =
      for {id, %{phase: phase}} <- state.clones,
          phase in [:running, :stopping, :failed, :cancelled],
          into: %{},
          do: {id, if(phase == :stopping, do: "running", else: "#{phase}")}

    Map.merge(folders, %{
      outside: "not a clone's",
      made_drive: false,
      projects: Map.new(state.projects, fn {id, p} -> {id, {p.slot, p.trusted}} end),
      unfinished: unfinished
    })
  end

  defp phase(state, id), do: state.clones[id][:phase]
  defp phase(state, id, phase), do: put_in(state.clones[id].phase, phase)
  defp slot(state, id), do: state.clones[id].slot

  # `{:helper, id}` of the clone whose helper is at work in the folder, also once that
  # clone is forgotten or deleted. No git is started beside one, so there is one at most.
  defp at_work(state, slot) do
    Enum.find_value(state.helpers, fn {id, where} ->
      if where == {:folder, slot}, do: {:helper, id}
    end)
  end

  # What git wrote goes, unless a helper it left may still write there.
  defp taken_away(state, id) do
    slot = slot(state, id)
    if at_work(state, slot), do: state, else: wrote(state, slot, [])
  end

  defp made(state, slot), do: %{state | made: MapSet.put(state.made, slot)}
  defp wrote(state, slot, names), do: %{state | wrote: Map.put(state.wrote, slot, names)}

  # --- commands -------------------------------------------------------------------

  def start(id, slot) do
    drain()

    result =
      case start_clone(id, slot) do
        # The gate goes by the address, which names the id that was asked for.
        {:ok, %{"projectId" => project}} ->
          Process.put({:token, project}, id)
          {held(project), project, projects(slot)}

        {:error, %{"_tag" => "WorkspaceInUse", "projectId" => owner}} ->
          {:in_use, owner}

        {:error, error} = refused ->
          named_helper(error) || refused
      end

    {result, listing()}
  end

  # A clone into the folder of a project that moves to `to` once the clone was decided:
  # held, the project's stream gets the move and then what the clone asks of it.
  def start_moved(id, slot, to) do
    drain()

    [owner] =
      for %{"workspaceRoot" => root} = p <- HalC2.Projects.stored(),
          root == folder(slot),
          do: p["id"]

    clones = Process.whereis(ProjectClones)
    stream = HalC2.Streams.ensure(owner)
    :ok = :sys.suspend(stream)
    1 = :erlang.trace(stream, true, [:receive])
    move = beside(fn -> move_project(owner, to) end)

    receive do
      {:trace, ^stream, :receive, {:"$gen_call", _, _}} -> :ok
    after
      20_000 -> raise "the move never reached the project"
    end

    clone = beside(fn -> start_clone(id, slot) end)

    # Or it was refused without asking.
    receive do
      {:trace, ^stream, :receive, {:"$gen_call", {^clones, _}, _}} -> :ok
      {:DOWN, ref, _, _, _} when ref == clone.ref -> :ok
    after
      20_000 -> raise "the clone neither asked the project nor was refused"
    end

    :erlang.trace(stream, false, [:receive])
    :ok = :sys.resume(stream)
    {:ok, _} = Task.await(move)
    {Task.await(clone, 20_000), listing()}
  end

  # `fun` in a task that knows the folders, the port and the repository as this process does.
  defp beside(fun) do
    known = for key <- [:root, :port, :bare], do: {key, Process.get(key)}

    Task.async(fn ->
      for {key, value} <- known, do: Process.put(key, value)
      fun.()
    end)
  end

  def move(id, slot) do
    result = with {:ok, _} <- move_project(id, slot), do: :ok
    {result, listing()}
  end

  def trust(id) do
    {:ok, _} =
      HalC2.Projects.mutate(%{"type" => "project.update", "projectId" => id, "trusted" => true})

    {:ok, listing()}
  end

  # The MC restarts; what it still knows of its clones. A running git goes with it, which
  # its gate's connection closing says.
  def restart do
    :ok = HalC2.Prop.restart_service(ProjectClones)

    for {{:gate, id}, gate} <- Process.get() do
      {:error, :closed} = :gen_tcp.recv(gate, 0, 5_000)
      drop_gate(id)
    end

    {:ok, clones} = ProjectClones.subscribe(self())
    {clones, listing()}
  end

  def user_writes(slot, name) do
    # Not `mkdir_p!`, which tries to make the drive too.
    File.mkdir(folder(slot))
    File.write!(Path.join(folder(slot), name), "the user's")
    {:ok, listing()}
  end

  def progress(id, {line, _stage}) do
    send(ProjectClones, {:clone_progress, id, ProjectClones.progress(line)})
    snapshot = :sys.get_state(ProjectClones).clones[id]
    {{snapshot["phase"], snapshot["stage"]}, listing()}
  end

  # Lets the fetch go on until git holds at the checkout of the last file, which is
  # named after the clone's folder.
  def checkout(id) do
    drain()
    CloneGate.release(Process.delete({:gate, id}), "ok")
    slot = Path.basename(:sys.get_state(ProjectClones).clones[id]["destinationPath"])
    Process.put({:gate, id}, CloneGate.await(slot))
    {:held, listing()}
  end

  def finish(id) do
    drain()
    CloneGate.release(Process.delete({:gate, id}), "ok")
    {await(id, &(&1["phase"] in ["done", "failed"]))["phase"], listing()}
  end

  def fail(id) do
    drain()
    CloneGate.release(Process.delete({:gate, id}), "access denied")
    snapshot = await(id, &(&1["phase"] in ["done", "failed"]))
    {{snapshot["phase"], snapshot["error"]}, listing()}
  end

  # Cancels a clone whose git is reported late and leaves a helper behind: the cancel
  # waits, in a task, for that report; this returns once git itself is gone.
  def slow_cancel(id) do
    gate = Process.get({:gate, id})
    {git, _group} = :sys.get_state(ProjectClones).runs[id].git
    :ok = :sys.suspend(git.pid)
    Process.put({:git, id}, git.pid)
    CloneGate.hold(gate)
    Process.put({:cancel, id}, Task.async(fn -> ProjectClones.cancel(%{"projectId" => id}) end))
    CloneGate.await_gone(gate)
    {:stopping, listing()}
  end

  # The helper ends and git is reported; the cancel can finish.
  # The cancel was still waiting for the report.
  def let_go(id) do
    waiting = :sys.get_state(ProjectClones).runs[id].waiters != []
    CloneGate.let_go(Process.delete({:gate, id}))
    :ok = :sys.resume(Process.delete({:git, id}))
    {{waiting, Task.await(Process.delete({:cancel, id}), 20_000)}, listing()}
  end

  def leave_helper(id, where) do
    slot = :sys.get_state(ProjectClones).clones[id]["destinationPath"]
    dir = if where == :folder, do: slot, else: Process.get(:root)
    Process.put({:helper, id}, CloneGate.leave_helper(Process.get({:gate, id}), dir))
    {:ok, listing()}
  end

  def end_helper(id) do
    stop_helper(id)
    {:ok, listing()}
  end

  def helper_writes(id, name) do
    {:ok, dir} = File.read_link("/proc/#{Process.get({:helper, id}).pid}/cwd")
    {CloneGate.order(Process.get({:helper, id}), "write #{Path.join(dir, name)}"), listing()}
  end

  def cancel(id) do
    result = ProjectClones.cancel(%{"projectId" => id})
    drop_gate(id)
    {result, listing()}
  end

  def retry(id) do
    result =
      case ProjectClones.retry(%{"projectId" => id}) do
        {:ok, %{"applied" => true}} -> held(id)
        {:error, error} = refused -> named_helper(error) || refused
        other -> other
      end

    {result, listing()}
  end

  def delete(id) do
    {:ok, _} =
      HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id, "force" => true})

    drop_gate(id)
    reported = Enum.any?(:sys.get_state(ProjectClones).clones, fn {other, _} -> other == id end)
    {if(reported, do: :still_reported, else: :gone), listing()}
  end

  def thread_create(id, thread) do
    result =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "commandId" => "cmd-#{thread}",
        "threadId" => "#{id}-#{thread}",
        "projectId" => id,
        "title" => thread
      })

    # What tells a project's threads follows the thread's stream a little later.
    with {:ok, _} <- result, do: HalC2.Streams.flush_shell("#{id}-#{thread}")
    {result, listing()}
  end

  # --- helpers --------------------------------------------------------------------

  defp folder(slot), do: Path.join(Process.get(:root), slot)

  defp start_clone(id, slot) do
    ProjectClones.start(%{
      "projectId" => id,
      "title" => slot,
      "remoteUrl" => CloneGate.transport_url(Process.get(:port), id, Process.get(:bare)),
      "destinationPath" => folder(slot)
    })
  end

  defp move_project(id, slot) do
    HalC2.Projects.mutate(%{
      "type" => "project.update",
      "projectId" => id,
      "workspaceRoot" => folder(slot)
    })
  end

  defp listing do
    folders =
      Map.new(@slots, fn slot ->
        case File.ls(folder(slot)) do
          {:ok, names} -> {slot, Enum.sort(names)}
          {:error, :enoent} -> {slot, nil}
        end
      end)

    # An answer can come before the table follows, within one step of the server.
    :sys.get_state(ProjectClones)

    Map.merge(folders, %{
      outside: File.read!(Path.join(Process.get(:root), "outside.txt")),
      made_drive: made_drive?(),
      projects:
        Map.new(HalC2.Projects.stored(), fn project ->
          {project["id"], {Path.basename(project["workspaceRoot"]), project["trusted"]}}
        end),
      unfinished:
        for(
          {id, phase} <- :ets.tab2list(ProjectClones),
          phase != "done",
          into: %{},
          do: {id, phase}
        )
    })
  end

  # Tells this process of each call that would make the folder `root`.
  defp trace_making(root) do
    trace = :trace.session_create(__MODULE__, self(), [])
    1 = :trace.function(trace, {:file, :make_dir, 1}, [{[root], [], []}], [:global])
    :trace.process(trace, :all, true, [:call])
    Process.put(:trace, trace)
    trace
  end

  # Whether anything tried to make the drive since this was last asked.
  defp made_drive? do
    ref = :trace.delivered(Process.get(:trace), :all)

    receive do
      {:trace_delivered, _, ^ref} -> :ok
    after
      5_000 -> raise "the trace was not delivered"
    end

    received_making?(false)
  end

  defp received_making?(made) do
    receive do
      {:trace, _, :call, {:file, :make_dir, _}} -> received_making?(true)
    after
      0 -> made
    end
  end

  # How many projects the folder has.
  defp projects(slot),
    do: Enum.count(HalC2.Projects.stored(), &(&1["workspaceRoot"] == folder(slot)))

  # git has made the clone's `.git` and waits at its gate.
  defp held(id) do
    Process.put({:gate, id}, CloneGate.await(Process.get({:token, id})))
    :held
  end

  defp stop_helper(id), do: CloneGate.end_helper(Process.delete({:helper, id}))

  # `{:helper, id}` of the helper an error says is still at work.
  defp named_helper(error) do
    Enum.find_value(Process.get(), fn
      {{:helper, id}, %{pid: pid}} ->
        if error =~ "still be writing to this folder (process #{pid})", do: {:helper, id}

      _ ->
        nil
    end)
  end

  # A gate git no longer waits on; closing it lets the gate process end.
  defp drop_gate(id) do
    case Process.delete({:gate, id}) do
      nil -> :ok
      socket -> :gen_tcp.close(socket)
    end
  end

  # Forgets the changes so far, so `await/2` sees only those that come after.
  defp drain do
    receive do
      {:hal_c2_project_clones, _mc, _snapshots} -> drain()
    after
      0 -> :ok
    end
  end

  # The clone's snapshot once a change satisfies `fun`, from the changes this case
  # subscribed to, in order.
  defp await(id, fun) do
    receive do
      {:hal_c2_project_clones, _mc, snapshots} ->
        snapshot = Enum.find(snapshots, &(&1["projectId"] == id))
        if snapshot && fun.(snapshot), do: snapshot, else: await(id, fun)
    after
      15_000 -> raise "clone #{id} never got there"
    end
  end
end

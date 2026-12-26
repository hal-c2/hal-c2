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

  A clone can also be of a repository looked up on a host whose SSH key check the property
  answers (`start_hosted/3`, `refuse/2`). A refused key has it tried once more over HTTPS,
  at the address the host gave, unless SSH was asked for, and a retry starts from SSH
  again. Only a running clone is ever stalled, and only once the time it was given since
  git last spoke is over: a timer that git, a second try, a retry or an end overtook does
  nothing (`stall/1`, `overtaken_stall/2`, `late_stall/1`).

  The MC can be upgraded in place from the version before clones could be stalled
  (`HalC2.Test.CloneUpgrade`), often before anything else: every clone goes on, ended ones
  can be retried, and each is shown and timed as if this version had started it. That
  version never tried HTTPS, so there is no upgrade while a clone may, and a clone that
  ended before one stays on SSH when it is retried.

  The folder the clones' folders are in stands in for a Windows drive, which refuses to be
  made even though it is there: the MC never tries to make it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProjectClones
  alias HalC2.Test.{CloneGate, CloneUpgrade}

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
  # The phases of the clones the server goes on with after an upgrade in place.
  @kept [:running, :stopping, :failed, :cancelled]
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
            bare = CloneGate.repo(Path.join(home, "repos"), @files)
            Process.put(:bare, bare)
            over_https = hosted(home, port, bare)
            Application.put_env(:hal_c2, :clone_stall_after, :timer.hours(1))

            unset =
              CloneGate.git_config(%{
                "core.sshCommand" => Path.join(home, "host/ssh"),
                "ssh.variant" => "ssh",
                "url.#{over_https}.insteadOf" => "https://git.example/",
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

            for key <- [:glab_command, :gh_command, :clone_stall_after],
                do: Application.delete_env(:hal_c2, key)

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
  # :forgotten | :deleted, slot, stage: :fetch | :checkout, asked, via}, the gate a running
  # clone is held at; `asked` is nil for one of a pasted address, else the protocol the
  # user asked of a host's repository (:auto, :ssh), and `via` the one git now uses; a
  # stopping one is being cancelled, its git killed but not reported yet, and a forgotten
  # one is a project whose clone the MC restarted since.
  # projects: id => %{slot, trusted}, the folder each project not deleted has now, which
  # can be another than its clone's; with_threads: the ids of those that have threads.
  # helpers: id => {:folder, slot} | :elsewhere, where a helper that project's git left
  # still works.
  # made: the folders that exist; user: slot => the user's and helpers' files in it;
  # wrote: slot => what of the clone's is in it.
  # upgraded: whether the MC was upgraded in place yet.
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
      threads: 0,
      upgraded: false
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
    # Steered to runs that go on from what the version before kept.
    upgrades = if state.upgraded, do: 1, else: 25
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

    over_ssh = for id <- at.(:fetch), state.clones[id].via == :ssh, do: id

    # Steered to a clone that failed over HTTPS and starts over from SSH.
    over_https = for id <- at.(:fetch), state.clones[id].via == :https, do: id

    both_failed =
      for {id, %{via: :https}} <- state.clones, retry_outcome(state, id) == :applied, do: id

    always = [
      {2, {:call, __MODULE__, :start, ["p#{state.next}", oneof(@slots)]}},
      {3, {:call, __MODULE__, :start_hosted, ["p#{state.next}", oneof(@slots), asked()]}},
      {1, {:call, __MODULE__, :user_writes, [oneof(@slots), "u#{state.files + 1}"]}}
    ]

    some = fn weight, list, call ->
      if list == [], do: [], else: [{weight, oneof(Enum.map(list, call))}]
    end

    frequency(
      always ++
        some.(1, running, &{:call, __MODULE__, :progress, [&1, oneof(@lines)]}) ++
        some.(1, running, &{:call, __MODULE__, :stall, [&1]}) ++
        some.(1, running, &{:call, __MODULE__, :overtaken_stall, [&1, oneof(@lines)]}) ++
        some.(1, settled -- running, &{:call, __MODULE__, :late_stall, [&1]}) ++
        some.(8, over_ssh, &{:call, __MODULE__, :refuse, [&1, oneof([:whole, :in_pieces])]}) ++
        some.(8, over_https, &{:call, __MODULE__, :fail, [&1]}) ++
        some.(12, both_failed, &{:call, __MODULE__, :retry, [&1]}) ++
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
        if(upgradable?(state), do: [{upgrades, {:call, __MODULE__, :upgrade, []}}], else: []) ++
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

  # The user mostly leaves the protocol to the MC, which can then change it.
  defp asked, do: frequency([{3, :auto}, {1, :ssh}])

  def precondition(state, {:call, _, :start, [id, _]}), do: id == "p#{state.next}"
  def precondition(state, {:call, _, :start_hosted, [id, _, _]}), do: id == "p#{state.next}"

  def precondition(state, {:call, _, :refuse, [id, _]}),
    do:
      phase(state, id) == :running and state.clones[id].stage == :fetch and
        state.clones[id].via == :ssh

  def precondition(state, {:call, _, :late_stall, [id]}),
    do: phase(state, id) not in [nil, :running, :stopping]

  def precondition(state, {:call, _, :restart, []}), do: restartable?(state)

  def precondition(state, {:call, _, :upgrade, []}), do: upgradable?(state)

  def precondition(state, {:call, _, :start_moved, [id, slot, to]}),
    do:
      id == "p#{state.next}" and owner(state, slot) != nil and
        start_outcome(state, slot) == :ok and owner(state, to) == nil

  def precondition(state, {:call, _, :move, [id, _]}), do: Map.has_key?(state.projects, id)
  def precondition(state, {:call, _, :trust, [id]}), do: Map.has_key?(state.projects, id)
  def precondition(state, {:call, _, :user_writes, [_, name]}), do: name == "u#{state.files + 1}"

  def precondition(state, {:call, _, command, [id | _]})
      when command in [:progress, :fail, :stall, :overtaken_stall],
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

  def next_state(state, result, {:call, _, :start, [id, slot]}),
    do: next_state(state, result, {:call, __MODULE__, :start_hosted, [id, slot, nil]})

  def next_state(state, _result, {:call, _, :start_hosted, [id, slot, asked]}) do
    state = %{state | next: state.next + 1}

    case start_outcome(state, slot) do
      :ok ->
        id = owner(state, slot) || id

        # What the project holds is about to change, so its trust is asked for again.
        %{
          state
          | clones: Map.put(state.clones, id, clone(slot, asked)),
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

  def next_state(state, _result, {:call, _, :upgrade, []}) do
    clones =
      Map.new(state.clones, fn {id, clone} ->
        {id, if(clone.asked == :auto, do: %{clone | asked: :ssh}, else: clone)}
      end)

    %{state | clones: clones, upgraded: true}
  end

  def next_state(state, result, {:call, _, :helper_writes, [id, name]}) do
    {:folder, slot} = state.helpers[id]
    next_state(state, result, {:call, __MODULE__, :user_writes, [slot, name]})
  end

  def next_state(state, _result, {:call, _, :user_writes, [slot, name]}) do
    %{state | files: state.files + 1, user: Map.update!(state.user, slot, &[name | &1])}
    |> made(slot)
  end

  def next_state(state, _result, {:call, _, command, _})
      when command in [:progress, :stall, :overtaken_stall, :late_stall],
      do: state

  # git empties the folder as for any fetch that failed, then is started again over HTTPS.
  # With a helper still at work in the folder it is not.
  def next_state(state, result, {:call, _, :refuse, [id, _]}) do
    slot = slot(state, id)
    failed = next_state(state, result, {:call, __MODULE__, :fail, [id]})

    if again?(state, id),
      do:
        failed
        |> phase(id, :running)
        |> put_in([:clones, id, :via], :https)
        |> wrote(slot, [".git"]),
      else: failed
  end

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
        |> put_in([:clones, id], clone(slot, state.clones[id].asked))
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

  defp answer?(state, {:call, _, :start_hosted, [id, slot, _]}, result),
    do: answer?(state, {:call, __MODULE__, :start, [id, slot]}, result)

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
  # Every clone is shown whole; the server is the one it was.
  defp answer?(state, {:call, _, :upgrade, _}, result) do
    known = for {id, %{phase: phase}} <- state.clones, phase in @kept, into: %{}, do: {id, false}
    result == {:ok, known}
  end

  defp answer?(_state, {:call, _, :user_writes, _}, result), do: result == :ok

  defp answer?(_state, {:call, _, :stall, _}, result), do: result == true

  defp answer?(_state, {:call, _, command, _}, result)
       when command in [:overtaken_stall, :late_stall],
       do: result == false

  # What was said names the second try only when there was one.
  defp answer?(state, {:call, _, :refuse, [id, _]}, result) do
    clone = state.clones[id]

    cond do
      again?(state, id) ->
        result == {:held, "https://git.example/#{Process.get({:name, id})}", false}

      match?({"failed", _}, result) ->
        {_, error} = result
        error =~ "(publickey)" and error =~ "HTTPS" == (clone.asked == :auto)

      true ->
        false
    end
  end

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

  defp clone(slot, asked),
    do: %{phase: :running, slot: slot, stage: :fetch, asked: asked, via: asked && :ssh}

  # Whether a clone whose key is refused now is tried over HTTPS.
  defp again?(state, id),
    do: state.clones[id].asked == :auto and at_work(state, slot(state, id)) == nil

  # The project whose folder it is.
  defp owner(state, slot) do
    Enum.find_value(state.projects, fn {id, project} -> if project.slot == slot, do: id end)
  end

  defp restartable?(state),
    do:
      state.clones != %{} and
        not Enum.any?(state.clones, fn {_, clone} -> clone.phase == :stopping end)

  # The version before had no clone that is, or may yet be, over HTTPS.
  defp upgradable?(state),
    do:
      Enum.any?(state.clones, fn {_, clone} -> clone.phase in @kept end) and
        not Enum.any?(state.clones, fn {_, clone} ->
          clone.via == :https or
            (clone.asked == :auto and clone.phase in [:running, :stopping])
        end)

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
      unfinished: unfinished,
      waiting: [],
      timed: for({id, %{phase: :running}} <- state.clones, do: id) |> Enum.sort()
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

  def start(id, slot), do: start(id, slot, "", &start_clone/2)

  # Of the repository `id` of the host, found with a stand-in `glab`; `gh` says the user
  # prefers SSH.
  def start_hosted(id, slot, asked) do
    protocol = if asked == :ssh, do: %{"protocol" => "ssh"}, else: %{}

    start(id, slot, "ssh-", fn id, slot ->
      ProjectClones.start(
        Map.merge(protocol, %{
          "projectId" => id,
          "title" => slot,
          "provider" => "gitlab",
          "repository" => id,
          "destinationPath" => folder(slot)
        })
      )
    end)
  end

  defp start(id, slot, via, clone) do
    drain()

    result =
      case clone.(id, slot) do
        # The gate goes by the address, which names the id that was asked for.
        {:ok, %{"projectId" => project}} ->
          Process.put({:token, project}, via <> id)
          Process.put({:name, project}, id)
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

  # The upgrade, whether the server outlived it, and which clones it then says are stalled.
  def upgrade do
    server = Process.whereis(ProjectClones)
    upgraded = CloneUpgrade.run()
    {:ok, clones} = ProjectClones.subscribe(self())
    # A done one goes by itself after a while.
    clones = Enum.reject(clones, &(&1["phase"] == "done" and &1["stalled"] == false))
    stalled = Map.new(clones, &{&1["projectId"], &1["stalled"]})

    {{if(Process.whereis(ProjectClones) == server, do: upgraded, else: :died), stalled},
     listing()}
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

  # The host refuses the key: git waits at the gate of the HTTPS address next, which the
  # clients see, or the clone failed. The timer of the first try is one git overtook.
  # ssh's words can come in pieces: the first was read once the clone is stalled no more.
  def refuse(id, words) do
    drain()
    gate = Process.delete({:gate, id})

    if words == :in_pieces do
      stall(id)
      CloneGate.say(gate, "git@git.example: Permission den")
      await(id, &(&1["stalled"] == false))
      timer = timer(id)
      CloneGate.say(gate, "ied (publickey).")
      CloneGate.release(gate, "no")
      over_https(id, timer)
    else
      timer = timer(id)
      CloneGate.release(gate, "git@git.example: Permission denied (publickey).")
      over_https(id, timer)
    end
  end

  defp over_https(id, timer) do
    https = "https-" <> Process.get({:name, id})

    {refused(id, https, timer), listing()}
  end

  defp refused(id, https, timer) do
    receive do
      {:clone_gate, ^https, gate} ->
        Process.put({:gate, id}, gate)
        {:held, :sys.get_state(ProjectClones).clones[id]["remoteUrl"], time_out(id, timer)}

      {:hal_c2_project_clones, _mc, snapshots} ->
        case Enum.find(snapshots, &(&1["projectId"] == id)) do
          %{"phase" => "failed", "error" => error} -> {"failed", error}
          _ -> refused(id, https, timer)
        end
    after
      15_000 -> raise "the refused clone #{id} neither went on nor failed"
    end
  end

  # The clone's time is over. A line git wrote before it got to its gate can still give it
  # more, which is over then.
  def stall(id) do
    if time_out(id, timer(id)), do: {true, listing()}, else: stall(id)
  end

  # Its time was over just as git spoke.
  def overtaken_stall(id, {line, _stage}) do
    timer = timer(id)
    send(ProjectClones, {:clone_progress, id, ProjectClones.progress(line)})
    {time_out(id, timer), listing()}
  end

  # The time of a clone that is over, or was forgotten since, runs out.
  def late_stall(id), do: {time_out(id, Process.get({:timer, id})), listing()}

  # Whether the clone is stalled once `timer` has run out.
  defp time_out(id, timer) do
    send(ProjectClones, {:timeout, timer, {:stalled, id}})
    clone = :sys.get_state(ProjectClones).clones[id]
    clone != nil and clone["stalled"]
  end

  defp timer(id) do
    timer = :sys.get_state(ProjectClones).runs[id].stall
    Process.put({:timer, id}, timer)
    timer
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

  # The commands of a host whose clones wait at the gates `ssh-<name>` and `https-<name>`,
  # and what stands for its HTTPS address.
  defp hosted(home, port, bare) do
    dir = Path.join(home, "host")
    File.mkdir_p!(dir)
    gate = "exec python3 '#{Path.expand("../../test/support/clone_gate.py", __DIR__)}' #{port}"

    scripts = %{
      # The last argument is `git-upload-pack '<name>.git'`.
      "ssh" => """
      for said; do :; done
      name=${said#*\\'}; name=${name%.git*}
      #{gate} "ssh-$name" git-upload-pack '#{bare}'
      """,
      "https" => ~s(#{gate} "https-$2" "$1" '#{bare}'),
      "glab" => """
      printf '{"path_with_namespace":"%s","web_url":"https://git.example/%s",' "$3" "$3"
      printf '"ssh_url_to_repo":"git@git.example:%s.git"}' "$3"
      """,
      "gh" => "echo ssh"
    }

    for {name, body} <- scripts do
      File.write!(Path.join(dir, name), "#!/bin/sh\n" <> body <> "\n")
      File.chmod!(Path.join(dir, name), 0o755)
    end

    Application.put_env(:hal_c2, :glab_command, Path.join(dir, "glab"))
    Application.put_env(:hal_c2, :gh_command, Path.join(dir, "gh"))
    "ext::#{Path.join(dir, "https")} %S "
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
    server = :sys.get_state(ProjectClones)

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
        ),
      # Clones said to be stalled that nothing is waited for, and those timed.
      waiting:
        for(
          {id, %{"stalled" => true, "phase" => phase}} <- server.clones,
          phase != "running",
          do: id
        ),
      timed:
        for({id, %{stall: timer, waiters: []}} <- server.runs, timer != nil, do: id)
        |> Enum.sort()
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
    timer(id)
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

defmodule HalC2.CheckpointPropTest do
  @moduledoc """
  The round-trip law of `HalC2.Checkpoint`: a workspace restored to a captured
  checkpoint holds exactly the files that were there when it was captured, and
  capturing or restoring, even one stopped part way, leaves the user's own staging
  area as it was and no private index behind; one an MC killed outright left is
  removed, and never one whose owner may live. And of a turn's diff: it holds the
  agent's own changes, all of them, and not what git brought in. And of what a checkpoint
  leaves out (build caches, very large untracked files): no restore changes it. Each case
  runs in a real git repository of its own, so the cases stay few.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Checkpoint
  alias HalC2.Checkpoint.IndexFiles

  @paths ["a.txt", "b.txt", "src/c.txt", "src/d.txt", "docs/e.md"]
  # The paths a cone sparse checkout of `src` keeps.
  @kept (@paths -- ["docs/e.md"]) ++ ["README.md"]
  @readme {"README.md", "readme\n"}
  # Where a repository is in the way of one of the paths: at it, or deeper.
  @nests ["a.txt", "src/c.txt", "docs/e.md", "b.txt/in/own", "src/d.txt/own"]
  # Where a bare repository keeps its own: files and folders it has, and some it may get.
  @parts ["HEAD", "HEAD/x", "config", "packed-refs", "objects", "objects/info", "objects/x"] ++
           ["refs", "refs/heads", "refs/heads/main", "refs/heads/main/x", "hooks", "logs"]
  @odd "hal-c2-no-index"

  # A cache's tag, files in the cache and beside it, and one that can grow large.
  @cache "out"
  @tag_file "out/CACHEDIR.TAG"
  @beside ["big.bin", "out/app.o", "out/deep/x.o", "notes.txt"]
  @signature "Signature: 8a477f597d28d172789f06886806bc55\n"

  # Every case is a few git processes (a fraction of a second, more on a busy machine),
  # so 500 cases outlast ExUnit's minute: each property gets up to 2 s a case.
  @case_ms 2_000

  # Each git run leaves a file in the MC's state directory. Unset, the home is the
  # developer's own.
  setup do
    previous = Application.fetch_env(:hal_c2, :home)
    home = scratch_dir()
    Application.put_env(:hal_c2, :home, home)

    on_exit(fn ->
      case previous do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end

      File.rm_rf!(home)
    end)
  end

  # The two snapshots are drawn as a list: PropCheck prints a 2-tuple counterexample
  # as a parallel state machine's `{sequential, parallel}` commands, and crashes.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "restoring a checkpoint puts back the workspace it captured",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second] <- [snapshot(), snapshot()] do
      round_trip(first, second)
    end
  end

  # hal-c2#623. Files grow large and shrink again, and a folder becomes a cache and stops
  # being one, between the checkpoint and the restore; some of them are tracked.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms * 2)
  property "a restore changes nothing its checkpoint left out or the next would, and can be undone",
    numtests: HalC2.Prop.numtests(25) do
    forall [tracked, first, now] <- [some_beside(), beside(), beside()] do
      left_out_round_trip(tracked, first, now)
    end
  end

  # The same law for a workspace that is a folder inside a repository: the
  # folder itself stays (even restored empty) and files outside it are left
  # as they were.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "restoring a checkpoint in a subfolder keeps the folder and the rest of the repository",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second] <- [sub_snapshot(), sub_snapshot()] do
      sub_round_trip(first, second)
    end
  end

  # The same law with a repository of the user's own in the workspace, put there after the
  # first checkpoint: `git clean` skips it on every pass, so it must neither fail the
  # restore as left behind nor be removed by it. Where the first checkpoint has a file (or
  # a link) at its path or at a folder above it, git would remove it to write that: the
  # restore is refused then and changes nothing. One to a checkpoint taken with the
  # repository there never is, as a failed rewind puts back the user's files so, whatever
  # HEAD and the index have at its path.
  #
  # A bare repository is plain files to git, so a clean would take it too: one new since the
  # first checkpoint, one that a `.gitignore` of the second hides until that is gone (with
  # one of its files tracked since: its HEAD, a ref, the commit), and what was committed
  # since in one the first has. One that only the first has makes way again when the second
  # is put back over it, but not once a commit was made in it, nor one made where the first
  # has a submodule. No file of the workspace's own changes that, an index of git's (`odd`)
  # least of all.
  #
  # Nor may the first checkpoint have a file or a link where a bare repository new since
  # keeps its own data (`{:bare_part, name}`), nor a repository of its own there
  # (`:bare_other`): git would write over that and leave the rest.
  # A folder that only has the names of a repository's in it (`{:alike, how}`) is the user's
  # like any other: it goes, and comes back.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "restoring a checkpoint never removes a repository inside the workspace",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second, nest, kind, linked, committed, odd] <-
             [
               snapshot(),
               snapshot(),
               oneof(["vendor/lib", oneof(@nests)]),
               frequency([
                 {12,
                  oneof(
                    [:born, :unborn, :ignored, :bare, :bare_hidden, :bare_since] ++
                      [:bare_first, :bare_again, :bare_linked] ++
                      [:bare_head, :bare_ref, :bare_object]
                  )},
                 {4, {:bare_part, oneof(@parts)}},
                 {1, :bare_other},
                 {2, {:alike, oneof([:files, :text, :folder])}}
               ]),
               boolean(),
               boolean(),
               oneof([:none, :garbage, :index])
             ] do
      nested_round_trip(first, second, nest, kind, linked, committed, odd)
    end
  end

  # The same law with the MC's own directories in the workspace (hal-c2#3163), in the
  # repository's last commit or not, in a folder of their own or in one the user's
  # files share: no checkpoint takes in what they hold, and no restore touches it. In a
  # submodule (`vendor/lib`) or an untracked repository (`vendor/own`) of the workspace
  # they are the inner repository's to leave out, and must not stop the outer one's.
  # Another MC's directory, which the marker in it tells, is left alone the same way,
  # except where git tracks files of the folder, with the marker or with the marker put
  # there since: anyone can put one in a project, so there it hides nothing, and a
  # checkpoint takes in and puts back what the folder holds.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "restoring a checkpoint leaves the MC's own directories in the workspace alone",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second, owner, home, tracked, states] <-
             [
               snapshot(),
               snapshot(),
               oneof([:this_mc, :another_mc]),
               frequency([
                 {5, oneof(["mc", "src/mc", "docs/deep/mc", "docs/m [c]*", ".mc"])},
                 {3, oneof(["vendor/lib/mc", "vendor/lib/m [c]*", "vendor/own/src/mc"])}
               ]),
               oneof([:nothing, :all, :all_but_marker]),
               vector(3, mc_state())
             ] do
      mc_state_round_trip(first, second, owner, home, tracked, states)
    end
  end

  # What the MC's directory holds: files named like the user's, one it always has.
  defp mc_state do
    let contents <- vector(length(@paths), content()) do
      kept =
        for {path, content} <- Enum.zip(@paths, contents), content != nil, do: {path, content}

      Map.new([{"access-token", "secret\n"} | kept])
    end
  end

  defp mc_state_round_trip(first, second, owner, home, tracked, [one, two, three]) do
    dir = scratch_dir()
    mc = Path.join(dir, home)
    # The repository the MC's directory is in, and where in it.
    {around, inner} =
      case Path.split(home) do
        ["vendor", name | rest] -> {Path.join([dir, "vendor", name]), Path.join(rest)}
        _ -> {dir, home}
      end

    previous = Application.get_env(:hal_c2, :home)

    held = fn ->
      for path <- ["access-token" | @paths],
          {:ok, content} <- [File.read(Path.join(mc, path))],
          into: %{},
          do: {path, content}
    end

    put = fn state ->
      File.rm_rf!(mc)

      for {path, content} <- state do
        File.mkdir_p!(Path.dirname(Path.join(mc, path)))
        File.write!(Path.join(mc, path), content)
      end

      if owner == :another_mc, do: :ok = HalC2.HomeMarker.write(mc)
    end

    # The untracked repository is never the checkpoint's, whosever directory it holds.
    left_alone =
      owner == :this_mc or tracked == :nothing or String.starts_with?(home, "vendor/own/")

    # The marker is itself a file the last commit has not.
    new_marker = owner == :another_mc and tracked == :all_but_marker

    users = fn ->
      dir
      |> read_snapshot()
      |> Map.reject(fn {path, _} -> String.starts_with?(path, home <> "/") end)
    end

    # As the last commit has them, which is not at all unless they were committed. The
    # untracked repository takes no checkpoint of its own.
    stored? = fn ref ->
      not String.starts_with?(home, "vendor/own/") and
        git!(around, ["--literal-pathspecs", "diff", "--name-only", "HEAD", ref, "--", inner]) !=
          ""
    end

    commit = fn repo -> git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m init)) end

    try do
      if owner == :this_mc, do: Application.put_env(:hal_c2, :home, mc)
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      put.(one)

      if around != dir do
        git!(around, ~w(init -q -b main))
        File.write!(Path.join(around, "lib.txt"), "lib\n")
        git!(around, ~w(add lib.txt))
      end

      if tracked != :nothing, do: git!(around, ["--literal-pathspecs", "add", "--", inner])

      if new_marker do
        marker = Path.join(inner, HalC2.HomeMarker.name())
        git!(around, ["--literal-pathspecs", "rm", "-q", "--cached", "--", marker])
      end

      if around != dir, do: commit.(around)

      if String.starts_with?(home, "vendor/lib/") do
        File.write!(
          Path.join(dir, ".gitmodules"),
          "[submodule \"lib\"]\n\tpath = vendor/lib\n\turl = ./lib\n"
        )

        git!(dir, ~w(add .gitmodules vendor/lib))
      end

      git!(dir, ~w(add README.md))
      commit.(dir)

      write_snapshot(dir, first)
      put.(two)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/mc-first")
      write_snapshot(dir, second)
      put.(three)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/mc-second")

      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/mc-first")
      first_back = users.() == first and held.() == if(left_alone, do: three, else: two)
      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/mc-second")
      second_back = users.() == second and held.() == three

      first_back and second_back and
        stored?.("refs/hal-c2/test/mc-first") == (not left_alone and (new_marker or two != one)) and
        stored?.("refs/hal-c2/test/mc-second") ==
          (not left_alone and (new_marker or three != one))
    after
      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)

      File.rm_rf!(dir)
    end
  end

  # The same law with files the user marked skip-worktree (`git update-index
  # --skip-worktree`), in a plain checkout or a cone sparse one that leaves out
  # `docs/`, with or without `sparse.expectFilesOutsideOfPatterns`: the flagged
  # files come back as captured, the folder the sparse checkout leaves out stays
  # out, and the user's index keeps every flag. HEAD holds either one content for
  # every path or the first snapshot itself, where each flagged file the first
  # checkpoint holds matches its index entry (so git keeps its flag), and every
  # file the checkout keeps may be flagged.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "restoring a checkpoint puts back files marked skip-worktree",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second, flagged, mode, head] <-
             [snapshot(), snapshot(), flagged(), checkout(), oneof([:base, :first])] do
      skip_worktree_round_trip(first, second, flagged, mode, head)
    end
  end

  defp flagged do
    frequency([
      {1, exactly(:all)},
      {1, let(flags <- vector(5, boolean()), do: for({p, true} <- Enum.zip(@kept, flags), do: p))}
    ])
  end

  defp checkout, do: frequency([{1, :plain}, {1, :sparse}, {2, :sparse_expect}])

  defp skip_worktree_round_trip(first, second, flagged, mode, head) do
    dir = scratch_dir()
    sparse = mode != :plain
    {first, second} = if sparse, do: {inside(first), inside(second)}, else: {first, second}

    committed =
      case head do
        :base -> Map.new(@paths ++ ["README.md"], &{&1, "base\n"})
        :first -> Map.merge(if(sparse, do: %{"docs/e.md" => "base\n"}, else: %{}), first)
      end

    flagged = if flagged == :all, do: @kept, else: flagged

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, committed)
      git!(dir, ~w(add -A))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      if sparse, do: git!(dir, ~w(sparse-checkout set --cone src))

      if mode == :sparse_expect,
        do: git!(dir, ~w(config sparse.expectFilesOutsideOfPatterns true))

      for path <- flagged,
          Map.has_key?(committed, path),
          do: git!(dir, ["update-index", "--skip-worktree", path])

      # The bits the user's index file holds: a sparse checkout's git hides those
      # of present files as it reads them.
      flags = ~w(-c sparse.expectFilesOutsideOfPatterns=true ls-files -v)
      flags_before = git!(dir, flags)

      write_snapshot(dir, first)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/flag-first")
      write_snapshot(dir, second)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/flag-second")

      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/flag-first")
      first_back = read_snapshot(dir) == first
      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/flag-second")
      second_back = read_snapshot(dir) == second

      first_back and second_back and (not sparse or not File.exists?(Path.join(dir, "docs"))) and
        git!(dir, flags) == flags_before
    after
      File.rm_rf!(dir)
    end
  end

  # A restore stopped at any of its git steps, its worker killed where it stands
  # the way a stopped MC kills it, leaves the user's index byte for byte and HEAD
  # as they were, and its guard removes the private index it staged into. A
  # restore with fewer steps than the stop runs to the end and puts the checkpoint
  # back, the user's index and HEAD still untouched.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "a restore stopped at any step leaves the user's index and HEAD alone",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second, stop_at] <- [snapshot(), snapshot(), integer(1, 6)] do
      stopped(:restore, first, second, stop_at)
    end
  end

  # The same for a capture (hal-c2#3110): stopped at any of its git steps against
  # its private index, it leaves the user's index and HEAD alone, publishes no
  # checkpoint, and its guard removes the private index. The held git leaves a
  # temporary pack where git writes its own (upstream #23715); the guard removes it
  # with every object the capture wrote, so the repository's store gains nothing it
  # cannot reach. One with fewer steps than the stop captures the workspace. So does one
  # that ends a turn which merged a branch, working out in the same index what the
  # turn's diff starts from (`HalC2.Checkpoint.TurnStart`). While the git is held, an MC
  # that just started its sweep takes nothing of the capture's.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "a capture stopped at any step leaves no private index behind",
    numtests: HalC2.Prop.numtests(25) do
    forall [operation, first, stop_at] <-
             oneof([
               [exactly(:capture), snapshot(), integer(1, 7)],
               [exactly(:turn), snapshot(), integer(1, 16)]
             ]) do
      stopped(operation, first, nil, stop_at)
    end
  end

  @doc false
  def relay_stopped(_event, _measurements, metadata, pid), do: send(pid, {:stopped, metadata})

  # The private index each operation stages into, and the receipt its guard sends.
  @held %{
    restore: {"hal-c2-restore-index-", :restore_stopped},
    capture: {"hal-c2-checkpoint-index-", :capture_stopped},
    turn: {"hal-c2-checkpoint-index-", :capture_stopped}
  }

  defp stopped(operation, first, second, stop_at) do
    {prefix, event} = @held[operation]
    dir = scratch_dir()
    hold = scratch_dir()
    handler = {__MODULE__, make_ref()}
    command = Application.get_env(:hal_c2, :git_command)

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      git!(dir, ~w(add README.md))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      if operation == :turn, do: merge_in_turn(dir)
      File.write!(Path.join(dir, "staged.txt"), "staged\n")
      git!(dir, ~w(add staged.txt))

      write_snapshot(dir, first)

      if operation == :restore do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/test/first")
        write_snapshot(dir, second)
        :ok = Checkpoint.capture(dir, "refs/hal-c2/test/second")
      end

      index = Path.join(dir, ".git/index")
      index_before = File.read!(index)
      head_before = git!(dir, ~w(rev-parse HEAD))

      # The git of the operation's `stop_at`-th step against its private index says
      # it is there and waits for a stop that never lets it go on.
      notify = Path.join(hold, "notify")
      gate = Path.join(hold, "gate")
      count = Path.join(hold, "count")
      for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
      script = Path.join(hold, "git")
      real_git = System.find_executable("git")

      # A held capture's git that writes objects leaves a temporary pack in the object
      # directory it was given.
      leave_pack =
        if operation != :restore,
          do:
            ~s[case " $* " in *" add "*|*" write-tree "*|*" commit-tree "*|*" mktree "*|*" update-index "*) ] <>
              ~s[p="$(#{real_git} rev-parse --path-format=absolute --git-path objects)/pack"; ] <>
              ~s[mkdir -p "$p"; : > "$p/tmp_pack_held";; esac],
          else: ":"

      File.write!(script, """
      #!/bin/sh
      case "$GIT_INDEX_FILE" in *#{prefix}*)
        n=$(( $(cat '#{count}' 2>/dev/null || echo 0) + 1 )); echo $n > '#{count}'
        if [ "$n" = #{stop_at} ]; then
          #{leave_pack}
          echo held > '#{notify}'; read _ < '#{gate}'; exit 1
        fi;;
      esac
      exec #{real_git} "$@"
      """)

      File.chmod!(script, 0o755)
      Application.put_env(:hal_c2, :git_command, script)

      :ok =
        :telemetry.attach(
          handler,
          [:hal_c2, :checkpoint, event],
          &__MODULE__.relay_stopped/4,
          self()
        )

      swept = [:hal_c2, :checkpoint, :swept]
      :ok = :telemetry.attach({handler, :swept}, swept, &__MODULE__.relay_swept/4, self())
      test = self()

      worker =
        spawn(fn ->
          result =
            case operation do
              :restore -> Checkpoint.restore(dir, "refs/hal-c2/test/first")
              :capture -> Checkpoint.capture(dir, "refs/hal-c2/test/first")
              :turn -> end_turn(dir)
            end

          send(test, {:finished, result})
        end)

      # `cat` hears the held git as soon as it speaks: a receipt, not a poll.
      cat = System.find_executable("cat")
      port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])

      completed =
        receive do
          {^port, {:data, _}} ->
            in_use =
              Enum.flat_map(~w(hal-c2-* objects/hal-c2-*), &Path.wildcard("#{dir}/.git/#{&1}"))

            HalC2.Prop.start_services([{IndexFiles, stale_s: 0}])
            IndexFiles.sweep(Path.join(dir, ".git"), Path.join(dir, ".git/objects"))
            spared = await_swept() == [] and Enum.all?(in_use, &File.exists?/1)
            Process.exit(worker, :kill)

            receive do
              {:stopped, %{index: private} = stopped} ->
                spared and not File.exists?(private) and not File.exists?(private <> ".lock") and
                  (stopped[:objects] == nil or not File.exists?(stopped.objects)) and
                  (operation == :restore or not published?(operation, dir))
            after
              15_000 -> false
            end

          {:finished, result} ->
            # Nothing held: `cat` still waits for a writer.
            File.write!(notify, "")
            result == :ok and finished?(operation, dir, first)
        after
          30_000 -> false
        end

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        15_000 -> :ok
      end

      leftovers = Path.wildcard(Path.join(dir, ".git/#{prefix}*"))

      completed and File.read!(index) == index_before and
        git!(dir, ~w(rev-parse HEAD)) == head_before and leftovers == [] and
        (operation == :restore or own_store?(dir))
    after
      HalC2.Prop.stop_services()
      :telemetry.detach(handler)
      :telemetry.detach({handler, :swept})

      if command,
        do: Application.put_env(:hal_c2, :git_command, command),
        else: Application.delete_env(:hal_c2, :git_command)

      File.rm_rf!(dir)
      File.rm_rf!(hold)
    end
  end

  # Starts a turn that merges a branch into `dir`, so its end asks git what that brought.
  # What the turn then writes is its own, beside the branch's `brought.txt`.
  defp merge_in_turn(dir) do
    identify(dir)
    git!(dir, ~w(checkout -q -b side))
    write_text(dir, "brought.txt", "brought\n")
    commit_all(dir)
    git!(dir, ~w(checkout -q main))
    scope = Checkpoint.scope_id("t")
    %{"status" => "ready"} = Checkpoint.capture_run(dir, scope, 0, nil, "n", "t", nil)
    git!(dir, ~w(merge -q side))
  end

  defp end_turn(dir) do
    turn = Checkpoint.capture_run(dir, Checkpoint.scope_id("t"), 1, "run-1", "n", "t", nil)
    shown = Enum.map(turn["files"], & &1["path"])
    if turn["status"] == "ready" and "brought.txt" not in shown, do: :ok, else: turn
  end

  # The model of a sweep (hal-c2#3119, hal-c2#3826): whether a private index or object
  # folder goes, by who left it.
  # The killed owner and the live one are processes of this machine; `:stale` ones go
  # only when they are past the age a file with no owner to look up is kept for.
  @fates %{
    killed: true,
    reused_pid: true,
    live: false,
    this_mc: false,
    container: false,
    other_machine: false,
    earlier_boot: :stale,
    no_owner: :stale
  }

  # Whatever mix of owners left private indexes in a repository, in its own directory or
  # a worktree's, and object folders in its store, the first capture or restore after the
  # MC starts removes those that go and no other, and is not failed by it. Later ones
  # remove nothing until it starts again, except a folder that could not be read, or removed
  # whole, at first.
  @tag :capture_log
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "the first capture or restore removes only the private files of gone owners",
    numtests: HalC2.Prop.numtests(25) do
    forall [files, operation, at, stale, locked] <- [
             left_files(),
             oneof([:capture, :restore]),
             oneof([:main, :linked]),
             boolean(),
             oneof([nil, :unreadable, :unremovable])
           ] do
      swept_files(files, operation, at, stale, locked)
    end
  end

  # Always a killed owner and a live one, among up to 8 more files and folders.
  defp left_files do
    let more <- resize(8, list(left_file(oneof(Map.keys(@fates))))) do
      let [killed <- left_file(:killed), live <- left_file(:live)], do: [killed, live | more]
    end
  end

  defp left_file(owner) do
    index = {oneof(~w(checkpoint restore)), oneof(["", ".lock"]), oneof([:main, :linked])}
    # A folder a killed capture left holds what its git had written by then.
    {owner, oneof([index, {:objects, list(oneof(~w(pack/tmp_pack_1 ab/cdef)))}])}
  end

  # Leaves what `left_file/1` drew, with the id `id`: its path.
  defp leave({:objects, holds}, id, git_dirs) do
    path = Path.join([git_dirs.main, "objects", "hal-c2-checkpoint-objects-#{id}"])
    File.mkdir_p!(path)

    for file <- Enum.uniq(holds) do
      File.mkdir_p!(Path.dirname(Path.join(path, file)))
      File.write!(Path.join(path, file), "")
    end

    path
  end

  defp leave({kind, lock, where}, id, git_dirs) do
    path = Path.join(git_dirs[where], "hal-c2-#{kind}-index-#{id}#{lock}")
    File.write!(path, "")
    path
  end

  # With `locked`, part of an old folder without an owner cannot be read, or not removed,
  # until the first sweep is over: that one spares it, and the next capture has it looked at
  # again. One whose removal was begun goes then however young that made it look.
  defp swept_files(files, operation, at, stale, locked) do
    root = scratch_dir()
    dir = Path.join(root, "repo")
    linked = Path.join(root, "linked")
    File.mkdir_p!(dir)
    handler = {__MODULE__, make_ref()}
    killed = owner_process()
    live = owner_process()

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      git!(dir, ~w(add README.md))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      git!(dir, ["worktree", "add", "-q", "--detach", linked])
      # As the sweep names it: the scratch directory's own path can go through a link.
      git = String.trim(git!(dir, ~w(rev-parse --absolute-git-dir)))
      git_dirs = %{main: git, linked: Path.join(git, "worktrees/linked")}

      ids = %{killed: IndexFiles.id(pid(killed)), live: IndexFiles.id(pid(live))}
      :ok = kill_owner(killed)

      left =
        for {{owner, what}, n} <- Enum.with_index(files) do
          path = leave(what, left_id(owner, ids, n), git_dirs)
          {path, @fates[owner] == true or (@fates[owner] == :stale and stale)}
        end

      # Its age is read from what is in it, which `locked` hides. A young one is not read.
      old = leave({:objects, ["pack/tmp_pack_1"]}, left_id(:no_owner, ids, 98), git_dirs)
      locked = if stale, do: locked
      modes = %{unreadable: 0o000, unremovable: 0o500}
      if locked, do: File.chmod!(Path.join(old, "pack"), modes[locked])
      left = [{old, stale and locked == nil} | left]

      event = [:hal_c2, :checkpoint, :swept]
      :ok = :telemetry.attach(handler, event, &__MODULE__.relay_swept/4, self())
      HalC2.Prop.start_services([{IndexFiles, if(stale, do: [stale_s: 0], else: [])}])
      cwd = if at == :main, do: dir, else: linked

      result =
        case operation do
          :capture -> Checkpoint.capture(cwd, "refs/hal-c2/test/swept")
          :restore -> Checkpoint.restore(cwd, "HEAD")
        end

      removed = await_swept()
      first = result == :ok and Enum.all?(left, fn {path, goes} -> File.exists?(path) != goes end)
      told = Enum.sort(removed) == Enum.sort(for {path, true} <- left, do: path)

      if locked == :unremovable, do: :sys.replace_state(IndexFiles, &%{&1 | stale_s: 3600})

      # A case that failed already waits for no more sweeps.
      first and told and
        later_sweeps(git_dirs, ids, [{old, stale} | tl(left)], locked && old)
    after
      HalC2.Prop.stop_services()
      :telemetry.detach(handler)
      kill_owner(live)
      # A case that failed can leave its folder locked.
      {_, 0} = System.cmd("chmod", ["-R", "u+rwx", root])
      File.rm_rf!(root)
    end
  end

  # The sweeps after the first: `locked` is the folder that one had to spare, if any.
  defp later_sweeps(git_dirs, ids, left, locked) do
    objects = Path.join(git_dirs.main, "objects")

    # Until everything could be read the repository is not done with.
    if locked do
      File.chmod!(Path.join(locked, "pack"), 0o700)
      IndexFiles.sweep(git_dirs.main, objects)
    end

    reread = !locked or await_swept() == [locked]

    # More the killed owner left, seen only by an MC that starts again.
    late =
      for what <- [{:objects, []}, {"checkpoint", "", :main}],
          do: leave(what, left_id(:killed, ids, 99), git_dirs)

    for git_dir <- Map.values(git_dirs), do: IndexFiles.sweep(git_dir, objects)
    _ = :sys.get_state(IndexFiles)
    once = Enum.all?(late, &File.exists?/1)
    :ok = HalC2.Prop.restart_service(IndexFiles)
    IndexFiles.sweep(git_dirs.main, objects)

    reread and once and Enum.sort(await_swept()) == Enum.sort(late) and
      Enum.all?(left, fn {path, goes} -> File.exists?(path) != goes end)
  end

  @doc false
  def relay_swept(_event, _measurements, metadata, pid), do: send(pid, {:swept, metadata})

  defp await_swept do
    receive do
      {:swept, %{removed: removed}} -> removed
    after
      30_000 -> :no_receipt
    end
  end

  # The id of a file `owner` left, the `n`th: this MC's with the part that differs changed.
  defp left_id(owner, ids, n) do
    [machine, boot, space, pid, start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)
    other = "0123456789ab"
    uuid = String.slice(uuid, 0..-3//1) <> String.pad_leading("#{n}", 2, "0")

    case owner do
      :no_owner -> if rem(n, 2) == 0, do: ["i:", uuid], else: [uuid]
      :killed -> [String.slice(ids.killed, 0..-37//1), uuid]
      :live -> [String.slice(ids.live, 0..-37//1), uuid]
      :this_mc -> Enum.intersperse([machine, boot, space, pid, start, uuid], "-")
      :reused_pid -> Enum.intersperse([machine, boot, space, pid, other, uuid], "-")
      :container -> Enum.intersperse([machine, boot, other, "7", start, uuid], "-")
      :other_machine -> Enum.intersperse([other, other, space, "7", start, uuid], "-")
      :earlier_boot -> Enum.intersperse([machine, other, space, pid, start, uuid], "-")
    end
    |> Enum.join()
  end

  # A process that stands for another MC: it runs until `kill_owner/1`.
  # One killed while it still starts ends its port, and so the property, with `:epipe`.
  defp owner_process do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, :exit_status])
    Port.command(port, "up\n")

    receive do
      {^port, {:data, "up\n"}} -> port
    after
      15_000 -> raise "the owner's process did not start"
    end
  end

  defp pid(port) do
    {:os_pid, pid} = Port.info(port, :os_pid)
    "#{pid}"
  end

  defp kill_owner(port) do
    {_, 0} = System.cmd("kill", ["-KILL", pid(port)])

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      15_000 -> :still_running
    end
  end

  # No temporary pack, private object directory or unreachable object is left in the
  # repository's store.
  defp own_store?(dir) do
    objects = Path.join(dir, ".git/objects")

    Path.wildcard(Path.join(objects, "**/tmp_pack_*")) == [] and
      Path.wildcard(Path.join(objects, "hal-c2-checkpoint-objects-*")) == [] and
      git!(dir, ~w(fsck --connectivity-only --no-progress)) == ""
  end

  defp published?(operation, dir), do: Checkpoint.exists?(dir, captured_ref(operation))

  defp captured_ref(:capture), do: "refs/hal-c2/test/first"
  defp captured_ref(:turn), do: Checkpoint.ref(Checkpoint.scope_id("t"), 1)

  # A restore that ran to its end put `first` back; a capture recorded its files.
  defp finished?(:restore, dir, first), do: read_snapshot(dir) == first

  defp finished?(operation, dir, first) do
    names = git!(dir, ["ls-tree", "-r", "--name-only", captured_ref(operation)])
    brought = if operation == :turn, do: ["brought.txt"], else: []

    String.split(names, "\n", trim: true) ==
      Enum.sort(["staged.txt" | brought] ++ Map.keys(first))
  end

  # Each run writes a file of its own and ends as the MC ends it. A completed, stopped
  # or failed provider turn captures a checkpoint and records its baselines
  # (`TurnWriter.finish_active/4`); a run abandoned as failed (its provider refused,
  # or died) captures none, and what it wrote is in the next run's start baseline
  # (`Orchestration.start_turn_now/2`). Only completed runs are turns. A turn's own
  # diff (the one before it to it) shows its run's file and no other, whatever runs
  # that are no turn came between.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "a turn's own diff shows only what its run changed",
    numtests: HalC2.Prop.numtests(25) do
    forall outcomes <- runs() do
      own_turn_diffs(outcomes)
    end
  end

  # Up to 8 runs: every mix of non-turns between turns, at a few git processes a run.
  defp runs, do: resize(8, non_empty(list(oneof(~w(completed interrupted failed abandoned)))))

  defp own_turn_diffs(outcomes) do
    dir = scratch_dir()

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      git!(dir, ~w(add README.md))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      scope = Checkpoint.scope_id("t")

      runs =
        for {outcome, n} <- Enum.with_index(outcomes, 1) do
          :ok = Checkpoint.baseline(dir, scope, n - 1)
          File.write!(Path.join(dir, "run-#{n}.txt"), "#{n}\n")

          captured =
            if outcome == "abandoned",
              do: [],
              else: [
                Checkpoint.capture_run(dir, scope, n, "run-#{n}", "n", "t", nil)
                | Checkpoint.baselines(dir, scope, n, "n", "t", nil)
              ]

          {n, if(outcome == "abandoned", do: "failed", else: outcome), captured}
        end

      # A baseline never replaces a ready checkpoint (`TurnWriter.baseline_changes/2`).
      checkpoints =
        for {_, _, captured} <- runs, checkpoint <- captured, reduce: %{} do
          acc ->
            Map.update(acc, checkpoint["id"], checkpoint, fn
              %{"status" => "ready"} = had -> had
              had -> Map.merge(had, checkpoint)
            end)
        end

      state = %HalC2.StreamState{
        entities: %{
          "run" =>
            Map.new(runs, fn {n, status, _} ->
              {"run-#{n}", %{"id" => "run-#{n}", "status" => status}}
            end),
          "checkpoint" => checkpoints,
          "checkpoint-scope" => %{
            scope => Checkpoint.scope("t", "run-1", "n", "pt", dir, "2026-01-01T00:00:00Z")
          }
        }
      }

      turns = for {n, "completed", _} <- runs, do: n

      turns
      |> Enum.with_index(1)
      |> Enum.all?(fn {n, turn} ->
        {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", turn - 1, turn)
        files = Regex.scan(~r"^\+\+\+ b/(\S+)$"m, diff, capture: :all_but_first)
        files == [["run-#{n}.txt"]]
      end)
    after
      File.rm_rf!(dir)
    end
  end

  # A turn in a repository with a remote, a colleague who pushes to it, and a branch
  # "side" of the user's own: the agent edits, commits, amends, pushes, merges and rebases
  # onto what the colleague pushed (resolving the conflicts) and switches branches, in any
  # order, while the user may have edits of their own from before. Every file the agent
  # wrote that ends up different is in the turn's diff; no file is that neither the agent
  # nor the user's edits touched, nor a commit the agent made over (an amend, a rebase);
  # and the turn's list of files is the diff's. The MC's own directory may be in the
  # workspace, and the checkpoint before from when checkpoints still took it in: what the
  # turn's checkpoint keeps holds none of it.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms * 2)
  property "a turn's diff has all the agent wrote and nothing git brought in",
    numtests: HalC2.Prop.numtests(25) do
    forall [side, dirty, steps, mc] <- [
             some_paths(),
             some_paths(),
             steps(),
             oneof([nil, "mc", "src/mc"])
           ] do
      played = with_home(fn -> play_turn(side, dirty, steps, mc) end)

      (played.shown == played.listed and played.missing == [] and played.extra == [] and
         played.kept == [])
      |> when_fail(IO.puts("the turn: #{inspect(played, pretty: true)}"))
      |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
    end
  end

  defp some_paths, do: let(some <- resize(3, list(oneof(@paths))), do: Enum.uniq(some))

  defp steps do
    path = oneof(@paths)

    resize(
      9,
      non_empty(
        list(
          frequency([
            {4, {:write, path}},
            {1, {:remove, path}},
            {3, {:colleague_pushes, path}},
            {3, :commit},
            {1, :amend},
            {1, :push},
            {3, :merge},
            {3, :rebase},
            {2, :switch}
          ])
        )
      )
    )
  end

  # `fun`, which may point the MC at another home.
  defp with_home(fun) do
    previous = Application.fetch_env(:hal_c2, :home)

    try do
      fun.()
    after
      case previous do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end
  end

  defp play_turn(side, dirty, steps, mc) do
    home = scratch_dir()
    [dir, theirs] = for name <- ["ours", "theirs"], do: Path.join(home, name)
    remote = Path.join(home, "remote.git")

    try do
      git!(home, ["init", "-q", "--bare", "-b", "main", remote])
      git!(home, ["clone", "-q", remote, dir])
      identify(dir)
      git!(dir, ~w(checkout -q -b main))
      # Not every path is there from the start.
      write_snapshot(dir, Map.new(["README.md" | Enum.take(@paths, 3)], &{&1, "start\n"}))
      commit_all(dir)
      git!(dir, ~w(push -q -u origin main))
      git!(home, ["clone", "-q", remote, theirs])
      identify(theirs)

      git!(dir, ~w(checkout -q -b side))
      for path <- side, do: write_text(dir, path, "side\n")
      commit_all(dir)
      git!(dir, ~w(checkout -q main))
      for path <- dirty, do: write_text(dir, path, "the user's\n")

      if mc, do: write_text(dir, mc <> "/access-token", "secret\n")

      scope = Checkpoint.scope_id("t")
      # What `Checkpoint.baseline/3` takes, without the 5 s it has: a busy disk outlasts them.
      %{"status" => "ready"} = Checkpoint.capture_run(dir, scope, 0, nil, "n", "t", nil)

      if mc do
        Application.put_env(:hal_c2, :home, Path.join(dir, mc))
        # The agent's own commits leave it out.
        write_text(dir, ".git/info/exclude", "/#{mc}/\n")
      end

      before = read_snapshot(dir)

      turn = %{dir: dir, theirs: theirs, open: [], committed: [], remade: []}

      turn =
        steps
        |> Enum.with_index()
        |> Enum.reduce(turn, fn {step, n}, turn ->
          missing = Enum.reject(turn.open, &File.exists?(Path.join(dir, &1)))
          put_back(step(step, "#{n}\n", turn), step, missing)
        end)

      now = read_snapshot(dir)
      checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

      checkpoints = [checkpoint | Checkpoint.baselines(dir, scope, 1, "n", "t", nil)]

      state = %HalC2.StreamState{
        entities: %{
          "run" => %{"run-1" => %{"id" => "run-1", "status" => "completed"}},
          "checkpoint" => Map.new(checkpoints, &{&1["id"], &1}),
          "checkpoint-scope" => %{
            scope => Checkpoint.scope("t", "run-1", "n", "pt", dir, "2026-01-01T00:00:00Z")
          }
        }
      }

      {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 0, 1, false)
      shown = for [_, path] <- Regex.scan(~r"^diff --git a/.* b/(.*)$"m, diff), do: path
      wrote = Enum.uniq(turn.open ++ turn.committed)
      differs = for path <- wrote, before[path] != now[path], do: path

      kept =
        for commit <- [checkpoint["ref"], checkpoint["ref"] <> "^1"],
            {names, 0} <- [git(dir, ["ls-tree", "-r", "--name-only", commit])],
            path <- String.split(names, "\n", trim: true),
            path =~ "access-token",
            do: path

      %{
        steps: steps,
        shown: Enum.sort(shown),
        listed: Enum.map(checkpoint["files"], & &1["path"]),
        missing: differs -- shown,
        extra: shown -- Enum.uniq(wrote ++ turn.remade ++ dirty),
        kept: kept
      }
    after
      File.rm_rf!(home)
    end
  end

  # One thing the agent (or the colleague) does; `text` is the step's own, so no two
  # writes are alike. Git may refuse a step for the state it finds, as it may for an agent.
  defp step({:write, path}, text, turn) do
    write_text(turn.dir, path, text)
    wrote(turn, [path])
  end

  defp step({:remove, path}, _text, turn) do
    case File.rm(Path.join(turn.dir, path)) do
      :ok -> wrote(turn, [path])
      {:error, _} -> turn
    end
  end

  defp step({:colleague_pushes, path}, text, turn) do
    git!(turn.theirs, ~w(pull -q --rebase))
    write_text(turn.theirs, path, "theirs " <> text)
    commit_all(turn.theirs)
    git!(turn.theirs, ~w(push -q))
    git!(turn.dir, ~w(fetch -q))
    turn
  end

  defp step(:commit, _text, turn) do
    turn = stage(turn)
    git(turn.dir, ~w(commit -q -m change))
    turn
  end

  # Only a commit nobody else has.
  defp step(:amend, _text, turn) do
    if lines(turn.dir, ~w(rev-list -n 1 HEAD ^origin/main)) == [] do
      turn
    else
      turn = turn |> remade(~w(HEAD^..HEAD)) |> stage()
      git!(turn.dir, ~w(commit -q --amend --no-edit --allow-empty))
      turn
    end
  end

  defp step(:push, _text, turn) do
    git(turn.dir, ~w(push -q origin HEAD:main))
    turn
  end

  defp step(:merge, text, turn) do
    git(turn.dir, ~w(merge -q --no-edit origin/main))
    resolve(turn, text, ~w(commit -q --no-edit))
  end

  defp step(:rebase, text, turn) do
    turn = remade(turn, ~w(origin/main..HEAD))
    git(turn.dir, ~w(rebase -q origin/main))
    resolve(turn, text, ~w(rebase --continue))
  end

  defp step(:switch, _text, turn) do
    other = if git!(turn.dir, ~w(branch --show-current)) == "main\n", do: "side", else: "main"
    git(turn.dir, ["checkout", "-q", other])
    turn
  end

  defp resolve(turn, text, continue) do
    case lines(turn.dir, ~w(diff --name-only --diff-filter=U)) do
      [] ->
        turn

      conflicts ->
        for path <- conflicts, do: write_text(turn.dir, path, "resolved " <> text)
        git!(turn.dir, ["add", "--" | conflicts])
        git(turn.dir, ["-c", "core.editor=true" | continue])
        resolve(%{turn | committed: conflicts ++ turn.committed}, "again " <> text, continue)
    end
  end

  # A deletion that is not committed leaves no trace once git has put its own version of
  # the file there, so the file is no longer the agent's.
  defp put_back(turn, step, missing) when step in [:merge, :rebase, :switch] do
    back = Enum.filter(missing, &File.exists?(Path.join(turn.dir, &1)))
    %{turn | open: turn.open -- back}
  end

  defp put_back(turn, _step, _missing), do: turn

  # The files the agent's writes are in: `open` ones not committed yet, `committed` ones.
  defp wrote(turn, paths), do: %{turn | open: Enum.uniq(paths ++ turn.open)}

  # Stages everything for a commit of the agent's.
  defp stage(turn) do
    git!(turn.dir, ~w(add -A))
    staged = lines(turn.dir, ~w(diff --cached --name-only --no-renames))
    %{turn | open: [], committed: staged ++ turn.committed}
  end

  # The files of commits about to be made over.
  defp remade(turn, commits),
    do: %{
      turn
      | remade: lines(turn.dir, ~w(log --format= --name-only -m) ++ commits) ++ turn.remade
    }

  defp lines(dir, args), do: String.split(git!(dir, args), "\n", trim: true)

  defp commit_all(dir) do
    git!(dir, ~w(add -A))
    git(dir, ~w(commit -q -m change))
  end

  defp identify(dir) do
    git!(dir, ~w(config user.name t))
    git!(dir, ~w(config user.email t@t))
  end

  defp write_text(dir, path, text) do
    full = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, text)
  end

  defp nested_round_trip(first, second, nest, kind, linked, committed, odd) do
    dir = scratch_dir()

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      git!(dir, ~w(add README.md))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))

      way = Enum.find(@paths, &(nest == &1 or String.starts_with?(nest, &1 <> "/")))
      in_first = kind in [:bare_since, :bare_first, :bare_again, :bare_other]
      part = match?({:bare_part, _}, kind)
      alike = match?({:alike, _}, kind)
      first = if in_first or part or kind == :bare_linked, do: Map.delete(first, way), else: first
      write_snapshot(dir, first)
      if in_first, do: nest!(dir, nest, :bare)
      if part, do: part!(dir, nest, elem(kind, 1), linked)
      if kind == :bare_linked, do: link!(dir, nest)
      way_in_first = Map.has_key?(first, way)
      in_the_way = part or kind == :bare_other or (way_in_first and not alike)

      if way_in_first and linked do
        File.rm!(Path.join(dir, way))
        File.ln_s!("elsewhere", Path.join(dir, way))
      end

      # Where git has a file, one without a commit yet cannot be captured, so no rewind starts.
      if committed and not (kind == :unborn and nest == way) do
        git!(dir, ~w(add -A))
        git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m first))
      end

      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/nested-first")

      {second, own} = nested_second(dir, second, nest, way, kind)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/nested-second")

      restored = Checkpoint.restore(dir, "refs/hal-c2/test/nested-first")
      # A link in the way leads nowhere, so no snapshot has it.
      first =
        if way_in_first and linked and not in_the_way, do: Map.delete(first, way), else: first

      first_back =
        if in_the_way,
          do: match?({:error, _}, restored) and around(dir, nest) == second,
          else: restored == :ok and around(dir, nest) == first

      gone = alike or kind in [:bare_first, :bare_again]
      first_kept = if gone, do: not own.(), else: own.()
      own = made_since(dir, nest, kind) || own
      odd_index(dir, odd)
      before = around(dir, nest)

      again =
        Checkpoint.restore_over(
          dir,
          "refs/hal-c2/test/nested-second",
          "refs/hal-c2/test/nested-first"
        )

      second_back =
        if kind in [:bare_again, :bare_linked] and Map.has_key?(second, way),
          do: match?({:error, _}, again) and around(dir, nest) == before,
          else: again == :ok and around(dir, nest) == second

      first_back and first_kept and second_back and own.()
    after
      File.rm_rf!(dir)
    end
  end

  # A submodule at `name`, not filled: `git add` keeps it as long as its folder is there.
  defp link!(dir, name) do
    File.mkdir_p!(Path.join(dir, name))
    id = String.trim(git!(dir, ~w(rev-parse HEAD)))
    git!(dir, ["update-index", "--add", "--cacheinfo", "160000,#{id},#{name}"])
  end

  # A file of the workspace's, or a link, at `part` of the folder `name` below `dir`.
  defp part!(dir, name, part, linked) do
    path = Path.join([dir, name, part])
    File.mkdir_p!(Path.dirname(path))
    if linked, do: File.ln_s!("elsewhere", path), else: File.write!(path, "the user's\n")
  end

  # What someone does at `nest` once the first checkpoint is back: whether that is still there.
  defp made_since(dir, nest, :bare_linked), do: nest!(dir, nest, :bare)

  defp made_since(dir, nest, :bare_again) do
    commit = bare_commit!(Path.join(dir, nest), "again")
    fn -> File.exists?(commit) end
  end

  defp made_since(_dir, _nest, _kind), do: nil

  # A file of the workspace's named like the index a restore once asked git to read: no
  # index, or one with every file there is now.
  defp odd_index(_dir, :none), do: :ok
  defp odd_index(dir, :garbage), do: File.write!(Path.join(dir, @odd), "no index\n")

  defp odd_index(dir, :index) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_INDEX_FILE", @odd}]
    # Git adds nothing beside a repository without a commit.
    System.cmd("git", ~w(add -A), cd: dir, stderr_to_stdout: true, env: env)
  end

  # The second workspace: its files, and whether the repository at `nest` is as it was then
  # (the first checkpoint's own, or none: gone).
  defp nested_second(dir, second, nest, _way, kind)
       when kind in [:bare_first, :bare_again, :bare_linked] do
    File.rm_rf!(Path.join(dir, nest |> Path.split() |> hd()))
    write_snapshot(dir, second)
    {second, fn -> not File.exists?(Path.join([dir, nest, "HEAD"])) end}
  end

  defp nested_second(dir, second, nest, way, kind) do
    if way && kind != :bare_since, do: File.rm(Path.join(dir, way))
    if kind == :bare_other or match?({:bare_part, _}, kind), do: File.rm_rf!(Path.join(dir, nest))
    second = Map.delete(second, way)
    write_snapshot(dir, second)
    own = nest!(dir, nest, kind)
    if tracked = nest_file(dir, nest, kind), do: git!(dir, ["add", tracked])

    if kind in [:bare_hidden, :bare_head, :bare_ref, :bare_object],
      do: File.write!(Path.join(dir, ".gitignore"), "/#{nest}/\n")

    {second, own}
  end

  # The one file git tracks of the bare repository at `nest`, if any.
  defp nest_file(_dir, nest, :bare_head), do: nest <> "/HEAD"
  defp nest_file(_dir, nest, :bare_ref), do: nest <> "/refs/heads/main"

  defp nest_file(dir, nest, :bare_object) do
    id = File.read!(Path.join([dir, nest, "refs/heads/main"]))
    Path.join([nest, "objects", binary_part(id, 0, 2), binary_part(id, 2, 38)])
  end

  defp nest_file(_dir, _nest, _kind), do: nil

  # The workspace's files, less those of the repository at `nest` in it.
  defp around(dir, nest) do
    dir
    |> read_snapshot()
    |> Map.reject(fn {path, _} -> path == @odd or String.starts_with?(path, nest <> "/") end)
  end

  # A repository at `name` below `dir`; the function given back says whether it is as it was.
  # Or no repository: a folder with a HEAD, objects and refs of someone's own.
  defp nest!(dir, name, {:alike, how}) do
    files =
      case how do
        :files -> %{"HEAD" => "ref: refs/heads/main\n", "objects" => "1\n", "refs" => "2\n"}
        :text -> %{"HEAD" => "a title\n", "objects/a" => "1\n", "refs/b" => "2\n"}
        :folder -> %{"HEAD/x" => "ref: \n", "objects/a" => "1\n", "refs/b" => "2\n"}
      end

    for {path, text} <- files, do: write_text(dir, Path.join(name, path), text)

    fn ->
      Enum.all?(files, fn {path, text} ->
        File.read(Path.join([dir, name, path])) == {:ok, text}
      end)
    end
  end

  defp nest!(dir, name, kind) do
    nest = Path.join(dir, name)
    File.mkdir_p!(nest)
    bare = kind not in [:born, :unborn, :ignored]
    git!(nest, ~w(init -q -b main) ++ if(bare, do: ["--bare"], else: []))
    if kind == :ignored, do: File.write!(Path.join(dir, ".git/info/exclude"), "/#{name}/\n")
    file = if bare, do: "description", else: "lib.txt"
    File.write!(Path.join(nest, file), "lib\n")

    if kind in [:born, :ignored] do
      git!(nest, ~w(add lib.txt))
      git!(nest, ~w(-c user.name=t -c user.email=t@t commit -q -m own))
    end

    head = Path.join(nest, if(bare, do: "HEAD", else: ".git/HEAD"))

    commits =
      if bare,
        do: [bare_commit!(nest, inspect(kind)), Path.join(nest, "refs/heads/main")],
        else: []

    fn ->
      File.exists?(head) and File.read(Path.join(nest, file)) == {:ok, "lib\n"} and
        Enum.all?(commits, &File.exists?/1)
    end
  end

  # A commit in the bare repository at `nest`; the file it is in.
  defp bare_commit!(nest, message) do
    # Git knows the empty tree without storing it.
    tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    identity = ~w(--git-dir=. -c user.name=t -c user.email=t@t)
    id = String.trim(git!(nest, identity ++ ["commit-tree", "-m", "#{message}", tree]))
    git!(nest, ["--git-dir=.", "update-ref", "HEAD", id])
    {folder, name} = String.split_at(id, 2)
    Path.join([nest, "objects", folder, name])
  end

  # The same law with a populated git submodule at `vendor/lib` (upstream #30829):
  # a restore puts back the submodule's files as captured, besides the workspace's.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms * 2)
  property "restoring a checkpoint puts back the files of a populated submodule",
    numtests: HalC2.Prop.numtests(25) do
    forall [first, second, sub_first, sub_second] <-
             [snapshot(), snapshot(), snapshot(), snapshot()] do
      submodule_round_trip({first, sub_first}, {second, sub_second})
    end
  end

  defp submodule_round_trip({first, sub_first}, {second, sub_second}) do
    dir = scratch_dir()
    source = dir <> "-lib"
    File.mkdir_p!(source)

    try do
      for repo <- [dir, source] do
        git!(repo, ~w(init -q -b main))
        write_snapshot(repo, %{"README.md" => "readme\n"})
        git!(repo, ~w(add README.md))
        git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      end

      git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, "vendor/lib"])
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))
      sub = Path.join(dir, "vendor/lib")

      write_snapshot(dir, first)
      write_snapshot(sub, sub_first)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/sub-first")
      write_snapshot(dir, second)
      write_snapshot(sub, sub_second)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/sub-second")

      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/sub-first")
      first_back = read_snapshot(dir) == first and read_snapshot(sub) == sub_first
      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/sub-second")
      second_back = read_snapshot(dir) == second and read_snapshot(sub) == sub_second

      Checkpoint.delete_ref(dir, "refs/hal-c2/test/sub-first")
      refs_gone = not Checkpoint.exists?(sub, "refs/hal-c2/test/sub-first")

      first_back and second_back and refs_gone
    after
      File.rm_rf!(dir)
      File.rm_rf!(source)
    end
  end

  # Upstream #24140: storage cleanup prunes a deleted thread's checkpoint refs unless a
  # standing thread still reads them, being forked from it (through any chain of forks,
  # deleted ones too); a subagent reads none of its parent's. The model says it from
  # the other side: a thread is needed when a fork of it stands or is itself needed.
  @tag timeout: max(60_000, HalC2.Prop.numtests(25) * @case_ms)
  property "pruning removes exactly the refs that only deleted threads need",
    numtests: HalC2.Prop.numtests(25) do
    forall threads <- lineage() do
      dir = scratch_dir()

      try do
        git!(dir, ~w(init -q -b main))
        # Git knows the empty tree without storing it.
        empty = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

        commit =
          String.trim(git!(dir, ~w(-c user.name=t -c user.email=t@t commit-tree -m c) ++ [empty]))

        for %{"id" => id} <- threads,
            do: git!(dir, ["update-ref", Checkpoint.ref(Checkpoint.scope_id(id), 1), commit])

        pruned = MapSet.new(Checkpoint.prunable_scopes(threads))

        expected =
          MapSet.new(
            for t <- threads,
                t["deletedAt"] && not needed?(t, threads),
                do: Checkpoint.scope_id(t["id"])
          )

        deleted = Checkpoint.prune(dir, pruned)

        kept =
          for %{"id" => id} <- threads,
              Checkpoint.exists?(dir, Checkpoint.ref(Checkpoint.scope_id(id), 1)),
              do: Checkpoint.scope_id(id)

        pruned == expected and deleted == MapSet.size(pruned) and
          MapSet.new(kept) ==
            MapSet.difference(MapSet.new(threads, &Checkpoint.scope_id(&1["id"])), pruned)
      after
        File.rm_rf!(dir)
      end
    end
  end

  defp needed?(thread, threads) do
    Enum.any?(threads, fn child ->
      get_in(child, ["lineage", "parentThreadId"]) == thread["id"] and
        get_in(child, ["lineage", "relationshipToParent"]) != "subagent" and
        (child["deletedAt"] == nil or needed?(child, threads))
    end)
  end

  # Up to 8 threads, each deleted or standing, the later ones forked from, or a
  # subagent or a plain child of, an earlier one.
  defp lineage do
    let links <-
          resize(
            8,
            list({boolean(), oneof([exactly(nil), {nat(), oneof(["fork", "subagent", nil])}])})
          ) do
      links
      |> Enum.with_index()
      |> Enum.map(fn {{deleted, link}, i} ->
        lineage =
          case link do
            {parent, relationship} when i > 0 ->
              %{"parentThreadId" => "t#{rem(parent, i)}", "relationshipToParent" => relationship}

            _ ->
              nil
          end

        %{
          "id" => "t#{i}",
          "deletedAt" => if(deleted, do: "2026-12-20T00:00:00Z"),
          "lineage" => lineage
        }
      end)
    end
  end

  defp sub_snapshot, do: oneof([exactly(%{}), snapshot()])

  defp sub_round_trip(first, second) do
    dir = scratch_dir()
    sub = Path.join(dir, "packages/app")
    File.mkdir_p!(sub)

    try do
      git!(dir, ~w(init -q -b main))
      File.write!(Path.join(dir, "root.txt"), "root\n")
      git!(dir, ~w(add root.txt))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))

      write_snapshot(sub, first)
      :ok = Checkpoint.capture(sub, "refs/hal-c2/test/sub-first")
      write_snapshot(sub, second)
      :ok = Checkpoint.capture(sub, "refs/hal-c2/test/sub-second")

      :ok = Checkpoint.restore(sub, "refs/hal-c2/test/sub-first")
      first_back = File.dir?(sub) and read_snapshot(sub) == first
      :ok = Checkpoint.restore(sub, "refs/hal-c2/test/sub-second")
      second_back = File.dir?(sub) and read_snapshot(sub) == second
      root_kept = File.read!(Path.join(dir, "root.txt")) == "root\n"

      first_back and second_back and root_kept
    after
      File.rm_rf!(dir)
    end
  end

  # A workspace: each pooled path is absent or holds one of a few contents.
  defp snapshot do
    let contents <- vector(length(@paths), content()) do
      @paths
      |> Enum.zip(contents)
      |> Enum.reject(fn {_path, content} -> content == nil end)
      |> Map.new()
      |> Map.put(elem(@readme, 0), elem(@readme, 1))
    end
  end

  defp inside(snapshot), do: Map.delete(snapshot, "docs/e.md")

  defp content do
    oneof([exactly(nil), "", "x\n", "one\ntwo\n", "no newline", "ünïcode\n"])
  end

  defp round_trip(first, second) do
    dir = scratch_dir()

    try do
      git!(dir, ~w(init -q -b main))
      write_snapshot(dir, %{"README.md" => "readme\n"})
      git!(dir, ~w(add README.md))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))

      # Something of the user's own is staged while the checkpoints are taken.
      File.write!(Path.join(dir, "staged.txt"), "staged\n")
      git!(dir, ~w(add staged.txt))

      write_snapshot(dir, first)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/first")
      write_snapshot(dir, second)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/second")

      staged_kept = git!(dir, ~w(diff --cached --name-only)) == "staged.txt\n"

      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/first")
      first_back = read_snapshot(dir) == first
      :ok = Checkpoint.restore(dir, "refs/hal-c2/test/second")
      second_back = read_snapshot(dir) == second

      staged_kept and first_back and second_back
    after
      File.rm_rf!(dir)
    end
  end

  # Makes the worktree hold exactly `snapshot` (besides `.git` and the staged
  # file, which a restore also removes once it is not in a snapshot, so it is
  # only written before the captures, never expected back).
  defp some_beside,
    do: let(some <- resize(3, list(oneof([@tag_file | @beside]))), do: Enum.uniq(some))

  # What is in the workspace at one moment: each path's content, `{:large, text}` for a
  # file over the bound that starts with `text`.
  defp beside do
    let {tag, contents} <-
          {frequency([{3, @signature}, {1, "no tag\n"}, {2, nil}]),
           vector(
             length(@beside),
             frequency([{2, nil}, {4, content()}, {2, {:large, oneof(["one", "two"])}}])
           )} do
      [{@tag_file, tag} | Enum.zip(@beside, contents)]
      |> Enum.reject(fn {_path, content} -> content == nil end)
      |> Map.new()
    end
  end

  defp left_out_round_trip(tracked, first, now) do
    dir = scratch_dir()
    ref = "refs/hal-c2/test/first"
    undo = "refs/hal-c2/test/undo"

    try do
      git!(dir, ~w(init -q -b main))
      identify(dir)
      write_beside(dir, Map.new(["README.md" | tracked], &{&1, "committed\n"}))
      commit_all(dir)

      write_beside(dir, first)
      :ok = Checkpoint.capture(dir, ref)
      left_then = left_out(first, tracked)
      # A tracked file is captured, inside a cache too.
      captured =
        Map.reject(first, fn {path, _} -> path not in tracked and left?(left_then, path) end)

      recorded = Checkpoint.left_out(dir, ref) == Enum.sort_by(left_then, &elem(&1, 1))
      listed = git!(dir, ~w(ls-tree -r --name-only #{ref})) |> String.split("\n", trim: true)
      holds = Enum.sort(listed -- ["README.md"]) == Enum.sort(Map.keys(captured))

      write_beside(dir, now)
      :ok = Checkpoint.capture(dir, undo)
      {:ok, told} = Checkpoint.restore_keeping(dir, ref)

      # As they were: what a checkpoint would leave out now, and what the first left out
      # and is still there. All else is as the checkpoint has it.
      left_now = left_out(now, tracked)
      unsure = unsure(first, left_then, tracked)

      kept =
        for path <- [@tag_file | @beside],
            path in unsure or
              (path not in tracked and
                 (left?(left_now, path) or (left?(left_then, path) and Map.has_key?(now, path)))),
            do: path

      expected = Map.merge(Map.drop(captured, kept), Map.take(now, kept))
      restored = read_beside(dir) == expected
      named = for path <- kept, Map.has_key?(now, path), not left?(told, path), do: path

      :ok = Checkpoint.restore(dir, undo)
      unsure = unsure(now, left_now, tracked)
      undone = Map.drop(read_beside(dir), unsure) == Map.drop(now, unsure)

      recorded and holds and restored and named == [] and undone
    after
      File.rm_rf!(dir)
    end
  end

  # Tracked files a checkpoint of `files` lacks inside a cache it left out: it cannot tell
  # one deleted before it from one git did not track then, so a restore removes neither.
  defp unsure(files, left, tracked),
    do: for(path <- tracked, left?(left, path), not Map.has_key?(files, path), do: path)

  # What a checkpoint of `files` leaves out, the `tracked` paths apart.
  defp left_out(files, tracked) do
    cache =
      if files[@tag_file] == @signature and @tag_file not in tracked,
        do: [{:cache, @cache}],
        else: []

    large =
      for {path, {:large, _}} <- files, path not in tracked, not left?(cache, path) do
        {:large, path}
      end

    # A cache with nothing but tracked files beside its tag is still one.
    cache ++ large
  end

  defp left?(entries, path) do
    Enum.any?(entries, fn {_, left} -> path == left or String.starts_with?(path, left <> "/") end)
  end

  defp write_beside(dir, files) do
    for path <- [@tag_file | @beside], do: File.rm(Path.join(dir, path))

    for {path, content} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))

      case content do
        {:large, text} ->
          File.write!(full, text)
          {:ok, file} = :file.open(full, [:read, :write, :raw])
          {:ok, _} = :file.position(file, Checkpoint.LeftOut.max_file_bytes() + 1)
          # Sparse: it takes no room on the disk.
          :ok = :file.truncate(file)
          :ok = :file.close(file)

        text ->
          File.write!(full, text)
      end
    end
  end

  defp read_beside(dir) do
    for path <- [@tag_file | @beside],
        full = Path.join(dir, path),
        File.regular?(full),
        into: %{} do
      content = File.read!(full)

      if byte_size(content) > Checkpoint.LeftOut.max_file_bytes(),
        do: {path, {:large, binary_part(content, 0, 3)}},
        else: {path, content}
    end
  end

  defp write_snapshot(dir, snapshot) do
    for path <- @paths ++ ["README.md"], not Map.has_key?(snapshot, path) do
      File.rm(Path.join(dir, path))
    end

    for {path, content} <- snapshot do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end
  end

  defp read_snapshot(dir) do
    dir
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: false)
    |> Enum.filter(&File.regular?/1)
    |> Map.new(fn full -> {Path.relative_to(full, dir), File.read!(full)} end)
    |> Map.delete("staged.txt")
    # The nested repository's files are no part of any snapshot.
    |> Map.reject(fn {path, _content} -> String.starts_with?(path, "vendor/") end)
  end

  # A repository of the case's own. The OS pid keeps two runs that share a temporary
  # folder (two `mix prop` at once) apart: `unique_integer` starts over in every VM, and
  # one run's cleanup would remove the other's repository mid-case.
  defp scratch_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hal-c2-checkpoint-prop-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    dir
  end

  defp git!(dir, args) do
    {out, 0} = git(dir, args)
    out
  end

  # Without the developer's own settings: some change what a pull or a rebase does.
  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: env)
  end
end

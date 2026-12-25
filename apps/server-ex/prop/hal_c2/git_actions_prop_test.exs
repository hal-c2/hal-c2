defmodule HalC2.GitActionsPropTest do
  @moduledoc """
  What a commit of picked files holds (`HalC2.GitActions`), in a repository whose files
  are clean, changed, new, deleted, renamed, staged or half staged, while another process
  stages a file between any two of the MC's git commands:

  - the commit changes exactly the picked files that differ from the last commit, a picked
    rename with the path it left, each as it is in the working tree, whatever was staged
    beside them before or meanwhile (hal-c2#3777);
  - an action whose picked files have no change fails, and commits, pushes and branches
    nothing (hal-c2#3776);
  - either way the working tree is untouched; one that fails leaves what was staged as it
    was, and one that commits leaves nothing staged but that and what the commit holds;
  - a file of the MC's own, staged or not, is never committed.

  Each case runs in a real git repository of its own.
  """

  use ExUnit.Case, async: false
  use PropCheck
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.GitActions

  @moduletag capture_log: true
  # A case is some fifty git processes, about a second of them.
  @cases 60
  @case_ms 10_000

  @paths ["a.txt", "with space.txt", "src/b[1].txt", "src/deep/c.txt", ":d.txt"]
  @left "moved/old.txt"
  @moved "moved/new name.txt"
  @mc ".mc/access-token"
  @all @paths ++ [@left, @moved]

  # Each file's state: what the last commit, the index and the working tree hold of it.
  @states [
    absent: {nil, nil, nil},
    clean: {1, 1, 1},
    changed: {1, 1, 2},
    staged: {1, 2, 2},
    half_staged: {1, 2, 3},
    staged_and_undone: {1, 2, 1},
    deleted: {1, 1, nil},
    delete_staged: {1, nil, nil},
    untracked_again: {1, nil, 1},
    new: {nil, nil, 1},
    new_staged: {nil, 1, 1},
    new_half_staged: {nil, 1, 2},
    new_staged_and_gone: {nil, 1, nil}
  ]

  @tag timeout: max(60_000, HalC2.Prop.numtests(@cases) * @case_ms)
  property "a commit of picked files changes those that differ and nothing else",
    numtests: HalC2.Prop.numtests(@cases) do
    forall %{} = drawn <- repository() do
      HalC2.Prop.explain(fn -> holds?(drawn) end, fn -> drawn end)
    end
  end

  defp repository do
    let [
      states <- vector(length(@paths), oneof(Keyword.keys(@states))),
      rename <- oneof([:none, :staged, :edited, :remade]),
      picks <- vector(length(@all), boolean()),
      action <- oneof(["commit", "commit_push"]),
      feature? <- boolean(),
      # The git command before which the other process stages its file: any of the
      # action's hundred, or mostly one from the first look at what is staged on, as the
      # commit follows within the next sixteen.
      at <- frequency([{1, {:action, integer(1, 100)}}, {5, {:staged, integer(1, 16)}}]),
      # Not a file made again where a renamed one was: staging that ends the rename.
      intruder <- oneof([@mc | @all -- [@left]]),
      mc_staged? <- boolean()
    ] do
      %{
        files: @paths |> Enum.zip(states) |> Map.new(),
        rename: rename,
        picks: for({path, true} <- Enum.zip(@all, picks), do: path),
        action: action,
        feature?: feature?,
        at: at,
        intruder: intruder,
        mc_staged?: mc_staged?
      }
    end
  end

  # The three trees, `%{path => content}`, of a drawn repository.
  defp trees(drawn) do
    moved =
      case drawn.rename do
        :none -> []
        :staged -> [{@left, {1, nil, nil}}, {@moved, {nil, 1, 1}}]
        :edited -> [{@left, {1, nil, nil}}, {@moved, {nil, 1, 2}}]
        :remade -> [{@left, {1, nil, 3}}, {@moved, {nil, 1, 1}}]
      end

    files = Enum.map(drawn.files, fn {path, state} -> {path, @states[state]} end) ++ moved

    for side <- 0..2 do
      for {path, versions} <- files, version = elem(versions, side), into: %{} do
        {path, content(path, version)}
      end
    end
  end

  # Files are unlike each other, so git finds no rename but the drawn one, whose two
  # paths share their content.
  defp content(path, version) do
    name = if path in [@left, @moved] and version != 3, do: "moved", else: path
    lines = for i <- 1..12, do: "#{Base.encode16(:crypto.hash(:md5, "#{name} #{i}"))}\n"
    IO.iodata_to_binary([lines, "version #{version}\n"])
  end

  defp holds?(drawn) do
    {home, repo} = HalC2.Prop.scratch_repo("git-actions")

    try do
      [head, index, tree] = trees(drawn)
      lay_out(repo, head, index, tree)
      HalC2.Prop.put_env(:home, Path.join(repo, Path.dirname(@mc)))
      write(repo, %{@mc => "secret\n"})
      if drawn.mc_staged?, do: git!(repo, ["add", "-f", "--", @mc])

      known = Enum.filter(@all, &Enum.any?([head, index, tree], fn t -> is_map_key(t, &1) end))
      picks = Enum.filter(drawn.picks, &(&1 in known))
      # Naming no file at all commits everything, which is not this law's.
      picks == [] or acts?(drawn, home, repo, picks, head, tree)
    after
      HalC2.Prop.restore_env()
      File.rm_rf!(home)
    end
  end

  defp acts?(drawn, home, repo, picks, head, tree) do
    before = look(repo)
    stage_meanwhile(home, repo, drawn)

    result =
      GitActions.run(
        %{
          "actionId" => "a1",
          "cwd" => repo,
          "action" => drawn.action,
          "commitMessage" => "Picked",
          "featureBranch" => drawn.feature?,
          "filePaths" => picks
        },
        fn _event -> :ok end
      )

    HalC2.Prop.put_env(:git_command, "git")
    now = look(repo)

    left = if @moved in picks and drawn.rename != :none, do: [@left], else: []

    wanted =
      Enum.reduce(left ++ picks, head, fn path, wanted ->
        if path in picks and is_map_key(tree, path),
          do: Map.put(wanted, path, tree[path]),
          else: Map.delete(wanted, path)
      end)

    staging = fn look -> Map.take(look.index, @all -- [drawn.intruder]) end

    checks =
      [tree: now.tree == before.tree] ++
        if wanted == head do
          [
            refused: match?({:error, "None of the chosen files" <> _}, result),
            staging: staging.(now) == staging.(before),
            nothing_done:
              {now.head, now.refs, now.pushed} == {before.head, before.refs, before.pushed}
          ]
        else
          [
            done: match?({:ok, %{"commit" => %{"status" => "created"}}}, result),
            on_top: now.parents == [before.head],
            holds: now.committed == Map.new(wanted, fn {path, text} -> {path, blob(text)} end),
            staged: Enum.all?(staging.(now), &(&1 in staging.(before) or &1 in now.committed)),
            branched: now.branch != "main" == drawn.feature?,
            pushed:
              if(drawn.action == "commit_push",
                do: now.pushed[now.branch] == now.head,
                else: now.pushed == before.pushed
              )
          ]
        end

    failed = for {name, false} <- checks, do: name

    if failed != [],
      do: IO.puts("\n#{inspect(failed)}: #{inspect(result)}\npicked #{inspect(picks)}")

    failed == []
  end

  # --- the repository ----------------------------------------------------------------

  defp lay_out(repo, head, index, tree) do
    git!(repo, ~w(rm -q a.txt))
    # A file of its own keeps the last commit from being empty.
    write(repo, Map.put(head, "kept.txt", "kept\n"))
    git!(repo, ~w(add -A))
    git!(repo, ~w(commit -q -m files))
    git!(repo, ~w(push -q origin main))

    become(repo, index)
    git!(repo, ~w(add -A))
    become(repo, tree)
  end

  # Makes the drawn files of the working tree those of `files`.
  defp become(repo, files) do
    for path <- @all, not is_map_key(files, path), do: File.rm(Path.join(repo, path))
    write(repo, files)
  end

  defp write(repo, files) do
    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, path)))
      File.write!(Path.join(repo, path), content)
    end
  end

  # Stands in for git, and stages the intruder's file right before the `at`th command,
  # counted from the first of the action or the first that reads what is staged.
  defp stage_meanwhile(home, repo, %{at: {from, at}} = drawn) do
    count = Path.join(home, "commands")
    script = Path.join(home, "git-and-another")
    File.write!(count, "")

    File.write!(script, """
    #!/bin/sh
    case "#{from} $* $(cat #{sh(count)})" in
      action*|*"diff --cached"*|*x) printf x >> #{sh(count)} ;;
    esac
    if [ "$(wc -c < #{sh(count)})" -eq #{at} ]; then
      (
        unset GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
        unset GIT_TRACE2_EVENT
        git -C #{sh(repo)} --literal-pathspecs add -f -A -- #{sh(drawn.intruder)}
      ) >/dev/null 2>&1 3>&-
    fi
    exec git "$@"
    """)

    File.chmod!(script, 0o755)
    HalC2.Prop.put_env(:git_command, script)
  end

  defp look(repo) do
    [head | parents] = repo |> git!(~w(log -1 --format=%H%n%P)) |> String.split()

    %{
      head: head,
      parents: parents,
      branch: String.trim(git!(repo, ~w(branch --show-current))),
      refs: refs(repo, "refs/heads"),
      pushed: refs(Path.join(Path.dirname(repo), "origin.git"), "refs/heads"),
      committed: repo |> git!(~w(ls-tree -r -z HEAD)) |> entries() |> Map.delete("kept.txt"),
      index: repo |> git!(~w(ls-files -s -z)) |> entries(),
      tree: Map.new(@all, &{&1, File.read(Path.join(repo, &1))})
    }
  end

  defp refs(repo, under) do
    for line <-
          repo
          |> git!(["for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", under])
          |> String.split("\n", trim: true),
        [sha, name] = String.split(line, " ", parts: 2),
        into: %{},
        do: {name, sha}
  end

  # `path => blob` of `ls-tree` and `ls-files -s`, NUL-separated.
  defp entries(out) do
    for line <- String.split(out, <<0>>, trim: true), into: %{} do
      [about, path] = String.split(line, "\t", parts: 2)
      {path, Regex.run(~r/[0-9a-f]{40}/, about) |> hd()}
    end
  end

  defp blob(text),
    do: Base.encode16(:crypto.hash(:sha, ["blob #{byte_size(text)}", 0, text]), case: :lower)

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end
end

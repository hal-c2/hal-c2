defmodule HalC2.WorktreeReattachPropTest do
  @moduledoc """
  A worktree folder left without its checkout gets one again
  (`HalC2.Vcs.reattach_worktree/4`): whatever files are in it, whatever became of its
  branch, whether an MC stopped halfway through this before, and whichever git command
  fails. No file in the folder changes either way, and asked to fill it, for a turn, the
  branch's files it lacks are checked out into it. It ends as the branch's only worktree,
  with the files as changes to it, or as it was: no `.git`, nothing left beside it, no
  worktree registered and the branches as they were, so that the next try can work.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Vcs

  @tracked %{"a.txt" => "a\n", "src/b.txt" => "b\n"}

  defp folder do
    let {files, branch, stopped, fails, fill} <-
          {list({oneof(~w(a.txt src/b.txt new.txt) ++ ["src/þ ð.txt"]), oneof(~w(a b c))}),
           oneof([:kept, :kept, :gone, :taken, :blocked]), boolean(),
           oneof([nil, nil, "worktree add", "reset -q", "worktree repair", "checkout-index"]),
           boolean()} do
      # The one that stopped held the branch, so nothing else came of it.
      {Map.new(files, fn {name, text} -> {name, text <> "\n"} end), branch,
       stopped and branch == :kept,
       if(not fill and fails == "checkout-index", do: nil, else: fails), fill}
    end
  end

  property "a folder without its checkout gets one, or stays as it was",
    numtests: HalC2.Prop.numtests(100) do
    forall {files, branch, stopped, fails, fill} = generated <- folder() do
      dir = HalC2.Prop.scratch_home("worktree-reattach")
      [root, path] = for name <- ["repo", "worktrees/left"], do: Path.join(dir, name)
      git = &git!(root, &1)
      write(root, @tracked)
      git.(~w(init -q -b main))
      git.(~w(add .))
      git.(~w(-c user.email=t@t -c user.name=t commit -q -m init))
      git.(~w(branch left))
      write(path, files)

      case branch do
        :kept -> :ok
        :gone -> git.(~w(branch -q -D left))
        :taken -> git.(["worktree", "add", "-q", Path.join(dir, "taken"), "left"])
        :blocked -> git.(~w(branch -q -m left left/next))
      end

      before = {branches(root), worktrees(root)}

      if stopped do
        beside = path <> ".hal-c2-checkout"
        git.(["worktree", "add", "-q", "--no-checkout", "--lock", beside, "left"])
      end

      HalC2.Prop.put_env(:git_command, failing(dir, fails))
      # A folder that lacks nothing is not filled.
      fails = if fails == "checkout-index" and lacks(files) == [], do: nil, else: fails
      whole = if fill, do: Map.merge(@tracked, files), else: files
      first = Vcs.reattach_worktree(root, "left", path, fill: fill)
      seen = {branches(root), worktrees(root)}
      kept? = read(path) in [files, whole] and Path.wildcard(path <> ".*") == []
      HalC2.Prop.put_env(:git_command, "git")

      possible? = branch in [:kept, :gone]

      right? =
        if possible? and fails == nil do
          match?({:ok, _}, first) and attached?(root, path, whole)
        else
          match?({:error, _}, first) and seen == before and
            not File.exists?(Path.join(path, ".git"))
        end

      # A failure does not stand in the way of the next try.
      again? =
        fails == nil or not possible? or
          (match?({:ok, _}, Vcs.reattach_worktree(root, "left", path, fill: fill)) and
             attached?(root, path, whole))

      File.rm_rf!(dir)

      (kept? and right? and again?)
      |> when_fail(
        IO.inspect({generated, first, before, seen, kept?, right?, again?},
          label: "folder, answer, before, after, files kept, right, again"
        )
      )
      |> aggregate([{branch, fails, fill}])
    end
  end

  defp lacks(files), do: Map.keys(@tracked) -- Map.keys(files)

  defp attached?(root, path, files) do
    changed = for {name, text} <- @tracked, files[name] != text, do: name

    read(path) == files and
      git!(path, ~w(symbolic-ref --short HEAD)) == "left\n" and
      git!(path, ~w(rev-parse HEAD)) == git!(root, ~w(rev-parse main)) and
      lines(git!(path, ~w(ls-files))) == Map.keys(@tracked) and
      lines(git!(path, ~w(diff --name-only))) == Enum.sort(changed) and
      worktrees(root) == ["worktree #{root}", "worktree #{path}"]
  end

  defp branches(root), do: git!(root, ~w(for-each-ref refs/heads))

  # With a line of its own for one that is locked or that a prune would take.
  defp worktrees(root) do
    for line <- lines(git!(root, ~w(worktree list --porcelain))),
        line =~ ~r/^(worktree|locked|prunable)/,
        do: line
  end

  defp write(dir, files) do
    File.mkdir_p!(dir)

    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, name)))
      File.write!(Path.join(dir, name), text)
    end
  end

  defp read(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        name = Path.relative_to(path, dir),
        name != ".git",
        into: %{},
        do: {name, File.read!(path)}
  end

  defp failing(_dir, nil), do: "git"

  defp failing(dir, command) do
    path = Path.join(dir, "git-failing")
    File.write!(path, ~s|#!/bin/sh\ncase "$*" in *"#{command}"*) exit 1;; esac\nexec git "$@"\n|)
    File.chmod!(path, 0o755)
    path
  end

  defp lines(text), do: String.split(text, "\n", trim: true)

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end

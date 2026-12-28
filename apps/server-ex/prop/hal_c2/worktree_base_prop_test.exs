defmodule HalC2.WorktreeBasePropTest do
  @moduledoc """
  Where a new worktree starts when its saved base may be gone
  (`HalC2.WorktreeSetup.usable_base/3`): the saved base while it resolves to a commit,
  else the remote's default branch while the remote's HEAD names one that is still
  there, else the checkout's current commit; with none of them the saved base stays,
  and the checkout fails as it would have. Only local refs are read: the remote here is
  a path that does not exist, so a fetch asked for always fails and changes nothing.

  And the base of a worktree nobody chose one for (`HalC2.WorktreeSetup.default_base/1`):
  the remote's default branch, else its main or master, else the checkout's own, else
  "main", which the rule above takes to the checkout's current commit.

  And when a launch asked for now is refused (`HalC2.WorktreeSetup.check_remote_base/2`):
  only when it fetches first, nothing in the checkout but the remote's copy can start
  it, and a remote that answers has no such branch. What a copy that is here was copied from
  the remote's fetch rules say, whatever they are: git's own, one naming the branch, a pull
  request checkout's, whose `*` stands for nothing in it, or one that copies it from another
  name or from no branch at all (`refs/pull/*`).
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.WorktreeSetup

  defp state do
    let {commits, remote, head, saved, fetch} <-
          {boolean(), oneof(~w(origin upstream)), oneof([:none, :no_head, :live, :dangling]),
           oneof([:branch, :tracking, :deleted, :deleted_tracking]), boolean()} do
      # A repository with no commit has no refs to point at, only names.
      if commits,
        do: {commits, remote, head, saved, fetch},
        else:
          {commits, remote, if(head == :live, do: :dangling, else: head),
           if(saved in [:branch, :tracking], do: :deleted, else: saved), fetch}
    end
  end

  property "a saved base gives way to the remote default, then the checkout",
    numtests: HalC2.Prop.numtests(100) do
    forall {commits, remote, head, saved, fetch} = generated <- state() do
      root = HalC2.Prop.scratch_home("worktree-base")
      git = &git!(root, &1)
      git.(~w(init -q -b main))

      if commits do
        git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
        git.(~w(branch saved))
      end

      if head != :none, do: git.(["remote", "add", remote, Path.join(root, "gone")])

      case head do
        :live ->
          git.(["update-ref", "refs/remotes/#{remote}/trunk", "HEAD"])
          git.(["symbolic-ref", "refs/remotes/#{remote}/HEAD", "refs/remotes/#{remote}/trunk"])

        :dangling ->
          git.(["symbolic-ref", "refs/remotes/#{remote}/HEAD", "refs/remotes/#{remote}/old"])

        _ ->
          :ok
      end

      if commits and saved == :tracking and head != :none,
        do: git.(["update-ref", "refs/remotes/#{remote}/saved", "HEAD"])

      ref =
        case saved do
          :branch -> "saved"
          :tracking when head != :none -> "#{remote}/saved"
          :tracking -> "saved"
          :deleted -> "release/old"
          :deleted_tracking -> "#{remote}/release/old"
        end

      sha = if commits, do: git.(~w(rev-parse HEAD)) |> String.trim()
      used = WorktreeSetup.usable_base(root, ref, %{"baseRef" => ref, "startFromOrigin" => fetch})
      File.rm_rf!(root)

      expected =
        cond do
          saved in [:branch, :tracking] -> ref
          head == :live -> "#{remote}/trunk"
          commits -> sha
          true -> ref
        end

      (used == expected)
      |> when_fail(
        IO.inspect({generated, ref, used, expected}, label: "state, ref, used, expected")
      )
    end
  end

  defp default do
    {oneof([:none, "origin", "upstream"]), oneof([:none, "trunk", "main", "gone"]),
     list(oneof(~w(main master))), list(oneof(~w(main master)))}
  end

  property "a base nobody chose is the remote's default, its main or master, then the checkout's",
    numtests: HalC2.Prop.numtests(80) do
    forall {remote, head, copies, locals} = generated <- default() do
      root = HalC2.Prop.scratch_home("default-base")
      git = &git!(root, &1)
      git.(~w(init -q -b work))
      git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
      for branch <- Enum.uniq(locals), do: git.(["branch", branch])

      if remote != :none do
        git.(["remote", "add", remote, Path.join(root, "gone")])
        there = if head in ["trunk", "main"], do: [head | copies], else: copies
        for branch <- there, do: git.(["update-ref", "refs/remotes/#{remote}/#{branch}", "HEAD"])

        if head != :none,
          do:
            git.([
              "symbolic-ref",
              "refs/remotes/#{remote}/HEAD",
              "refs/remotes/#{remote}/#{head}"
            ])
      end

      found = WorktreeSetup.default_base(root)
      File.rm_rf!(root)

      expected =
        cond do
          remote != :none and head in ["trunk", "main"] -> "#{remote}/#{head}"
          remote != :none and "main" in copies -> "#{remote}/main"
          remote != :none and "master" in copies -> "#{remote}/master"
          "main" in locals -> "main"
          "master" in locals -> "master"
          true -> "main"
        end

      (found == expected)
      |> when_fail(IO.inspect({generated, found, expected}, label: "state, found, expected"))
    end
  end

  # Mostly launches the remote's answer decides, from a copy its rules say the source of.
  defp launch do
    {frequency([{1, :bare}, {2, :tracking}]), oneof([:none, :branch, :tag]), mostly(true),
     oneof([:nothing, :source, :branch]), frequency([{4, :answers}, {1, :gone}]), mostly(true),
     mostly(false), rule()}
  end

  defp mostly(value), do: frequency([{4, value}, {1, not value}])

  # A fetch rule and the ref of the remote it copies to `refs/remotes/origin/topic`. `*` may
  # stand in the middle of a name, and for nothing.
  defp rule do
    let cut <- integer(0, 5) do
      {before, rest} = String.split_at("topic", cut)
      copy = "refs/remotes/origin/"

      oneof([
        {"+refs/heads/*:#{copy}*", "refs/heads/topic"},
        {"+refs/heads/topic:#{copy}topic", "refs/heads/topic"},
        {"+refs/heads/#{before}*#{rest}:#{copy}#{before}*#{rest}", "refs/heads/topic"},
        # The one `HalC2.PullRequests.Checkout` adds.
        {"+refs/h*eads/topic:#{copy}#{before}*#{rest}", "refs/heads/topic"},
        {"+refs/heads/old-#{before}*:#{copy}#{before}*", "refs/heads/old-topic"},
        {"+refs/pull/*/head:#{copy}*", "refs/pull/topic/head"},
        {"+refs/pull/topic*/head:#{copy}#{before}*#{rest}", "refs/pull/topic/head"}
      ])
    end
  end

  property "a launch is refused only when the remote alone could start it and has not the branch",
    numtests: HalC2.Prop.numtests(120) do
    forall {form, local, copy, there, remote, fetch, saved, {rule, source}} = generated <-
             launch() do
      dir = HalC2.Prop.scratch_home("remote-base")
      [root, bare] = for name <- ~w(repo origin.git), do: Path.join(dir, name)
      File.mkdir_p!(root)
      git = &git!(root, &1)
      git.(~w(init -q -b main))
      git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
      git.(["init", "-q", "--bare", bare])
      git.(["remote", "add", "origin", bare])
      git.(~w(push -q origin main))
      git.(["config", "remote.origin.fetch", rule])
      # The rules say what a copy here came from; without one the launch asks for the branch.
      wanted = if form == :tracking and copy, do: source, else: "refs/heads/topic"
      held = %{nothing: nil, source: source, branch: "refs/heads/topic"}[there]
      if held, do: git.(["push", "-q", "origin", "main:#{held}"])

      # A push leaves a copy too, which a prune or another clone's push would not.
      if copy,
        do: git.(~w(update-ref refs/remotes/origin/topic HEAD)),
        else: git.(~w(update-ref -d refs/remotes/origin/topic))

      if local != :none, do: git.([to_string(local), "topic"])
      if remote == :gone, do: File.rm_rf!(bare)

      base = if form == :bare, do: "topic", else: "origin/topic"

      strategy = %{
        "type" => "worktree",
        "baseRef" => base,
        "startFromOrigin" => fetch,
        "fallbackBase" => saved
      }

      checked = WorktreeSetup.check_remote_base(root, strategy)
      File.rm_rf!(dir)

      refused? = fetch and not saved and remote == :answers and held != wanted
      refused? = refused? and (form == :tracking or local == :none)

      right? =
        case checked do
          :ok ->
            not refused?

          {:error, message} ->
            lost = if copy, do: "has deleted", else: "does not have"
            refused? and message =~ ~s("origin/topic", a branch the remote "origin" #{lost}.)
        end

      when_fail(
        right?,
        IO.inspect({generated, checked, refused?}, label: "state, answer, refused")
      )
    end
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end

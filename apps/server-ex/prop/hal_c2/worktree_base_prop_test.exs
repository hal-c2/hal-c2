defmodule HalC2.WorktreeBasePropTest do
  @moduledoc """
  Where a new worktree starts when its saved base may be gone
  (`HalC2.WorktreeSetup.usable_base/3`): the saved base while it resolves to a commit,
  else the remote's default branch while the remote's HEAD names one that is still
  there, else the checkout's current commit; with none of them the saved base stays,
  and the checkout fails as it would have. Only local refs are read: the remote here is
  a path that does not exist, so a fetch asked for always fails and changes nothing.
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

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end

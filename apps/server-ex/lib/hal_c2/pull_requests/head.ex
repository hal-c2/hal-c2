defmodule HalC2.PullRequests.Head do
  @moduledoc """
  Where a local branch's pull request would come from: the branch name it has on the
  host and the repository holding it. `--head` on the host matches any fork's branch
  of that name, so a pull request is the branch's only when its head is this one
  (`matches?/2`).

  Ported from T3 Code's `resolveLookupHeadContext`, `isUnpublishedBranch` and
  `matchesBranchHeadContext` (apps/server/src/git/GitManager.ts).
  """

  alias HalC2.Git

  @doc """
  The head of `branch` in checkout `cwd`: `%{head, remote, repository, cross?,
  identity}`, where `repository` is the `owner/name` of `remote` when its URL names one,
  `cross?` says it is not the primary remote's repository, and `identity` (the remote's
  URL and the head) changes when the branch is pushed somewhere else. `:unpublished` when the branch tracks
  nothing and no remote holds a branch of its name, so it cannot have a pull request
  yet. `:cut_from_base` when it tracks the branch it was cut from (the default branch, or
  the base recorded for it, `HalC2.Git.base_branch/2`) and no remote holds it under its
  own name, so that branch's pull requests are not its.
  """
  def context(cwd, branch) do
    case Git.upstream(cwd, branch) do
      %{remote: remote, ref: ref} when is_binary(remote) ->
        name = String.replace_prefix(ref, remote <> "/", "")

        if name != branch and (default?(cwd, name) or base?(cwd, branch, remote, name)) do
          case tracking_remote(cwd, branch, remote) do
            nil -> :cut_from_base
            holder -> head(cwd, branch, holder)
          end
        else
          head(cwd, name, remote)
        end

      _ ->
        case tracking_remote(cwd, branch, nil) do
          nil ->
            if remote_refs?(cwd),
              do: :unpublished,
              else: head(cwd, branch, Git.primary_remote(cwd))

          holder ->
            head(cwd, branch, holder)
        end
    end
  end

  @doc """
  Whether pull request `pr` (`headRef`, `crossRepository` and, when known, `headOwner`
  and `headRepository`) comes from head `context`: the same branch name, and a fork's
  only when the context is that fork.
  """
  def matches?(pr, %{head: head} = context) do
    # No `headRef` at all: the host's own `--head` filter stands.
    pr["headRef"] in [head, nil] and
      if pr["crossRepository"] == true,
        do: context.cross? and same_owner?(pr, context.repository),
        else: not context.cross?
  end

  defp same_owner?(pr, repository) do
    case {pr["headOwner"], repository && String.split(repository, "/")} do
      {owner, [expected_owner, expected_name]} when is_binary(owner) ->
        String.downcase(owner) == String.downcase(expected_owner) and
          (not is_binary(pr["headRepository"]) or
             String.downcase(pr["headRepository"]) == String.downcase(expected_name))

      _ ->
        true
    end
  end

  defp head(cwd, name, remote) do
    url = remote && url(cwd, remote)
    parsed = url && HalC2.PullRequests.parse_remote(url)
    repository = parsed && parsed.repository
    primary = Git.primary_remote(cwd)
    primary = if primary == remote, do: repository, else: primary && repository(url(cwd, primary))

    %{
      identity: "#{url}\n#{name}",
      head: name,
      remote: remote,
      repository: repository,
      host: parsed && parsed.host,
      cross?:
        repository != nil and primary != nil and
          String.downcase(repository) != String.downcase(primary)
    }
  end

  defp url(cwd, remote) do
    case Git.ok(cwd, ["remote", "get-url", "--", remote]) do
      {:ok, url} -> String.trim(url)
      _ -> nil
    end
  end

  defp repository(nil), do: nil

  defp repository(url) do
    case HalC2.PullRequests.parse_remote(url) do
      %{repository: repository} -> repository
      _ -> nil
    end
  end

  defp default?(cwd, name) do
    default =
      with remote when is_binary(remote) <- Git.primary_remote(cwd),
           prefix = "refs/remotes/#{remote}/",
           {:ok, ^prefix <> branch} <- Git.ok(cwd, ["symbolic-ref", prefix <> "HEAD"]) do
        String.trim(branch)
      else
        _ -> nil
      end

    name == default or (default == nil and name in ["main", "master"])
  end

  # Whether `name` on the primary remote is the base recorded for `branch` when it was
  # cut. The same name on a fork is a fork's pull request checked out: that one is its head.
  defp base?(cwd, branch, remote, name) do
    with ^remote <- Git.primary_remote(cwd),
         {:ok, base} <- Git.ok(cwd, ["config", "--get", "branch.#{branch}.gh-merge-base"]),
         do: String.trim(base) in [name, "#{remote}/#{name}"],
         else: (_ -> false)
  end

  # The remote holding a branch named `branch`: `preferred`, then origin, then the first.
  defp tracking_remote(cwd, branch, preferred) do
    remotes = Git.remotes(cwd)

    [preferred, "origin" | remotes]
    |> Enum.filter(&(&1 in remotes))
    |> Enum.uniq()
    |> Enum.find(
      &match?(
        {:ok, _},
        Git.ok(cwd, ["show-ref", "--verify", "--quiet", "refs/remotes/#{&1}/#{branch}"])
      )
    )
  end

  # A repository tracking no remote branch at all cannot tell an unpublished branch.
  defp remote_refs?(cwd) do
    case Git.ok(cwd, ["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"]) do
      {:ok, out} -> String.trim(out) != ""
      _ -> false
    end
  end
end

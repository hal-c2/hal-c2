defmodule HalC2.Review.Commits do
  @moduledoc """
  The commits a review picks from and shows (`HalC2.Review`): those a branch has over its
  base, and one found by its hash, with the commit its changes are counted from. Each is a
  `ReviewCommit` of `packages/contracts/src/review.ts`.

  Everything is read from what the checkout has: git fetches nothing, not even what a
  partial clone left out (`env/0`).
  """

  alias HalC2.{Git, OneLine}

  @limit 100
  @subject_max 300
  @author_max 100
  # A hundred commits come to some tens of kilobytes.
  @list_max 1024 * 1024
  @hash ~r/\A[0-9a-f]{4,64}\z/i

  # `%P` is the parents git goes by, none for a commit it records as a shallow clone's edge.
  # A repository's own `log.showSignature` would run the program its config names.
  @log ~w(log -z --no-show-signature --no-notes --encoding=UTF-8 --format=%H%x00%P%x00%s%x00%an%x00%cI)
  @fields 5

  @doc "What git is run with here, `HalC2.Git.run/3`'s `:env`: no object is fetched."
  def env, do: [{"GIT_NO_LAZY_FETCH", "1"}]

  @doc """
  The commits HEAD has and `base` lacks, newest first, a hundred at most:
  `{:ok, commits, more?}`. A base that is no commit here, or has none in common with HEAD,
  is `{:error, reason}`, as every commit of the repository would be listed.
  """
  @spec since(Path.t(), String.t()) :: {:ok, [map], boolean} | {:error, String.t()}
  def since(root, base) do
    with :ok <- in_common(root, base),
         {:ok, %{status: 0} = log} <-
           Git.run(
             root,
             @log ++ ["--max-count=#{@limit + 1}", "--end-of-options", "#{base}..HEAD", "--"],
             env: env(),
             max_bytes: @list_max
           ) do
      commits = parse(log.out)

      {:ok, commits |> Enum.take(@limit) |> Enum.map(& &1.commit),
       log.truncated or length(commits) > @limit}
    else
      {:ok, %{err: err}} -> {:error, "Could not list the commits: #{said(err)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp in_common(root, base) do
    case Git.run(root, ["merge-base", "--end-of-options", base, "HEAD"], env: env()) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{status: 1}} -> {:error, "This branch and #{base} have no commit in common."}
      {:ok, %{err: err}} -> {:error, "Could not compare with #{base}: #{said(err)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The commit `hash` names, whole or its first characters (four at least), wherever it is in
  the repository: `{:ok, %{commit: commit, parent: parent}}`, `parent` the first one's hash
  and nil for a commit that has none. A branch or tag of that name is not looked at.

  `{:error, {reason, detail}}` when it cannot be shown, `reason` a
  `ReviewCommitUnavailableReason`; `{:error, detail}` when git fails.
  """
  @spec find(Path.t(), term) ::
          {:ok, %{commit: map, parent: String.t() | nil}}
          | {:error, {String.t(), String.t()} | String.t()}
  def find(root, hash) do
    with {:ok, sha} <- full_hash(root, hash),
         {:ok, out} <-
           git(root, @log ++ ["--no-walk", "--end-of-options", sha, "--"], max_bytes: @list_max),
         [%{commit: commit, parents: parents}] <- parse(out),
         {:ok, parent} <- parent(root, sha, parents) do
      {:ok, %{commit: commit, parent: parent}}
    else
      [] -> {:error, "Could not read commit #{hash}."}
      error -> error
    end
  end

  # `--disambiguate` lists the objects a hash can be short for, and never takes it for a ref.
  defp full_hash(root, hash) do
    if is_binary(hash) and hash =~ @hash do
      with {:ok, objects} <- git(root, ["rev-parse", "--disambiguate=#{hash}"]),
           {:ok, commits} <- commits_among(root, objects) do
        case commits do
          [sha] ->
            {:ok, sha}

          [] ->
            {:error, {"commit-not-found", "This checkout does not have the commit #{hash}."}}

          _ ->
            {:error,
             {"ambiguous-hash",
              "#{length(commits)} commits start with #{hash}. Give more of its hash."}}
        end
      end
    else
      {:error, {"commit-not-found", "A commit is named by its hash."}}
    end
  end

  defp commits_among(root, objects) do
    with {:ok, out} <-
           git(root, ["cat-file", "--batch-check=%(objecttype) %(objectname)"], input: objects),
         do: {:ok, for("commit " <> sha <- String.split(out, "\n"), do: sha)}
  end

  # The parent is read from the commit as it was made. Git hides it for a commit it records
  # as shallow, among them a first commit a shallow clone happens to reach, which has none.
  # One recorded so can still be compared when its parent came with another branch.
  defp parent(root, sha, parents) do
    with {:ok, made} <- git(root, ["cat-file", "commit", sha], max_bytes: 4_096),
         [_, parent] <- Regex.run(~r/\Atree [0-9a-f]+\nparent ([0-9a-f]+)\n/, made),
         {:ok, []} <- commits_among(root, parent <> "\n") do
      if parents == "",
        do:
          {:error,
           {"parent-missing",
            "This checkout is a shallow clone that ends at this commit, so there is nothing to compare it with."}},
        else: {:error, "The commit before #{sha} is missing from this repository."}
    else
      nil -> {:ok, nil}
      {:ok, [parent]} -> {:ok, parent}
      {:error, _reason} = error -> error
    end
  end

  # A record cut short at the output's limit is left out.
  defp parse(out) do
    for [sha, parents, subject, author, at] <-
          out |> String.split(<<0>>) |> Enum.drop(-1) |> Enum.chunk_every(@fields),
        do: %{
          parents: parents,
          commit: %{
            "sha" => sha,
            "subject" => OneLine.text(subject, @subject_max),
            "authorName" => OneLine.text(author, @author_max),
            "committedAt" => at
          }
        }
  end

  defp git(root, args, opts \\ []) do
    case Git.ok(root, args, [env: env()] ++ opts) do
      {:ok, out} -> {:ok, out}
      {:error, {_status, err}} -> {:error, "Could not read the commit: #{said(err)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "What git said of a failure, as one line to show."
  def said(err), do: OneLine.text(err, 300)
end

defmodule HalC2.SourceControl.CommitLink do
  @moduledoc """
  Whether a web address is that of a commit of a repository a checkout has a remote for.
  Which hosts there are is never asked: the address has to name one of the remotes'
  repositories (`HalC2.RepositoryKey`), on the same server, so a self-hosted one needs no
  settings. An address is only taken apart, never fetched.

  Read are GitHub's, Forgejo's, Gitea's, GitCafe's and Azure DevOps' `/commit/<hash>`,
  GitLab's `/-/commit/<hash>` and Bitbucket Cloud's `/commits/<hash>`, and a commit inside
  a pull request's address. A list of commits, a range, or a `.patch` is none.
  """

  alias HalC2.{Git, RepositoryKey}
  alias HalC2.Projection.PullRequests
  alias HalC2.SourceControl.RemoteHost

  # Longer than any host makes one.
  @url_max 4_096

  @address ~r"\A(https?://(?:[^/?#\\\s]*@)?(?:\[[^\]/\s]*\]|[^/?#:\\\s]+)(?::\d*)?)(/[^?#\\\s]*)(?:\?([^#\s]*))?"i
  @port ~r"\A(https?)://(?:[^/?#]*@)?(?:\[[^\]/]*\]|[^/?#:]+):?(\d*)"i

  # Seven is the shortest any host writes.
  @commit ~r"\A/(.+?)/(?:-/)?commit/([0-9a-f]{7,64})/?\z"i
  # Elsewhere this is the history up to a commit.
  @bitbucket_commit ~r"\A/(.+?)/commits/([0-9a-f]{7,64})/?\z"i
  @in_pull_request ~r"\A/(.+?)/(?:pulls?|pull-requests)/([1-9]\d{0,8})/commits/([0-9a-f]{7,64})/?\z"i
  @in_merge_request ~r"\A/(.+?)/-/merge_requests/([1-9]\d{0,8})/diffs/?\z"i
  @commit_id ~r"(?:\A|&)commit_id=([0-9a-f]{7,64})(?:&|\z)"i

  @type link :: %{
          sha: String.t(),
          remote: String.t(),
          repository: String.t(),
          pull_request: pos_integer | nil
        }

  @doc "`find/2` among the remotes of the checkout at `root`."
  @spec of_checkout(Path.t(), String.t()) :: link | nil
  def of_checkout(root, url) do
    # Most addresses are no commit's, and need no remote read.
    if readings(url) != [],
      do:
        find(
          url,
          for({name, <<_, _::binary>> = at} <- Git.remote_urls(root), do: {name, web(at)})
        )
  end

  # A remote on an SSH name of the user's own (`git@github.com-work:o/r`) with the host it
  # stands for.
  defp web(address) do
    with {host, _path} <- RepositoryKey.parts(address),
         %{host: known, repository: repository} <- RemoteHost.remote(address),
         known = RepositoryKey.host_name(known),
         true <- known != host do
      "ssh://#{RepositoryKey.url_host(known)}/#{repository}"
    else
      _ -> address
    end
  end

  @doc """
  The commit `url` is the address of, when one of `remotes` (`[{name, address}]`) names its
  repository, else nil: its hash as the address has it, lowercase, the first such remote,
  the repository's key, and the pull request the address shows the commit in, if any.
  """
  @spec find(String.t(), [{String.t(), String.t()}]) :: link | nil
  def find(url, remotes) do
    Enum.find_value(readings(url), fn {repository, sha, number} ->
      Enum.find_value(remotes, fn {name, address} ->
        if key(repository) == key(address) and same_server?(repository, address),
          do: %{
            sha: String.downcase(sha),
            remote: name,
            repository: key(address),
            pull_request: number
          }
      end)
    end)
  end

  # Every `{repository's address, hash, pull request}` the shape of `url` allows.
  defp readings(url) when is_binary(url) and byte_size(url) <= @url_max do
    case Regex.run(@address, String.trim(url)) do
      [_, server, path | query] ->
        bitbucket? = String.starts_with?(key(server <> path), "bitbucket.org/")

        for {repository, sha, number} <-
              in_pull_request(path, query) ++
                commit(@commit, path) ++
                if(bitbucket?, do: commit(@bitbucket_commit, path), else: []),
            do: {"#{server}/#{repository}", sha, number}

      nil ->
        []
    end
  end

  defp readings(_url), do: []

  defp commit(pattern, path) do
    for [_, repository, sha] <- [Regex.run(pattern, path)], do: {repository, sha, nil}
  end

  defp in_pull_request(path, query) do
    in_path =
      for [_, repository, number, sha] <- [Regex.run(@in_pull_request, path)],
          do: {repository, sha, String.to_integer(number)}

    in_query =
      for [_, repository, number] <- [Regex.run(@in_merge_request, path)],
          [_, sha] <- Enum.map(query, &Regex.run(@commit_id, &1)),
          do: {repository, sha, String.to_integer(number)}

    in_path ++ in_query
  end

  defp key(address), do: address |> RepositoryKey.of() |> PullRequests.canonical_repository_key()

  # Two servers on one host are told apart by their ports. SSH's says nothing of the web's.
  defp same_server?(url, address), do: port(address) in [nil, port(url)]

  defp port(address) do
    case Regex.run(@port, address) do
      [_, scheme, port] ->
        default = if String.downcase(scheme) == "https", do: "443", else: "80"
        if port in ["", default], do: :default, else: port

      nil ->
        nil
    end
  end
end

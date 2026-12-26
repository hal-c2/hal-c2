defmodule HalC2.SourceControl.RemoteHost do
  @moduledoc """
  Which host a checkout is on, as its git status tells clients (`sourceControlProvider`),
  who name its change requests after it. It says what a host is by its name, or by the
  sign-ins this machine's hosting tools hold.

  That grants nothing: a host called "github" by name alone is GitHub there, while whether
  the MC reads it with the user's account stays with `HalC2.PullRequests.host_kind/1`,
  which `remote/1` goes by.
  """

  alias HalC2.PullRequests
  alias HalC2.SourceControl.{Cli, EnvTokens, Forgejo, HeldAsk}

  # An SSH alias for one account of a well-known host, as `git@github.com-work:o/r`.
  @account_alias ~r/^(github\.com|gitlab\.com|bitbucket\.org|codeberg\.org)-[a-z0-9_-]+$/

  # What else github.com goes by: over SSH on port 443, and in its web addresses.
  @github_names ~w(ssh.github.com www.github.com)

  # How long a status read waits on the hosting tools for a host its name does not tell.
  @wait 1_000

  @doc """
  The host of a checkout with `remotes` (`[{name, url}]`, as git lists them), as a
  `SourceControlProviderInfo`: that of `origin`, else of the first remote on a host
  told by its name, else of the first; nil when none is on a host.
  """
  def of_checkout(remotes) do
    hosts = for {name, url} <- remotes, host = parse(url), do: Map.put(host, :remote, name)

    host =
      Enum.find(hosts, &(&1.remote == "origin")) || Enum.find(hosts, &(&1.kind != "unknown")) ||
        List.first(hosts)

    host && host |> unaliased() |> signed_in() |> info()
  end

  @doc """
  The repository a remote's `url` names, as `HalC2.PullRequests.parse_remote/1` has it, on
  the host an SSH name in it stands for: an account's alias (`git@github.com-work:o/r`), a
  `Host` of the user's SSH configuration, or `ssh.github.com`. Its kind says whether the
  MC reads that host with the user's account.
  """
  def remote(url) do
    with %{host: host, kind: kind} = remote <- PullRequests.parse_remote(url) do
      ssh? = match?(%{ssh: true}, Forgejo.parse_remote(String.trim(url)))

      host =
        case ssh? && Regex.run(@account_alias, host) do
          [_, known] -> known
          nil when kind == "unknown" and host not in @github_names -> configured(host)
          _ -> host
        end

      host = if host in @github_names, do: "github.com", else: host
      %{remote | host: host, kind: PullRequests.host_kind(host)}
    end
  end

  # `host` is spelled with the port it has in a web address, `hostname` without.
  defp parse(nil), do: nil

  defp parse(url) do
    with %{} <- PullRequests.parse_remote(url),
         %{ssh: ssh, hostname: hostname} = remote <- Forgejo.parse_remote(url) do
      case ssh && Regex.run(@account_alias, hostname) do
        [_, known] ->
          Map.merge(remote, %{url: url, host: known, hostname: known, kind: kind(known)})

        _ ->
          Map.merge(remote, %{url: url, kind: kind(hostname)})
      end
    else
      _ -> nil
    end
  end

  defp kind(hostname) do
    case PullRequests.host_kind(hostname) do
      "unknown" ->
        # `github.com-work` over https and `github.com-evil.example` only start like GitHub.
        cond do
          String.starts_with?(hostname, "github.com-") -> "unknown"
          String.ends_with?(hostname, ".ghe.com") -> "github"
          "github" in String.split(hostname, ".") -> "github"
          true -> "unknown"
        end

      kind ->
        kind
    end
  end

  # An SSH alias stands for the host its configuration names, as in the pull request list.
  defp unaliased(%{kind: "unknown", ssh: true, hostname: name} = host) do
    case configured(name) do
      ^name -> host
      real -> %{host | host: real, hostname: real, kind: kind(real)}
    end
  end

  defp unaliased(host), do: host

  # The host SSH goes to for `name`: `name` itself when its configuration has no other.
  defp configured(name) do
    resolve = fn -> PullRequests.resolve_ssh_alias(%{host: name, kind: "unknown"}).host end
    HeldAsk.ask("ssh-alias", name, resolve, @wait) || name
  end

  defp signed_in(%{kind: "unknown"} = host) do
    logins = HeldAsk.ask("signed-in-hosts", nil, &logins/0, @wait) || %{gitlab: [], forgejo: []}

    cond do
      gitlab?(logins.gitlab, host) -> %{host | kind: "gitlab"}
      Enum.any?(logins.forgejo, &Forgejo.match_login([&1], host)) -> %{host | kind: "forgejo"}
      true -> host
    end
  end

  defp signed_in(host), do: host

  # An SSH port is not the port the server's web address has.
  defp gitlab?(logins, %{ssh: true, hostname: hostname}),
    do: Enum.any?(logins, &(String.replace(&1, ~r/:\d+$/, "") == hostname))

  defp gitlab?(logins, %{host: host}), do: host in logins

  # The servers glab, fj and tea are signed in to. glab is not told the repository's host:
  # it answers for all of them at once, and a token kept from that check is tried on its
  # own server.
  defp logins do
    glab =
      for args <- [~w(auth status), EnvTokens.apart("glab", ~w(auth status))], args do
        Task.async(fn -> Cli.run("glab", args, timeout: 10_000, any_exit: true) end)
      end

    {:ok, fj} = with {:error, _} <- Forgejo.fj_logins(), do: {:ok, []}
    {:ok, tea} = with {:error, _} <- Forgejo.tea_logins(nil), do: {:ok, []}

    gitlab =
      for {:ok, out, err} <- Task.await_many(glab, 15_000),
          [_, host] <- Regex.scan(~r/Logged in to (\S+) as /, out <> "\n" <> err),
          do: String.downcase(host)

    %{gitlab: gitlab, forgejo: fj ++ tea}
  end

  defp info(%{kind: kind, host: host} = remote),
    do: %{
      "kind" => kind,
      "name" => name(remote),
      "baseUrl" => "#{scheme(remote)}://#{HalC2.RepositoryKey.url_host(host)}"
    }

  defp scheme(%{url: url}), do: if(url =~ ~r/^http:/i, do: "http", else: "https")

  defp name(%{kind: "unknown", host: host}), do: host
  defp name(%{kind: "forgejo"}), do: "Forgejo"
  defp name(%{kind: "azure-devops"}), do: "Azure DevOps"

  defp name(%{kind: "github", hostname: hostname}) do
    if hostname == "github.com" or String.ends_with?(hostname, ".ghe.com"),
      do: "GitHub",
      else: "GitHub Self-Hosted"
  end

  defp name(%{kind: "gitlab", hostname: "gitlab.com"}), do: "GitLab"
  defp name(%{kind: "gitlab"}), do: "GitLab Self-Hosted"
  defp name(%{kind: "bitbucket", hostname: "bitbucket.org"}), do: "Bitbucket"
  defp name(%{kind: "bitbucket"}), do: "Bitbucket Self-Hosted"
end

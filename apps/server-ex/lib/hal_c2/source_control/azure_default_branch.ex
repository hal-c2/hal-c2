defmodule HalC2.SourceControl.AzureDefaultBranch do
  @moduledoc """
  The default branch of an Azure DevOps repository, asked of the host (`az repos show`)
  for a checkout whose remote records none (no `refs/remotes/<remote>/HEAD`), so the
  branch is not guessed (upstream #29586). The repository is the one the remote names,
  in the organization it names, never the checkout's detected one, and a name `az`
  would read as an option or as a local file (a leading `-` or `@`) is not asked about.

  Believed for ten minutes per repository, a failed or unanswered ask included: status
  reads are frequent and `az` is slow. A caller waits on the ask only as long as it
  says; the ask goes on past that for the next caller, one at a time per repository.
  """

  alias HalC2.PullRequests.Identities
  alias HalC2.SourceControl.Cli

  @timeout 10_000

  @doc """
  The default branch of the repository `remote_url` names when that is on Azure DevOps
  and the host says so within `wait` ms, else nil.
  """
  def lookup(cwd, remote_url, wait) do
    with %{} = repository <- repository(remote_url),
         {:ok, args} <- args(repository) do
      key = {repository.organization, repository.project, repository.name}
      ask(key, fn -> read(cwd, args) end, wait)
    else
      _ -> nil
    end
  end

  @doc """
  What `read` answers for the repository `key`, held for ten minutes: a held answer at
  once, whatever the wait; else `read` is started, unless one is already running for
  `key`, and waited on for `wait` ms. nil when no answer came within the wait.
  """
  def ask(key, read, wait) do
    # A held answer is given here and now: a task would answer it only once scheduled,
    # which a wait of 0 does not allow for.
    case Identities.held("azure-default-branch", "azure-devops", key) do
      {:ok, branch} -> branch
      :miss -> start(key, read, wait)
    end
  end

  # Let go of once the wait is over: the ask outlives this caller, and its late answer
  # is dropped (the reply's alias is gone) rather than left in the caller's mailbox.
  defp start(key, read, wait) do
    task =
      Task.async(fn ->
        ask_once(key, fn ->
          Identities.believed("azure-default-branch", "azure-devops", key, fn ->
            {:ok, read.()}
          end)
        end)
      end)

    case Task.yield(task, wait) do
      {:ok, branch} ->
        branch

      _ ->
        Task.ignore(task)
        nil
    end
  end

  # An ask already running for the repository is not started again: this one answers nil.
  defp ask_once(key, ask) do
    lock = {{__MODULE__, key}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        {:ok, branch} = ask.()
        branch
      after
        :global.del_lock(lock, [node()])
      end
    end
  end

  @doc """
  The Azure DevOps repository `url` (a clone or web address) names, as
  `%{organization: url, project:, name:}` with the names decoded as the host spells
  them (`My%20Repo` is `My Repo`) and a trailing `.git` kept as part of the name
  (upstream #36576); nil for another host or a path that names no repository.
  """
  def repository(url) when is_binary(url) do
    with %{kind: "azure-devops", host: host, repository: path} <-
           HalC2.PullRequests.parse_remote(url),
         segments = path |> String.split("/", trim: true) |> Enum.map(&URI.decode/1),
         {organization, project, name} <- locate(host, segments),
         true <- name != "" and project != "" do
      %{organization: organization, project: project, name: name}
    else
      _ -> nil
    end
  end

  def repository(_url), do: nil

  # The organization's address and the project, from where the host puts them: an SSH
  # path (`v3/org/project/name`), after the organization on dev.azure.com, or the host
  # itself on visualstudio.com. A repository named without a project (`org/_git/name`)
  # is its project's own.
  defp locate(host, ["v3", org, project, name])
       when host in ["ssh.dev.azure.com", "vs-ssh.visualstudio.com"],
       do: {"https://dev.azure.com/#{org}", project, name}

  defp locate("dev.azure.com", [org, project, "_git", name]),
    do: {"https://dev.azure.com/#{org}", project, name}

  defp locate("dev.azure.com", [org, "_git", name]),
    do: {"https://dev.azure.com/#{org}", name, name}

  defp locate(host, segments) do
    with [org, "visualstudio", "com"] <- String.split(host, "."),
         [project, "_git", name] <- Enum.drop_while(segments, &(&1 =~ ~r/^defaultcollection$/i)) do
      {"https://#{org}.visualstudio.com", project, name}
    else
      _ -> nil
    end
  end

  # Each value joined to its option, so it is the value whatever it starts with; a name
  # starting with "@" would still be read by `az` as a file.
  defp args(%{organization: organization, project: project, name: name}) do
    if not String.starts_with?(name, ["@", "-"]),
      do:
        {:ok,
         [
           "repos",
           "show",
           "--organization=#{organization}",
           "--project=#{project}",
           "--repository=#{name}"
         ]}
  end

  defp read(cwd, args) do
    case Cli.run("az", args ++ ~w(--only-show-errors --output json), cd: cwd, timeout: @timeout) do
      {:ok, out, _} ->
        with {:ok, %{"defaultBranch" => "refs/heads/" <> branch}} <- JSON.decode(out),
             true <- branch != "" do
          branch
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end
end

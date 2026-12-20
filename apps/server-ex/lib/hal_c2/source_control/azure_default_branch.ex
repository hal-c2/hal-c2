defmodule HalC2.SourceControl.AzureDefaultBranch do
  @moduledoc """
  The default branch of an Azure DevOps repository, asked of the host (`az repos show`)
  for a checkout whose remote records none (no `refs/remotes/<remote>/HEAD`), so the
  branch is not guessed (upstream #29586). The repository is the one the remote names,
  never the checkout's detected one, and a name `az` would read as an option or as a
  local file (a leading `-` or `@`) is not asked about.

  Believed for ten minutes per repository, a failed or unanswered ask included: status
  reads are frequent and `az` is slow.
  """

  alias HalC2.PullRequests.Identities
  alias HalC2.SourceControl.Cli

  @timeout 10_000

  @doc """
  The default branch of the repository `remote_url` names when that is on Azure DevOps
  and the host says, else nil.
  """
  def lookup(cwd, remote_url) do
    with %{kind: "azure-devops"} = remote <- HalC2.PullRequests.parse_remote(remote_url),
         {:ok, args} <- args(remote) do
      {:ok, branch} =
        Identities.believed("azure-default-branch", remote.host, remote.repository, fn ->
          {:ok, read(cwd, args)}
        end)

      branch
    else
      _ -> nil
    end
  end

  # `--repository=<name>` joined, so the name is the option's value whatever it starts
  # with; a leading "@" would still be read by `az` as a file.
  defp args(%{repository: repository}) do
    {project, name} = repository |> String.split("/", trim: true) |> split()

    if is_binary(name) and name != "" and not String.starts_with?(name, ["@", "-"]) do
      project = if project, do: ["--project", project], else: []
      {:ok, ~w(repos show --detect true) ++ ["--repository=#{name}"] ++ project}
    end
  end

  # The name is the last segment, spelled as the host spells it (a space as `%20`); the
  # project is the one before `_git/`, or the one an SSH path (`v3/org/project/name`)
  # names. A repository named without a project (`org/_git/name`) is its project's own.
  defp split(segments) do
    name = segments |> List.last() |> decode()

    project =
      case segments do
        ["v3", _org, project, _name] -> project
        [_org, project, "_git", _name] -> project
        [project, "_git", _name] -> project
        _ -> nil
      end

    {project && decode(project), name}
  end

  defp decode(nil), do: nil
  defp decode(text), do: URI.decode(text)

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

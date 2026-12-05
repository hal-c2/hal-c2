defmodule HalC2Plugins.Forgejo do
  @moduledoc """
  Forgejo as a bundled GitHost plugin: it claims the hosts the MC reads as
  Forgejo (`HalC2.PullRequests.host_kind/1`) and lists a repository's pull
  requests through the same read the pull request list uses.

  The pull request screens, reviews and thread wakes stay behind this
  plugin's switch in core (`HalC2.PullRequests.host_plugin_on?/1`): with the
  plugin off, Forgejo pull requests cannot be browsed and their threads are
  not woken, while local git keeps working.
  """
  @behaviour HalC2.Plugins.GitHost
  @behaviour HalC2.Plugins.Extension

  @impl HalC2.Plugins.GitHost
  def host?(host, _settings), do: HalC2.PullRequests.host_kind(host) == "forgejo"

  @impl HalC2.Plugins.GitHost
  def list_pull_requests(repository, _settings) do
    project = %{kind: "forgejo", root: System.tmp_dir!(), repository: repository, host: nil}

    case HalC2.PullRequests.Hosts.list(project, %{state: "open", query: nil}) do
      {:ok, %{items: items}} -> {:ok, items}
      {:error, {_reason, detail}} -> {:error, detail}
      _ -> {:error, "Forgejo could not be read."}
    end
  end

  @impl HalC2.Plugins.Extension
  def call("status", _input, _context), do: {:ok, %{"kind" => "forgejo"}}

  def call(method, _input, _context), do: {:error, "forgejo has no call #{method}"}
end

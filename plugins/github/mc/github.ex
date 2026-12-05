defmodule HalC2Plugins.GitHub do
  @moduledoc """
  GitHub as a bundled GitHost plugin: it claims the hosts the MC reads as
  GitHub (`HalC2.PullRequests.host_kind/1`) and lists a repository's pull
  requests through the same `gh` read the pull request list uses.

  The pull request screens, reviews, actions, stacks and thread wakes stay
  behind this plugin's switch in core (`HalC2.PullRequests.host_plugin_on?/1`):
  with the plugin off, GitHub pull requests cannot be browsed and their
  threads are not woken, while local git keeps working.
  """
  @behaviour HalC2.Plugins.GitHost
  @behaviour HalC2.Plugins.Extension

  @impl HalC2.Plugins.GitHost
  def host?(host, _settings), do: HalC2.PullRequests.host_kind(host) == "github"

  @impl HalC2.Plugins.GitHost
  def list_pull_requests(repository, _settings) do
    ctx = %{cwd: System.tmp_dir!(), host: "github.com", repository: repository, number: nil}

    opts = %{
      state: "open",
      involvement: "all",
      viewer: nil,
      limit: 99,
      query: nil,
      filters: nil,
      cursor: nil,
      page: nil
    }

    case HalC2.PullRequests.GitHub.list(ctx, opts) do
      {:ok, %{items: items}} -> {:ok, items}
      {:error, {_reason, detail}} -> {:error, detail}
      {:error, detail} when is_binary(detail) -> {:error, detail}
      _ -> {:error, "GitHub could not be read."}
    end
  end

  @impl HalC2.Plugins.Extension
  def call("status", _input, _context),
    do: {:ok, %{"host" => "github.com", "kind" => "github"}}

  def call(method, _input, _context), do: {:error, "github has no call #{method}"}
end

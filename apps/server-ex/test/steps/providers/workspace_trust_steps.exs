defmodule HalC2.Steps.Providers.WorkspaceTrust do
  @moduledoc false

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step("the MC logs fake provider requests", context, do: World.agents(context))

  step "the MC serves HAL-C2's own MCP server to its agents", context do
    Mc.ensure(HalC2.Mcp)
    context
  end

  step "Claude starts with repository configuration deferred", context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    assert ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1, :discard)
    assert "--strict-mcp-config" in argv
    settings = JSON.decode!(Enum.at(argv, Enum.find_index(argv, &(&1 == "--settings")) + 1))
    assert settings["disableAllHooks"] == true
    context
  end

  # What the fake Claude CLI was handed with `mcp_set_servers` (`World.claude_mcp_servers/1`),
  # which `--strict-mcp-config` keeps.
  step "Claude is given the {string} server and the connector {string}",
       %{args: [hal_c2, connector]} = context do
    assert [_ | _] = starts = World.claude_mcp_servers(context)
    servers = List.last(starts)
    assert %{"type" => "http", "url" => url} = servers[hal_c2]
    assert String.ends_with?(url, "/mcp")
    assert %{"type" => "stdio", "command" => "github-mcp"} = servers[connector]
    context
  end

  step "Codex is given the {string} server and the connector {string}",
       %{args: [hal_c2, connector]} = context do
    assert [_ | _] = requests = World.codex_requests(context, "thread/start")
    servers = World.codex_mcp_servers(get_in(List.last(requests), ["config"]))
    assert %{"url" => url} = servers[hal_c2]
    assert String.ends_with?(url, "/mcp")
    assert %{"command" => "github-mcp"} = servers[connector]
    context
  end

  step "Codex starts with the working directory marked untrusted", context do
    requests =
      World.codex_requests(context, "thread/start") ++
        World.codex_requests(context, "thread/resume")

    assert requests != []
    request = List.last(requests)
    cwd = request["cwd"]

    assert get_in(request, ["config", "projects", cwd, "trust_level"]) == "untrusted",
           "Codex thread request: #{inspect(request)}"

    context
  end

  step "OpenCode starts with repository configuration deferred", context do
    assert Enum.any?(World.provider_log(context, "acp"), fn start ->
             get_in(start, ["env", "OPENCODE_DISABLE_PROJECT_CONFIG"]) == "1"
           end)

    context
  end

  step "Cursor starts with repository configuration deferred", context do
    assert Enum.any?(World.provider_log(context, "acp"), fn start ->
             "--workspace-untrusted" in start["argv"]
           end)

    context
  end

  step "Pi starts with repository configuration deferred", context do
    assert Enum.any?(HalC2.Test.FakeAcp.starts(context), fn start ->
             argv = start["argv"]

             "--no-extensions" in argv and "--no-mcp" in argv and
               "--no-context-files" in argv and "--no-approve" in argv and
               "--extension" in argv
           end)

    context
  end

  step "Muse Code starts with repository configuration deferred", context do
    assert [_ | _] = hosts = launches(context, "Muse Code")
    assert Enum.all?(hosts, &deferred?("Muse Code", &1)), "Muse hosts: #{inspect(hosts)}"
    context
  end

  # A Gemini CLI agent from the ACP registry, running the fake ACP agent.
  step "a {string} thread from the ACP registry in {string} runs a turn",
       %{args: [name, _project]} = context do
    context
    |> World.acp_registry_agent("gemini", name)
    |> World.run_turns("Work", "gemini", ["hello"])
  end

  # The notice a provider with no project-configuration switch leaves on an untrusted
  # project's run (`HalC2.ProjectEnvironment.config_not_deferred/2`).
  step ~r/^the turn says (?<label>.+) cannot defer repository configuration here$/,
       %{args: [label]} = context do
    notices =
      for item <- context |> World.stream("Work") |> StreamState.list("turn-item"),
          item["type"] == "system_notice",
          do: item

    assert Enum.any?(notices, fn notice ->
             notice["title"] == "Project configuration not deferred" and
               String.starts_with?(notice["message"], label <> " has no switch") and
               notice["message"] =~ "not supported here"
           end),
           "notices: #{inspect(notices)}"

    context
  end

  # The session the second turn ran in was launched anew, under the trust it names.
  step ~r/^(?<provider>Claude|Codex|OpenCode|Pi|Muse Code) starts again with repository configuration (?<state>deferred|loaded)$/,
       %{args: [provider, state]} = context do
    launches = launches(context, provider)
    assert length(launches) >= 2, "#{provider} was not launched again: #{inspect(launches)}"
    assert deferred?(provider, List.last(launches)) == (state == "deferred")
    context
  end

  # Trust is read from a store that is not running (`HalC2.Projects.trust/1`); every
  # other read and write of the MC's goes on.
  step "the MC cannot read the project's trust", context do
    World.put_app_env(:trust_store, :"unreadable-trust-store")
    context
  end

  step ~r/^(?<provider>Claude|Codex|OpenCode|Pi|Muse Code) is not started again$/,
       %{args: [provider]} = context do
    assert [_] = launches(context, provider)
    context
  end

  step ~r/^(?<provider>Claude|Codex|OpenCode|Pi|Muse Code) starts once with repository configuration deferred$/,
       %{args: [provider]} = context do
    assert [launch] = launches(context, provider)
    assert deferred?(provider, launch)
    context
  end

  # Each launch of the provider's session, oldest first: a process for Claude, OpenCode
  # and Pi, and an opened native thread for Codex, which resumes one with new config.
  defp launches(context, "Claude"),
    do: for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)

  defp launches(context, "Codex") do
    for %{"in" => %{"method" => method, "params" => params}} <-
          World.provider_log(context, "codex"),
        method in ["thread/start", "thread/resume"],
        do: params
  end

  defp launches(context, "OpenCode"),
    do: for(%{"argv" => _} = start <- World.provider_log(context, "acp"), do: start)

  defp launches(context, "Pi"), do: HalC2.Test.FakeAcp.starts(context)

  # Muse's thread hosts; a read-only host (titles and the like) runs without the
  # workspace either way.
  defp launches(context, "Muse Code"),
    do: Enum.reject(HalC2.Test.FakeAcp.starts(context), &("--disable-write" in &1["argv"]))

  defp deferred?("Claude", argv),
    do: ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1, :discard)

  defp deferred?("Codex", params),
    do: get_in(params, ["config", "projects", params["cwd"], "trust_level"]) == "untrusted"

  defp deferred?("OpenCode", start),
    do: get_in(start, ["env", "OPENCODE_DISABLE_PROJECT_CONFIG"]) == "1"

  defp deferred?("Pi", start), do: "--no-approve" in start["argv"]
  defp deferred?("Muse Code", start), do: "--trust-workspace" not in start["argv"]
end

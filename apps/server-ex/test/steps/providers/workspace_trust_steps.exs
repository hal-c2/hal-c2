defmodule HalC2.Steps.Providers.WorkspaceTrust do
  @moduledoc false

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  step("the MC logs fake provider requests", context, do: World.agents(context))

  step "Claude starts with repository configuration deferred", context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    assert ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1, :discard)
    assert "--strict-mcp-config" in argv
    settings = JSON.decode!(Enum.at(argv, Enum.find_index(argv, &(&1 == "--settings")) + 1))
    assert settings["disableAllHooks"] == true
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
               "--no-context-files" in argv and "--extension" in argv
           end)

    context
  end
end

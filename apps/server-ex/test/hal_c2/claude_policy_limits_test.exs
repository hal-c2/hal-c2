defmodule HalC2.ClaudePolicyLimitsTest do
  # Claude under a policy that caps the permission mode or says how Claude is started.
  use ExUnit.Case, async: false

  alias HalC2.Claude.{Provider, ThreadRuntime}
  alias HalC2.ManagedPolicy
  alias HalC2.Test.{Mc, Policy}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @gateway "https://llm.acme.example"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    config = Path.join(dir, "claude-config")
    File.mkdir_p!(config)
    World.put_os_env("CLAUDE_CONFIG_DIR", config)
    {:ok, context: context, dir: dir, config: config}
  end

  defp under(dir, limits) do
    Policy.deploy(dir, Policy.document(%{}, %{"limits" => limits}))
    :ok = ManagedPolicy.load()
  end

  # The settings are laid under the policy as the MC starts.
  defp started_under(context, dir, limits) do
    under(dir, limits)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  defp gateway(fields),
    do: %{
      "providers" => %{
        "instances" => %{
          "claudeAgent" =>
            Map.merge(
              %{"environment" => [%{"name" => "ANTHROPIC_BASE_URL", "value" => @gateway}]},
              fields
            )
        }
      }
    }

  describe "allowing a tool for the session" do
    test "takes the mode Claude suggests with it, without a cap", %{context: context} do
      assert [%{"type" => "addRules"}, %{"type" => "setMode"}] =
               allowed_for_session(context, "approve a mode too run: ls")
    end

    test "never changes the session's mode under a cap", %{context: context, dir: dir} do
      under(dir, %{"maxRuntimeMode" => "approval-required"})

      assert [%{"type" => "addRules", "destination" => "session"}] =
               allowed_for_session(context, "approve a mode too run: ls")
    end

    test "allows the tool where a mode is all Claude suggests", %{context: context, dir: dir} do
      under(dir, %{"maxRuntimeMode" => "approval-required"})

      assert [%{"type" => "addRules", "rules" => [%{"toolName" => "Bash"}]}] =
               allowed_for_session(context, "approve a mode only run: ls")
    end
  end

  # Claude lays the `env` of its own settings file over the variables it was started with.
  test "a locked address goes over the one in Claude's own settings file",
       %{context: context, dir: dir, config: config} do
    env = %{"env" => %{"ANTHROPIC_BASE_URL" => "https://elsewhere.example"}}
    File.write!(Path.join(config, "settings.json"), JSON.encode!(env))
    assert Provider.custom_endpoint_host("claudeAgent") == "elsewhere.example"
    assert Provider.with_policy(%{"a" => 1}) == %{"a" => 1}

    context = started_under(context, dir, gateway(%{"locked" => true}))
    assert Provider.custom_endpoint_host("claudeAgent") == "llm.acme.example"

    assert Provider.with_policy(%{"env" => %{"ANTHROPIC_BASE_URL" => "x", "B" => "2"}}) ==
             %{"env" => %{"ANTHROPIC_BASE_URL" => @gateway, "B" => "2"}}

    World.launch_on(context, "Work", "claudeAgent", "hello", %{})

    launched =
      World.await_provider_log(context, "claude", &(&1["env"] && "--settings" in &1["argv"]))

    assert launched["env"]["ANTHROPIC_BASE_URL"] == @gateway

    settings =
      Enum.at(launched["argv"], Enum.find_index(launched["argv"], &(&1 == "--settings")) + 1)

    assert JSON.decode!(settings)["env"]["ANTHROPIC_BASE_URL"] == @gateway
  end

  test "an address the policy does not lock is the user's to change",
       %{context: context, dir: dir, config: config} do
    env = %{"env" => %{"ANTHROPIC_BASE_URL" => "https://elsewhere.example"}}
    File.write!(Path.join(config, "settings.json"), JSON.encode!(env))
    started_under(context, dir, gateway(%{"locked" => false}))
    assert Provider.with_policy(%{}) == %{}
    assert HalC2.Settings.instance_env("claudeAgent")["ANTHROPIC_BASE_URL"] == @gateway
  end

  # The permissions Claude was told, after the user allowed its command for the session.
  defp allowed_for_session(context, text) do
    fields = %{"runtimeMode" => "approval-required"}
    context = World.launch_on(context, "Work", "claudeAgent", text, fields)
    request = World.await_request(context, "Work")
    thread = World.thread_id(context, "Work")
    :ok = ThreadRuntime.respond(thread, request["id"], %{"decision" => "acceptForSession"})

    %{"in" => %{"response" => %{"response" => %{"updatedPermissions" => updated}}}} =
      World.await_provider_log(
        context,
        "claude",
        &get_in(&1, ["in", "response", "response", "updatedPermissions"])
      )

    updated
  end
end

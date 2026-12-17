Code.require_file("../../../../plugins/cliproxyapi/mc/instances.ex", __DIR__)

defmodule HalC2.CliProxyApiInstancesTest do
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.Instances

  @base "http://127.0.0.1:8317"
  @key "client-key"

  test "standalone Claude keeps its own home and Codex keeps user launch arguments" do
    claude = Instances.desired("claude", @base, @key, "/plugin/claude")
    assert claude["config"]["homePath"] == "/plugin/claude"

    desired = Instances.desired("codex", @base, @key, "/plugin/claude")

    current = %{
      "driver" => "codex",
      "environment" => [%{"name" => "USER_TOKEN", "value" => "kept"}],
      "config" => %{
        "launchArgs" =>
          "-c model_provider=cliproxyapi --profile work -c model_providers.cliproxyapi.wire_api=responses -c model_reasoning_effort=high"
      }
    }

    merged = Instances.merge(current, desired)
    args = OptionParser.split(merged["config"]["launchArgs"])

    assert Enum.take(args, 10) == desired["config"]["launchArgs"] |> OptionParser.split()
    assert Enum.drop(args, 10) == ["--profile", "work", "-c", "model_reasoning_effort=high"]
    assert Enum.count(args, &(&1 == "model_provider=cliproxyapi")) == 1
    assert Enum.count(args, &(&1 == "model_providers.cliproxyapi.wire_api=responses")) == 1
    assert %{"name" => "USER_TOKEN", "value" => "kept"} in merged["environment"]
  end

  test "takeover routes each supported local provider without creating a Claude home" do
    assert Instances.route("claude", @base, @key) == %{
             "env" => %{
               "ANTHROPIC_BASE_URL" => @base,
               "ANTHROPIC_AUTH_TOKEN" => @key,
               "ANTHROPIC_API_KEY" => ""
             },
             "prependLaunchArgs" => [],
             "appendLaunchArgs" => [],
             "label" => "CLIProxyAPI",
             "proxyBase" => @base
           }

    codex = Instances.route("codex", @base <> "/", @key)
    assert codex["env"] == %{"CLIPROXYAPI_API_KEY" => @key}

    assert codex["prependLaunchArgs"] == [
             "-c",
             "model_provider=cliproxyapi",
             "-c",
             "model_providers.cliproxyapi.name=CLIProxyAPI",
             "-c",
             "model_providers.cliproxyapi.base_url=#{@base}/v1",
             "-c",
             "model_providers.cliproxyapi.env_key=CLIPROXYAPI_API_KEY",
             "-c",
             "model_providers.cliproxyapi.wire_api=responses"
           ]

    for provider <- ~w(opencode pi) do
      env = Instances.route(provider, @base, @key)["env"]
      assert env["ANTHROPIC_BASE_URL"] == @base
      assert env["OPENAI_BASE_URL"] == "#{@base}/v1"
      assert env["GOOGLE_GEMINI_BASE_URL"] == @base
    end

    assert Instances.route("gemini", @base, @key)["env"] == %{
             "GOOGLE_GEMINI_BASE_URL" => @base,
             "GEMINI_API_KEY" => @key
           }

    assert Instances.route("kimi", @base, @key)["env"] == %{
             "KIMI_BASE_URL" => "#{@base}/v1",
             "KIMI_API_KEY" => @key,
             "OPENAI_BASE_URL" => "#{@base}/v1",
             "OPENAI_API_KEY" => @key
           }

    assert Instances.route("qwen", @base, @key)["env"] == %{
             "OPENAI_BASE_URL" => "#{@base}/v1",
             "OPENAI_API_KEY" => @key
           }
  end

  test "takeover targets match the local driver or ACP agent" do
    assert Instances.target?("claude", %{"driver" => "claudeAgent", "instanceId" => "claudeAgent"})

    assert Instances.target?("codex", %{"driver" => "codex", "instanceId" => "codex"})
    assert Instances.target?("gemini", %{"driver" => "acpRegistry", "agentId" => "gemini-cli"})
    assert Instances.target?("kimi", %{"driver" => "acpRegistry", "agentId" => "kimi"})
    assert Instances.target?("qwen", %{"driver" => "acpRegistry", "agentId" => "qwen-code"})

    refute Instances.target?("gemini", %{"driver" => "acpRegistry", "agentId" => "kimi"})
    refute Instances.target?("claude", %{"driver" => "claudeAgent", "instanceId" => "other"})
  end

  test "a standalone instance suspended for takeover returns with saved user settings" do
    desired = Instances.desired("codex", @base, @key, "/plugin/claude")
    entry = %{"state" => "suspended", "digest" => "old"}
    assert {:put, ^desired} = Instances.decide(entry, nil, desired, false)

    saved = %{
      "driver" => "codex",
      "displayName" => "Team Codex",
      "enabled" => false,
      "environment" => [%{"name" => "USER_TOKEN", "value" => "kept"}],
      "config" => %{"launchArgs" => "--profile work"}
    }

    for state <- ["suspended", "suspending"] do
      assert {:put, restored} =
               Instances.decide(%{"state" => state, "saved" => saved}, nil, desired, false)

      assert restored["displayName"] == "Team Codex"
      assert restored["enabled"] == false
      assert %{"name" => "USER_TOKEN", "value" => "kept"} in restored["environment"]
      assert restored["config"]["launchArgs"] =~ "--profile work"
      assert restored["config"]["launchArgs"] =~ "model_provider=cliproxyapi"
    end

    current = Map.delete(desired, "displayName")
    unchanged = %{"state" => "suspended", "digest" => Instances.digest(desired)}
    assert {:put, merged} = Instances.decide(unchanged, current, desired, false)
    assert merged["driver"] == desired["driver"]
  end
end

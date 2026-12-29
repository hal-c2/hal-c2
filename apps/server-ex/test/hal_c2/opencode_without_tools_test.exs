defmodule HalC2.OpencodeWithoutToolsTest do
  @moduledoc "What OpenCode is started with for a run that may use no tool."
  use ExUnit.Case, async: false

  alias HalC2.Acp.OpenCode
  alias HalC2.Test.Env

  @name "OPENCODE_CONFIG_CONTENT"

  setup do
    Env.delete_system(@name)
    :ok
  end

  test "an agent denied every tool is the one it starts with" do
    assert [{"A", "1"}, {@name, content}] = OpenCode.without_tools([{"A", "1"}])

    assert %{"default_agent" => agent, "agent" => agents} = JSON.decode!(content)
    assert %{^agent => %{"mode" => "primary", "permission" => %{"*" => "deny"}}} = agents
  end

  test "the user's own configuration is kept but opens no tool" do
    own = %{
      "provider" => %{"acme" => %{"name" => "Acme"}},
      "permission" => %{"bash" => "allow"},
      "default_agent" => "build",
      "agent" => %{"build" => %{"permission" => %{"bash" => "allow"}}}
    }

    assert [{@name, content}] =
             OpenCode.without_tools([{@name, ~s({"stale":true})}, {@name, JSON.encode!(own)}])

    config = JSON.decode!(content)

    assert Map.take(config, ["provider", "permission"]) ==
             Map.take(own, ["provider", "permission"])

    assert config["agent"]["build"] == own["agent"]["build"]
    refute config["default_agent"] == "build"
    assert config["agent"][config["default_agent"]]["permission"] == %{"*" => "deny"}
    refute Map.has_key?(config, "stale")
  end

  test "the MC's own configuration holds when the launch names none, and text that is no JSON is left out" do
    Env.put_system(@name, ~s({"model":"acme/one"}))
    assert [{@name, content}] = OpenCode.without_tools([])
    assert JSON.decode!(content)["model"] == "acme/one"

    assert [{@name, content}] = OpenCode.without_tools([{@name, "not json"}])
    assert content |> JSON.decode!() |> Map.keys() == ["agent", "default_agent"]
  end
end

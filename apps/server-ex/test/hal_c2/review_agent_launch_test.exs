defmodule HalC2.ReviewAgentLaunchTest do
  # An agent in a review sandbox reads a stranger's pull request, so what the user set for
  # their own agent (variables, arguments, a stored key) must never reach it: the sandbox
  # gives it a gateway and a token of its own (`HalC2.ReviewSandbox.proxy_env/4`).
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @secret "the-users-own-secret"

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)

    {exe, harness} = HalC2.Acp.Antigravity.names()

    for name <- [exe, harness] do
      File.write!(Path.join(dir, name), "#!/bin/sh\n")
      File.chmod!(Path.join(dir, name), 0o755)
    end

    HalC2.Test.Env.put_app(:antigravity_node, "/bin/true")
    %{antigravity: Path.join(dir, exe)}
  end

  defp instances(antigravity) do
    environment = [
      %{"name" => "MY_SECRET", "value" => @secret},
      %{"name" => "OPENCODE_CONFIG_CONTENT", "value" => ~s({"key":"#{@secret}"})}
    ]

    configs = %{
      "grok" => %{},
      "opencode" => %{},
      "muse" => %{},
      "pi" => %{"launchArgs" => "--api-key #{@secret}"},
      "antigravity" => %{
        "authMethod" => "gemini-api-key",
        "apiKey" => @secret,
        "binaryPath" => antigravity
      }
    }

    for {driver, config} <- configs, into: %{} do
      {driver, %{"driver" => driver, "environment" => environment, "config" => config}}
    end
  end

  for driver <- ~w(antigravity grok muse opencode pi) do
    test "#{driver} in a review gets none of the user's own variables, arguments or key", %{
      antigravity: antigravity
    } do
      driver = unquote(driver)

      {:ok, _} =
        HalC2.Settings.put(
          %{"providerInstances" => instances(antigravity)},
          elem(HalC2.Settings.get(), 1)
        )

      # An ordinary turn has them, so this really is where they would come from.
      assert {:ok, command, env} = launch(driver, [])
      assert {"MY_SECRET", @secret} in env
      if driver == "pi", do: assert(@secret in command)
      if driver == "antigravity", do: assert({"GEMINI_API_KEY", @secret} in env)

      assert {:ok, command, env} = launch(driver, review: true)
      refute inspect({command, env}, limit: :infinity) =~ @secret
      refute List.keymember?(env, "MY_SECRET", 0)
      refute List.keymember?(env, "OPENCODE_CONFIG_CONTENT", 0)
    end
  end

  # The sandbox's own key for Antigravity is set outside the command, so a command that
  # began with `env -u GEMINI_API_KEY` would take it away again.
  test "Antigravity in a review keeps the key its sandbox sets", %{antigravity: antigravity} do
    {:ok, _} =
      HalC2.Settings.put(
        %{"providerInstances" => instances(antigravity)},
        elem(HalC2.Settings.get(), 1)
      )

    assert {:ok, [_env, "-u" | _], _} = launch("antigravity", [])
    assert {:ok, [^antigravity | rest], _} = launch("antigravity", review: true)
    refute "-u" in rest
  end

  defp launch("pi", opts), do: HalC2.Pi.launch("pi", opts)
  defp launch("muse", opts), do: HalC2.Muse.launch("muse", opts)
  defp launch(driver, opts), do: HalC2.Acp.command(driver, "approval-required", opts)
end

defmodule HalC2.ManagedPolicy.LimitsInUseTest do
  # Where a policy's limits hold outside a thread's turn (`HalC2.OrchestrationModeCapTest`):
  # the providers a client is shown, how one is started, and the images one makes.
  use ExUnit.Case, async: false

  alias HalC2.ManagedPolicy
  alias HalC2.Space.ImageGeneration
  alias HalC2.Test.{Env, Policy}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    # The program that would make the image notes that it ran.
    program = Path.join(dir, "agent")
    File.write!(program, "#!/bin/sh\n: > '#{program}.ran'\nexit 1\n")
    File.chmod!(program, 0o755)
    previous = Application.get_env(:hal_c2, :acp_commands)
    Application.put_env(:hal_c2, :text_codex_command, program)
    Application.put_env(:hal_c2, :acp_commands, %{"grok" => [program]})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :text_codex_command)

      if previous,
        do: Application.put_env(:hal_c2, :acp_commands, previous),
        else: Application.delete_env(:hal_c2, :acp_commands)
    end)

    # A Codex that failed another test's check makes no images.
    HalC2.Codex.Provider.record_check("codex", nil)
    start_supervised!(HalC2.Settings)

    {:ok, _} =
      HalC2.Settings.update(&Map.put(&1, "providers", %{"grok" => %{"enabled" => true}}))

    %{ran: program <> ".ran"}
  end

  test "a provider the policy leaves out is shown as off, with who says so", %{tmp_dir: dir} do
    provider = fn -> Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "codex")) end
    assert provider.()["enabled"]
    assert HalC2.Acp.enabled?("grok")

    limit(dir, %{"providers" => %{"allowedDrivers" => ["claudeAgent"]}})

    assert %{"enabled" => false, "status" => "disabled", "message" => message} = provider.()
    assert message == "Acme's policy does not allow the Codex provider."
    refute HalC2.Acp.enabled?("grok")
  end

  test "a program or arguments from the MC's environment do not go around the policy", %{
    tmp_dir: dir
  } do
    Env.put_system("HAL_C2_CODEX_LAUNCH_ARGS", "-c a=1")
    assert HalC2.Codex.Provider.launch_args("codex") == {:ok, ["-c", "a=1"]}

    # Cursor's credentials are looked for in the user's home.
    Env.put_system("HOME", dir)
    Env.put_system("HAL_C2_NODE_COMMAND", "/opt/mine")
    assert {:ok, ["/opt/mine" | _], _env} = HalC2.Acp.command("cursor")

    limit(dir, %{"maxRuntimeMode" => "auto"})
    assert HalC2.Codex.Provider.launch_args("codex") == {:ok, []}
    assert {:ok, ["node" | _], _env} = HalC2.Acp.command("cursor")
  end

  test "no image is made with more permission than the policy allows", %{tmp_dir: dir, ran: ran} do
    for {mode, refused} <- [
          {"approval-required", ~w(codex grok)},
          {"auto-accept-edits", ~w(grok)},
          {"auto", ~w(grok)}
        ] do
      limit(dir, %{"maxRuntimeMode" => mode})
      listed = Map.new(ImageGeneration.providers()["providers"], &{&1["instanceId"], &1})

      for id <- refused do
        assert %{"status" => "unavailable", "message" => message} = listed[id]
        assert message =~ "#{id} cannot generate images here. Acme limits threads to "

        assert ImageGeneration.generate("A boat", %{"instanceId" => id}) ==
                 {:error, :unavailable, message}
      end

      for id <- ~w(codex grok) -- refused, do: assert(listed[id]["status"] == "ready")
    end

    # Nor when the user leaves the provider to the MC.
    limit(dir, %{"maxRuntimeMode" => "approval-required"})
    assert ImageGeneration.providers()["selection"] == nil
    assert {:error, :unavailable, _} = ImageGeneration.generate("A boat", nil)
    refute File.exists?(ran)

    limit(dir, %{"maxRuntimeMode" => "full-access"})
    assert {:error, :failed, _} = ImageGeneration.generate("A boat", %{"instanceId" => "grok"})
    assert File.exists?(ran)
  end

  defp limit(dir, limits) do
    Policy.deploy(dir, Policy.document(%{}, %{"limits" => limits}))
    assert ManagedPolicy.load() == :ok
  end
end

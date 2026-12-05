defmodule HalC2.ShellAgentSandboxTest do
  # This MC's project rows say whether the project's agents run in the sandbox here,
  # so a client of another MC in the cluster shows this one's state
  # (features/settings/agent-sandbox.feature).
  # Uses the MC-wide named Store and Shell processes.
  use ExUnit.Case, async: false

  alias HalC2.{Shell, Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    start_supervised!(HalC2.Settings)
    start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Shell)
    :ok
  end

  defp put_settings(change) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.merge(settings, change), version)
    :ok = Shell.sync()
  end

  # The answers of the machine checks the test stands in for, by tier: the shell's
  # own read is no longer listened to.
  defp machines(answers) do
    ref = make_ref()
    :sys.replace_state(Shell, &%{&1 | providers_read: ref})
    send(Shell, {:agent_sandbox_machine, ref, answers})
    :ok = Shell.sync()
  end

  defp sandbox_of(id) do
    {"project", row} = Shell.row(node(), id)
    row["agentSandbox"]
  end

  test "a project's row follows its sandbox setting and what this machine can do" do
    Shell.put_row(
      "p1",
      {"project", %{"id" => "p1", "title" => "shop", "workspaceRoot" => "/srv"}}
    )

    :ok = Shell.sync()
    assert sandbox_of("p1") == %{"on" => false, "tier" => "off"}

    machines(%{"os" => {:ok, HalC2.AgentSandbox.Bubblewrap}})
    put_settings(%{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => true}}})
    assert sandbox_of("p1") == %{"on" => true, "tier" => "os", "driver" => "bubblewrap"}

    machines(%{"os" => {:error, "The agent sandbox needs socat, which this machine lacks."}})

    assert sandbox_of("p1") == %{
             "on" => true,
             "tier" => "os",
             "reason" => "The agent sandbox needs socat, which this machine lacks."
           }

    put_settings(%{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => false}}})
    assert sandbox_of("p1") == %{"on" => false, "tier" => "off"}
  end

  test "a microVM project's row follows the cached microVM answer, not the OS one" do
    Shell.put_row(
      "p1",
      {"project", %{"id" => "p1", "title" => "shop", "workspaceRoot" => "/srv"}}
    )

    # No tier checked yet (this also stops the shell listening to its own read).
    machines(%{})
    put_settings(%{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => "microvm"}}})

    # No answer yet, then an OS answer alone: only that the tier is on. The row
    # never runs the microVM check itself (which would name this machine's KVM
    # and image); it waits for the check read beside the providers.
    assert sandbox_of("p1") == %{"on" => true, "tier" => "microvm"}

    machines(%{"os" => {:ok, HalC2.AgentSandbox.Bubblewrap}})
    assert sandbox_of("p1") == %{"on" => true, "tier" => "microvm"}

    machines(%{
      "os" => {:ok, HalC2.AgentSandbox.Bubblewrap},
      "microvm" => {:error, "The agent microVM needs /dev/kvm, which this machine lacks."}
    })

    assert sandbox_of("p1") == %{
             "on" => true,
             "tier" => "microvm",
             "reason" => "The agent microVM needs /dev/kvm, which this machine lacks."
           }

    machines(%{"microvm" => {:ok, HalC2.AgentSandbox.MicroVM}})
    assert sandbox_of("p1") == %{"on" => true, "tier" => "microvm", "driver" => "microvm"}

    put_settings(%{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => false}}})
    assert sandbox_of("p1") == %{"on" => false, "tier" => "off"}
  end
end

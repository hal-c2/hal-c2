defmodule HalC2.AgentMicroVMTest do
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.Mounts

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :agent_microvm)
    home = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))

    on_exit(fn ->
      restore(:agent_microvm, previous)
      restore(:home, home)
    end)

    workspace = Path.join(dir, "workspace")
    File.mkdir_p!(workspace)
    {:ok, workspace: workspace, dir: dir}
  end

  test "legacy settings name the OS tier and current settings name all three" do
    assert AgentSandbox.tier(true) == "os"
    assert AgentSandbox.tier(false) == "off"
    assert AgentSandbox.tier(nil) == "off"
    assert AgentSandbox.tier("os") == "os"
    assert AgentSandbox.tier("microvm") == "microvm"
    assert AgentSandbox.tier("unknown") == "off"
  end

  test "a mount inside the workspace cannot escape through a symlink or ..", %{
    workspace: workspace,
    dir: dir
  } do
    outside = Path.join(dir, "outside")
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(workspace, "escape"))

    for path <- [Path.join(workspace, "escape"), workspace <> "/sub/../../outside"] do
      assert {:error, reason} = Mounts.resolve(%{spec(workspace) | writable: [path]}, [], [])
      assert reason =~ "escapes"
    end
  end

  test "a symlink to another path in the workspace mounts where it leads", %{workspace: workspace} do
    real = Path.join(workspace, "real")
    File.mkdir_p!(real)
    link = Path.join(workspace, "link")
    File.ln_s!(real, link)

    assert {:ok, mounts} = Mounts.resolve(%{spec(workspace) | writable: [link]}, [], [])
    assert Enum.any?(mounts, &(&1.host == real and &1.guest == link and &1.mode == :rw))
  end

  test "a symlink loop fails closed", %{workspace: workspace} do
    a = Path.join(workspace, "a")
    b = Path.join(workspace, "b")
    File.ln_s!(b, a)
    File.ln_s!(a, b)

    assert {:error, reason} = Mounts.resolve(%{spec(workspace) | writable: [a]}, [], [])
    assert reason =~ "symlink loop"
  end

  test "the mount modes allow only their own operations" do
    for mode <- [:ro, :rw, :rw_no_delete] do
      assert Mounts.allows?(:read, mode)
      assert Mounts.allows?(:write, mode) == (mode != :ro)
      assert Mounts.allows?(:delete, mode) == (mode == :rw)
      assert Mounts.allows?(:rename, mode) == (mode == :rw)
    end
  end

  test "no KVM, VMM or guest image refuses the tier", %{dir: dir} do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm-missing")
    configure(image, kvm)
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "/dev/kvm"

    File.write!(kvm, "")
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "cloud-hypervisor"

    make_image(image)
    assert MicroVM.check() == :ok
    File.chmod!(Path.join(image, "cloud-hypervisor"), 0o644)
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "not executable"
  end

  test "host runtime executables use the guest while their host PATH stays available", %{
    workspace: workspace,
    dir: dir
  } do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm")
    File.write!(kvm, "")
    configure(image, kvm)
    make_image(image)

    for {host, guest} <- %{
          "/host/tools/node" => "/usr/bin/node",
          "python3.12" => "/usr/bin/python3",
          "/host/tools/npm" => "/usr/bin/npm",
          "/host/tools/git" => "/usr/bin/git",
          "/host/tools/bash" => "/bin/bash",
          "/host/tools/provider-native" => "/host/tools/provider-native"
        } do
      assert {:ok, path, _launcher} =
               MicroVM.request([host], [{"PATH", "/host/tools:/usr/bin"}], spec(workspace))

      request = path |> File.read!() |> JSON.decode!()
      File.rm_rf!(Path.dirname(path))
      assert request["argv"] == [guest]

      assert request["env"]["PATH"] ==
               "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/host/tools:/usr/bin"

      refute Enum.any?(request["mounts"], &(&1["host"] == host))
    end
  end

  test "the owning MC's project row names the microVM tier and its setup failure", %{
    workspace: workspace,
    dir: dir
  } do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm")
    File.write!(kvm, "")
    configure(image, kvm)
    project = %{"id" => "p1", "workspaceRoot" => workspace}
    settings = %{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => "microvm"}}}

    assert %{"on" => true, "tier" => "microvm", "reason" => reason} =
             AgentSandbox.state(project, settings, nil)

    assert reason =~ "cloud-hypervisor"
    make_image(image)

    assert AgentSandbox.state(project, settings, nil) == %{
             "on" => true,
             "tier" => "microvm",
             "driver" => "microvm"
           }
  end

  defp spec(workspace) do
    %{
      driver: MicroVM,
      tier: "microvm",
      provider: "unknown",
      workspace: workspace,
      writable: [],
      readable: [],
      protected: [],
      no_delete: [],
      hosts: [],
      endpoint: %{socket: "/run/egress/s"},
      mc_port: 3780,
      key: "key"
    }
  end

  defp configure(image, kvm) do
    Application.put_env(:hal_c2, :agent_microvm,
      image_dir: image,
      kvm: kvm,
      run_dir: Path.join(System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(), "microvm-test")
    )
  end

  defp make_image(image) do
    File.mkdir_p!(image)

    for name <- ~w(cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz) do
      path = Path.join(image, name)
      File.write!(path, "")
      File.chmod!(path, 0o755)
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:hal_c2, key, value)
  defp restore(key, :error), do: Application.delete_env(:hal_c2, key)
end

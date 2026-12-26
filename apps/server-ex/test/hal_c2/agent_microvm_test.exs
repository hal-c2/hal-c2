defmodule HalC2.AgentMicroVMTest do
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.Mounts
  alias HalC2.AgentSandbox.Shim
  alias HalC2.Test.{Env, FakeMise}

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

  test "an image whose guest is not this version's refuses the tier", %{dir: dir} do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm")
    File.write!(kvm, "")
    configure(image, kvm)
    make_image(image)
    assert MicroVM.check() == :ok

    File.write!(Path.join(image, "guest_agent.py"), "# an older guest\n")
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "another version of HAL-C2"
    assert reason =~ "mix hal_c2.microvm.image"

    File.rm!(Path.join(image, "guest_agent.py"))
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "no guest_agent.py"
  end

  # The guest shares a single file's folder, and all of home for the read-only paths
  # under it, and runs the agent as the user who owns them: nothing but the staging
  # folder's own mode is between the agent and the rest of what is shared.
  test "the guest stages wider shares where only root reaches them", %{dir: dir} do
    staging = Path.join(dir, "staging")
    guest = Path.join([:code.priv_dir(:hal_c2), "agent-microvm", "guest_agent.py"])

    script = """
    import importlib.util, json, subprocess, sys
    spec = importlib.util.spec_from_file_location("guest_agent", sys.argv[1])
    guest = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(guest)
    guest.STAGING = sys.argv[2]
    mounted = []
    guest.subprocess = type("Fake", (), {
        "DEVNULL": None, "run": staticmethod(lambda argv, **_: mounted.append(argv))})
    staged = {}
    for mount in json.loads(sys.argv[3]):
        guest.mount_share(mount, staged)
    print(json.dumps(mounted))
    """

    file = Path.join(dir, "guest/config")
    tools = Path.join(dir, "guest/tools")

    mounts = [
      %{tag: "fs0", path: file, mode: "rw", kind: "file", staged: true, source: "config"},
      %{tag: "fs1", path: tools, mode: "ro", kind: "directory", staged: true, source: "a/tools"}
    ]

    {out, 0} =
      System.cmd("python3", ["-B", "-c", script, guest, staging, JSON.encode!(mounts)],
        stderr_to_stdout: true
      )

    mounted = JSON.decode!(out)
    assert ["mount", "--bind", Path.join(staging, "fs0/config"), file] in mounted
    assert ["mount", "--bind", Path.join(staging, "fs1/a/tools"), tools] in mounted
    assert Bitwise.band(File.stat!(staging).mode, 0o777) == 0o700
  end

  test "a review's launch shares each path itself, never the whole home folder", %{
    workspace: workspace,
    dir: dir
  } do
    home = Path.join(dir, "home")
    tools = Path.join(home, ".local/tools")
    File.mkdir_p!(tools)
    HalC2.Test.Env.put_system("HOME", home)
    spec = %{spec(workspace) | readable: [tools]}

    assert {:ok, mounts} = Mounts.resolve(spec, [], [])
    assert %{share: ^home} = Enum.find(mounts, &(&1.guest == tools))

    assert {:ok, mounts} = Mounts.resolve(Map.put(spec, :review, true), [], [])
    assert %{host: ^tools} = mount = Enum.find(mounts, &(&1.guest == tools))
    refute Map.has_key?(mount, :share)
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
      # Behind the guest's own start check.
      assert ["/bin/sh", "-c", _check, "agent-start", ^guest] = request["argv"]

      assert request["env"]["PATH"] ==
               "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/host/tools:/usr/bin"

      refute Enum.any?(request["mounts"], &(&1["host"] == host))
    end
  end

  # hal-c2/hal-c2#3779
  test "a review's tools are mounted from their install folders, behind the guest's own", %{
    workspace: workspace,
    dir: dir
  } do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm")
    File.write!(kvm, "")
    configure(image, kvm)
    make_image(image)

    [mise, config] = for name <- ~w(mise config), do: Path.join(dir, name)
    [age, node] = for name <- ~w(age node), do: Path.join(dir, "installs/#{name}/1.0/bin")
    Env.put_system("MISE_CONFIG_DIR", config)
    Env.put_system("MISE_STATE_DIR", Path.join(dir, "state"))
    FakeMise.write!(mise)
    for path <- [config, age, node, Path.join(dir, "shims")], do: File.mkdir_p!(path)

    for {name, bin} <- [{"age", age}, {"node", node}] do
      File.write!(Path.join(bin, name), "")
      File.chmod!(Path.join(bin, name), 0o755)
      File.ln_s!(mise, Path.join([dir, "shims", name]))
    end

    tools = for bin <- [age, node], do: {"tool", Path.dirname(bin)}
    File.write!(Path.join(config, "config.toml"), FakeMise.config(tools))

    env = [{"PATH", Path.join(dir, "shims") <> ":/usr/bin"}]
    launch = Shim.with_tools(%{argv: ["/agent"], env: env, readable: []}, [workspace])
    spec = %{spec(workspace) | readable: launch.readable}
    assert {:ok, path, _launcher} = MicroVM.request(launch.argv, launch.env, spec)
    request = path |> File.read!() |> JSON.decode!()
    File.rm_rf!(Path.dirname(path))

    assert request["env"]["PATH"] ==
             "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:#{age}:#{node}:/usr/bin"

    read_only = for %{"mode" => "ro", "guest" => guest} <- request["mounts"], do: guest
    for bin <- [age, node], do: assert(Path.dirname(bin) in read_only)
    refute Enum.any?(read_only, &(&1 in [dir, Path.join(dir, "shims"), config]))
  end

  test "the owning MC's project row names the microVM tier and its checked answer", %{
    workspace: workspace
  } do
    project = %{"id" => "p1", "workspaceRoot" => workspace}
    settings = %{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => "microvm"}}}

    missing = "The agent microVM has no cloud-hypervisor at /nowhere/cloud-hypervisor."

    assert AgentSandbox.state(project, settings, %{"microvm" => {:error, missing}}) ==
             %{"on" => true, "tier" => "microvm", "reason" => missing}

    assert AgentSandbox.state(project, settings, %{"microvm" => {:ok, MicroVM}}) == %{
             "on" => true,
             "tier" => "microvm",
             "driver" => "microvm"
           }

    # Not checked yet: only that it is on, as the OS tier says while unknown. An
    # answer for the OS tier is not this tier's.
    assert AgentSandbox.state(project, settings, nil) == %{"on" => true, "tier" => "microvm"}

    assert AgentSandbox.state(project, settings, %{
             "os" => {:ok, HalC2.AgentSandbox.Bubblewrap}
           }) == %{"on" => true, "tier" => "microvm"}
  end

  test "the project row does not run the microVM check itself", %{
    workspace: workspace,
    dir: dir
  } do
    image = Path.join(dir, "image")
    kvm = Path.join(dir, "kvm")
    File.write!(kvm, "")
    configure(image, kvm)
    project = %{"id" => "p1", "workspaceRoot" => workspace}
    settings = %{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => "microvm"}}}

    # The check itself would refuse (there is no image), yet the row follows only
    # the injected answer, so `state/3` cannot have run it. Before the fix the
    # first assertion said the missing cloud-hypervisor instead.
    assert {:error, reason} = MicroVM.check()
    assert reason =~ "cloud-hypervisor"

    assert AgentSandbox.state(project, settings, %{"microvm" => {:ok, MicroVM}}) ==
             %{"on" => true, "tier" => "microvm", "driver" => "microvm"}

    assert AgentSandbox.state(project, settings, nil) == %{"on" => true, "tier" => "microvm"}

    # And with a good image the row still follows the injected answer, not a check.
    make_image(image)
    assert MicroVM.check() == :ok

    assert AgentSandbox.state(project, settings, %{"microvm" => {:error, "checked: no"}}) ==
             %{"on" => true, "tier" => "microvm", "reason" => "checked: no"}
  end

  test "an unsupported architecture is named, not called unsupported", %{dir: dir} do
    os_type = Application.fetch_env(:hal_c2, :os_type)
    system_architecture = Application.fetch_env(:hal_c2, :system_architecture)
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    Application.put_env(:hal_c2, :system_architecture, ~c"aarch64-unknown-linux-gnu")

    on_exit(fn ->
      restore(:os_type, os_type)
      restore(:system_architecture, system_architecture)
    end)

    configure(Path.join(dir, "image"), Path.join(dir, "kvm"))
    assert {:error, reason} = MicroVM.check()
    assert reason == "The agent microVM does not support aarch64 yet."
    refute reason =~ "unsupported"

    # x86_64 under either spelling is the supported architecture: the refusal
    # moves on to the missing KVM device.
    for triple <- [~c"x86_64-pc-linux-gnu", ~c"amd64-pc-linux-gnu"] do
      Application.put_env(:hal_c2, :system_architecture, triple)
      assert {:error, reason} = MicroVM.check()
      assert reason =~ "/dev/kvm"
    end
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

    File.cp!(
      Path.join([:code.priv_dir(:hal_c2), "agent-microvm", "guest_agent.py"]),
      Path.join(image, "guest_agent.py")
    )
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:hal_c2, key, value)
  defp restore(key, :error), do: Application.delete_env(:hal_c2, key)
end

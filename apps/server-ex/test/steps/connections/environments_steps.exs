defmodule HalC2.Steps.Connections.Environments do
  @moduledoc """
  Steps for `features/connections/environments.feature`: the MC's side of a
  client's environment list, its descriptor and the persisted environment icon.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # The client's list of environments is client state; the MC's part is that
  # pairing with it over HTTP gives the client a session, as for any other environment.
  step "a client paired with two environments", context do
    {:ok, %{"credential" => credential}} = HalC2.Auth.create_pairing_link(%{"label" => "Laptop"})

    {200, %{"access_token" => access, "token_type" => "Bearer"}} =
      Mc.pair_http(context.mc, credential)

    Map.put(context, :paired_access, access)
  end

  # The machine's SSH server and Tailscale: a listener on a free port and a fake
  # `tailscale` stand in for them.
  defp ssh_listening(context, ip) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: ip])
    {:ok, port} = :inet.port(socket)
    set_env(:remote_open_ssh_port, port)
    Map.put(context, :ssh_listener, socket)
  end

  defp nothing_listening(context) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    set_env(:remote_open_ssh_port, port)
    context
  end

  defp fake_tailscale(script) do
    path = Path.join(System.tmp_dir!(), "fake-tailscale-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\n" <> script <> "\n")
    File.chmod!(path, 0o755)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    set_env(:tailscale_command, [path])
  end

  # --- commands over SSH ------------------------------------------------------------------------

  @host_says "build-box: down for maintenance until 18:00"
  @banner "Authorised use only"

  # A stand-in for the `ssh` git runs for a project's remote, and for the one the MC asks
  # GitHub with. Git reads the remote's standard output itself, so only the second has both.
  step "the MC runs a command on a remote host over SSH that prints diagnostics and then hangs",
       context do
    dir = Mc.tmp_dir(context.mc, "ssh")
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!/bin/sh
    case "$*" in *git@github.com*) echo #{sh(@banner)};; esac
    echo #{sh(@host_says)} >&2
    exec sleep 600
    """)

    File.chmod!(ssh, 0o755)

    # What it says of GitHub's answer is no warning.
    Logger.put_module_level(HalC2.Git, :info)
    ExUnit.Callbacks.on_exit(fn -> Logger.delete_module_level(HalC2.Git) end)
    context = context |> World.capture_log() |> World.create_project("shop")
    root = World.project(context, "shop").root
    World.git!(root, ["config", "core.sshCommand", sh(ssh)])
    World.git!(root, ~w(remote add origin git@build-box:acme/shop.git))
    World.git!(root, ~w(update-ref refs/remotes/origin/main HEAD))
    World.git!(root, ~w(branch --set-upstream-to=origin/main))

    # The MC asks GitHub over SSH where the GitHub CLI is signed in and an agent runs.
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\nexit 1\n")
    File.chmod!(gh, 0o755)
    File.write!(Path.join(dir, "hosts.yml"), "github.com:\n    user: acme\n")
    World.put_os_env("GH_CONFIG_DIR", dir)
    World.put_os_env("SSH_AUTH_SOCK", Path.join(dir, "agent.sock"))
    World.put_os_env("PATH", dir <> ":" <> System.get_env("PATH"))
    context
  end

  step "the SSH command times out", context do
    HalC2.Test.OverdueGit.after_printing([@host_says])
    root = World.project(context, "shop").root
    {reply, context} = World.call(context, "vcs.pull", %{"cwd" => root})

    HalC2.Test.OverdueGit.after_printing([@banner, @host_says])
    before = for {"GIT_CONFIG_" <> _ = name, value} <- System.get_env(), do: {name, value}

    ExUnit.Callbacks.on_exit(fn ->
      for {"GIT_CONFIG_" <> _ = name, _} <- System.get_env(), do: System.delete_env(name)
      System.put_env(before)
    end)

    assert {:asking, pid} = HalC2.Git.use_gh_for_github()
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, HalC2.Test.Wait.ms()
    Map.put(context, :reply, reply)
  end

  step "the reported error retains the stdout and stderr captured before the deadline",
       context do
    assert {:error, _message, %{"_tag" => "GitCommandError", "detail" => detail}} = context.reply
    assert detail =~ ~r/git pull timed out after \d+ ms\. It had printed:\n/
    assert detail =~ @host_says

    assert [asked] =
             for(
               line <- String.split(World.logged(context), "\n"),
               line =~ "SSH did not answer",
               do: line
             )

    assert asked =~ @banner
    assert asked =~ @host_says
    context
  end

  defp set_env(key, value) do
    before = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  defp mdns_name do
    {:ok, hostname} = :inet.gethostname()
    (hostname |> List.to_string() |> String.split(".") |> hd()) <> ".local"
  end

  step "no SSH server is listening on this machine", context do
    fake_tailscale(~s(echo '{"Self":{"DNSName":"box.tail.ts.net."}}'))
    nothing_listening(context)
  end

  step "the SSH server listens only on IPv6 loopback", context do
    fake_tailscale("exit 1")
    ssh_listening(context, {0, 0, 0, 0, 0, 0, 0, 1})
  end

  step "Tailscale reports a MagicDNS name and the machine has a name", context do
    fake_tailscale(~s(echo '{"Self":{"DNSName":"box.tail.ts.net."}}'))
    ssh_listening(context, {127, 0, 0, 1})
  end

  step "Tailscale is not available", context do
    fake_tailscale("exit 1")
    ssh_listening(context, {127, 0, 0, 1})
  end

  # Tailscale's own SSH answers on the tailnet with no SSH server. `tailscale down` leaves
  # it switched on, and the status still names the machine.
  step "Tailscale reports a MagicDNS name and serves SSH", context do
    tailscale_ssh("Running", %{"RunSSH" => true, "WantRunning" => true})
    context
  end

  step "Tailscale reports a MagicDNS name and does not serve SSH", context do
    tailscale_ssh("Running", %{"RunSSH" => false, "WantRunning" => true})
    context
  end

  step "Tailscale reports a MagicDNS name and was taken down with SSH still switched on",
       context do
    tailscale_ssh("Stopped", %{"RunSSH" => true, "WantRunning" => false})
    context
  end

  # 127.0.0.2 stands in for the tailnet address: this machine's, and not the loopback
  # address other SSH servers answer on.
  step "sshd on the MC listens only on the machine's Tailscale IPv4 address", context do
    tailscale_ssh("Running", %{"RunSSH" => false, "WantRunning" => true}, ["127.0.0.2"])
    ssh_listening(context, {127, 0, 0, 2})
  end

  defp tailscale_ssh(state, prefs, ips \\ []) do
    self = %{"DNSName" => "box.tail.ts.net.", "TailscaleIPs" => ips}
    status = JSON.encode!(%{"BackendState" => state, "Self" => self})

    fake_tailscale("""
    case "$*" in
      "status --json") echo #{sh(status)} ;;
      "debug prefs") echo #{sh(JSON.encode!(prefs))} ;;
      *) exit 1 ;;
    esac
    """)
  end

  step "finding the machine's SSH names takes longer than a client should wait", context do
    fake_tailscale("sleep 5")
    set_env(:remote_open_budget_ms, 50)
    ssh_listening(context, {127, 0, 0, 1})
  end

  step "a client asks the MC for its configuration", context do
    ask_for_configuration(context)
  end

  step "the MC advertises its SSH names", context do
    ask_for_configuration(context)
  end

  defp ask_for_configuration(context) do
    Mc.ensure(HalC2.Settings)

    client =
      World.client(context)
      |> Mc.sub(21, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == 21))
    context |> World.put_client(client) |> Map.put(:server_config, frame["config"])
  end

  step "the MC advertises no SSH names for opening workspaces over SSH", context do
    assert context.server_config["remoteOpenTargets"] == []
    context
  end

  step "the MC advertises its names, because it is listening for opening workspaces over SSH",
       context do
    assert context.server_config["remoteOpenTargets"] == [
             %{"kind" => "mdns", "host" => mdns_name()}
           ]

    context
  end

  step "the MC advertises the tailnet name first, then the .local name for opening workspaces over SSH",
       context do
    assert context.server_config["remoteOpenTargets"] == [
             %{"kind" => "tailscale", "host" => "box.tail.ts.net"},
             %{"kind" => "mdns", "host" => mdns_name()}
           ]

    context
  end

  step "the MC advertises only the machine's .local name for opening workspaces over SSH",
       context do
    assert context.server_config["remoteOpenTargets"] == [
             %{"kind" => "mdns", "host" => mdns_name()}
           ]

    context
  end

  step "the MC advertises only the tailnet name for opening workspaces over SSH", context do
    only_the_tailnet_name(context)
  end

  step "it advertises the Tailscale MagicDNS name and omits mDNS names", context do
    only_the_tailnet_name(context)
  end

  defp only_the_tailnet_name(context) do
    assert context.server_config["remoteOpenTargets"] == [
             %{"kind" => "tailscale", "host" => "box.tail.ts.net"}
           ]

    context
  end

  step "the configuration arrives without SSH names", context do
    assert context.server_config["remoteOpenTargets"] == []
    context
  end

  step "a client reads the MC's descriptor", context do
    {200, descriptor} = Mc.http(context.mc, :get, "/.well-known/hal-c2/environment")
    Map.put(context, :descriptor, descriptor)
  end

  step "it names the environment id, label, platform and detected machine kind", context do
    descriptor = context.descriptor
    assert descriptor["environmentId"] == context.mc.environment
    {:ok, host} = :inet.gethostname()
    assert descriptor["label"] == (System.get_env("HAL_C2_LABEL") || List.to_string(host))
    assert %{"os" => os, "arch" => arch} = descriptor["platform"]
    assert is_binary(os) and is_binary(arch)
    assert descriptor["platform"]["machine"] == HalC2.Environment.Machine.kind()
    assert descriptor["capabilities"]["environmentIcon"] == true
    context
  end

  # Windows programs run from the distro's PATH; `cmd.exe /c hostname` answers with CRLF.
  step "an MC runs inside a WSL distro on a Windows host", context do
    bin = Mc.tmp_dir(context.mc, "wsl-bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "cmd.exe"), "#!/bin/sh\nprintf 'WINBOX\\r\\n'\n")
    File.chmod!(Path.join(bin, "cmd.exe"), 0o755)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    World.put_os_env("HAL_C2_LABEL", nil)
    World.put_os_env("WSL_DISTRO_NAME", "Ubuntu")
    World.put_app_env(:wsl, true)
    context
  end

  # The descriptor is what a remote client reads and the cluster's own entry what the
  # sidebar lists, so both carry the label.
  step "any local or remote client lists connected environments", context do
    {200, descriptor} = Mc.http(context.mc, :get, "/.well-known/hal-c2/environment")
    Map.put(context, :descriptor, descriptor)
  end

  step "the WSL environment is labelled with both its Windows host name and WSL designation",
       context do
    assert context.descriptor["label"] == "WINBOX (WSL: Ubuntu)"
    assert context.descriptor["platform"]["wsl"] == true
    assert HalC2.Environment.label() == "WINBOX (WSL: Ubuntu)"
    context
  end

  step "a paired administrator's client", context do
    admin_client(context)
  end

  step "it sets the environment icon to {string}", %{args: [icon]} = context do
    set_icon(context, icon)
  end

  step "the MC's settings still name {string} as the environment icon",
       %{args: [icon]} = context do
    {settings, context} = read_settings(admin_client(context))
    assert settings["environmentIcon"] == icon
    context
  end

  step "an environment icon was chosen", context do
    context |> admin_client() |> set_icon("mac-studio")
  end

  step "a client clears the environment icon", context do
    set_icon(context, nil)
  end

  step "the MC's settings name no icon", context do
    {settings, context} = read_settings(context)
    assert settings["environmentIcon"] == nil
    assert HalC2.Settings.settings()["environmentIcon"] == nil
    context
  end

  step "the descriptor still names the machine the MC detected", context do
    {200, descriptor} = Mc.http(context.mc, :get, "/.well-known/hal-c2/environment")
    assert descriptor["platform"]["machine"] == HalC2.Environment.Machine.kind()
    context
  end

  defp admin_client(context) do
    Mc.ensure(HalC2.Settings)
    access = Mc.pair(Mc.admin_scopes(), "Admin")
    World.put_client(context, Mc.connect_as(context.mc, access))
  end

  defp read_settings(context) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    {settings, Map.put(context, :settings_version, version)}
  end

  defp set_icon(context, icon) do
    {settings, context} = read_settings(context)

    {%{"version" => _}, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => Map.put(settings, "environmentIcon", icon),
        "version" => context.settings_version
      })

    context
  end
end

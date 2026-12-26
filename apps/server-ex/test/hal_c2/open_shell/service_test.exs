defmodule HalC2.OpenShell.ServiceTest do
  # The service manager is chosen through the app env.
  use ExUnit.Case, async: false

  alias HalC2.OpenShell
  alias HalC2.OpenShell.Config
  alias HalC2.OpenShell.Service
  alias HalC2.Test.FakeOpenShell
  alias HalC2.Test.Storage
  alias HalC2.Test.SystemdUnit

  @moduletag :tmp_dir

  # xmerl ships with OTP but is no dependency of the MC, so Mix leaves it off the path.
  setup_all do
    [ebin] = Path.wildcard(Path.join([to_string(:code.root_dir()), "lib", "xmerl-*", "ebin"]))
    true = :code.add_patha(String.to_charlist(ebin))
    :ok
  end

  @state %{
    "mode" => "managed",
    "version" => "0.1.7",
    "port" => 17_670,
    "driver" => "podman",
    "socket" => "/run/user/1000/podman/podman.sock",
    "endpoint" => "https://127.0.0.1:17670"
  }

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    log = Storage.fake_service_manager(bin)
    # This user already lingers; the tests that it is switched on set it off.
    File.touch!(Path.join(bin, "linger"))

    FakeOpenShell.put_env(
      home: Path.join(dir, "mc dir"),
      service_platform: {:unix, :linux},
      service_user_home: Path.join(dir, "user"),
      systemctl_command: Path.join(bin, "systemctl"),
      loginctl_command: Path.join(bin, "loginctl"),
      launchctl_command: Path.join(bin, "launchctl")
    )

    %{log: log}
  end

  describe "systemd" do
    test "the unit runs the pinned gateway with its environment pinned" do
      unit = Service.render(:systemd, @state)
      lines = String.split(unit, "\n")

      assert "Wants=podman.socket" in lines
      assert "UMask=0077" in lines
      assert "NoNewPrivileges=yes" in lines

      # The user manager's environment is not the gateway's: it starts from an empty one.
      [exec] = for "ExecStart=" <> argv <- lines, do: argv
      assert exec =~ ~r{\A/usr/bin/env -i }
      assert exec =~ " OPENSHELL_TELEMETRY_ENABLED=false "
      assert exec =~ " OPENSHELL_DISABLE_TLS=false "
      refute Enum.any?(lines, &String.starts_with?(&1, "Environment="))

      # The home has a space in it: every path is one quoted argument.
      assert exec =~ ~s("#{OpenShell.gateway_bin("0.1.7")}" --config "#{OpenShell.config_path()}")

      refute unit =~ "docker.sock"
    end

    test "the gateway waits for Podman's socket" do
      podman = String.split(Service.render(:systemd, @state), "\n")
      assert "After=podman.socket" in podman
    end

    # Without lingering the user manager, and the gateway with it, stops at logout
    # and does not start at boot.
    test "install switches lingering on for a user who does not linger", %{log: log} do
      Storage.service_state(log, "linger", false)
      assert :ok = Service.install(@state)
      assert [first | _] = Storage.service_calls(log)
      assert first =~ ~r/\Aloginctl enable-linger --no-ask-password \d+\z/
    end

    test "a systemd that cannot say whether this user lingers is refused", %{log: log} do
      Storage.service_state(log, "no-logind", true)
      assert {:error, "[linger-unavailable] " <> _} = Service.install(@state)
      refute File.exists?(Service.unit_path(:systemd))
      assert ["loginctl enable-linger" <> _] = Storage.service_calls(log)
    end

    test "install writes the unit, enables and restarts it; uninstall takes it away", %{log: log} do
      assert :ok = Service.install(@state)
      path = Service.unit_path(:systemd)
      assert File.read!(path) == Service.render(:systemd, @state)

      assert Storage.service_calls(log) == [
               # The reaper and then the gateway stop before their units are written.
               "systemctl --user stop #{Service.reap_name(:timer)}",
               "systemctl --user stop #{Service.reap_name(:systemd)}",
               "systemctl --user stop #{Service.name(:systemd)}",
               "systemctl --user daemon-reload",
               "systemctl --user enable #{Service.name(:systemd)}",
               "systemctl --user restart #{Service.name(:systemd)}",
               "systemctl --user enable --now #{Service.reap_name(:timer)}"
             ]

      # The reaper, beside it, so a review's lease ends while the MC is down too.
      for {path, unit} <- Service.reaper(:systemd), do: assert(File.read!(path) == unit)

      assert %{"installed" => true, "running" => true, "current" => true} = Service.status(@state)
      assert %{"current" => false} = Service.status(%{@state | "version" => "0.1.8"})

      assert :ok = Service.stop()
      assert %{"running" => false} = Service.status(@state)

      File.rm!(log)
      assert :ok = Service.uninstall()
      refute File.exists?(path)

      assert Storage.service_calls(log) == [
               "systemctl --user stop #{Service.reap_name(:timer)}",
               "systemctl --user stop #{Service.reap_name(:systemd)}",
               "systemctl --user stop #{Service.name(:systemd)}",
               "systemctl --user disable #{Service.reap_name(:timer)}",
               "systemctl --user disable #{Service.name(:systemd)}",
               "systemctl --user daemon-reload"
             ]

      for {path, _} <- Service.reaper(:systemd), do: refute(File.exists?(path))

      assert %{"installed" => false, "running" => false} = Service.status(@state)
      assert :ok = Service.uninstall()
    end

    test "the reaper runs openshell reap every minute with the MC's home", %{tmp_dir: dir} do
      previous =
        Map.new(
          ~w(HAL_C2_MC_HOME XDG_DATA_HOME XDG_STATE_HOME MIX_HOME RELEASE_ROOT),
          &{&1, System.get_env(&1)}
        )

      on_exit(fn ->
        for {name, value} <- previous,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
      end)

      System.put_env("HAL_C2_MC_HOME", Path.join(dir, "mc dir"))
      System.put_env("XDG_DATA_HOME", Path.join(dir, "xdg data"))
      System.delete_env("XDG_STATE_HOME")
      System.put_env("MIX_HOME", Path.join(dir, "mix"))
      System.delete_env("RELEASE_ROOT")

      [{service, unit}, {timer, schedule}] = Service.reaper(:systemd)
      assert Path.basename(service) == "hal-c2-openshell-#{OpenShell.instance()}-reap.service"
      assert Path.basename(timer) == "hal-c2-openshell-#{OpenShell.instance()}-reap.timer"
      assert Path.basename(timer) == Service.reap_name(:timer)

      lines = String.split(unit, "\n")
      assert "Type=oneshot" in lines
      # After the gateway, which is after its runtime, and pulling in neither.
      assert "After=#{Service.name(:systemd)}" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, ["Wants=", "Requires="]))
      [exec] = for "ExecStart=" <> argv <- lines, do: argv
      root = HalC2.Service.unit_value(OpenShell.root(), :exec)
      assert String.ends_with?(exec, " hal_c2.openshell reap --root #{root}")
      assert ~s(Environment=HAL_C2_MC_HOME="#{Path.join(dir, "mc dir")}") in lines

      # Every XDG base, overridden or not, so the user manager's own cannot move it.
      assert ~s(Environment=XDG_DATA_HOME="#{Path.join(dir, "xdg data")}") in lines

      assert "Environment=XDG_STATE_HOME=#{Path.join(HalC2.Paths.user_home(), ".local/state")}" in lines

      # A checkout's reaper runs `mix`, which finds Hex through the MC's MIX_HOME.
      assert ~s(Environment=MIX_HOME="#{Path.join(dir, "mix")}") in lines

      assert "OnUnitActiveSec=1min" in String.split(schedule, "\n")
      assert schedule =~ "WantedBy=timers.target"

      # A unit from before the reaper is not current, so install repairs it.
      File.mkdir_p!(Path.dirname(Service.unit_path(:systemd)))
      File.write!(Service.unit_path(:systemd), Service.render(:systemd, @state))
      assert %{"installed" => true, "current" => false} = Service.status(@state)
    end

    test "a unit that is not loaded is already stopped", %{log: log} do
      Storage.service_state(log, "not-loaded", true)
      assert :ok = Service.stop()
      assert :ok = Service.uninstall()
    end

    test "a stop that fails leaves the unit in place, as it was", %{log: log} do
      assert :ok = Service.install(@state)
      unit = File.read!(Service.unit_path(:systemd))
      Storage.service_state(log, "stop-fails", true)
      File.rm!(log)

      assert {:error, _} = Service.stop()
      assert {:error, _} = Service.uninstall()
      # The next version's unit is not written over a gateway that did not stop.
      assert {:error, _} = Service.install(%{@state | "version" => "0.1.8", "driver" => "docker"})
      assert File.read!(Service.unit_path(:systemd)) == unit
      refute Enum.any?(Storage.service_calls(log), &(&1 =~ ~r/daemon-reload|restart/))
      assert %{"running" => true, "current" => true} = Service.status(@state)
      # The gateway runs on, and so does its reaper.
      assert "systemctl --user start #{Service.reap_name(:timer)}" in Storage.service_calls(log)
      assert File.exists?(Path.join(Path.dirname(log), "reap-active"))
    end

    test "a reaper that does not stop keeps its units and the gateway's", %{log: log} do
      assert :ok = Service.install(@state)

      units =
        for path <- [Service.unit_path(:systemd) | Service.reaper_paths(:systemd)],
            do: {path, File.read!(path)}

      Storage.service_state(log, "reap-stop-fails", true)
      File.rm!(log)

      assert {:error, _} = Service.stop()
      assert {:error, _} = Service.install(%{@state | "version" => "0.1.8", "driver" => "docker"})
      assert {:error, _} = Service.uninstall()
      for {path, text} <- units, do: assert(File.read!(path) == text)
      calls = Storage.service_calls(log)
      refute Enum.any?(calls, &(&1 =~ ~r/daemon-reload|restart|disable/))
      # The gateway was never asked to stop, and runs on.
      refute "systemctl --user stop #{Service.name(:systemd)}" in calls
      assert %{"running" => true, "current" => true} = Service.status(@state)
    end

    test "a reap service that does not stop gets its timer back", %{log: log} do
      assert :ok = Service.install(@state)
      Storage.service_state(log, "reap-service-stop-fails", true)
      File.rm!(log)

      assert {:error, _} = Service.stop()
      calls = Storage.service_calls(log)
      refute "systemctl --user stop #{Service.name(:systemd)}" in calls
      assert %{"running" => true} = Service.status(@state)
      # The gateway runs on, and its leases are still reaped.
      assert "systemctl --user start #{Service.reap_name(:timer)}" in calls
      assert File.exists?(Path.join(Path.dirname(log), "reap-active"))
    end

    test "a reaper that does not start again after a failed stop says so", %{log: log} do
      assert :ok = Service.install(@state)
      Storage.service_state(log, "stop-fails", true)
      Storage.service_state(log, "reap-start-fails", true)

      assert {:error, message} = Service.stop()
      assert message =~ "stop #{Service.name(:systemd)}"
      assert message =~ "the reaper did not start again"
      assert message =~ "start #{Service.reap_name(:timer)}"
    end

    test "a gateway that does not start still gets its reaper", %{log: log} do
      Storage.service_state(log, "start-fails", true)

      assert {:error, message} = Service.install(@state)
      assert message =~ "restart #{Service.name(:systemd)}"

      assert "systemctl --user enable --now #{Service.reap_name(:timer)}" in Storage.service_calls(
               log
             )

      assert File.exists?(Path.join(Path.dirname(log), "reap-active"))
    end

    test "uninstall stops a gateway whose unit file is already gone", %{log: log} do
      assert :ok = Service.install(@state)
      File.rm!(Service.unit_path(:systemd))
      File.rm!(log)

      assert :ok = Service.uninstall()

      assert Storage.service_calls(log) == [
               "systemctl --user stop #{Service.reap_name(:timer)}",
               "systemctl --user stop #{Service.reap_name(:systemd)}",
               "systemctl --user stop #{Service.name(:systemd)}",
               "systemctl --user disable #{Service.reap_name(:timer)}"
             ]

      refute File.exists?(Path.join(Path.dirname(log), "active"))
    end

    test "a systemd without a user manager is refused before anything is written", %{log: log} do
      Storage.service_state(log, "no-user-manager", true)
      assert {:error, "[user-manager-unavailable] " <> _} = Service.install(@state)
      refute File.exists?(Service.unit_path(:systemd))
      assert Storage.service_calls(log) == []
    end
  end

  # systemd expands `%` in each setting and `$` in ExecStart=, and takes a path
  # setting's quotes as part of the path.
  describe "a home with systemd's special characters in its path" do
    setup %{tmp_dir: dir} do
      FakeOpenShell.put_env(home: Path.join(dir, ~s(mc %i $HOME "q" \\b &<x>)))
    end

    test "the unit runs the gateway from that path, as written" do
      unit = Service.render(:systemd, @state)

      assert [dir] = SystemdUnit.values(unit, "WorkingDirectory")
      assert SystemdUnit.path(dir) == OpenShell.root()

      assert [exec] = SystemdUnit.values(unit, "ExecStart")
      assert SystemdUnit.exec(exec) == Config.command(OpenShell.gateway_bin("0.1.7"))

      for key <- ["StandardOutput", "StandardError"] do
        assert ["append:" <> log] = SystemdUnit.values(unit, key)
        assert SystemdUnit.path(log) == OpenShell.log_path()
      end
    end

    test "the unit it installed is its own" do
      assert :ok = Service.install(@state)
      assert :ok = Service.owned()
      assert %{"foreign" => false, "current" => true} = Service.status(@state)
    end

    test "the plist runs the gateway from that path, as written" do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      plist = Service.render(:launchd, @state)

      {doc, _} = apply(:xmerl_scan, :string, [String.to_charlist(plist), [quiet: true]])
      dict = dict(xpath(doc, "/plist/dict"))

      assert dict["WorkingDirectory"] == OpenShell.root()
      assert dict["ProgramArguments"] == Config.command(OpenShell.gateway_bin("0.1.7"))
      assert dict["StandardOutPath"] == OpenShell.log_path()

      assert :ok = Service.install(@state)
      assert :ok = Service.owned()
    end
  end

  describe "launchd" do
    setup do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      :ok
    end

    test "the plist is well formed and runs the gateway with its environment" do
      state = %{@state | "driver" => "docker", "socket" => "/Users/me/.docker/run/docker.sock"}
      plist = Service.render(:launchd, state)

      {doc, _} = apply(:xmerl_scan, :string, [String.to_charlist(plist), [quiet: true]])
      dict = dict(xpath(doc, "/plist/dict"))

      assert dict["Label"] == Service.name(:launchd)
      # launchd's own environment (`launchctl setenv`) would reach the gateway otherwise.
      assert dict["ProgramArguments"] == Config.command(OpenShell.gateway_bin("0.1.7"))
      assert ["/usr/bin/env", "-i" | _] = dict["ProgramArguments"]
      refute Map.has_key?(dict, "EnvironmentVariables")
      assert dict["WorkingDirectory"] == OpenShell.root()
      assert dict["Umask"] == 63
      assert dict["RunAtLoad"] == true
      assert dict["KeepAlive"] == %{"SuccessfulExit" => false}
      assert dict["StandardErrorPath"] == OpenShell.log_path()
    end

    test "install bootstraps the agent, uninstall boots it out", %{log: log} do
      assert :ok = Service.install(@state)
      path = Service.unit_path(:launchd)
      assert path =~ "Library/LaunchAgents/#{Service.name(:launchd)}.plist"

      uid = HalC2.Service.uid()

      [{reaper, plist}] = Service.reaper(:launchd)

      assert Storage.service_calls(log) == [
               # Both booted out before either plist is written.
               "launchctl bootout gui/#{uid}/#{Service.reap_name(:launchd)}",
               "launchctl bootout gui/#{uid}/#{Service.name(:launchd)}",
               "launchctl bootstrap gui/#{uid} #{path}",
               "launchctl bootstrap gui/#{uid} #{reaper}"
             ]

      {doc, _} = apply(:xmerl_scan, :string, [String.to_charlist(plist), [quiet: true]])
      dict = dict(xpath(doc, "/plist/dict"))
      assert dict["Label"] == "io.github.halc2.openshell.#{OpenShell.instance()}.reap"
      assert dict["Label"] == Service.reap_name(:launchd)
      assert Path.basename(reaper) == Service.reap_name(:launchd) <> ".plist"
      assert dict["StartInterval"] == 60
      root = OpenShell.root()

      assert ["hal_c2.openshell", "reap", "--root", ^root] =
               Enum.take(dict["ProgramArguments"], -4)

      assert Map.has_key?(dict["EnvironmentVariables"], "XDG_DATA_HOME")

      File.rm!(log)
      assert :ok = Service.uninstall()
      refute File.exists?(path)
      refute File.exists?(reaper)

      assert Storage.service_calls(log) == [
               "launchctl bootout gui/#{uid}/#{Service.reap_name(:launchd)}",
               "launchctl bootout gui/#{uid}/#{Service.name(:launchd)}"
             ]

      refute File.exists?(Path.join(Path.dirname(log), "loaded"))
    end

    test "an agent that is not loaded is already stopped" do
      assert :ok = Service.stop()
      assert :ok = Service.uninstall()
    end

    test "a bootout that fails is an error, and leaves the agent and its plist as they were",
         %{log: log} do
      assert :ok = Service.install(@state)
      plist = File.read!(Service.unit_path(:launchd))
      Storage.service_state(log, "stop-fails", true)
      File.rm!(log)

      assert {:error, message} = Service.stop()
      assert message =~ "Boot-out failed: 5"
      assert {:error, _} = Service.uninstall()
      # The next version's plist is not written over an agent that did not stop.
      assert {:error, _} = Service.install(%{@state | "version" => "0.1.8", "driver" => "docker"})
      assert File.read!(Service.unit_path(:launchd)) == plist
      calls = Storage.service_calls(log)
      refute Enum.any?(calls, &String.ends_with?(&1, Service.unit_path(:launchd)))
      assert %{"running" => true, "current" => true} = Service.status(@state)
      # The gateway runs on, and so does its reaper.
      [reaper] = Service.reaper_paths(:launchd)
      assert "launchctl bootstrap gui/#{HalC2.Service.uid()} #{reaper}" in calls
      assert File.exists?(Path.join(Path.dirname(log), "reap-loaded"))
    end

    test "a reaper that does not boot out keeps both plists as they were", %{log: log} do
      assert :ok = Service.install(@state)

      units =
        for path <- [Service.unit_path(:launchd) | Service.reaper_paths(:launchd)],
            do: {path, File.read!(path)}

      Storage.service_state(log, "reap-stop-fails", true)
      File.rm!(log)

      assert {:error, _} = Service.install(%{@state | "version" => "0.1.8", "driver" => "docker"})
      assert {:error, _} = Service.stop()
      assert {:error, _} = Service.start()
      assert {:error, _} = Service.uninstall()
      for {path, text} <- units, do: assert(File.read!(path) == text)
      calls = Storage.service_calls(log)
      refute Enum.any?(calls, &(&1 =~ "bootstrap"))
      # The gateway was never booted out, and runs on.
      refute Enum.any?(calls, &String.ends_with?(&1, "/" <> Service.name(:launchd)))
      assert %{"running" => true, "current" => true} = Service.status(@state)
    end

    test "an agent that does not bootstrap still gets its reaper", %{log: log} do
      Storage.service_state(log, "start-fails", true)

      assert {:error, message} = Service.install(@state)
      assert message =~ "Bootstrap failed: 5"
      [reaper] = Service.reaper_paths(:launchd)

      assert "launchctl bootstrap gui/#{HalC2.Service.uid()} #{reaper}" in Storage.service_calls(
               log
             )

      assert File.exists?(Path.join(Path.dirname(log), "reap-loaded"))
    end

    test "a reaper that does not bootstrap again after a failed bootout says so", %{log: log} do
      assert :ok = Service.install(@state)
      Storage.service_state(log, "stop-fails", true)
      Storage.service_state(log, "reap-start-fails", true)

      assert {:error, message} = Service.stop()
      assert message =~ "Boot-out failed: 5"
      assert message =~ "the reaper did not start again"
    end

    test "uninstall boots out an agent whose plist is already gone", %{log: log} do
      assert :ok = Service.install(@state)
      File.rm!(Service.unit_path(:launchd))
      File.rm!(log)

      assert :ok = Service.uninstall()

      assert Storage.service_calls(log) == [
               "launchctl bootout gui/#{HalC2.Service.uid()}/#{Service.reap_name(:launchd)}",
               "launchctl bootout gui/#{HalC2.Service.uid()}/#{Service.name(:launchd)}"
             ]

      refute File.exists?(Path.join(Path.dirname(log), "loaded"))
    end
  end

  for platform <- [{:unix, :linux}, {:unix, :darwin}] do
    test "a unit by this home's name that another home wrote is left alone (#{elem(platform, 1)})",
         %{log: log, tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, unquote(Macro.escape(platform)))
      manager = Service.manager()
      name = Service.name(manager)

      # Another home's unit, under this home's name.
      FakeOpenShell.put_env(home: Path.join(dir, "other"))
      refute Service.name(manager) == name
      other = Service.render(manager, @state)
      FakeOpenShell.put_env(home: Path.join(dir, "mc dir"))
      File.mkdir_p!(Path.dirname(Service.unit_path(manager)))
      File.write!(Service.unit_path(manager), other)

      assert %{"installed" => true, "foreign" => true, "running" => false, "current" => false} =
               Service.status(@state)

      for result <- [
            Service.install(@state),
            Service.start(),
            Service.stop(),
            Service.uninstall()
          ] do
        assert {:error, "[unit-not-ours] " <> _} = result
      end

      assert Storage.service_calls(log) == []
      assert File.read!(Service.unit_path(manager)) == other

      File.rm!(Service.unit_path(manager))
      assert :ok = Service.install(@state)
      assert %{"foreign" => false, "current" => true} = Service.status(@state)
    end
  end

  for platform <- [{:unix, :linux}, {:unix, :darwin}] do
    test "a reaper by this home's name that another home wrote is left alone (#{elem(platform, 1)})",
         %{log: log, tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, unquote(Macro.escape(platform)))
      manager = Service.manager()
      paths = Service.reaper_paths(manager)

      # Another home's reaper, under this home's names.
      FakeOpenShell.put_env(home: Path.join(dir, "other"))
      refute Service.reaper_paths(manager) == paths
      others = for {_, unit} <- Service.reaper(manager), do: unit
      FakeOpenShell.put_env(home: Path.join(dir, "mc dir"))

      for {path, unit} <- Enum.zip(paths, others) do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, unit)
      end

      for result <- [Service.install(@state), Service.stop(), Service.uninstall()] do
        assert {:error, "[unit-not-ours] " <> message} = result
        assert message =~ "another home's reaper"
      end

      assert Storage.service_calls(log) == []
      refute File.exists?(Service.unit_path(manager))
      assert for(path <- paths, do: File.read!(path)) == others

      for path <- paths, do: File.rm!(path)
      assert :ok = Service.install(@state)
      assert %{"foreign" => false, "current" => true} = Service.status(@state)

      # Its own gateway with another home's reaper beside it is not this home's.
      File.write!(hd(paths), hd(others))

      assert %{"installed" => true, "foreign" => true, "current" => false} =
               Service.status(@state)
    end
  end

  test "two homes' reapers have names of their own", %{tmp_dir: dir} do
    names = fn ->
      for manager <- [:systemd, :timer, :launchd], do: Service.reap_name(manager)
    end

    mine = names.()
    FakeOpenShell.put_env(home: Path.join(dir, "other"))
    assert Enum.all?(Enum.zip(mine, names.()), fn {a, b} -> a != b end)
  end

  test "no service manager means no service" do
    Application.put_env(:hal_c2, :service_platform, {:win32, :nt})
    assert {:error, _} = Service.install(@state)
    assert %{"installed" => false} = Service.status(@state)
  end

  defp xpath(doc, path), do: hd(apply(:xmerl_xpath, :string, [String.to_charlist(path), doc]))

  # A plist value as Elixir terms.
  defp dict(element) do
    element
    |> children()
    |> Enum.chunk_every(2)
    |> Map.new(fn [key, value] -> {text(key), value(value)} end)
  end

  defp value({:xmlElement, :string, _, _, _, _, _, _, _, _, _, _} = e), do: text(e)

  defp value({:xmlElement, :integer, _, _, _, _, _, _, _, _, _, _} = e),
    do: String.to_integer(text(e))

  defp value({:xmlElement, true, _, _, _, _, _, _, _, _, _, _}), do: true
  defp value({:xmlElement, false, _, _, _, _, _, _, _, _, _, _}), do: false

  defp value({:xmlElement, :array, _, _, _, _, _, _, _, _, _, _} = e),
    do: Enum.map(children(e), &value/1)

  defp value({:xmlElement, :dict, _, _, _, _, _, _, _, _, _, _} = e), do: dict(e)

  defp children({:xmlElement, _, _, _, _, _, _, _, content, _, _, _}),
    do: Enum.filter(content, &(elem(&1, 0) == :xmlElement))

  defp text({:xmlElement, _, _, _, _, _, _, _, content, _, _, _}),
    do:
      content
      |> Enum.map(fn {:xmlText, _, _, _, value, _} -> List.to_string(value) end)
      |> Enum.join()
end

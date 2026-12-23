defmodule HalC2.ServiceTest do
  # The service manager is chosen through the app env.
  use ExUnit.Case, async: false

  alias HalC2.Service
  alias HalC2.Test.Storage
  alias HalC2.Test.SystemdUnit

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    log = Storage.fake_service_manager(bin)

    env =
      [
        home: Path.join(dir, "mc"),
        # Tests that start an MC leave the port it took behind.
        port: 3790,
        service_platform: {:unix, :linux},
        service_user_home: Path.join(dir, "user"),
        systemctl_command: Path.join(bin, "systemctl"),
        loginctl_command: Path.join(bin, "loginctl")
      ]

    previous = for {key, _} <- env, do: {key, Application.fetch_env(:hal_c2, key)}
    for {key, value} <- env, do: Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    %{log: log}
  end

  test "a platform with no service manager refuses install, restart and uninstall" do
    Application.put_env(:hal_c2, :service_platform, {:unix, :freebsd})
    message = "Background services are supported on Linux (systemd), macOS and Windows only."
    assert Service.install() == {:error, message}
    assert Service.restart() == {:error, message}
    assert Service.uninstall() == {:error, message}
  end

  test "lingering that is only switched off is switched on before the service changes",
       %{log: log} do
    assert {:ok, %{"current" => true, "problems" => []}} = Service.install()

    assert [
             "loginctl enable-linger --no-ask-password " <> _,
             "systemctl --user daemon-reload",
             "systemctl --user enable hal-c2.service",
             "systemctl --user reset-failed hal-c2.service",
             "systemctl --user restart --no-block hal-c2.service"
           ] = Storage.service_calls(log)
  end

  test "a systemd that cannot run user services is refused before anything is written",
       %{log: log} do
    Storage.service_state(log, "no-user-manager", true)
    assert {:error, "[user-manager-unavailable] " <> _} = Service.install()

    Storage.service_state(log, "no-user-manager", false)
    Storage.service_state(log, "no-logind", true)
    assert {:error, "[linger-unavailable] " <> _} = Service.install()

    assert Storage.service_calls(log) == []
    refute Service.status()["installed"]
  end

  test "an install where no service can run names the command that runs the MC in a terminal",
       %{log: log, tmp_dir: dir} do
    home = Path.join(dir, "srv")
    run = "\nTo run the MC without a service, keep a terminal open running `"

    Storage.service_state(log, "no-user-manager", true)

    assert {:error, "[user-manager-unavailable] " <> message} =
             Service.command(["install", "--home-dir", home])

    assert String.ends_with?(message, run <> "hal-c2-mc --home-dir #{home}`.")

    # Without logind a terminal would not outlast the session either, so no hint.
    Storage.service_state(log, "no-user-manager", false)
    Storage.service_state(log, "no-logind", true)
    assert {:error, "[linger-unavailable] " <> message} = Service.command(["install"])
    refute message =~ run

    Application.put_env(:hal_c2, :service_platform, {:unix, :freebsd})

    assert Service.command(["install", "--lan", "--home-dir", home]) ==
             {:error,
              "Background services are supported on Linux (systemd), macOS and Windows only." <>
                run <> "HAL_C2_MC_HOST=0.0.0.0 hal-c2-mc --home-dir #{home}`."}

    assert Storage.service_calls(log) == []
    refute File.exists?(home)
  end

  test "status names every problem in the order systemd would hit them", %{log: log} do
    {:ok, _} = Service.install()
    for state <- ~w(linger enabled active), do: Storage.service_state(log, state, false)
    Service.mark_restart_pending("1.4.0")

    assert %{"installed" => true, "current" => false, "problems" => problems} = Service.status()

    assert problems == [
             "linger-disabled",
             "service-disabled",
             "service-stopped",
             "restart-pending"
           ]

    # The service questions are not asked of a user manager that does not answer.
    Storage.service_state(log, "no-user-manager", true)

    assert Service.status()["problems"] ==
             ["user-manager-unavailable", "linger-disabled", "restart-pending"]
  end

  # hal-c2#2826: systemd is told the MC is up only once it holds its home, so a service
  # restarted while another MC holds it stays starting until that one lets go.
  test "a service still starting is not reported stopped", %{log: log} do
    {:ok, _} = Service.install()
    Storage.service_state(log, "active", false)
    Storage.service_state(log, "activating", true)
    assert %{"current" => true, "problems" => []} = Service.status()

    Storage.service_state(log, "activating", false)
    assert "service-stopped" in Service.status()["problems"]
  end

  test "restart starts the installed service again and clears restart-pending", %{log: log} do
    assert {:ok, false} = Service.restart()

    {:ok, _} = Service.install()
    Service.mark_restart_pending("1.4.0")
    assert "restart-pending" in Service.status()["problems"]

    File.rm!(log)
    assert {:ok, "Background service restarted."} = Service.command(["restart"])
    assert "systemctl --user restart --no-block hal-c2.service" in Storage.service_calls(log)
    assert %{"current" => true, "problems" => []} = Service.status()
  end

  test "a start clears restart-pending only on the version it names or a later one" do
    pending = fn -> "restart-pending" in Service.status()["problems"] end
    {:ok, _} = Service.install()

    Service.mark_restart_pending("1.4.0")
    Service.started("1.3.9")
    assert pending.()
    Service.started("1.4.0")
    refute pending.()

    Service.mark_restart_pending("1.4.0")
    Service.started("1.10.0")
    refute pending.()

    # A marker no version compares with stands only for what is installed, which runs.
    Service.mark_restart_pending("latest")
    Service.started("1.3.0")
    refute pending.()
  end

  # systemd takes the unit as started only once the MC says so (`HalC2.Service.Notify`),
  # which may be after it waited for another MC on its home, however long that runs.
  test "the unit waits for the MC to say it is up" do
    {:ok, %{"unitPath" => path}} = Service.install()
    unit = File.read!(path)

    assert SystemdUnit.values(unit, "Type") == ["notify"]
    assert SystemdUnit.values(unit, "NotifyAccess") == ["all"]
    assert SystemdUnit.values(unit, "TimeoutStartSec") == ["infinity"]
  end

  test "the local network is chosen on each install, and an install without it ends it" do
    {:ok, %{"unitPath" => path, "localNetwork" => true, "current" => true}} =
      Service.install(nil, lan: true)

    assert "HAL_C2_MC_HOST=0.0.0.0" in SystemdUnit.values(File.read!(path), "Environment")

    {:ok, %{"localNetwork" => false, "current" => true}} = Service.install()
    refute File.read!(path) =~ "HAL_C2_MC_HOST"
  end

  test "the port others can reach is the one service.env gives the service" do
    {:ok, _} = Service.install(nil, lan: true)
    assert Service.format_status(Service.status()) =~ "can reach port 3790."

    file = HalC2.Service.Env.path(Application.get_env(:hal_c2, :home))
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "HAL_C2_MC_PORT=3800\n")
    assert Service.format_status(Service.status()) =~ "can reach port 3800."
  end

  # Upstream #36359: a unit systemd stopped restarting starts again once repaired.
  test "a restart starts a unit systemd throttled", %{log: log} do
    {:ok, _} = Service.install()
    Storage.service_state(log, "active", false)
    Storage.service_state(log, "start-limit-hit", true)

    assert Service.restart() == {:ok, true}
    assert Service.status()["problems"] == []
  end

  describe "an install over a newer version" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        :persistent_term.erase({HalC2.Upgrade, :version})
        System.delete_env("RELEASE_ROOT")
      end)

      version("1.4.0")
      {:ok, _} = Service.install()
      version("1.3.0")
      %{root: Path.join(dir, "release")}
    end

    test "is refused with the command that allows it, flags and home kept", %{tmp_dir: dir} do
      home = Path.join(dir, "flagged")
      Application.put_env(:hal_c2, :home, {:mc, home})
      version("1.4.0")
      {:ok, _} = Service.command(["install", "--home-dir", home])
      version("1.3.0")

      assert {:error, message} =
               Service.command(["install", "--lan", "--no-start", "--home-dir", home])

      assert message =~
               "`hal-c2-mc install --home-dir #{home} --lan --no-start --allow-downgrade`"
    end

    # The single-file MC names its own version as the next to start before `install` runs.
    test "leaves the release on the version the service runs", %{root: root} do
      release(root, ["1.3.0", "1.4.0"])
      System.put_env("RELEASE_ROOT", root)

      assert {:error, _} = Service.install()
      assert File.read!(Path.join(root, "releases/start_erl.data")) == "16.0 1.4.0\n"
      # So that the same file, run again with consent, unpacks and names itself again.
      refute File.exists?(Path.join(root, "releases/1.3.0.installed"))
      assert File.exists?(Path.join(root, "releases/1.4.0.installed"))
    end

    test "leaves the release on the newer version still waiting for a restart", %{root: root} do
      release(root, ["1.3.0", "1.4.0", "1.5.0"])
      System.put_env("RELEASE_ROOT", root)
      Service.mark_restart_pending("1.5.0")

      assert {:error, _} = Service.install()
      assert File.read!(Path.join(root, "releases/start_erl.data")) == "16.0 1.5.0\n"
    end

    test "goes ahead once the service ran the older version, or is removed" do
      # A rollback: the service came up on 1.3.0.
      Service.started("1.3.0")
      assert {:ok, _} = Service.install()

      Service.started("1.4.0")
      assert {:error, _} = Service.install()
      :ok = Service.uninstall()
      assert {:ok, _} = Service.install()
    end

    test "is not refused for a home the service does not serve", %{tmp_dir: dir} do
      other = Path.join(dir, "other")
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, _} = Service.install({:mc, other})
    end
  end

  # An update nobody will finish must not stand in the way of the repair.
  test "an install over an update a stopped service never finished goes ahead", %{log: log} do
    {:ok, _} = Service.install()
    outcome = Path.join([HalC2.Paths.data_dir(), "upgrades", "outcome.json"])
    File.mkdir_p!(Path.dirname(outcome))
    File.write!(outcome, ~s({"status":"restarting","targetVersion":"9.9.9"}))

    assert {:error, "A remote update to 9.9.9 is still pending" <> _} = Service.install()
    Storage.service_state(log, "active", false)
    assert {:ok, _} = Service.install()
  end

  # The release root names this version as the next to start, and that cannot be undone.
  describe "a refused install that cannot put the next start back" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        :persistent_term.erase({HalC2.Upgrade, :version})
        System.delete_env("RELEASE_ROOT")
      end)

      version("1.4.0")
      {:ok, _} = Service.install()
      version("1.3.0")
      root = Path.join(dir, "release")
      release(root, ["1.3.0", "1.4.0", "9.9.9"])
      System.put_env("RELEASE_ROOT", root)
      %{start: Path.join(root, "releases/start_erl.data")}
    end

    for refusal <- [:downgrade, :update_pending], broken <- [:missing, :empty, :unwritable] do
      test "still says #{refusal}, and what may start, with start_erl.data #{broken}",
           %{log: log, start: start} do
        refusal = refuse(unquote(refusal))
        reason = break(unquote(broken), start)
        calls = Storage.service_calls(log)

        assert {:error, message} = Service.install()
        assert message =~ refusal
        assert message =~ " The service's next start may run 1.3.0 all the same: "
        assert message =~ reason
        assert Storage.service_calls(log) == calls
        # The single-file MC unpacks again, and writes start_erl.data anew.
        refute File.exists?(Path.join(Path.dirname(start), "1.3.0.installed"))
      end
    end
  end

  defp refuse(:downgrade), do: "runs 1.4.0, and this is the older 1.3.0, so it was left alone."

  defp refuse(:update_pending) do
    outcome = Path.join([HalC2.Paths.data_dir(), "upgrades", "outcome.json"])
    File.mkdir_p!(Path.dirname(outcome))
    File.write!(outcome, ~s({"status":"restarting","targetVersion":"9.9.9"}))
    "A remote update to 9.9.9 is still pending, so the service was left alone."
  end

  # Breaks the file at `start`; what the refusal says of it.
  defp break(:missing, start) do
    File.rm!(start)
    "could not read file #{inspect(start)}: no such file or directory"
  end

  defp break(:empty, start) do
    File.write!(start, "")
    "#{start} is empty"
  end

  # A directory where the new file goes, which stops root too.
  defp break(:unwritable, start) do
    File.mkdir!(start <> ".new")
    "could not write to file #{inspect(start <> ".new")}: illegal operation on a directory"
  end

  test "a service from before it kept its version runs the version before this one" do
    on_exit(fn -> :persistent_term.erase({HalC2.Upgrade, :version}) end)
    version("1.4.0")
    {:ok, _} = Service.install()

    assert {:ok, %{"stillRunning" => "as it was before"}} = Service.install(nil, start: false)
    File.rm!(Path.join(HalC2.Paths.state_dir(), ".service-version"))

    assert {:ok, %{"stillRunning" => "the version before 1.4.0"}} =
             Service.install(nil, start: false)
  end

  defp version(version), do: HalC2.PersistentTerm.put({HalC2.Upgrade, :version}, version)

  # A release root as the single-file MC of the first version left it.
  defp release(root, [own | _] = versions) do
    for version <- versions do
      File.mkdir_p!(Path.join([root, "releases", version]))
      File.write!(Path.join([root, "releases", version <> ".installed"]), "")
    end

    File.write!(Path.join([root, "releases", "start_erl.data"]), "16.0 #{own}\n")
  end

  test "only install takes --lan, --no-start and --allow-downgrade" do
    for verb <- ~w(status restart uninstall),
        flag <- ~w(--lan --no-start --allow-downgrade) do
      assert {:error, "usage: " <> _} = Service.command([verb, flag])
    end

    refute Service.status()["installed"]
  end

  # The programs a leaving MC kept, under the home it runs on now.
  defp kept_program(thread) do
    {:ok, sub} = HalC2.Subprocess.start(["sh", "-c", "while read l; do :; done"], durable: thread)
    HalC2.Orchestration.Recovery.leaving(true)
    :detached = HalC2.Subprocess.stop(sub)
    HalC2.Orchestration.Recovery.leaving(false)
    {sub.durable.dir, HalC2.Subprocess.os_pid(sub)}
  end

  # systemd reads a single quote as a quote in Environment= and ExecStart=, as it
  # does a double one, so a value with only an apostrophe in it is quoted too.
  describe "a home given as a flag" do
    setup do
      previous = System.get_env("HAL_C2_MC_HOME")

      on_exit(fn ->
        if previous,
          do: System.put_env("HAL_C2_MC_HOME", previous),
          else: System.delete_env("HAL_C2_MC_HOME")
      end)
    end

    # A flag wins over the variables, so the unit keeps the flag and none of them.
    test "goes on the unit's command, which then sets no home variable", %{tmp_dir: dir} do
      flagged = Path.join(dir, "flagged")
      System.put_env("HAL_C2_MC_HOME", Path.join(dir, "from-env"))

      assert {:ok, "Background service installed." <> _} =
               Service.command(["install", "--home-dir", flagged])

      assert %{"current" => true, "unitPath" => path} = Service.status({:mc, flagged})
      unit = File.read!(path)
      assert [exec] = SystemdUnit.values(unit, "ExecStart")
      assert Enum.take(SystemdUnit.exec(exec), -2) == ["--home-dir", flagged]

      refute Enum.any?(SystemdUnit.values(unit, "Environment"), fn raw ->
               elem(SystemdUnit.env(raw), 0) in ["HAL_C2_MC_HOME", "HAL_C2_HOME"]
             end)

      assert {:ok, "Background service: installed\n" <> _} =
               Service.command(["status", "--home-dir", flagged])

      # No flag: `status` reads the home from the unit, so it is not a repair.
      assert {:ok, "Background service: installed\n" <> _} = Service.command(["status"])
    end

    test "status, restart and uninstall without a flag act on the unit's home", %{
      tmp_dir: dir,
      log: log
    } do
      flagged = Path.join(dir, "flagged home's")
      other = Path.join(dir, "other")
      assert {:ok, _} = Service.command(["install", "--home-dir", flagged])
      assert Service.installed_home() == {:mc, flagged}

      # The home the VM had is not the service's.
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, "Background service: installed\n" <> _} = Service.command(["status"])
      assert Application.get_env(:hal_c2, :home) == {:mc, flagged}

      # restart clears the marker of the unit's home, not of another.
      File.mkdir_p!(Path.join(flagged, "state"))
      Service.mark_restart_pending("9.9.9")
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, "Background service restarted."} = Service.command(["restart"])
      refute File.exists?(Path.join([flagged, "state", ".restart-pending"]))

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      assert Service.installed_home() == nil
      assert "systemctl --user disable --now hal-c2.service" in Storage.service_calls(log)
    end

    test "install without a flag does not take the unit's home", %{tmp_dir: dir} do
      flagged = Path.join(dir, "flagged")
      assert {:ok, _} = Service.command(["install", "--home-dir", flagged])
      assert {:ok, _} = Service.command(["install"])
      assert Service.installed_home() == nil
    end

    test "a LaunchAgent's home is read from its ProgramArguments", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)
      flagged = Path.join(dir, "a & <b>")

      assert {:ok, _} = Service.command(["install", "--base-dir", flagged])
      assert Service.installed_home() == {:root, flagged}
    end

    test "is kept in a LaunchAgent too", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)
      flagged = Path.join(dir, "flagged")

      assert {:ok, _} = Service.command(["install", "--base-dir", flagged])
      assert %{"unitPath" => path} = Service.status({:root, flagged})
      assert File.read!(path) =~ "<string>--base-dir</string>\n    <string>#{flagged}</string>"
    end

    test "that cannot be read is refused with the usage", %{tmp_dir: dir} do
      assert {:error, "Give --home-dir or --base-dir, not both.\nusage: " <> _} =
               Service.command(["install", "--home-dir", dir, "--base-dir", dir])

      assert {:error, "usage: " <> _} = Service.command(["install", "--home-dir", dir, "extra"])
    end
  end

  describe "take_home_flags/1" do
    test "take_home_flags/1 takes the flags out of a command's own arguments and sets the home",
         %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, :dev)

      assert HalC2.Paths.take_home_flags(["invite", "--tailscale"]) ==
               {:ok, ["invite", "--tailscale"]}

      assert Application.get_env(:hal_c2, :home) == :dev

      assert HalC2.Paths.take_home_flags(["--home-dir", dir, "add", "--title", "T", "x"]) ==
               {:ok, ["add", "--title", "T", "x"]}

      assert Application.get_env(:hal_c2, :home) == {:mc, dir}

      assert HalC2.Paths.take_home_flags(["doctor", "--base-dir=" <> dir, "--fix"]) ==
               {:ok, ["doctor", "--fix"]}

      assert Application.get_env(:hal_c2, :home) == {:root, dir}

      # A switch after the flag is not its directory.
      assert {:error, "--home-dir needs a directory."} =
               HalC2.Paths.take_home_flags(["--home-dir", "--fix"])

      assert {:error, "Give --home-dir or --base-dir, not both."} =
               HalC2.Paths.take_home_flags(["--home-dir", dir, "--base-dir", dir])
    end

    test "leave what follows `--` alone", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, :dev)

      assert HalC2.Paths.take_home_flags(["--home-dir", dir, "rename", "ID", "--", "--home-dir"]) ==
               {:ok, ["rename", "ID", "--", "--home-dir"]}

      assert Application.get_env(:hal_c2, :home) == {:mc, dir}
    end

    test "take a `--flag=dir` whose dir starts with a dash" do
      assert HalC2.Paths.take_home_flags(["--home-dir=-scratch", "status"]) == {:ok, ["status"]}
      assert Application.get_env(:hal_c2, :home) == {:mc, Path.expand("-scratch")}
    end
  end

  describe "the other commands" do
    # `doctor` names the store it looked for: the one in the flag's home.
    test "act on the home a flag names", %{tmp_dir: dir} do
      home = Path.join(dir, "flagged")

      assert {:ok, "No store at " <> path} = HalC2.Doctor.command(["--home-dir", home, "--fix"])
      assert String.starts_with?(path, Path.join(home, "data"))

      assert {:ok, "No store at " <> path} = HalC2.Doctor.command(["--base-dir=" <> home])
      assert String.starts_with?(path, Path.join([home, "data", "elixir"]))
    end

    test "refuse a flag they cannot read, before doing anything", %{tmp_dir: dir} do
      expected = {:error, "Give --home-dir or --base-dir, not both."}
      both = ["--home-dir", dir, "--base-dir", dir]

      assert HalC2.Doctor.command(both) == expected
      assert HalC2.Cluster.Command.command(["status" | both]) == expected
      assert HalC2.OpenShell.Command.command(["status" | both]) == expected
      assert HalC2.ProjectCommand.run(["list" | both]) == expected
      assert HalC2.Pair.command(both) == expected

      assert HalC2.Cluster.Command.command(["--home-dir"]) ==
               {:error, "--home-dir needs a directory."}
    end
  end

  describe "format_status/2" do
    # Repairing without the flag would rewrite the unit onto the usual directories.
    test "repair commands keep the home flag the status was read with" do
      status = %{
        "supported" => true,
        "installed" => true,
        "current" => false,
        "problems" => ["service-disabled", "service-stopped"],
        "localNetwork" => false,
        "unitPath" => "unit",
        "logPath" => "log"
      }

      text = Service.format_status(status, {:mc, "/srv/mc a's"})
      repair = ~S(`hal-c2-mc install --home-dir '/srv/mc a'\''s'`)
      assert length(String.split(text, repair)) == 4
      refute text =~ "`hal-c2-mc install`"

      assert Service.format_status(status, {:root, "/srv/hal-c2"}) =~
               "`hal-c2-mc install --base-dir /srv/hal-c2` to repair it."

      assert Service.format_status(status) =~ "`hal-c2-mc install` to repair it."
    end
  end

  describe "unit_value/2" do
    test "a value with an apostrophe reads back as written" do
      for value <- ["/home/o'brien/hal-c2", "it's", "'", "a'b'c"] do
        assert SystemdUnit.exec(Service.unit_value(value, :exec)) == [value]
        assert SystemdUnit.env("X=" <> Service.unit_value(value, :env)) == {"X", value}
        assert SystemdUnit.path(Service.unit_value(value, :path)) == value
      end
    end
  end

  describe "uninstall" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :durable_programs, true)
      on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
      %{other: Path.join(dir, "other")}
    end

    test "stops the programs of the home the unit ran on, not this command's",
         %{tmp_dir: dir, other: other} do
      {:ok, _} = Service.install()
      {service_dir, service_pid} = kept_program("t1")

      # The command runs on another home, where an MC in the foreground keeps its own.
      Application.put_env(:hal_c2, :home, other)
      {own_dir, own_pid} = kept_program("t2")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
      assert HalC2.Subprocess.Durable.attachable?(own_dir)
      refute HalC2.Subprocess.Orphans.gone?(own_pid)

      HalC2.Subprocess.Durable.stop(own_dir)
      assert String.starts_with?(service_dir, Path.join(dir, "mc"))
    end

    test "reads the home from a LaunchAgent too", %{tmp_dir: dir, other: other} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)

      {:ok, %{"unitPath" => path}} = Service.install()
      assert String.ends_with?(path, ".plist")
      {service_dir, service_pid} = kept_program("t1")
      Application.put_env(:hal_c2, :home, other)

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
    end

    # systemd expands `%` in a unit's log path; uninstall reads the home back from it.
    test "finds a home with systemd's special characters in its path",
         %{tmp_dir: dir, other: other} do
      Application.put_env(:hal_c2, :home, Path.join(dir, "mc %i dir"))
      {:ok, %{"unitPath" => path}} = Service.install()
      unit = File.read!(path)

      for key <- ["StandardOutput", "StandardError"] do
        assert ["append:" <> log] = SystemdUnit.values(unit, key)

        assert SystemdUnit.path(log) ==
                 Path.join([HalC2.Paths.state_dir(), "logs", "boot-service.log"])
      end

      {service_dir, service_pid} = kept_program("t1")
      Application.put_env(:hal_c2, :home, other)

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
    end

    test "with no unit installed stops nothing", %{log: log} do
      {own_dir, own_pid} = kept_program("t1")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      assert HalC2.Subprocess.Durable.attachable?(own_dir)
      refute HalC2.Subprocess.Orphans.gone?(own_pid)
      refute File.exists?(log)

      HalC2.Subprocess.Durable.stop(own_dir)
    end

    # T3 Code's units, and the Node server's, kept no programs through a restart.
    test "a unit that names no home, as T3 Code's did, stops nothing" do
      {:ok, %{"unitPath" => path}} = Service.install()
      File.write!(path, String.replace(File.read!(path), ~r/^StandardOutput=.*$/m, ""))
      {own_dir, own_pid} = kept_program("t1")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])

      refute HalC2.Subprocess.Orphans.gone?(own_pid)
      HalC2.Subprocess.Durable.stop(own_dir)
    end
  end
end

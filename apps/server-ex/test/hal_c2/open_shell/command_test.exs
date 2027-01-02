defmodule HalC2.OpenShell.CommandTest do
  # The MC's home and the platform facts come from the app env.
  use ExUnit.Case, async: false

  alias HalC2.OpenShell
  alias HalC2.OpenShell.Command
  alias HalC2.OpenShell.Manifest
  alias HalC2.OpenShell.Platform
  alias HalC2.Test.FakeOpenShell

  @moduletag :tmp_dir

  describe "settings_status/2" do
    test "an Intel Mac is not supported, and says why", %{tmp_dir: dir} do
      FakeOpenShell.put_env(
        home: Path.join(dir, "mc"),
        openshell_facts: %{os: :darwin, arch: "x86_64", runtime: nil}
      )

      assert {:ok,
              %{
                "supported" => false,
                "ready" => false,
                "mode" => nil,
                "version" => nil,
                "pinnedVersion" => pinned,
                "problems" => [%{"code" => "intel-mac", "message" => message}]
              }} = Command.settings_status()

      assert pinned == Manifest.version()
      assert message == Platform.problem_message("intel-mac")
    end

    test "a machine that can run it says how to install it" do
      status = fn -> status(%{"supported" => true, "problems" => ["not-installed"]}) end

      assert {:ok, %{"supported" => true, "ready" => false, "problems" => [problem]}} =
               Command.settings_status(status)

      assert problem == %{
               "code" => "not-installed",
               "message" => Command.settings_problem_message("not-installed", "Install")
             }

      assert {:ok, %{"actions" => [%{"operation" => "install", "label" => "Install"}]}} =
               Command.settings_status(status)
    end

    test "an installed gateway with no problems is ready; one with problems is not" do
      ready = status(%{"mode" => "managed", "version" => Manifest.version()})

      assert {:ok, %{"ready" => true, "mode" => "managed", "problems" => []}} =
               Command.settings_status(fn -> ready end)

      unreachable = %{ready | "problems" => ["gateway-unreachable"]}

      assert {:ok, %{"ready" => false, "problems" => [%{"code" => "gateway-unreachable"}]}} =
               Command.settings_status(fn -> unreachable end)
    end

    test "names the machines of the cluster that can run review sandboxes" do
      status = fn -> status(%{"supported" => false, "problems" => ["intel-mac"]}) end

      assert {:ok, %{"sandboxMachines" => ["desk", "lab"]}} =
               Command.settings_status(status, 1_000, fn -> ["desk", "lab"] end)

      # On its own, no machine takes them.
      assert {:ok, %{"sandboxMachines" => []}} = Command.settings_status(status)
    end

    # The contract's names are trimmed and non-empty: one blank name would fail the
    # whole status on the clients.
    test "leaves out a ready machine with a blank label, and one not ready" do
      answers = [
        {:ok, %{"machine" => "  ", "ready" => true}},
        {:ok, %{"machine" => "", "ready" => true}},
        {:ok, %{"machine" => " lab ", "ready" => true}},
        {:ok, %{"machine" => "desk", "ready" => false}},
        {:error, {:erpc, :noconnection}}
      ]

      assert HalC2.OpenShell.Review.machines([:a, :b, :c, :d, :e], 1_000, fn _, _ -> answers end) ==
               ["lab"]
    end

    test "a status that does not answer in time is the contract's error" do
      assert {:error, %{"_tag" => "ServerOpenShellStatusError", "message" => message}} =
               Command.settings_status(fn -> Process.sleep(:infinity) end, 0)

      assert message =~ "Refresh"
    end

    @tag :capture_log
    test "a status that raises is the contract's error, without its stack" do
      assert {:error, %{"_tag" => "ServerOpenShellStatusError", "message" => message}} =
               Command.settings_status(fn -> raise "state file is not JSON" end)

      assert message =~ "Refresh"
      refute message =~ "state file is not JSON"
    end
  end

  describe "settings_actions/1" do
    test "a host OpenShell has no build for offers nothing; one that can run it, Install" do
      assert Command.settings_actions(status(%{"problems" => ["intel-mac"]})) == []

      assert Command.settings_actions(status(%{"problems" => ["not-installed"]})) == [
               %{"operation" => "install", "label" => "Install"}
             ]
    end

    test "a managed gateway is updated, repaired or left, then checked, rotated or removed" do
      labels = fn problems ->
        status(%{"mode" => "managed", "problems" => problems})
        |> Command.settings_actions()
        |> Enum.map(& &1["label"])
      end

      rest = ["Check", "Rotate certificates", "Uninstall"]
      assert labels.([]) == rest
      assert labels.(["update-available", "service-stopped"]) == ["Update" | rest]
      assert labels.(["service-stopped"]) == ["Repair" | rest]
    end

    test "the problems name the button that fixes them" do
      repair = status(%{"mode" => "managed", "problems" => ["service-not-ours"]})

      assert {:ok, %{"problems" => [%{"message" => message}]}} =
               Command.settings_status(fn -> repair end)

      assert message =~ "press Repair"
      refute message =~ "hal-c2-service"
    end

    test "a service problem names Update when Update is what Settings offers" do
      problems = ["update-available", "service-missing", "service-outdated", "service-stopped"]
      outdated = status(%{"mode" => "managed", "problems" => problems})

      assert {:ok, %{"actions" => [%{"label" => "Update"} | _], "problems" => messages}} =
               Command.settings_status(fn -> outdated end)

      for %{"message" => message} <- messages do
        assert message =~ "Update"
        refute message =~ "Repair"
      end
    end

    test "a dev run's old gateway is still to update, by the dev run, not a button" do
      dev = status(%{"mode" => "foreground", "problems" => ["update-available"]})

      assert {:ok,
              %{
                "actions" => actions,
                "problems" => [%{"code" => "update-available", "message" => message}]
              }} = Command.settings_status(fn -> dev end)

      refute Enum.any?(actions, &(&1["operation"] == "install"))
      assert message =~ "mise run openshell"
      refute message =~ "Press"
    end

    test "a user's own gateway is checked or stopped being used" do
      assert Command.settings_actions(status(%{"mode" => "external"})) == [
               %{"operation" => "check", "label" => "Check"},
               %{"operation" => "uninstall", "label" => "Stop using it"}
             ]
    end
  end

  describe "settings_error/1" do
    test "running sandboxes are counted and named, and the CLI's flag is not named" do
      assert %{
               "code" => "sandboxes-running",
               "sandboxes" => 3,
               "drain" => ["review-a", "review-b", "review-c"],
               "message" => message
             } =
               Command.settings_error(
                 "[sandboxes-running] 3 of this MC's sandboxes are on the gateway (review-a, review-b, review-c). Let their reviews finish, or pass --drain to delete them."
               )

      assert message =~ "3 of this MC's review sandboxes are on the gateway"
      refute message =~ "--drain"

      assert %{"sandboxes" => 1, "drain" => ["review-a"], "message" => one} =
               Command.settings_error(
                 "[sandboxes-running] 1 of this MC's sandboxes is on the gateway (review-a). Let its review finish, or pass --drain to delete it."
               )

      assert one =~
               "1 of this MC's review sandboxes is on the gateway. Going ahead deletes it, which stops its review"
    end

    test "running reviews that changed since the yes are asked about again, by name" do
      assert %{
               "code" => "sandboxes-changed",
               "sandboxes" => 2,
               "drain" => ["review-a", "review-b"],
               "message" => message
             } =
               Command.settings_error(
                 "[sandboxes-changed] The running reviews changed since they were confirmed: 2 of this MC's sandboxes are on the gateway (review-a, review-b). Check them again before deleting them."
               )

      assert message =~ "changed since you confirmed"
      assert message =~ "2 of this MC's review sandboxes are on the gateway"
    end

    test "a busy lock and a platform problem are worded for Settings" do
      assert %{"code" => "busy", "sandboxes" => nil, "message" => busy} =
               Command.settings_error(HalC2.OpenShell.Install.busy())

      refute busy =~ "Run this one"

      assert %{"code" => "podman-missing", "message" => podman} =
               Command.settings_error(
                 "[podman-missing] " <> Platform.problem_message("podman-missing")
               )

      assert podman =~ "press Install"
    end

    test "a message without a code keeps its text" do
      assert Command.settings_error("Downloading failed: timeout") == %{
               "code" => nil,
               "message" => "Downloading failed: timeout",
               "sandboxes" => nil,
               "drain" => nil
             }
    end
  end

  describe "reap" do
    setup %{tmp_dir: dir} do
      FakeOpenShell.put_env(home: Path.join(dir, "mc"))
      File.mkdir_p!(Path.dirname(OpenShell.log_path()))
      :ok
    end

    # The gateway and the reaper's unit hold the log open for appending.
    test "cuts a log past its size to its newest lines, under a gateway that writes on" do
      log = OpenShell.log_path()
      gateway = File.open!(log, [:append, :raw])
      line = fn n -> String.pad_leading("#{n}", 99) <> "\n" end
      :ok = :file.write(gateway, for(n <- 1..110_000, do: line.(n)))
      inode = File.stat!(log).inode

      assert {:ok, "OpenShell is not installed" <> _} = Command.command(["reap"])

      kept = File.read!(log)
      assert byte_size(kept) in 4_999_900..5_000_000
      assert String.starts_with?(kept, line.(110_000 - div(byte_size(kept), 100) + 1))
      assert String.ends_with?(kept, line.(110_000))

      :ok = :file.write(gateway, "still here\n")
      assert File.read!(log) == kept <> "still here\n"
      assert File.stat!(log).inode == inode
    end

    test "leaves a log within its size, and a missing one, as they are" do
      assert {:ok, _} = Command.command(["reap"])
      refute File.exists?(OpenShell.log_path())

      File.write!(OpenShell.log_path(), "one\ntwo\n")
      assert {:ok, _} = Command.command(["reap"])
      assert File.read!(OpenShell.log_path()) == "one\ntwo\n"
      assert :ok = OpenShell.trim_log(7, 5)
      assert File.read!(OpenShell.log_path()) == "two\n"
    end

    # Each reap's own look at the size may be from before another one's cut.
    test "reaps at the same time do not fail each other, under a gateway that keeps writing" do
      log = OpenShell.log_path()
      line = String.duplicate("x", 99) <> "\n"
      File.write!(log, String.duplicate(line, 20_000))

      writes =
        Task.async(fn ->
          gateway = File.open!(log, [:append, :raw])
          for _ <- 1..2_000, do: :ok = :file.write(gateway, line)
        end)

      reaps = for _ <- 1..8, do: Task.async(fn -> OpenShell.trim_log(1_000_000, 500_000) end)
      assert Enum.uniq(Task.await_many(reaps)) == [:ok]
      Task.await(writes)

      assert :ok = OpenShell.trim_log(1_000_000, 500_000)
      assert File.stat!(log).size <= 1_000_000
    end

    test "a log smaller than what is kept of it is cut without an error" do
      File.write!(OpenShell.log_path(), "one\ntwo\n")
      assert :ok = OpenShell.trim_log(7, 100)
      assert File.read!(OpenShell.log_path()) == "two\n"
    end

    test "a log that cannot be cut is said, and does not stop the reap" do
      File.mkdir_p!(OpenShell.log_path())
      assert {:error, :eisdir} = OpenShell.trim_log(-1, 0)
      File.rmdir!(OpenShell.log_path())
      File.ln_s!("openshell.log", OpenShell.log_path())

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert {:ok, _} = Command.command(["reap"])
             end) =~ "could not be cut to size"
    end

    # What the reaper's unit runs in a checkout (#4462).
    test "runs in a checkout that does not build, without compiling or checking deps",
         %{tmp_dir: dir} do
      checkout = Path.join(dir, "apps/server-ex")
      libs = Path.join(dir, "build/#{Mix.env()}/lib")
      for path <- [Path.join(checkout, "lib"), libs], do: File.mkdir_p!(path)
      for file <- ["mix.exs", "VERSION"], do: File.cp!(file, Path.join(checkout, file))
      File.cp_r!("config", Path.join(checkout, "config"))
      File.write!(Path.join(checkout, "lib/broken.ex"), "defmodule Broken do")
      # No dep is fetched, and the lock names none.
      File.write!(Path.join(checkout, "mix.lock"), "%{}")

      for lib <- Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*")) do
        ebin = Path.join([libs, Path.basename(lib), "ebin"])
        File.mkdir_p!(Path.dirname(ebin))
        File.ln_s!(Path.join(lib, "ebin"), ebin)
      end

      assert {"OpenShell is not installed; no review sandbox to reap.\n", 0} =
               System.cmd("mix", ["hal_c2.openshell", "reap"],
                 cd: checkout,
                 stderr_to_stdout: true,
                 env: [
                   {"MIX_ENV", "#{Mix.env()}"},
                   {"MIX_BUILD_ROOT", Path.join(dir, "build")},
                   {"MIX_DEPS_PATH", Path.join(dir, "deps")}
                 ]
               )
    end
  end

  defp status(fields) do
    Map.merge(
      %{"supported" => true, "problems" => [], "mode" => nil, "version" => nil},
      fields
    )
  end
end

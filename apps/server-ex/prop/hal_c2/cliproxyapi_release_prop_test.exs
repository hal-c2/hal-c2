defmodule HalC2.CliProxyApiReleasePropTest do
  @moduledoc """
  The CLIProxyAPI release the plugin (`plugins/cliproxyapi/mc/cliproxyapi.ex` and
  `release.ex`) runs, as a state machine over the real package under `HalC2.Plugins`,
  with `test/support/fake_cli_proxy_api.sh` for the binary and
  `HalC2.Test.FakeCliProxyApi` for the proxy's management API and the GitHub releases,
  as `features/plugins/cliproxyapi.feature` runs them.

  The plugin starts without a binary, so it downloads the tested release, with a newer
  one, 8.2.0, out. Then the user updates to it from the page (its download matching its
  checksums or not), goes back to the tested release, sets a binary in the settings,
  tries to switch the release while it is set, clears it, and turns the plugin off and
  on.

  After every step:

  - the proxy runs: the binary in the settings while one is set, else the release the
    user last updated to, else the tested one, from `bin/<version>/` in the plugin's
    data folder;
  - the page shows that release as running and offers 8.2.0 only while it runs an
    older one;
  - the choice is in the data folder's `release` file only while it is the newer
    release, and the folder holds no release but the tested and the chosen one, and no
    download left over;
  - an update whose download does not match its checksums, or a switch while a binary
    is set, leaves the same proxy running; the failed update shows until the next one
    or a restart.

  Every wait is on the plugin's `status` topic, never a sleep.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Test.FakeCliProxyApi, as: Fake

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @id "cliproxyapi"
  @package Path.expand("../../../../plugins/cliproxyapi", __DIR__)
  @binary Path.expand("../../test/support/fake_cli_proxy_api.sh", __DIR__)
  @tested "8.1.35"
  @newer "8.2.0"
  @wait_ms 15_000

  property "the proxy runs the release the user chose, the tested one, or their binary",
    numtests: HalC2.Prop.numtests(15) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `chosen`: the user updated to the newer release; `set`: a binary is in the settings;
  # `failed`: the last update did not match its checksums, shown until the next one or
  # a restart.

  def initial_state, do: %{started: false, chosen: false, set: false, failed: false}

  def command(%{started: false}), do: {:call, __MODULE__, :start, []}

  def command(s) do
    frequency(
      [
        {2, {:call, __MODULE__, :restart, []}}
      ] ++
        if(s.set,
          do: [{2, {:call, __MODULE__, :clear_binary, []}}, {1, {:call, __MODULE__, :switch, []}}],
          else:
            [{2, {:call, __MODULE__, :set_binary, []}}] ++
              if(s.chosen,
                do: [{3, {:call, __MODULE__, :back, []}}],
                else: [{4, {:call, __MODULE__, :update, [boolean()]}}]
              )
        )
    )
  end

  def precondition(s, {:call, _, :start, []}), do: not s.started
  def precondition(%{started: false}, _call), do: false
  def precondition(s, {:call, _, :update, _}), do: not s.set and not s.chosen
  def precondition(s, {:call, _, :back, []}), do: not s.set and s.chosen
  def precondition(s, {:call, _, :set_binary, []}), do: not s.set
  def precondition(s, {:call, _, name, []}) when name in [:clear_binary, :switch], do: s.set
  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, :start, []}), do: %{s | started: true}

  def next_state(s, _result, {:call, _, :update, [true]}),
    do: %{s | chosen: true, failed: false}

  def next_state(s, _result, {:call, _, :update, [false]}), do: %{s | failed: true}
  def next_state(s, _result, {:call, _, :back, []}), do: %{s | chosen: false, failed: false}
  def next_state(s, _result, {:call, _, :set_binary, []}), do: %{s | set: true}
  def next_state(s, _result, {:call, _, :clear_binary, []}), do: %{s | set: false}
  def next_state(s, _result, {:call, _, :switch, []}), do: s
  def next_state(s, _result, {:call, _, :restart, []}), do: %{s | failed: false}

  def postcondition(_s, _call, %{settled: false}), do: false

  def postcondition(s, {:call, _, name, _} = call, seen) do
    next = next_state(s, nil, call)
    release = if next.chosen, do: @newer, else: @tested

    runs =
      if next.set,
        do:
          seen.status["source"] == "setting" and seen.status["binary"] == @binary and
            seen.status["version"] == nil,
        else:
          seen.status["source"] == "download" and seen.status["version"] == release and
            seen.status["binary"] == installed(release)

    kept = if next.chosen, do: [@newer, @tested], else: [@tested]

    same = not keeps_proxy?(call) or seen.status["pid"] == seen.before["pid"]

    seen.settled and runs and same and
      seen.status["state"] == "running" and alive?(seen.status["pid"]) and
      seen.status["pinned"] == @tested and
      seen.status["latest"] == if(next.chosen, do: nil, else: @newer) and
      seen.choice == if(next.chosen, do: @newer, else: nil) and
      Enum.sort(seen.installed) -- Enum.sort(kept) == [] and
      @tested in seen.installed and not seen.leftover and
      failed?(seen.status, next.failed) and refused?(name, seen)
  end

  # A failed update and a refused switch leave the proxy that ran.
  defp keeps_proxy?({:call, _, :update, [match]}), do: not match
  defp keeps_proxy?({:call, _, name, _}), do: name == :switch

  defp failed?(status, true),
    do: match?(%{"version" => @newer, "state" => "failed"}, status["update"])

  defp failed?(status, false), do: status["update"] == nil

  defp refused?(:switch, seen), do: match?({:error, _}, seen.answer)
  defp refused?(_name, _seen), do: true

  # -- Commands ------------------------------------------------------------------

  def start do
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => settings("")})
    turn_on()
    observe(settle(&download_running?(&1, @tested)), nil)
  end

  # The page's "Update to 8.2.0", its download matching the release's checksums or not.
  def update(match) do
    before = status()
    release(@newer, match)
    flush()
    answer = call("useRelease", %{"version" => @newer})

    seen =
      settle(fn status ->
        if match,
          do: download_running?(status, @newer) and status["update"] == nil,
          else: match?(%{"state" => "failed"}, status["update"])
      end)

    observe(seen, before) |> Map.put(:answer, answer)
  end

  # The page's "Back to 8.1.35 (tested)".
  def back do
    before = status()
    flush()
    answer = call("useRelease", %{"version" => @tested})
    observe(settle(&download_running?(&1, @tested)), before) |> Map.put(:answer, answer)
  end

  def set_binary do
    before = status()
    flush()
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => %{"binaryPath" => @binary}})
    observe(settle(&(&1["source"] == "setting" and running?(&1))), before)
  end

  def clear_binary do
    before = status()
    flush()
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => %{"binaryPath" => ""}})
    observe(settle(&(&1["source"] == "download" and running?(&1))), before)
  end

  # A release switch while a binary is set, which the plugin refuses.
  def switch do
    before = status()
    answer = call("useRelease", %{"version" => @tested})
    observe(status(), before) |> Map.put(:answer, answer)
  end

  def restart do
    before = status()
    {:ok, _} = plugins("disable", %{"id" => @id})
    flush()
    turn_on()
    observe(settle(&running?/1), before)
  end

  # -- One case ------------------------------------------------------------------

  defp begin_case do
    HalC2.Prop.scratch_home("cliproxyapi-release")
    sup = HalC2.Prop.start_services([HalC2.Settings, HalC2.Plugins])

    fake =
      Fake.start(fn spec ->
        {:ok, pid} = Supervisor.start_child(sup, Supervisor.child_spec(spec, id: :fake))
        pid
      end)

    Process.put(:fake, fake)
    Fake.update(fake, &%{&1 | latest: @newer})
    release(@tested, true)

    # No PATH lookup. The drain timer is an hour, so only the plugin's own reactions run.
    HalC2.Prop.put_env(:cliproxyapi,
      releases: fake.base <> "/releases",
      path: "",
      drain_ms: 3_600_000,
      backoff_ms: {10, 10}
    )

    plugins_dir = Path.join(HalC2.Paths.data_dir(), "plugins")
    File.mkdir_p!(plugins_dir)
    File.cp_r!(@package, Path.join(plugins_dir, @id))
    {:ok, _} = plugins("rescan", %{})
  end

  defp end_case do
    HalC2.Prop.stop_services()
    flush()
  end

  defp settings(binary),
    do: %{"mode" => "run", "binaryPath" => binary, "port" => Process.get(:fake).port}

  defp turn_on do
    {:ok, _} =
      plugins("enable", %{"id" => @id, "acceptPermissions" => ["providers:configure"]})

    {:ok, _} = HalC2.Plugins.subscribe_topic(self(), @id, "status")
  end

  # Release `version` on the fake's GitHub, the fake binary in every archive, its
  # checksums matching or not.
  defp release(version, match) do
    archive = Path.join(HalC2.Paths.data_dir(), "cli-proxy-api.tar.gz")

    :ok =
      :erl_tar.create(to_charlist(archive), [{~c"cli-proxy-api", File.read!(@binary)}], [
        :compressed
      ])

    bytes = File.read!(archive)

    hex =
      :crypto.hash(:sha256, if(match, do: bytes, else: "other")) |> Base.encode16(case: :lower)

    names =
      for os <- ~w(linux darwin freebsd),
          arch <- ~w(amd64 aarch64 aarch64_no-plugin),
          do: "CLIProxyAPI_#{version}_#{os}_#{arch}.tar.gz"

    files =
      Map.new(names, &{"v#{version}/#{&1}", bytes})
      |> Map.put("v#{version}/checksums.txt", Enum.map_join(names, &"#{hex}  #{&1}\n"))

    Fake.update(Process.get(:fake), &%{&1 | release: Map.merge(&1.release, files)})
  end

  defp running?(status), do: status["state"] == "running" and is_integer(status["pid"])

  defp download_running?(status, version),
    do: running?(status) and status["source"] == "download" and status["version"] == version

  # The status once `done` holds of it; `nil` when it never does.
  defp settle(done) do
    status = status()
    if done.(status), do: status, else: await(done)
  end

  defp await(done) do
    receive do
      {:hal_c2_plugin_topic, _, @id, "status", value} ->
        if done.(value), do: status(), else: await(done)
    after
      @wait_ms -> nil
    end
  end

  # What the plugin shows and keeps in its data folder.
  defp observe(nil, before), do: %{settled: false, before: before}

  defp observe(status, before) do
    %{
      settled: true,
      before: before,
      status: status,
      answer: nil,
      choice:
        case File.read(Path.join(dir(), "release")) do
          {:ok, text} -> String.trim(text)
          _ -> nil
        end,
      installed:
        case File.ls(Path.join(dir(), "bin")) do
          {:ok, versions} -> versions
          _ -> []
        end,
      leftover: File.exists?(Path.join(dir(), "download"))
    }
  end

  defp installed(version), do: Path.join([dir(), "bin", version, "cli-proxy-api"])

  defp status do
    {:ok, %{"status" => status}} = call("status", %{})
    status
  end

  defp dir, do: HalC2.Plugins.Host.data_dir(@id)

  defp plugins(method, input), do: HalC2.Plugins.handle(method, input)

  defp call(method, input),
    do: plugins("call", %{"id" => @id, "method" => method, "input" => input})

  defp alive?(pid),
    do:
      is_integer(pid) and
        match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp flush do
    receive do
      {:hal_c2_plugin_topic, _, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end

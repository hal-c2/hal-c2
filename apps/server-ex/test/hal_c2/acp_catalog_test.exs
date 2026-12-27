defmodule HalC2.Acp.CatalogTest do
  use ExUnit.Case, async: false

  alias HalC2.Acp.{Catalog, InstallLock}

  @moduletag :tmp_dir
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)

  defmodule Files do
    @moduledoc false
    @behaviour Plug

    def init(dir), do: dir

    def call(%{request_path: "/" <> name} = conn, dir) do
      case File.read(Path.join(dir, name)) do
        {:ok, body} -> Plug.Conn.send_resp(conn, 200, body)
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    :persistent_term.erase({HalC2.Acp.Catalog, :fetch_failed_at})
    start_supervised!(HalC2.Settings)

    served = Path.join(dir, "served")
    File.mkdir_p!(served)
    server = start_supervised!({Bandit, plug: {Files, served}, port: 0, ip: :loopback})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    base = "http://127.0.0.1:#{port}"
    Application.put_env(:hal_c2, :acp_registry_url, "#{base}/registry.json")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :acp_registry_url)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
      :persistent_term.erase({HalC2.Acp.Catalog, :fetch_failed_at})
    end)

    # An agent archive holding bin/fake, a script that runs the fake ACP agent.
    script = Path.join(dir, "fake")
    File.write!(script, "#!/bin/sh\nexec python3 -u #{@fake_acp} \"$@\"\n")
    File.chmod!(script, 0o755)
    archive = Path.join(served, "fake.tar.gz")

    :ok =
      :erl_tar.create(to_charlist(archive), [{~c"bin/fake", to_charlist(script)}], [:compressed])

    sha = :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower)
    %{served: served, base: base, sha: sha}
  end

  defp publish(served, agents),
    do:
      File.write!(
        Path.join(served, "registry.json"),
        JSON.encode!(%{"version" => "1.0.0", "agents" => agents})
      )

  defp fake(base, sha, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "fake-agent",
        "name" => "Fake Agent",
        "version" => "1.2.3",
        "description" => "A test agent",
        "authors" => ["Tests"],
        "distribution" => %{
          "binary" => %{
            HalC2.Acp.Catalog.platform() => %{
              "archive" => "#{base}/fake.tar.gz",
              "cmd" => "./bin/fake",
              "args" => ["--acp"],
              "env" => %{"FAKE_MODE" => "1"},
              "sha256" => sha
            }
          }
        }
      },
      extra
    )
  end

  test "search ranks agents and describes their distribution", %{
    served: served,
    base: base,
    sha: sha
  } do
    publish(served, [
      fake(base, sha),
      %{
        "id" => "other",
        "name" => "Other",
        "version" => "1.0.0",
        "description" => "mentions fake in passing",
        "distribution" => %{"npx" => %{"package" => "other@1.0.0"}}
      },
      # Unsafe entries are dropped.
      fake(base, sha, %{"id" => "../escape"})
    ])

    assert {:ok, %{"agents" => [first, second]}} = HalC2.Acp.Catalog.search(%{"query" => "fake"})
    assert %{"id" => "fake-agent", "distribution" => "binary", "integrity" => "sha256"} = first
    assert %{"id" => "other", "distribution" => "npx", "integrity" => "registry"} = second
  end

  test "search leaves out twins of HAL-C2's own providers, which still install by id",
       %{served: served, base: base, sha: sha} do
    publish(served, [
      fake(base, sha, %{"id" => "codex-acp", "name" => "Codex ACP"})
    ])

    assert {:ok, %{"agents" => []}} = HalC2.Acp.Catalog.search(%{"query" => "codex"})

    assert {:ok, %{"agentId" => "codex-acp", "prepared" => true}} =
             HalC2.Acp.Catalog.prepare(%{"agentId" => "codex-acp"})
  end

  test "an agent installs, runs from its instance, and uninstalls when unused",
       %{served: served, base: base, sha: sha} do
    publish(served, [fake(base, sha)])

    assert {:ok, %{"agentId" => "fake-agent", "version" => "1.2.3", "distribution" => "binary"}} =
             HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})

    instance = %{
      "driver" => "acpRegistry",
      "displayName" => "My Fake",
      "environment" => [%{"name" => "FAKE_KEY", "value" => "secret"}],
      "config" => %{"agentId" => "fake-agent"}
    }

    {:ok, _} =
      HalC2.Settings.put(
        %{"providerInstances" => %{"acpRegistry_fake" => instance}},
        elem(HalC2.Settings.get(), 1)
      )

    assert HalC2.Acp.agent?("acpRegistry_fake")
    assert {:ok, [exe, "--acp"], env} = HalC2.Acp.command("acpRegistry_fake")
    assert exe =~ ~r{/tools/fake-agent/1\.2\.3/[^/]+/bin/fake$}
    assert {"FAKE_MODE", "1"} in env and {"FAKE_KEY", "secret"} in env

    # The provider entry reads the agent's models from a throwaway session.
    :ok = HalC2.Settings.watch(self())

    assert %{"driver" => "acpRegistry", "displayName" => "My Fake", "enabled" => true} =
             HalC2.Acp.entry("acpRegistry_fake")

    assert_receive {:hal_c2_providers_changed, _}, 5_000

    assert %{"version" => "1.18.0", "models" => [%{"slug" => "fake/one"}, _]} =
             HalC2.Acp.entry("acpRegistry_fake")

    assert {:ok, %{"removed" => false}} =
             HalC2.Acp.Catalog.uninstall(%{"agentId" => "fake-agent"})

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{}}, elem(HalC2.Settings.get(), 1))
    assert {:ok, %{"removed" => true}} = HalC2.Acp.Catalog.uninstall(%{"agentId" => "fake-agent"})
    refute File.exists?(Path.dirname(Path.dirname(Path.dirname(exe))))
  end

  test "an archive that does not match its checksum is not installed",
       %{served: served, base: base} do
    publish(served, [fake(base, String.duplicate("0", 64))])

    assert {:error, %{"_tag" => "AcpRegistryOperationError", "reason" => "checksum_mismatch"}} =
             HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})

    home = Application.fetch_env!(:hal_c2, :home)
    assert Path.wildcard(Path.join(home, "tools/fake-agent/**/bin/fake")) == []
  end

  test "the cached index serves when the registry is unreachable",
       %{served: served, base: base, sha: sha} do
    publish(served, [fake(base, sha)])
    assert {:ok, %{"agents" => [_]}} = HalC2.Acp.Catalog.search(%{"query" => ""})

    File.rm!(Path.join(served, "registry.json"))
    :persistent_term.erase({HalC2.Acp.Catalog, :index})

    assert {:ok, %{"agents" => [%{"id" => "fake-agent"}]}} =
             HalC2.Acp.Catalog.search(%{"query" => ""})
  end

  test "a command replaced by a relative link inside its folder still runs, a chained link out does not",
       %{served: served, base: base, sha: sha, tmp_dir: dir} do
    publish(served, [fake(base, sha)])
    assert {:ok, _} = HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})
    root = exe |> Path.dirname() |> Path.dirname()

    # bin/fake -> ../lib/real, the layout real archives use.
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join([root, "lib", "real"]), "#!/bin/sh\nexit 0\n")
    File.rm!(exe)
    File.ln_s!("../lib/real", exe)
    assert {:ok, [^exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})

    # bin/fake -> ../lib/out -> a file outside the install folder.
    outside = Path.join(dir, "outside")
    File.write!(outside, "#!/bin/sh\nexit 0\n")
    File.ln_s!(outside, Path.join([root, "lib", "out"]))
    File.rm!(exe)
    File.ln_s!("../lib/out", exe)

    assert {:error, %{"reason" => "archive_invalid", "message" => message}} =
             HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})

    assert message =~ "resolves outside its installation directory"
  end

  test "a command reached through a linked folder outside its install folder does not run",
       %{served: served, base: base, sha: sha, tmp_dir: dir} do
    publish(served, [fake(base, sha)])
    assert {:ok, _} = HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})
    root = exe |> Path.dirname() |> Path.dirname()
    bin = Path.dirname(exe)

    # bin -> realbin, both inside the install folder.
    File.rename!(bin, Path.join(root, "realbin"))
    File.ln_s!("realbin", bin)
    assert {:ok, [^exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})

    # bin -> a folder outside it holding a same-named file.
    outside = Path.join(dir, "outside-bin")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "fake"), "#!/bin/sh\nexit 0\n")
    File.rm!(bin)
    File.ln_s!(outside, bin)

    assert {:error, %{"reason" => "archive_invalid", "message" => message}} =
             HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})

    assert message =~ "resolves outside its installation directory"
  end

  test "a link target that climbs through another link does not escape the check",
       %{served: served, base: base, sha: sha, tmp_dir: dir} do
    publish(served, [fake(base, sha)])
    assert {:ok, _} = HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})
    bin = Path.dirname(exe)

    # bin/evil -> a folder outside; bin/fake -> evil/../bin/sh. Folding the
    # ".." by string lands on the decoy at bin/bin/sh inside, while the OS
    # resolves evil first and lands outside.
    outside_lib = Path.join(dir, "outside-lib")
    File.mkdir_p!(outside_lib)
    File.mkdir_p!(Path.join([dir, "bin"]))
    File.write!(Path.join([dir, "bin", "sh"]), "#!/bin/sh\nexit 0\n")
    File.mkdir_p!(Path.join([bin, "bin"]))
    File.write!(Path.join([bin, "bin", "sh"]), "#!/bin/sh\nexit 0\n")
    File.ln_s!(outside_lib, Path.join(bin, "evil"))
    File.rm!(exe)
    File.ln_s!("evil/../bin/sh", exe)

    assert {:error, %{"reason" => "archive_invalid", "message" => message}} =
             HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})

    assert message =~ "resolves outside its installation directory"
  end

  test "a package spec that only ends in a version is not pinned", %{
    served: served,
    base: base,
    sha: sha
  } do
    npx_agent = fn id, package ->
      fake(base, sha, %{
        "id" => id,
        "name" => id,
        "distribution" => %{"npx" => %{"package" => package}}
      })
    end

    publish(served, [
      npx_agent.("url-pkg", "pkg@https://evil.example/pkg-1.2.3"),
      npx_agent.("alias-pkg", "pkg@npm:other@1.2.3"),
      npx_agent.("git-pkg", "pkg@git+https://host.example/x#1.2.3"),
      npx_agent.("good-pkg", "good@1.2.3")
    ])

    assert {:ok, %{"agents" => agents}} = HalC2.Acp.Catalog.search(%{"query" => ""})
    assert Enum.map(agents, & &1["id"]) == ["good-pkg"]
  end

  test "the agent's PATH has no trailing empty entry when nothing sets one", %{
    served: served,
    base: base,
    sha: sha
  } do
    publish(served, [fake(base, sha)])
    assert {:ok, _} = HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})

    path = System.get_env("PATH")
    on_exit(fn -> if path, do: System.put_env("PATH", path), else: System.delete_env("PATH") end)
    System.delete_env("PATH")

    assert {:ok, [exe | _], env} = HalC2.Acp.Catalog.command(%{"agentId" => "fake-agent"})
    assert {"PATH", Path.dirname(exe)} in env
  end

  test "after a failed fetch a search serves the cached copy without fetching again at once",
       %{served: served, base: base, sha: sha} do
    publish(served, [fake(base, sha)])

    assert {:ok, %{"agents" => [%{"id" => "fake-agent"}]}} =
             HalC2.Acp.Catalog.search(%{"query" => ""})

    {_, agents, _} = :persistent_term.get({HalC2.Acp.Catalog, :index})
    aged = System.system_time(:millisecond) - 10 * 60_000
    :persistent_term.put({HalC2.Acp.Catalog, :index}, {aged, agents, true})

    File.rm!(Path.join(served, "registry.json"))

    assert {:ok, %{"agents" => [%{"id" => "fake-agent"}]}} =
             HalC2.Acp.Catalog.search(%{"query" => ""})

    # The registry is back with other agents, but the failed fetch is still
    # recent: this search must not fetch again.
    publish(served, [fake(base, sha, %{"id" => "second", "name" => "Second"})])

    assert {:ok, %{"agents" => [%{"id" => "fake-agent"}]}} =
             HalC2.Acp.Catalog.search(%{"query" => ""})

    # A forced read still fetches.
    assert {:ok, [%{"id" => "second"}]} = HalC2.Acp.Catalog.index(true)
  end

  test "installing a package agent leaves the caller's exit trapping and mailbox alone",
       %{served: served, base: base, sha: sha, tmp_dir: dir} do
    bin = fake_npm(dir)
    path = System.get_env("PATH")
    on_exit(fn -> if path, do: System.put_env("PATH", path), else: System.delete_env("PATH") end)
    System.put_env("PATH", bin <> ":" <> (path || ""))

    publish(served, [
      fake(base, sha, %{
        "id" => "np-agent",
        "name" => "Np Agent",
        "distribution" => %{"npx" => %{"package" => "agent@2.0.0"}}
      })
    ])

    Process.flag(:trap_exit, false)
    assert {:ok, %{"prepared" => true}} = HalC2.Acp.Catalog.prepare(%{"agentId" => "np-agent"})
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
    refute_receive {:EXIT, _, _}, 100
  end

  test "an archive whose listing runs past the cap is refused and not installed",
       %{served: served, base: base, tmp_dir: dir} do
    # A tar that lists a little over 1 MiB, the cap on what the MC holds of a listing.
    bin = Path.join(dir, "fake-tar-bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "tar"), "#!/bin/sh\nhead -c 1100000 /dev/zero | tr '\\0' 'a'\n")
    File.chmod!(Path.join(bin, "tar"), 0o755)
    path = System.get_env("PATH")
    on_exit(fn -> if path, do: System.put_env("PATH", path), else: System.delete_env("PATH") end)
    System.put_env("PATH", bin <> ":" <> (path || ""))

    File.write!(Path.join(served, "fake.tar.bz2"), "not really bzip2")
    sha = :crypto.hash(:sha256, "not really bzip2") |> Base.encode16(case: :lower)

    agent = fake(base, sha)

    agent =
      put_in(
        agent,
        ["distribution", "binary", HalC2.Acp.Catalog.platform(), "archive"],
        "#{base}/fake.tar.bz2"
      )

    publish(served, [agent])

    assert {:error, %{"_tag" => "AcpRegistryOperationError", "reason" => "archive_invalid"} = err} =
             HalC2.Acp.Catalog.prepare(%{"agentId" => "fake-agent"})

    assert err["message"] =~ "produced more output than expected"

    home = Application.fetch_env!(:hal_c2, :home)
    assert Path.wildcard(Path.join(home, "tools/fake-agent/**/bin/fake")) == []
  end

  describe "limits on an install" do
    test "are 1 GB, 20 minutes for the answer and for the archive, and 30 seconds for the lock" do
      assert Catalog.limits() == %{
               max_bytes: 1_073_741_824,
               answer_ms: 20 * 60_000,
               read_ms: 20 * 60_000,
               lock_ms: 30_000
             }
    end

    for {answer, limits, reason} <- [
          {{:announces, 1_073_741_825}, %{},
           "ACP Registry agent fake-agent archive exceeds 1073741824 bytes."},
          {:silent, %{answer_ms: 50},
           "Timed out downloading ACP Registry agent fake-agent 1.2.3."},
          {:stalls, %{read_ms: 50}, "Timed out reading ACP Registry agent fake-agent download."}
        ] do
      test "give up a download that #{inspect(answer)}", %{served: served, base: base} do
        lower_limits(unquote(Macro.escape(limits)))
        url = HalC2.Test.ArchiveServer.start(unquote(Macro.escape(answer)))
        publish(served, [archived_at(fake(base, nil), url)])

        assert {:error, %{"message" => unquote(reason)}} =
                 Catalog.prepare(%{"agentId" => "fake-agent"})

        assert files_of("fake-agent") == []
        refute_received {:http, _}
      end
    end

    # The size a server announces is only what it says.
    test "count what arrives when no size is announced", %{served: served, base: base, sha: sha} do
      lower_limits(%{max_bytes: 10})
      publish(served, [fake(base, sha)])

      assert {:error, %{"message" => message}} = Catalog.prepare(%{"agentId" => "fake-agent"})
      assert message =~ "archive exceeds 10 bytes"
      assert files_of("fake-agent") == []
    end
  end

  describe "another install of the agent" do
    setup %{served: served, base: base, sha: sha} do
      publish(served, [fake(base, sha)])
    end

    test "that gets no further is not waited for past the limit" do
      lower_limits(%{lock_ms: 20})
      holder = hold_install("fake-agent")

      timed_out = "Timed out waiting for ACP Registry install lock fake-agent."

      assert {:error, %{"reason" => "install_failed", "message" => ^timed_out}} =
               Catalog.prepare(%{"agentId" => "fake-agent"})

      assert {:error, %{"message" => ^timed_out}} =
               Catalog.uninstall(%{"agentId" => "fake-agent"})

      # Nothing is left to take over once the process that held it is gone.
      Process.exit(holder, :kill)
      assert {:ok, %{"prepared" => true}} = Catalog.prepare(%{"agentId" => "fake-agent"})
    end

    test "that gets further is waited for" do
      # Each turn the holder gets further, and the waiter looks once more: together the
      # turns take longer than the waiter's patience.
      patience = 600
      lock = {{InstallLock, "moving"}, self()}
      true = :global.set_lock(lock, [node()])

      HalC2.Test.CallTrace.calls({:global, :set_lock, 3}, [[{{InstallLock, "moving"}, :_}, :_, 0]])

      started = System.monotonic_time(:millisecond)
      waiter = Task.async(fn -> InstallLock.run("moving", patience, fn -> :ran end) end)
      move_until(started + 2 * patience)
      :global.del_lock(lock, [node()])
      assert Task.await(waiter) == :ran
    end

    test "outlasts a check that stopped waiting for it, and the next check finds the agent" do
      instance = "acpRegistry_slow"
      limits = Application.get_env(:hal_c2, :acp_check_limits)

      on_exit(fn ->
        Application.put_env(:hal_c2, :acp_check_limits, limits)
        HalC2.Acp.forget(instance)
      end)

      config = %{"driver" => "acpRegistry", "config" => %{"agentId" => "fake-agent"}}

      {:ok, _} =
        HalC2.Settings.put(
          %{"providerInstances" => %{instance => config}},
          elem(HalC2.Settings.get(), 1)
        )

      holder = hold_install("fake-agent")
      HalC2.Test.CallTrace.calls({InstallLock, :run, 3}, [["fake-agent", :_, :_]])

      Application.put_env(:hal_c2, :acp_check_limits, Map.put(limits, :session_ms, 50))
      :ok = HalC2.Acp.reload(instance)

      assert %{"status" => "warning", "message" => "The ACP agent did not resolve" <> _} =
               HalC2.Acp.entry(instance)

      # The install the check began is still there, waiting its turn.
      assert_receive {:trace, install, :call, _}, HalC2.Test.Wait.ms()
      ref = Process.monitor(install)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :normal}, HalC2.Test.Wait.ms()
      assert [_ | _] = files_of("fake-agent")

      Application.put_env(:hal_c2, :acp_check_limits, limits)
      :ok = HalC2.Acp.reload(instance)

      assert %{"status" => "ready", "models" => [_ | _]} = HalC2.Acp.entry(instance)
    end

    test "keeps its files from an uninstall that was asked for first" do
      assert {:ok, _} = Catalog.prepare(%{"agentId" => "fake-agent"})
      lock = {{InstallLock, "fake-agent"}, self()}
      true = :global.set_lock(lock, [node()])
      HalC2.Test.CallTrace.calls({InstallLock, :run, 3}, [["fake-agent", :_, :_]])
      uninstall = Task.async(fn -> Catalog.uninstall(%{"agentId" => "fake-agent"}) end)
      pid = uninstall.pid
      assert_receive {:trace, ^pid, :call, _}, HalC2.Test.Wait.ms()

      assert {:ok, _} = Catalog.prepare(%{"agentId" => "fake-agent"})
      :global.del_lock(lock, [node()])

      assert {:ok, %{"removed" => false}} = Task.await(uninstall)
      assert [_ | _] = files_of("fake-agent")

      # Asked for again, it goes.
      assert {:ok, %{"removed" => true}} = Catalog.uninstall(%{"agentId" => "fake-agent"})
    end
  end

  describe "an instance's own PATH" do
    setup %{tmp_dir: dir, served: served, base: base, sha: sha} do
      mc_path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", mc_path) end)
      empty = Path.join(dir, "empty")
      File.mkdir_p!(empty)
      System.put_env("PATH", empty)

      publish(served, [
        fake(base, sha, %{"distribution" => %{"npx" => %{"package" => "agent@2.0.0"}}})
      ])

      %{env: [{"PATH", fake_npm(dir) <> ":" <> mc_path}]}
    end

    test "is where npm is looked up and what it runs with", %{env: env} do
      config = %{"agentId" => "fake-agent"}
      assert {:error, message} = Catalog.readiness(config)
      assert message =~ "requires 'npm'"
      assert Catalog.readiness(config, env) == :ok

      assert {:error, %{"reason" => "runner_unavailable"}} = Catalog.command(config)
      assert {:ok, [exe], run_env} = Catalog.command(config, env)
      assert exe =~ ~r{/tools/fake-agent/1\.2\.3/npm/bin/agent$}

      [{"PATH", own}] = env
      assert List.keyfind(run_env, "PATH", 0) == {"PATH", Path.dirname(exe) <> ":" <> own}
    end

    test "is where a chosen command is looked up", %{env: env} do
      config = %{"agentId" => "fake-agent", "commandPath" => "npm"}
      assert {:error, %{"reason" => "runner_unavailable"}} = Catalog.command(config)
      assert {:ok, [exe], _} = Catalog.command(config, env)
      assert exe =~ ~r{/fake-bin/npm$}
    end
  end

  test "the folders for a terminal hold the command of the newest install of each agent",
       %{served: served, base: base, sha: sha} do
    assert Catalog.command_dirs() == []

    for version <- ["1.2.3", "1.3.0"] do
      publish(served, [fake(base, sha, %{"version" => version})])
      :persistent_term.erase({Catalog, :index})
      assert {:ok, _} = Catalog.prepare(%{"agentId" => "fake-agent"})
    end

    old =
      Path.join([HalC2.Paths.cache_dir(), "tools/fake-agent/1.2.3", Catalog.platform(), "bin"])

    File.touch!(old, 1_000_000_000)

    assert [dir] = Catalog.command_dirs()
    assert dir == String.replace(old, "1.2.3", "1.3.0")

    # Files left behind without a command are nothing to run.
    File.rm!(Path.join(dir, "fake"))
    assert Catalog.command_dirs() == [old]
  end

  test "an instance with no agent chosen has nothing to run" do
    for config <- [%{}, %{"agentId" => nil}, %{"agentId" => " "}] do
      assert {:error, %{"message" => "ACP Registry provider requires a registry agent ID."}} =
               Catalog.command(config)
    end
  end

  test "an agent that cannot be looked up is not ready, and says why", %{served: served} do
    File.write!(Path.join(served, "registry.json"), "not json")

    assert Catalog.readiness(%{"agentId" => "fake-agent"}) ==
             {:error, "Could not inspect ACP Registry agent: ACP Registry returned invalid JSON."}
  end

  defp lower_limits(limits) do
    Application.put_env(:hal_c2, :acp_install_limits, limits)
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_install_limits) end)
  end

  defp archived_at(agent, url) do
    target = ["distribution", "binary", Catalog.platform()]
    agent |> put_in(target ++ ["archive"], url) |> update_in(target, &Map.delete(&1, "sha256"))
  end

  defp files_of(id) do
    [HalC2.Paths.cache_dir(), "tools", id, "**"]
    |> Path.join()
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
  end

  # A process that installs the agent and gets no further.
  defp hold_install(id) do
    test = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           InstallLock.run(id, 0, fn ->
             send(test, :held)
             Process.sleep(:infinity)
           end)
         end}
      )

    assert_receive :held
    holder
  end

  defp move_until(deadline) do
    InstallLock.progress("moving")
    assert_receive {:trace, _, :call, _}, HalC2.Test.Wait.ms()
    if System.monotonic_time(:millisecond) < deadline, do: move_until(deadline)
  end

  # An npm that installs a package "agent" 2.0.0 with one command; returns its folder.
  defp fake_npm(dir) do
    bin = Path.join(dir, "fake-bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "npm"), """
    #!/bin/sh
    mkdir -p "$npm_config_prefix/lib/node_modules/agent" "$npm_config_prefix/bin"
    printf '{"name":"agent","version":"2.0.0","bin":{"agent":"index.js"}}' > "$npm_config_prefix/lib/node_modules/agent/package.json"
    printf '#!/bin/sh\\nexit 0\\n' > "$npm_config_prefix/bin/agent"
    chmod +x "$npm_config_prefix/bin/agent"
    """)

    File.chmod!(Path.join(bin, "npm"), 0o755)
    bin
  end

  # An MC that loads new code keeps the index it read before: the new code's entries
  # still apply to it.
  test "an index read before an upgrade runs Kimi Code", %{base: base, sha: sha} do
    kimi_cli =
      fake(base, sha, %{
        "id" => "kimi",
        "name" => "Kimi CLI",
        "repository" => "https://github.com/MoonshotAI/kimi-cli"
      })

    now = System.system_time(:millisecond)
    :persistent_term.put({HalC2.Acp.Catalog, :index}, {now, [kimi_cli]})

    assert %{name: "Kimi Code", version: "2.3.1"} = HalC2.Acp.Catalog.describe("kimi")
  end

  # Upstream #22889: a server lists every release of a model's family.
  test "an OpenCode server's superseded and deprecated models are legacy" do
    models = %{
      "glm-5" => %{"family" => "glm", "release_date" => "2026-02-11"},
      "glm-4.5" => %{"family" => "glm", "release_date" => "2025-07-28"},
      # Newest of its family, but not a release to move to.
      "glm-6" => %{"family" => "glm", "release_date" => "2026-09-01", "status" => "deprecated"},
      "kimi" => %{"family" => "kimi", "release_date" => "2024-01-01"},
      "plain" => %{}
    }

    named =
      Map.new(models, fn {id, model} -> {id, Map.merge(model, %{"id" => id, "name" => id})} end)

    all = [%{"id" => "zen", "name" => "Zen", "models" => named}]
    body = %{"all" => all, "connected" => ["zen"]}
    {url, _log} = HalC2.Test.FakeHttp.start(%{"/provider" => {200, body}})

    settings = %{"providers" => %{"opencode" => %{"enabled" => true, "serverUrl" => url}}}
    {:ok, _} = HalC2.Settings.put(settings, elem(HalC2.Settings.get(), 1))
    :ok = HalC2.Settings.watch(self())
    on_exit(fn -> HalC2.Acp.forget("opencode") end)
    HalC2.Acp.reload("opencode")
    assert_receive {:hal_c2_providers_changed, _}, 5_000

    assert for(m <- HalC2.Acp.entry("opencode")["models"], m["isLegacy"], do: m["slug"]) ==
             ["zen/glm-4.5", "zen/glm-6"]
  end

  describe "the password of an OpenCode server" do
    setup do
      {url, log} = HalC2.Test.FakeHttp.start(%{"/provider" => {200, %{"all" => []}}})
      on_exit(fn -> for id <- ~w(opencode work), do: HalC2.Acp.forget(id) end)
      %{url: url, log: log}
    end

    # The instance "work" beside its driver's own settings, read once; who it said it was.
    defp discover(driver, config, log) do
      settings = %{
        "providers" => %{"opencode" => Map.put(driver, "enabled", true)},
        "providerInstances" => %{
          "work" => %{"driver" => "opencode", "enabled" => true, "config" => config}
        }
      }

      {:ok, _} = HalC2.Settings.put(settings, elem(HalC2.Settings.get(), 1))
      :ok = HalC2.Settings.watch(self())
      HalC2.Acp.reload("work")
      assert_receive {:hal_c2_providers_changed, _}, 5_000
      List.last(HalC2.Test.FakeHttp.requests(log))["authorization"]
    end

    defp basic(password), do: "Basic " <> Base.encode64("opencode:" <> password)

    test "is not sent to another server than the one it was set for", %{url: url, log: log} do
      driver = %{"serverUrl" => "http://127.0.0.1:9", "serverPassword" => "theirs"}
      assert discover(driver, %{"serverUrl" => url}, log) == nil
    end

    test "is the instance's own, or its driver's for the same server", %{url: url, log: log} do
      driver = %{"serverUrl" => url <> "/", "serverPassword" => "theirs"}
      assert discover(driver, %{"serverUrl" => url}, log) == basic("theirs")
      assert discover(driver, %{}, log) == basic("theirs")

      own = %{"serverUrl" => url, "serverPassword" => "own"}
      assert discover(driver, own, log) == basic("own")

      # One its driver holds for no server in particular is for any.
      assert discover(%{"serverPassword" => "any"}, %{"serverUrl" => url}, log) == basic("any")
    end

    # A save between two reads would pair one server's address with another's password.
    test "is read from the same settings as the address", %{url: url, log: log} do
      config = %{"serverUrl" => url, "serverPassword" => "own"}

      calls =
        calls(fn -> assert discover(%{}, config, log) == basic("own") end, [
          {HalC2.Settings, :get, 0},
          {HalC2.ProviderSecrets, :setting, 3},
          {HalC2.ProviderUsageLimits, :get_json, 3}
        ])

      {reader, _} = Enum.find(calls, &match?({_, {_, :get_json, _}}, &1))
      calls = for {^reader, call} <- calls, do: call
      {before, _} = Enum.split_while(calls, &(not match?({_, :get_json, _}, &1)))

      since_address =
        before
        |> Enum.reverse()
        |> Enum.take_while(&(not match?({_, :setting, [_, "serverUrl", ^url]}, &1)))

      assert Enum.any?(since_address, &match?({_, :setting, [_, "serverPassword", _]}, &1))
      assert for({HalC2.Settings, _, _} = call <- since_address, do: call) == []
    end
  end

  # An agent's program, and the variables and keys it is given, are one instance's.
  test "an agent's program and environment are read from the same settings", %{tmp_dir: dir} do
    program = Path.join(dir, "agent")
    File.write!(program, "#!/bin/sh\n")
    File.chmod!(program, 0o755)
    drivers = ~w(opencode grok pi muse)

    instances =
      Map.new(drivers, fn driver ->
        variable = %{"name" => "AGENT_KEY", "value" => driver, "sensitive" => true}
        config = %{"binaryPath" => program}

        {"my-" <> driver, %{"driver" => driver, "config" => config, "environment" => [variable]}}
      end)

    {:ok, _} =
      HalC2.Settings.put(%{"providerInstances" => instances}, elem(HalC2.Settings.get(), 1))

    for driver <- drivers do
      id = "my-" <> driver
      reads = [{HalC2.Settings, :get, 0}]

      calls =
        calls(
          fn ->
            assert {:ok, command, env} = HalC2.Acp.command(id)
            assert program in command
            assert {"AGENT_KEY", driver} in env
          end,
          reads
        )

      assert length(calls) == 1, "#{driver} read the settings #{length(calls)} times"
    end
  end

  # The calls of `functions` made while `fun` runs, as `{pid, {module, name, args}}`, by
  # this process or any other. A module nobody has used yet has nothing to trace, so each
  # is loaded first.
  defp calls(fun, functions) do
    tracer = self()
    functions |> Enum.map(&elem(&1, 0)) |> Code.ensure_all_loaded!()
    for mfa <- functions, do: :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, tracer}])

    # The tracer itself is never traced, so `fun` runs in a process of its own.
    try do
      fun |> Task.async() |> Task.await(10_000)
    after
      :erlang.trace(:all, false, [:call])
      for mfa <- functions, do: :erlang.trace_pattern(mfa, false, [:local])
    end

    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    traced([])
  end

  defp traced(calls) do
    receive do
      {:trace, pid, :call, call} -> traced([{pid, call} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end
end

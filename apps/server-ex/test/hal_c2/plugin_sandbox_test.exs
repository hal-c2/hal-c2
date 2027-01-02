defmodule HalC2.PluginSandboxTest do
  # A real sandbox: bubblewrap on Linux. Each test boots one (about a second).
  use ExUnit.Case, async: false

  alias HalC2.Plugins.Sandbox

  @moduletag :tmp_dir
  @moduletag capture_log: true

  case Sandbox.check() do
    :ok -> :ok
    {:error, why} -> @moduletag skip: why
  end

  # What a plugin's pure code would try if it wanted out.
  @probe ~S'''
  defmodule Probe do
    def socket(port) do
      for host <- [~c"127.0.0.1", ~c"1.1.1.1"], into: %{} do
        case :gen_tcp.connect(host, if(host == ~c"127.0.0.1", do: port, else: 443), [:binary], 2_000) do
          {:ok, _socket} -> {to_string(host), "connected"}
          {:error, reason} -> {to_string(host), inspect(reason)}
        end
      end
    end

    def home(file) do
      %{
        "userHome" => System.user_home(),
        "read" => inspect(File.read(file)),
        "list" => inspect(File.ls(Path.dirname(file))),
        "homes" => inspect(File.ls("/home"))
      }
    end

    def env, do: System.get_env()

    def programs do
      # A port that dies takes its caller with it; this one wants each answer.
      Process.flag(:trap_exit, true)

      %{
        "cmd" => attempt(fn -> System.cmd("sh", ["-c", "id"]) end),
        "env" => attempt(fn -> System.cmd("/usr/bin/env", []) end),
        "os" => attempt(fn -> :os.cmd(~c"id") end),
        "port" => attempt(fn -> Port.open({:spawn_executable, "/usr/bin/curl"}, []) end)
      }
    end

    defp attempt(fun) do
      inspect(fun.())
    rescue
      e -> Exception.message(e)
    catch
      kind, reason -> Exception.format_banner(kind, reason)
    end

    def files do
      %{
        "plugin" => inspect(File.write("/plugin/x", "y")),
        "otp" => inspect(File.write("/otp/x", "y")),
        "root" => inspect(File.write("/x", "y")),
        "dev" => inspect(File.write("/dev/x", "y")),
        "shm" => inspect(File.write("/dev/shm/x", "y")),
        "scratch" => inspect(File.write("/scratch/x", "y"))
      }
    end

    def add(a, b), do: {:ok, a + b}
    def refuse(why), do: {:error, why}
    def plain, do: %{"a" => [1, 2]}
    def boom, do: raise("no")
    def spin, do: spin()
    def hog, do: Enum.to_list(1..100_000_000)
    def halt, do: System.halt(3)
    def pid, do: {:ok, self()}

    def run(inputs, config, ctx),
      do: {:ok, %{"sum" => inputs["a"] + config["b"], "flow" => ctx["flowId"]}}
  end

  # A pure node type, as a plugin writes one: the same `spec/0` and `run/3` as in the MC.
  defmodule Probe.Sum do
    def spec, do: %{"type" => "sum", "label" => "Sum", "inputs" => [%{"name" => "a"}]}
    def run(%{"a" => a}, %{"b" => b}, _ctx), do: {:ok, %{"sum" => a + b}}
  end
  '''

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.World.put_app_env(:home, Path.join(dir, "home"))
    pure = Path.join(dir, "pure")
    File.mkdir_p!(pure)
    File.write!(Path.join(pure, "probe.ex"), @probe)
    %{pure: pure}
  end

  defp sandbox(pure, opts \\ []) do
    name = :"sandbox_#{System.unique_integer([:positive])}"
    start_supervised!({Sandbox, {"probe", pure, [name: name] ++ opts}})
    name
  end

  test "a pure node cannot open a socket, read the home folder, see the environment or start a program",
       %{pure: pure, tmp_dir: dir} do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    secret = Path.join(dir, "secret.txt")
    File.write!(secret, "the MC user's file")
    System.put_env("HAL_C2_SANDBOX_PROBE", "a secret")
    on_exit(fn -> System.delete_env("HAL_C2_SANDBOX_PROBE") end)
    s = sandbox(pure)

    # No network at all: not the MC's loopback, not the internet.
    sockets = Sandbox.call(s, "Probe", "socket", [port])
    refute "connected" in Map.values(sockets)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 0)

    # No home folder, nor any file under it.
    home = Sandbox.call(s, "Probe", "home", [secret])
    assert home["userHome"] == nil
    assert home["read"] == "{:error, :enoent}"
    assert home["list"] == "{:error, :enoent}"
    assert home["homes"] == "{:error, :enoent}"

    # Nothing of the MC's environment: only what starts the VM.
    env = Sandbox.call(s, "Probe", "env", [])
    assert Map.keys(env) -- ~w(ROOTDIR BINDIR EMU PROGNAME PATH PWD) == []
    refute Enum.any?(Map.values(env), &(&1 =~ "secret"))

    # No program to start, not even a shell.
    programs = Sandbox.call(s, "Probe", "programs", [])
    assert programs["cmd"] =~ "enoent"
    assert programs["env"] =~ "enoent"
    assert programs["os"] == "[]"
    assert programs["port"] =~ "enoent"

    # Its own code and the runtime are read-only; only the scratch directory takes a file.
    assert Sandbox.call(s, "Probe", "files", []) == %{
             "plugin" => "{:error, :erofs}",
             "otp" => "{:error, :erofs}",
             "root" => "{:error, :erofs}",
             "dev" => "{:error, :erofs}",
             "shm" => "{:error, :erofs}",
             "scratch" => ":ok"
           }
  end

  test "a sandbox booted at once tells its node types' specs before any call", %{pure: pure} do
    s = sandbox(pure, boot: true, notify: self())

    assert_receive {:sandbox_specs, "probe", specs}, 30_000

    assert specs == %{
             "Probe.Sum" => %{"type" => "sum", "label" => "Sum", "inputs" => [%{"name" => "a"}]}
           }

    assert Sandbox.specs(s) == specs
    assert Sandbox.run_node(s, "Probe.Sum", %{"a" => 1}, %{"b" => 2}, %{}) == {:ok, %{"sum" => 3}}
  end

  test "a call answers what the function returned, as an in-VM node type would", %{pure: pure} do
    s = sandbox(pure)

    assert Sandbox.call(s, "Probe", "add", [1, 2]) == {:ok, 3}
    assert Sandbox.call(s, "Probe", "refuse", ["no keys"]) == {:error, "no keys"}
    assert Sandbox.call(s, "Probe", "plain", []) == %{"a" => [1, 2]}

    assert Sandbox.run_node(s, "Probe", %{"a" => 1}, %{"b" => 2}, %{"flowId" => "f1"}) ==
             {:ok, %{"sum" => 3, "flow" => "f1"}}

    # Only the plugin's own pure modules, never Elixir's or Erlang's.
    assert {:error, message} = Sandbox.call(s, "File", "read", ["/etc/passwd"])
    assert message =~ "not in the plugin's pure code"
    assert {:error, _} = Sandbox.call(s, "Probe", "missing", [])
    assert {:error, message} = Sandbox.call(s, "Probe", "pid", [])
    assert message =~ "not JSON"
  end

  test "a call that raises, runs too long or uses too much memory fails alone", %{pure: pure} do
    s = sandbox(pure)

    assert {:error, "raised: no"} = Sandbox.call(s, "Probe", "boom", [])
    assert {:error, "did not finish within 200 ms"} = Sandbox.call(s, "Probe", "spin", [], 200)

    assert {:error, "used more memory than its sandbox allows"} =
             Sandbox.call(s, "Probe", "hog", [], 30_000)

    assert Sandbox.call(s, "Probe", "add", [2, 2]) == {:ok, 4}
  end

  test "a sandbox that dies fails its call, starts again on the next and gives up past the limits",
       %{pure: pure} do
    s = sandbox(pure, max_restarts: 1, max_seconds: 3600)

    assert {:error, message} = Sandbox.call(s, "Probe", "halt", [])
    assert message =~ "stopped (status 3)"
    assert Sandbox.call(s, "Probe", "add", [1, 1]) == {:ok, 2}

    assert {:error, _} = Sandbox.call(s, "Probe", "halt", [])
    assert {:error, message} = Sandbox.call(s, "Probe", "add", [1, 1])
    assert message =~ "stays off until the plugin starts again"
  end

  test "pure code that does not compile fails each call with why", %{pure: pure} do
    File.write!(Path.join(pure, "zz_broken.ex"), "defmodule Broken do\n  def x, do: y\nend\n")
    s = sandbox(pure)

    assert {:error, message} = Sandbox.call(s, "Probe", "add", [1, 1])
    assert message =~ "zz_broken.ex:2 does not compile"
    assert message =~ "undefined variable"
  end

  test "a machine whose bubblewrap is refused user namespaces says so, and nothing boots",
       %{pure: pure, tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    refusal = "bwrap: setting up uid map: Permission denied"

    for {tool, script} <- [{"bwrap", "echo '#{refusal}' >&2; exit 1"}, {"prlimit", "exit 0"}] do
      File.write!(Path.join(bin, tool), "#!/bin/sh\n#{script}\n")
      File.chmod!(Path.join(bin, tool), 0o755)
    end

    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", bin)

    assert {:error, why} = Sandbox.check()
    assert why =~ refusal
    assert why =~ "kernel.apparmor_restrict_unprivileged_userns"

    assert Sandbox.call(sandbox(pure), "Probe", "add", [1, 1]) ==
             {:error, "probe's sandbox cannot start: #{why}"}
  end

  describe "in the plugin host" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :settings_check_ms, nil)
      bundled = Application.fetch_env(:hal_c2, :bundled_plugins)
      Application.put_env(:hal_c2, :bundled_plugins, [])

      on_exit(fn ->
        case bundled do
          {:ok, value} -> Application.put_env(:hal_c2, :bundled_plugins, value)
          :error -> Application.delete_env(:hal_c2, :bundled_plugins)
        end
      end)

      start_supervised!({Registry, keys: :unique, name: HalC2.Plugins.Sandbox.Registry})
      start_supervised!(HalC2.Settings)
      start_supervised!(HalC2.Plugins)

      # A package of pure code only, its node type marked pure.
      package = Path.join([HalC2.Paths.data_dir(), "plugins", "pure-demo"])
      File.mkdir_p!(Path.join(package, "pure"))
      File.cp!(Path.join([dir, "pure", "probe.ex"]), Path.join(package, "pure/probe.ex"))

      File.write!(
        Path.join(package, "plugin.json"),
        JSON.encode!(%{
          "id" => "pure-demo",
          "name" => "Pure demo",
          "version" => "1",
          "description" => "Adds numbers in a sandbox.",
          "apiVersion" => 1,
          "contributes" => %{
            "nodeTypes" => [
              %{"type" => "sum", "label" => "Sum", "pure" => true, "module" => "Probe.Sum"}
            ]
          }
        })
      )

      HalC2.Plugins.handle("rescan", %{})
      :ok
    end

    test "a flow's pure node type runs in its plugin's sandbox once that told its spec, and not when off" do
      # The host offers the type once the sandbox's specs reach it.
      host = Process.whereis(HalC2.Plugins)
      :erlang.trace(host, true, [:receive])

      assert {:ok, _} =
               HalC2.Plugins.handle("enable", %{"id" => "pure-demo", "acceptPermissions" => []})

      assert_receive {:trace, ^host, :receive, {:sandbox_specs, "pure-demo", _}}, 30_000
      :erlang.trace(host, false, [:receive])
      # Answered only after the host has handled what it received before.
      :sys.get_state(host)

      assert %{module: nil, pure: "Probe.Sum"} = HalC2.Plugins.node_type("pure-demo.sum")

      # The MC's `ctx` holds more than may cross: a process would not even encode.
      ctx = %{flow_id: "f1", run_id: "r1", node_id: "n1", trigger: nil, mc: self()}

      assert HalC2.Plugins.run_node("pure-demo.sum", %{"a" => 1}, %{"b" => 2}, ctx) ==
               {:ok, %{"sum" => 3}}

      # The MC never loaded the code that answered.
      refute :code.is_loaded(Module.concat(["Probe", "Sum"]))

      assert {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "pure-demo"})

      assert HalC2.Plugins.run_node("pure-demo.sum", %{"a" => 1}, %{"b" => 2}, ctx) ==
               {:error, "No running plugin offers the node type pure-demo.sum."}
    end

    test "listing the plugins does not boot again a sandbox whose script stopped as it started" do
      package = Path.join([HalC2.Paths.data_dir(), "plugins", "pure-demo", "pure"])

      File.write!(
        Path.join(package, "zz_broken.ex"),
        "defmodule Broken do\n  def x, do: y\nend\n"
      )

      # The host runs a copy of the package, made as it scans.
      HalC2.Plugins.handle("rescan", %{})
      host = Process.whereis(HalC2.Plugins)
      :erlang.trace(host, true, [:receive])

      assert {:ok, _} =
               HalC2.Plugins.handle("enable", %{"id" => "pure-demo", "acceptPermissions" => []})

      # The boot at start, its receipt.
      assert_receive {:trace, ^host, :receive, {:sandbox_down, "pure-demo", why}}, 30_000
      assert why =~ "does not compile"

      for _ <- 1..2, do: assert({:ok, _} = HalC2.Plugins.handle("list", %{}))
      sandbox = {:via, Registry, {Sandbox.Registry, "pure-demo"}}
      # Answered after the wakes the listings sent: a boot would be under way by then.
      assert %{status: :idle} = :sys.get_state(sandbox)
      :erlang.trace(host, false, [:receive])
      refute_received {:trace, ^host, :receive, {:sandbox_down, _, _}}

      # A flow's node of that type says why, not that there is none.
      assert {:error, ^why} = HalC2.Plugins.run_node("pure-demo.sum", %{"a" => 1}, %{}, %{})
    end

    test "a plugin of pure code runs it in its sandbox, says so, and starts it again with the plugin" do
      assert {:ok, entry} =
               HalC2.Plugins.handle("enable", %{"id" => "pure-demo", "acceptPermissions" => []})

      assert entry["sandboxed"] == true
      assert entry["runsCode"] == false

      assert Sandbox.run_node("pure-demo", "Probe.Sum", %{"a" => 1}, %{"b" => 2}, %{}) ==
               {:ok, %{"sum" => 3}}

      assert Map.keys(Sandbox.specs("pure-demo")) == ["Probe.Sum"]

      # The plugin restarted: a new sandbox under the same name, at once.
      assert {:ok, _} = HalC2.Plugins.handle("restart", %{"id" => "pure-demo"})

      assert Sandbox.run_node("pure-demo", "Probe.Sum", %{"a" => 2}, %{"b" => 2}, %{}) ==
               {:ok, %{"sum" => 4}}

      # Turned off, its sandbox goes with it.
      assert {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "pure-demo"})

      assert {:error, "pure-demo's sandbox is not running."} =
               Sandbox.run_node("pure-demo", "Probe.Sum", %{"a" => 1}, %{"b" => 2}, %{})
    end
  end

  test "an upgrade takes the directory back out of the old command fun" do
    dir = System.tmp_dir!()
    old = %{command: fn -> {:ok, [dir]} end, now: fn -> 0 end}

    assert {:ok, %{dir: ^dir, command: nil, now: nil}} = Sandbox.code_change(nil, old, [])

    # Kept even while it is not there: restoring it must still find a bootable sandbox.
    gone = Path.join(dir, "hal-c2-no-such-plugin")
    old = %{command: fn -> {:ok, [gone]} end, now: fn -> 0 end}
    assert {:ok, %{dir: ^gone}} = Sandbox.code_change(nil, old, [])
  end

  test "a command for no directory is an error, not a crash" do
    assert {:error, message} = Sandbox.command(nil)
    assert message =~ "missing"
    assert {:error, ^message} = Sandbox.command(:gone)
  end
end

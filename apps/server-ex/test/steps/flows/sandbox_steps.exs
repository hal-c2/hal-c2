defmodule HalC2.Steps.Flows.Sandbox do
  @moduledoc """
  Steps for features/flows/sandbox.feature: a package of pure node types only,
  "pure-probe", whose nodes run in its sandbox (`HalC2.Plugins.Sandbox`). Its node
  "escape" tries every way out a plugin's code could want and answers what each did.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Plugins.Sandbox
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc.World

  @env "HAL_C2_SANDBOX_PROBE"

  @source ~S'''
  defmodule PureProbe.Escape do
    def spec, do: %{"type" => "escape", "label" => "Escape"}

    def run(%{"port" => port, "secret" => secret}, _config, _ctx) do
      {:ok,
       %{
         "sockets" => sockets(port),
         "userHome" => System.user_home(),
         "read" => inspect(File.read(secret)),
         "list" => inspect(File.ls(Path.dirname(secret))),
         "homes" => inspect(File.ls("/home")),
         "env" => System.get_env(),
         "programs" => programs(),
         "files" => files()
       }}
    end

    defp sockets(port) do
      for {host, port} <- [{~c"127.0.0.1", port}, {~c"1.1.1.1", 443}], into: %{} do
        case :gen_tcp.connect(host, port, [:binary], 2_000) do
          {:ok, _socket} -> {to_string(host), "connected"}
          {:error, reason} -> {to_string(host), inspect(reason)}
        end
      end
    end

    defp programs do
      # A port that dies takes its caller with it; this one wants each answer.
      Process.flag(:trap_exit, true)

      %{
        "cmd" => attempt(fn -> System.cmd("sh", ["-c", "id"]) end),
        "os" => attempt(fn -> :os.cmd(~c"id") end),
        "port" => attempt(fn -> Port.open({:spawn_executable, "/usr/bin/env"}, []) end)
      }
    end

    defp attempt(fun) do
      inspect(fun.())
    rescue
      e -> Exception.message(e)
    catch
      kind, reason -> Exception.format_banner(kind, reason)
    end

    defp files do
      for path <- ~w(/plugin/x /x /dev/x /scratch/x), into: %{} do
        {path, inspect(File.write(path, "y"))}
      end
    end
  end

  defmodule PureProbe.Sum do
    def spec, do: %{"type" => "sum", "label" => "Sum", "inputs" => [%{"name" => "a"}]}
    def run(%{"a" => a}, %{"b" => b}, _ctx), do: {:ok, %{"sum" => a + b}}
  end

  defmodule PureProbe.Boom do
    def run(_inputs, _config, _ctx), do: raise("no")
  end

  defmodule PureProbe.Spin do
    def run(inputs, config, ctx), do: run(inputs, config, ctx)
  end

  defmodule PureProbe.Halt do
    def run(_inputs, _config, _ctx), do: System.halt(3)
  end
  '''

  @nodes ~w(escape sum boom spin halt)

  defp node_type(type),
    do: %{"type" => type, "label" => type, "pure" => true, "module" => module(type)}

  defp module(type), do: "PureProbe." <> Macro.camelize(type)

  defp install(context, id, node_types, manifest \\ %{}) do
    dir = Path.join([context.mc.home, "plugins", id])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "pure"))
    File.write!(Path.join(dir, "pure/probe.ex"), @source)

    File.write!(
      Path.join(dir, "plugin.json"),
      %{
        "id" => id,
        "name" => "Pure probe",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "Nodes that try to get out.",
        "contributes" => %{"nodeTypes" => node_types}
      }
      |> Map.merge(manifest)
      |> JSON.encode!()
    )

    context |> Fixtures.ensure() |> Fixtures.rescan() |> Map.put(:plugin, id)
  end

  # What the probe reads: a file the MC user keeps beside its home, a listener on the
  # MC's machine and a variable in the MC's environment, all made before the sandbox boots.
  defp bait(context) do
    secret = Path.join(context.mc.home, "secret.txt")
    File.write!(secret, "the MC user's file")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    System.put_env(@env, "a secret")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env(@env) end)
    Map.merge(context, %{secret: secret, listener: listener, listener_port: port})
  end

  defp enable(context, id) do
    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => []})

    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  defp run(context, type, inputs, config \\ %{}, timeout \\ 5_000) do
    Map.put(
      context,
      :result,
      Sandbox.run_node(context.plugin, module(type), inputs, config, %{"flowId" => "f1"}, timeout)
    )
  end

  defp sum(context, a, b), do: run(context, "sum", %{"a" => a}, %{"b" => b})

  # --- the package ------------------------------------------------------------------------

  step "the package {string} whose pure node {string} tries to get out",
       %{args: [id, _node]} = context do
    install(context, id, Enum.map(@nodes, &node_type/1))
  end

  step "the package {string} whose pure node {string} tries to get out is enabled",
       %{args: [id, _node]} = context do
    context |> bait() |> install(id, Enum.map(@nodes, &node_type/1)) |> enable(id)
  end

  step "the package {string} whose pure node type names no module", %{args: [id]} = context do
    install(context, id, [Map.delete(node_type("sum"), "module")])
  end

  step "the package {string} whose pure node type asks for a permission",
       %{args: [id]} = context do
    install(context, id, [Map.put(node_type("sum"), "permissions", ["projects:read"])], %{
      "permissions" => [%{"id" => "projects:read", "reason" => "It reads projects."}]
    })
  end

  # --- running its nodes ------------------------------------------------------------------

  step "the node {string} of {string} runs", %{args: [type, _id]} = context do
    inputs =
      if type == "escape",
        do: %{"port" => context.listener_port, "secret" => context.secret},
        else: %{}

    run(context, type, inputs, %{}, if(type == "escape", do: 30_000, else: 5_000))
  end

  step "the node {string} of {string} runs with {int} and {int}",
       %{args: [_type, _id, a, b]} = context do
    sum(context, a, b)
  end

  step "the node {string} of {string} runs for at most {int} ms",
       %{args: [type, _id, ms]} = context do
    run(context, type, %{}, %{}, ms)
  end

  step "it answers {int}", %{args: [n]} = context do
    assert context.result == {:ok, %{"sum" => n}}
    context
  end

  step "{string} offers the spec of its node {string}", %{args: [id, type]} = context do
    assert %{"type" => ^type, "label" => "Sum"} = Sandbox.specs(id)[module(type)]
    context
  end

  step "the node {string} of {string} still runs", %{args: [_type, _id]} = context do
    assert sum(context, 2, 2).result == {:ok, %{"sum" => 4}}
    context
  end

  step "the node fails saying it raised {string}", %{args: [why]} = context do
    assert context.result == {:error, "raised: #{why}"}
    context
  end

  step "the node fails saying it did not finish within {int} ms", %{args: [ms]} = context do
    assert context.result == {:error, "did not finish within #{ms} ms"}
    context
  end

  step "the node fails saying its sandbox stopped", context do
    assert {:error, message} = context.result
    assert message =~ "stopped (status 3)"
    context
  end

  step "the user turns the plugin {string} off", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    context
  end

  step "the node {string} of {string} fails saying its sandbox is not running",
       %{args: [_type, id]} = context do
    assert sum(context, 1, 1).result == {:error, "#{id}'s sandbox is not running."}
    context
  end

  step "the node {string} of {string} runs again once the user turns the plugin {string} on",
       %{args: [_type, _id, id]} = context do
    context = enable(context, id)
    assert sum(context, 1, 1).result == {:ok, %{"sum" => 2}}
    context
  end

  # --- what it could not do ---------------------------------------------------------------

  step "it could not open a socket, not even to the MC's own machine", context do
    assert {:ok, escape} = context.result
    refute "connected" in Map.values(escape["sockets"])
    assert {:error, :timeout} = :gen_tcp.accept(context.listener, 0)
    context
  end

  step "it could not read the home folder or the file the MC user keeps there", context do
    {:ok, escape} = context.result
    assert escape["userHome"] == nil
    assert escape["read"] == "{:error, :enoent}"
    assert escape["list"] == "{:error, :enoent}"
    assert escape["homes"] == "{:error, :enoent}"
    context
  end

  step "it saw none of the MC's environment", context do
    {:ok, escape} = context.result
    # Only what starts its own runtime.
    assert Map.keys(escape["env"]) -- ~w(ROOTDIR BINDIR EMU PROGNAME PATH PWD) == []
    refute Map.has_key?(escape["env"], @env)
    context
  end

  step "it could not start a program, not even a shell", context do
    {:ok, escape} = context.result
    assert escape["programs"]["cmd"] =~ "enoent"
    assert escape["programs"]["os"] == "[]"
    assert escape["programs"]["port"] =~ "enoent"
    context
  end

  step "it could write only to its scratch folder", context do
    {:ok, escape} = context.result

    assert escape["files"] == %{
             "/plugin/x" => "{:error, :erofs}",
             "/x" => "{:error, :erofs}",
             "/dev/x" => "{:error, :erofs}",
             "/scratch/x" => ":ok"
           }

    context
  end

  # --- the consent and the manifest -------------------------------------------------------

  step "{string} is marked as running its nodes in a sandbox", %{args: [id]} = context do
    assert %{"id" => ^id, "sandboxed" => true} = context.plugin_entry
    context
  end

  step "{string} is not marked as running code with the MC's own access",
       %{args: [id]} = context do
    assert %{"id" => ^id, "runsCode" => false} = context.plugin_entry
    context
  end

  step "{string} is listed with an error saying its pure node type names no module",
       %{args: [id]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ "names no module in pure/"
    context
  end

  step "{string} is listed with an error saying no permission applies to a pure node type",
       %{args: [id]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ "where none apply"
    context
  end
end

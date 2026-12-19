defmodule HalC2.PluginsHostCallerTest do
  # The plugin host checks a call against the plugin whose process makes it, not the id
  # the call names (hal-c2/hal-c2#1904).
  use ExUnit.Case, async: false

  alias HalC2.Plugins
  alias HalC2.Plugins.{Host, Run}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @bundled [:bundled_plugins, :bundled_packages]

  setup %{tmp_dir: dir} do
    saved = Map.new(@bundled, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    for key <- @bundled, do: Application.put_env(:hal_c2, key, [])
    start_supervised!(HalC2.Settings)
    start_supervised!(Plugins)

    # "granted" may read projects and start threads; "other" may do neither.
    worker_package("granted", ["projects:read", "threads:create"])
    worker_package("other", [])
    Plugins.handle("rescan", %{})

    assert {:ok, _} =
             Plugins.handle("enable", %{
               "id" => "granted",
               "acceptPermissions" => ["projects:read", "threads:create"]
             })

    assert {:ok, _} = Plugins.handle("enable", %{"id" => "other", "acceptPermissions" => []})
    :ok
  end

  test "a plugin cannot use another plugin's grant, and the denial names the one that called" do
    assert {:error, message} = ask("other", {:projects, "granted"})
    assert message =~ "other cannot act as granted"
    assert denied("other") == ["projects:read"]
    assert denied("granted") == []
  end

  test "a plugin's own call, and a Task it starts, act as that plugin" do
    assert {:ok, []} = ask("granted", {:projects, "granted"})
    assert {:ok, []} = ask("granted", {:task_projects, "granted"})
    assert {:error, message} = ask("other", {:task_projects, "granted"})
    assert message =~ "other cannot act as granted"

    # Its own id without the grant is refused as before, on itself.
    assert {:error, message} = ask("other", {:projects, "other"})
    assert message =~ "other was not granted"
    assert denied("other") == ["projects:read"]
  end

  test "the MC acting for a plugin names it and is checked against that plugin's grants" do
    assert {:ok, []} = Host.projects("granted")
    assert {:error, message} = Host.projects("other")
    assert message =~ "other was not granted"
    assert denied("granted") == []
  end

  # A built-in review sandbox mounts the checkout and clone a plugin names, so it names
  # only folders in its own data, however the path reaches them.
  test "a plugin's built-in review sandbox mounts no folder outside its own data",
       %{tmp_dir: dir} do
    outside = Path.join(dir, "elsewhere")
    File.mkdir_p!(outside)
    link = Path.join(Host.data_dir("granted"), "link")
    File.ln_s!(outside, link)
    own = Path.join(Host.data_dir("granted"), "checkout")
    File.mkdir_p!(own)

    for {checkout, clone} <- [{outside, nil}, {link, nil}, {own, outside}, {own, link}] do
      spec = %{tier: "os", instance: "antigravity", checkout: checkout, clone: clone}
      assert {:error, message} = Host.open_sandbox("granted", "review-thread", spec)
      assert message =~ "only folders in its plugin's own data"
    end
  end

  test "a provider's thread processes under a plugin's run act as the MC" do
    {:ok, run} =
      Run.start_link("adapter", [{Run.Sessions, nil}], strategy: :one_for_one)

    [{_, sessions, _, _}] = Supervisor.which_children(run)
    test = self()
    tell = fn tag -> fn -> send(test, {tag, Run.plugin_of()}) end end

    {:ok, _} = DynamicSupervisor.start_child(sessions, {Task, tell.(:session)})

    {:ok, _} =
      Supervisor.start_child(run, Supervisor.child_spec({Task, tell.(:own)}, restart: :temporary))

    assert_receive {:session, nil}
    assert_receive {:own, "adapter"}
    send(test, {:test, Run.plugin_of()})
    assert_receive {:test, nil}
    Supervisor.stop(run)
  end

  test "a process whose parent has exited still belongs to the run above it" do
    {:ok, run} = Run.start_link("adapter", [], strategy: :one_for_one)
    test = self()

    parent = fn ->
      {:ok, orphan} =
        Task.start(fn ->
          receive do
            :go -> send(test, {:orphan, Run.plugin_of()})
          end
        end)

      send(test, {:orphan_pid, orphan})
    end

    {:ok, pid} =
      Supervisor.start_child(run, Supervisor.child_spec({Task, parent}, restart: :temporary))

    ref = Process.monitor(pid)
    assert_receive {:orphan_pid, orphan}
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    send(orphan, :go)
    assert_receive {:orphan, "adapter"}
    Supervisor.stop(run)
  end

  defp ask(id, request), do: GenServer.call(module(id), request)

  defp denied(id) do
    :sys.get_state(Plugins)
    Enum.find(GenServer.call(Plugins, :list), &(&1["id"] == id))["denied"]
  end

  defp module(id), do: Module.concat(HalC2PluginsHostCallerTest, Macro.camelize(id))

  defp worker_package(id, permissions) do
    dir = Path.join([HalC2.Paths.data_dir(), "plugins", id])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => id,
        "name" => id,
        "version" => "1",
        "description" => "A package whose process asks the host.",
        "apiVersion" => 1,
        "permissions" => for(p <- permissions, do: %{"id" => p, "reason" => "The test."})
      })
    )

    File.write!(Path.join([dir, "mc", "worker.ex"]), """
    defmodule #{inspect(module(id))} do
      @behaviour HalC2.Plugins.Extension
      use GenServer

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)
      def init(settings), do: {:ok, settings}
      def call(method, _input, _context), do: {:error, "no method " <> method}

      def handle_call({:projects, as}, _from, state),
        do: {:reply, HalC2.Plugins.Host.projects(as), state}

      def handle_call({:task_projects, as}, _from, state),
        do: {:reply, Task.await(Task.async(fn -> HalC2.Plugins.Host.projects(as) end)), state}
    end
    """)
  end
end

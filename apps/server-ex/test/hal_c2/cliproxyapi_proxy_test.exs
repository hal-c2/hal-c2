Code.require_file("../../../../plugins/cliproxyapi/mc/proxy.ex", __DIR__)

defmodule HalC2.CliProxyApiProxyTest do
  @moduledoc """
  Regressions in how the CLIProxyAPI plugin supervises its binary
  (`HalC2Plugins.CliProxyApi.Proxy`, in `plugins/cliproxyapi/mc`), run against
  `test/support/fake_cli_proxy_api.sh`. The rest of the supervisor is
  `prop/hal_c2/cliproxyapi_prop_test.exs`, the plugin process
  `features/plugins/cliproxyapi.feature`.
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.CliProxyApi.Proxy

  @binary Path.expand("../support/fake_cli_proxy_api.sh", __DIR__)

  setup %{tmp_dir: dir} do
    prior = Application.fetch_env(:hal_c2, :cliproxyapi)
    Application.put_env(:hal_c2, :cliproxyapi, backoff_ms: {10, 10})
    start()

    on_exit(fn ->
      if proxy = Process.whereis(Proxy), do: GenServer.stop(proxy)

      case prior do
        {:ok, value} -> Application.put_env(:hal_c2, :cliproxyapi, value)
        :error -> Application.delete_env(:hal_c2, :cliproxyapi)
      end
    end)

    %{spec: fn password -> spec(dir, password) end}
  end

  @tag :tmp_dir
  test "a proxy a dead MC left running is stopped before the next one starts", %{
    spec: spec,
    tmp_dir: dir
  } do
    %{"pid" => left} = Proxy.run(spec.("a"))
    kill_supervisor()
    assert alive?(left)

    start()
    %{"state" => "running", "pid" => pid} = Proxy.run(spec.("a"))

    # Gone before the new one started, not only by the reply: it held the port the new
    # one listens on. The fake notes a run it finds still running as it starts.
    refute alive?(left)
    assert alive?(pid)
    refute File.exists?(Path.join(dir, "fake-overlaps.log"))
    Proxy.halt()
  end

  @tag :tmp_dir
  test "a proxy that started but could not be recorded is stopped", %{tmp_dir: dir} do
    config = Path.join(dir, "config.yaml")
    before = running(config)

    spec = %{spec(dir, "a") | pidfile: Path.join([dir, "missing", "cli-proxy-api.pid"])}
    assert %{"state" => "failed", "pid" => nil} = Proxy.run(spec)
    assert running(config) -- before == []
  end

  @tag :tmp_dir
  test "a restart that fails to start is tried again", %{tmp_dir: dir} do
    binary = Path.join(dir, "cli-proxy-api")
    File.cp!(@binary, binary)
    %{"pid" => first} = Proxy.run(%{spec(dir, "a") | binary: binary})
    # Consumed here, so the "running" after the binary is back is the restart's, not
    # this first run's left in the mailbox.
    assert_receive {:cliproxyapi_proxy, %{"state" => "running", "pid" => ^first}}, 5_000

    File.rm!(binary)
    System.cmd("kill", ["-USR1", to_string(first)])
    assert_receive {:cliproxyapi_proxy, %{"state" => "restarting", "restarts" => 0}}, 5_000
    assert_receive {:cliproxyapi_proxy, %{"state" => "restarting", "restarts" => 1}}, 5_000

    File.cp!(@binary, binary)
    assert_receive {:cliproxyapi_proxy, %{"state" => "running", "pid" => pid}}, 5_000
    assert pid != first
    Proxy.halt()
    refute alive?(pid)
  end

  @tag :tmp_dir
  test "a restart timer that fired as another run came in starts no second proxy", %{spec: spec} do
    %{"pid" => first} = Proxy.run(spec.("a"))
    System.cmd("kill", ["-USR1", to_string(first)])
    assert_receive {:cliproxyapi_proxy, %{"state" => "restarting"}}, 5_000

    %{"pid" => pid} = Proxy.run(spec.("b"))
    # What the timer left in the mailbox if it fired before `run/1` cancelled it.
    send(Proxy, :restart)

    assert %{"state" => "running", "pid" => ^pid, "restarts" => 0} = Proxy.status()
    Proxy.halt()
    refute alive?(pid)
  end

  @tag :tmp_dir
  test "a restart whose port another program took is not tried again", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "config.yaml"), ~s({"port":18400}))
    spec = Map.put(spec(dir, "a"), :port, 18_400)
    # The restart finds the port taken as it starts, as Go's listener does. The port is
    # taken once the first process has exited, so that process never reads the marker,
    # and before the restart starts: the test fires the restart itself, in place of a
    # timer set too long to fire first. Set before the run, which keeps that backoff.
    Application.put_env(:hal_c2, :cliproxyapi, backoff_ms: {60_000, 60_000})
    %{"pid" => first} = Proxy.run(spec)
    assert_receive {:cliproxyapi_proxy, %{"state" => "running", "pid" => ^first}}, 5_000

    System.cmd("kill", ["-USR1", to_string(first)])
    assert_receive {:cliproxyapi_proxy, %{"state" => "restarting", "taken" => false}}, 5_000
    # Cancelled before the marker exists: an integer means the timer had not fired, so no
    # restart can start until the `:restart` sent below, after the marker is on disk.
    assert is_integer(Process.cancel_timer(:sys.get_state(Proxy).timer))
    File.write!(Path.join(dir, "fake-taken-18400"), "")
    send(Proxy, :restart)
    assert_receive {:cliproxyapi_proxy, %{"state" => "running", "restarts" => 1}}, 5_000
    assert_receive {:cliproxyapi_proxy, %{"state" => "failed", "taken" => true}}, 5_000

    # Waiting for the next `run/1`: nothing set a timer for another restart.
    assert :sys.get_state(Proxy).timer == nil
    assert %{"state" => "failed", "pid" => nil, "taken" => true} = Proxy.status()

    # Another port is a fresh start.
    File.write!(Path.join(dir, "config.yaml"), ~s({"port":18401}))
    assert %{"state" => "running", "taken" => false} = Proxy.run(%{spec | port: 18_401})
    Proxy.halt()
  end

  defp start do
    {:ok, _} = GenServer.start(Proxy, nil, name: Proxy)
    :ok
  end

  defp kill_supervisor do
    proxy = Process.whereis(Proxy)
    ref = Process.monitor(proxy)
    Process.exit(proxy, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  defp spec(dir, password) do
    %{
      binary: @binary,
      args: ["-config", Path.join(dir, "config.yaml")],
      env: %{"MANAGEMENT_PASSWORD" => password, "WRITABLE_PATH" => dir},
      cd: dir,
      pidfile: Path.join(dir, "cli-proxy-api.pid")
    }
  end

  # The fake proxies still running on `config`: read from `ps`, never signalled.
  defp running(config) do
    {out, 0} = System.cmd("ps", ["-eo", "pid=,args="])

    for line <- String.split(out, "\n", trim: true),
        String.contains?(line, "fake_cli_proxy_api.sh -config #{config}"),
        do: line
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))
end

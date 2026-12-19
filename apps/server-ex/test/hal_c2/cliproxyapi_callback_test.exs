defmodule HalC2.CliProxyApiCallbackTest do
  @moduledoc """
  Regression tests for the CLIProxyAPI plugin's OAuth loopback callback
  lifecycle: denied callbacks, pending status replies, manual fallback
  cleanup, failed re-signIn preservation, and unexpected listener closure.
  """

  use ExUnit.Case, async: false

  alias HalC2.Test.FakeCliProxyApi, as: Fake
  alias HalC2.Test.Mc

  @moduletag :tmp_dir
  @id "cliproxyapi"
  @package Path.expand("../../../../plugins/cliproxyapi", __DIR__)
  @binary Path.expand("../support/fake_cli_proxy_api.sh", __DIR__)

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Plugins.ProviderRoutes)
    Mc.ensure(HalC2.OAuthCallback)
    Mc.ensure(HalC2.Plugins)

    fake = Fake.start()
    previous = Application.get_env(:hal_c2, :cliproxyapi)

    Application.put_env(:hal_c2, :cliproxyapi,
      releases: fake.base <> "/releases",
      path: "",
      drain_ms: 3_600_000
    )

    on_exit(fn ->
      if Process.whereis(HalC2.Plugins), do: HalC2.Plugins.handle("disable", %{"id" => @id})

      if previous,
        do: Application.put_env(:hal_c2, :cliproxyapi, previous),
        else: Application.delete_env(:hal_c2, :cliproxyapi)
    end)

    plugins_dir = Path.join(HalC2.Paths.data_dir(), "plugins")
    File.mkdir_p!(plugins_dir)
    File.cp_r!(@package, Path.join(plugins_dir, @id))

    {:ok, _} = HalC2.Plugins.handle("rescan", %{})

    {:ok, _} =
      HalC2.Plugins.handle("saveSettings", %{
        "id" => @id,
        "settings" => %{
          "mode" => "run",
          "binaryPath" => @binary,
          "port" => fake.port,
          "autoStart" => true,
          "routeLocalProviders" => false
        }
      })

    {:ok, _} =
      HalC2.Plugins.handle("enable", %{
        "id" => @id,
        "acceptPermissions" => ["providers:configure"]
      })

    {:ok, _} = HalC2.Plugins.subscribe_topic(self(), @id, "status")
    await_running()

    %{fake: fake}
  end

  test "a denied OAuth callback returns an HTTP 400 error even when /oauth/status still says wait",
       %{fake: fake} do
    port = free_port()
    state_key = "st-denied-wait"

    queue_auth_url(fake, port, state_key)
    queue_response(fake, "GET /oauth/status", {200, %{"status" => "wait"}})
    queue_response(fake, "GET /oauth/status", {200, %{"status" => "wait"}})

    {:ok, %{"callbackListening" => true}} = call_plugin("signIn", %{"provider" => "claude"})

    response =
      http_get(
        port,
        "/callback?error=access_denied&error_description=User+cancelled+consent&state=#{state_key}"
      )

    assert response =~ "HTTP/1.1 400 Bad Request"
    assert response =~ "User cancelled consent"
    refute response =~ "Signed in"

    wait_until(fn ->
      {:ok, view} = call_plugin("refresh")
      view["signIn"]["callbackListening"] == false
    end)
  end

  test "a callback whose /oauth/status is still waiting renders Callback received instead of Signed in",
       %{fake: fake} do
    port = free_port()
    state_key = "st-pending"

    queue_auth_url(fake, port, state_key)
    queue_response(fake, "GET /oauth/status", {200, %{"status" => "wait"}})
    queue_response(fake, "GET /oauth/status", {200, %{"status" => "wait"}})

    {:ok, %{"callbackListening" => true}} = call_plugin("signIn", %{"provider" => "claude"})

    response = http_get(port, "/callback?code=slow-exchange&state=#{state_key}")

    assert response =~ "HTTP/1.1 200 OK"
    assert response =~ "Callback received"
    refute response =~ "Signed in"

    wait_until(fn ->
      {:ok, view} = call_plugin("refresh")
      view["signIn"]["status"] == "wait" and view["signIn"]["callbackListening"] == false
    end)
  end

  test "manual finishSignIn clears callbackListening when /oauth/status stays wait", %{
    fake: fake
  } do
    port = free_port()
    state_key = "st-manual-wait"

    queue_auth_url(fake, port, state_key)
    queue_response(fake, "GET /oauth/status", {200, %{"status" => "wait"}})

    {:ok, %{"callbackListening" => true}} = call_plugin("signIn", %{"provider" => "claude"})

    {:ok, %{"signIn" => sign_in}} =
      call_plugin("finishSignIn", %{
        "address" => "http://localhost:#{port}/callback?code=manual&state=#{state_key}"
      })

    assert sign_in["status"] == "wait"
    assert sign_in["callbackListening"] == false
    assert {:ok, sock} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
    :gen_tcp.close(sock)
  end

  test "a failed new signIn preserves the existing waiting sign-in and live callback listener", %{
    fake: fake
  } do
    port = free_port()
    state_key = "st-preserve"

    queue_auth_url(fake, port, state_key)
    {:ok, %{"callbackListening" => true}} = call_plugin("signIn", %{"provider" => "claude"})

    # A second signIn that fails must not kill the first sign-in's listener.
    queue_response(fake, "GET /oauth/auth-url", {500, %{"error" => "upstream busy"}})
    assert {:error, _} = call_plugin("signIn", %{"provider" => "codex"})

    # The original listener still completes sign-in automatically.
    response = http_get(port, "/callback?code=still-alive&state=#{state_key}")
    assert response =~ "HTTP/1.1 200 OK"
    assert response =~ "Signed in"
  end

  test "unexpected listener closure clears callbackListening while keeping manual paste fallback",
       %{fake: fake} do
    port = free_port()
    state_key = "st-closed"

    queue_auth_url(fake, port, state_key)
    {:ok, %{"callbackListening" => true}} = call_plugin("signIn", %{"provider" => "claude"})

    [{_, listener_pid, _, _}] = DynamicSupervisor.which_children(HalC2.OAuthCallback.Listeners)
    Process.exit(listener_pid, :kill)

    wait_until(fn ->
      {:ok, view} = call_plugin("refresh")
      view["signIn"]["status"] == "wait" and view["signIn"]["callbackListening"] == false
    end)

    # Manual paste fallback still completes the sign-in.
    {:ok, _} =
      call_plugin("finishSignIn", %{
        "address" => "http://localhost:#{port}/callback?code=fallback&state=#{state_key}"
      })

    {:ok, view} = call_plugin("refresh")
    assert view["signIn"] == nil
    assert Enum.any?(view["accounts"], &(&1["provider"] == "claude"))
  end

  defp queue_auth_url(fake, port, state_key) do
    auth_url =
      "https://example.invalid/oauth/authorize?redirect_uri=" <>
        URI.encode_www_form("http://localhost:#{port}/callback") <> "&state=#{state_key}"

    Fake.update(fake, fn s ->
      %{
        s
        | oauth: Map.put(s.oauth, state_key, %{"provider" => "claude", "status" => "wait"}),
          next:
            Map.update(
              s.next,
              "GET /oauth/auth-url",
              [{200, %{"status" => "ok", "url" => auth_url, "state" => state_key}}],
              &(&1 ++ [{200, %{"status" => "ok", "url" => auth_url, "state" => state_key}}])
            )
      }
    end)
  end

  defp queue_response(fake, key, reply) do
    Fake.update(fake, fn s ->
      %{s | next: Map.update(s.next, key, [reply], &(&1 ++ [reply]))}
    end)
  end

  defp call_plugin(method, input \\ %{}) do
    HalC2.Plugins.handle("call", %{"id" => @id, "method" => method, "input" => input})
  end

  defp await_running do
    case call_plugin("refresh") do
      {:ok, %{"status" => %{"state" => "running"}}} ->
        :ok

      _ ->
        receive do
          {:hal_c2_plugin_topic, _, @id, "status", %{"state" => "running"}} -> :ok
          _ -> await_running()
        after
          5_000 -> flunk("CLIProxyAPI plugin did not reach running state")
        end
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp http_get(port, target) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)

    :ok =
      :gen_tcp.send(
        socket,
        "GET #{target} HTTP/1.1\r\nHost: localhost:#{port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(socket, <<>>)
    :gen_tcp.close(socket)
    response
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  defp wait_until(fun, tries \\ 50)
  defp wait_until(fun, 0), do: assert(fun.())

  defp wait_until(fun, tries) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(fun, tries - 1)
    end
  end
end

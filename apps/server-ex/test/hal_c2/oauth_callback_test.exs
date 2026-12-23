defmodule HalC2.OAuthCallbackTest do
  use ExUnit.Case, async: false

  alias HalC2.OAuthCallback

  setup do
    start_supervised!(HalC2.OAuthCallback)
    :ok
  end

  describe "parse_redirect_uri/1" do
    test "parses loopback http redirect_uri query parameters" do
      assert OAuthCallback.parse_redirect_uri(
               "https://claude.ai/oauth/authorize?client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback&state=st-1"
             ) == {:ok, %{host: "localhost", port: 54_545, path: "/callback"}}

      assert OAuthCallback.parse_redirect_uri(
               "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback"
             ) == {:ok, %{host: "127.0.0.1", port: 1455, path: "/auth/callback"}}

      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A51121%2Foauth-callback"
             ) == {:ok, %{host: "::1", port: 51_121, path: "/oauth-callback"}}

      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=HTTP%3A%2F%2FLOCALHOST%3A8317"
             ) == {:ok, %{host: "localhost", port: 8317, path: "/"}}
    end

    test "ignores non-loopback, https, missing explicit port, or missing redirect_uri" do
      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=https%3A%2F%2Flocalhost%3A54545%2Fcallback"
             ) == :none

      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=http%3A%2F%2Fexample.com%3A54545%2Fcallback"
             ) == :none

      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=http%3A%2F%2Flocalhost%2Fcallback"
             ) == :none

      assert OAuthCallback.parse_redirect_uri(
               "https://example.com/auth?redirect_uri=http%3A%2F%2F127.0.0.1%2Fcallback"
             ) == :none

      assert OAuthCallback.parse_redirect_uri("https://example.com/auth?state=st-1") == :none
      assert OAuthCallback.parse_redirect_uri(nil) == :none
    end
  end

  describe "input validation" do
    test "rejects invalid nodes, ttl_ms, host, and relative path" do
      port = free_port()

      assert {:error, :invalid} =
               OAuthCallback.start(port: port, state: "st", nodes: ["not_an_atom"])

      assert {:error, :invalid} =
               OAuthCallback.start(port: port, state: "st", ttl_ms: 4_294_967_296)

      assert {:error, :invalid} =
               OAuthCallback.start(port: port, state: "st", ttl_ms: 0)

      assert {:error, :invalid} =
               OAuthCallback.start(port: port, state: "st", host: %{bad: 1}, nodes: [node()])

      assert {:error, :invalid} =
               OAuthCallback.start(port: port, state: "st", path: "callback", nodes: [node()])
    end
  end

  describe "local loopback callback" do
    test "delivers a matching callback, renders HTML, and frees the port" do
      port = free_port()

      auth_url =
        "https://example.invalid/oauth?redirect_uri=" <>
          URI.encode_www_form("http://localhost:#{port}/callback") <> "&state=st-ok"

      assert {:ok, %{ref: ref, nodes: [local], port: ^port}} =
               OAuthCallback.start(url: auth_url, state: "st-ok", nodes: [node()])

      assert local == node()

      task =
        Task.async(fn ->
          http_get(port, "/callback?code=auth-code-123&state=st-ok")
        end)

      assert_receive {:hal_c2_oauth_callback, ^ref, callback_url}, 5_000
      assert callback_url == "http://localhost:#{port}/callback?code=auth-code-123&state=st-ok"

      assert :ok = OAuthCallback.reply(ref, :ok)

      response = Task.await(task, 5_000)
      assert response =~ "HTTP/1.1 200 OK"
      assert response =~ "Cache-Control: no-store"
      assert response =~ "Signed in"

      wait_until(fn -> not OAuthCallback.alive?(ref) end)
      refute_received {:hal_c2_oauth_callback_closed, ^ref, _}
      assert {:ok, sock} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(sock)
    end

    test "renders a pending page when sign-in completion is not yet confirmed" do
      port = free_port()

      assert {:ok, %{ref: ref, port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-pend",
                 nodes: [node()]
               )

      task = Task.async(fn -> http_get(port, "/callback?code=abc&state=st-pend") end)

      assert_receive {:hal_c2_oauth_callback, ^ref, _}, 5_000
      assert :ok = OAuthCallback.reply(ref, {:pending, "Still confirming in HAL-C2."})

      response = Task.await(task, 5_000)
      assert response =~ "HTTP/1.1 200 OK"
      assert response =~ "Callback received"
      assert response =~ "Still confirming in HAL-C2."
      refute response =~ "Signed in"
    end

    test "ignores unrelated paths and invalid callbacks without stopping the listener" do
      port = free_port()

      assert {:ok, %{ref: ref, port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-keep",
                 nodes: [node()]
               )

      assert http_get(port, "/favicon.ico") =~ "HTTP/1.1 404 Not Found"
      assert http_get(port, "/callback?code=abc&state=wrong") =~ "HTTP/1.1 400 Bad Request"
      assert http_get(port, "/callback?state=st-keep") =~ "HTTP/1.1 400 Bad Request"

      assert http_raw(
               port,
               "POST /callback?code=abc&state=st-keep HTTP/1.1\r\nHost: localhost\r\n\r\n"
             ) =~
               "HTTP/1.1 405 Method Not Allowed"

      refute_received {:hal_c2_oauth_callback, ^ref, _}

      task = Task.async(fn -> http_get(port, "/callback?code=real-code&state=st-keep") end)
      assert_receive {:hal_c2_oauth_callback, ^ref, callback_url}, 5_000
      assert callback_url == "http://localhost:#{port}/callback?code=real-code&state=st-keep"

      OAuthCallback.reply(ref, :ok)
      assert Task.await(task, 5_000) =~ "HTTP/1.1 200 OK"
    end

    test "survives aborted/idle connections and closes slowloris clients at the total deadline" do
      previous = Application.fetch_env(:hal_c2, :oauth_callback_read_timeout)
      Application.put_env(:hal_c2, :oauth_callback_read_timeout, 150)

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:hal_c2, :oauth_callback_read_timeout, v)
          :error -> Application.delete_env(:hal_c2, :oauth_callback_read_timeout)
        end
      end)

      port = free_port()

      assert {:ok, %{ref: ref, port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-slow",
                 nodes: [node()]
               )

      # Immediate disconnect before any request bytes must not crash the listener.
      {:ok, aborted} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
      :gen_tcp.close(aborted)

      # Trickle client sending 1 byte every 40ms must still be closed by the
      # single 150ms monotonic header deadline (never reset per chunk).
      {:ok, slow} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
      started = System.monotonic_time(:millisecond)

      closed? =
        Enum.any?(1..15, fn _ ->
          Process.sleep(40)

          case :gen_tcp.send(slow, "G") do
            :ok ->
              case :gen_tcp.recv(slow, 0, 10) do
                {:error, :closed} -> true
                _ -> false
              end

            {:error, _} ->
              true
          end
        end)

      elapsed = System.monotonic_time(:millisecond) - started
      :gen_tcp.close(slow)
      assert closed?
      assert elapsed < 1_000

      # Listener is still alive and serves a real callback afterward.
      task = Task.async(fn -> http_get(port, "/callback?code=after-slow&state=st-slow") end)
      assert_receive {:hal_c2_oauth_callback, ^ref, _}, 5_000
      OAuthCallback.reply(ref, :ok)
      assert Task.await(task, 5_000) =~ "HTTP/1.1 200 OK"
    end

    test "closes incomplete client connections immediately when stopped" do
      port = free_port()

      assert {:ok, %{ref: ref, port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-idle",
                 nodes: [node()]
               )

      {:ok, idle} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
      :ok = :gen_tcp.send(idle, "GET /callback")

      # Give the listener a moment to accept and hand off the socket.
      Process.sleep(30)
      assert :ok = OAuthCallback.stop(ref)
      assert {:error, :closed} = :gen_tcp.recv(idle, 0, 1_000)
      :gen_tcp.close(idle)
    end

    test "forwards OAuth error callbacks and HTML-escapes error replies" do
      port = free_port()

      assert {:ok, %{ref: ref, port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-err",
                 nodes: [node()]
               )

      task =
        Task.async(fn ->
          http_get(port, "/callback?error=access_denied&state=st-err")
        end)

      assert_receive {:hal_c2_oauth_callback, ^ref, callback_url}, 5_000
      assert callback_url == "http://localhost:#{port}/callback?error=access_denied&state=st-err"

      OAuthCallback.reply(ref, {:error, "denied <script>alert(1)</script>"})

      response = Task.await(task, 5_000)
      assert response =~ "HTTP/1.1 400 Bad Request"
      assert response =~ "denied &lt;script&gt;alert(1)&lt;/script&gt;"
      refute response =~ "<script>"
    end

    test "ignores stop and reply calls from processes other than the owner" do
      port = free_port()

      assert {:ok, %{ref: ref}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-own",
                 nodes: [node()]
               )

      Task.async(fn ->
        OAuthCallback.stop(ref)
        OAuthCallback.reply(ref, :ok)
      end)
      |> Task.await(5_000)

      assert OAuthCallback.alive?(ref)
      assert :ok = OAuthCallback.stop(ref)
      wait_until(fn -> not OAuthCallback.alive?(ref) end)
    end

    test "refuses the MC's own reserved ports and already-bound ports" do
      HalC2.Test.Env.put_app(:port, 3781)

      for reserved <- [HalC2.Web.port(), HalC2.Cluster.dist_port()] do
        assert {:error, :unavailable} =
                 OAuthCallback.start(
                   port: reserved,
                   path: "/callback",
                   state: "st-res",
                   nodes: [node()]
                 )
      end

      {:ok, held} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      {:ok, busy_port} = :inet.port(held)

      try do
        assert {:error, :unavailable} =
                 OAuthCallback.start(
                   port: busy_port,
                   path: "/callback",
                   state: "st-busy",
                   nodes: [node()]
                 )
      after
        :gen_tcp.close(held)
      end
    end

    test "releases the port on stop, TTL expiry, listener exit, and owner exit, notifying on unexpected closure" do
      port = free_port()

      assert {:ok, %{ref: ref}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-stop",
                 nodes: [node()]
               )

      assert :ok = OAuthCallback.stop(ref)
      refute_received {:hal_c2_oauth_callback_closed, ^ref, _}
      assert {:ok, sock} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(sock)

      assert {:ok, %{ref: ttl_ref}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-ttl",
                 ttl_ms: 40,
                 nodes: [node()]
               )

      assert_receive {:hal_c2_oauth_callback_closed, ^ttl_ref, :expired}, 5_000
      wait_until(fn -> not OAuthCallback.alive?(ttl_ref) end)
      assert {:ok, sock2} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(sock2)

      assert {:ok, %{ref: down_ref}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-down",
                 nodes: [node()]
               )

      [{_, listener_pid, _, _}] = DynamicSupervisor.which_children(HalC2.OAuthCallback.Listeners)
      Process.exit(listener_pid, :kill)
      assert_receive {:hal_c2_oauth_callback_closed, ^down_ref, :listeners_closed}, 5_000
      wait_until(fn -> not OAuthCallback.alive?(down_ref) end)

      parent = self()

      owner =
        spawn(fn ->
          {:ok, info} =
            OAuthCallback.start(port: port, path: "/callback", state: "st-owner", nodes: [node()])

          send(parent, {:started, info.ref})
          receive do: (:quit -> :ok)
        end)

      assert_receive {:started, owner_ref}, 5_000
      Process.exit(owner, :kill)
      wait_until(fn -> not OAuthCallback.alive?(owner_ref) end)
      assert {:ok, sock3} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(sock3)
    end
  end

  describe "the port when the owner hears the wait ended" do
    test "is free after its listener was killed" do
      assert {:ok, %{ref: ref, port: port}} =
               OAuthCallback.start(port: 0, state: "st-killed", nodes: [node()])

      [{_, listener, _, _}] = DynamicSupervisor.which_children(HalC2.OAuthCallback.Listeners)
      monitors = for socket <- :sys.get_state(listener).sockets, do: Port.monitor(socket)
      assert monitors != []

      Process.exit(listener, :kill)
      assert_receive {:hal_c2_oauth_callback_closed, ^ref, :listeners_closed}, 5_000

      # `:normal` is an explicit close, which the coordinator waited for. `:killed`
      # is the VM's own, which nothing orders before the notice.
      for monitor <- monitors do
        assert_receive {:DOWN, ^monitor, :port, _, reason}, 5_000
        assert reason == :normal
      end

      assert {:ok, socket} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(socket)
    end

    test "is free after the wait expired, even if its listener cannot stop" do
      assert {:ok, %{ref: ref, port: port}} =
               OAuthCallback.start(port: 0, state: "st-expired", nodes: [node()])

      [{_, listener, _, _}] = DynamicSupervisor.which_children(HalC2.OAuthCallback.Listeners)
      [{coordinator, _}] = Registry.lookup(HalC2.OAuthCallback.Registry, ref)
      true = :erlang.suspend_process(listener)
      send(coordinator, :ttl)

      assert_receive {:hal_c2_oauth_callback_closed, ^ref, :expired}, 5_000
      assert {:ok, socket} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
      :gen_tcp.close(socket)
      :erlang.resume_process(listener)
    end
  end

  describe "cluster delivery across MCs" do
    @describetag :tmp_dir
    @describetag :cluster

    setup %{tmp_dir: dir} do
      unless Node.alive?() do
        {_, 0} = System.cmd("epmd", ["-daemon"])
        name = :"hal_c2_oauth#{System.unique_integer([:positive])}@127.0.0.1"
        {:ok, _} = Node.start(name, :longnames)
      end

      {:ok, peer, mc} =
        :peer.start_link(%{
          name: :"hal_c2_oauth_peer#{System.unique_integer([:positive])}",
          host: ~c"127.0.0.1",
          longnames: true,
          connection: :standard_io,
          args:
            Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
              [~c"-setcookie", ~c"#{Node.get_cookie()}"]
        })

      HalC2.Test.PeerEnv.start_mc(&:peer.call(peer, &1, &2, &3, :infinity),
        start_mc: true,
        home: Path.join(dir, "peer"),
        port: 0
      )

      true = Node.connect(mc)

      %{peer: peer, mc: mc}
    end

    test "a callback arriving on a remote cluster MC is delivered back to this MC", %{
      peer: peer,
      mc: mc
    } do
      port = free_port()

      assert {:ok, %{ref: ref, nodes: [^mc], port: ^port}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-cluster",
                 nodes: [mc]
               )

      assert [_] =
               :peer.call(peer, DynamicSupervisor, :which_children, [
                 HalC2.OAuthCallback.Listeners
               ])

      task = Task.async(fn -> http_get(port, "/callback?code=cluster-code&state=st-cluster") end)

      assert_receive {:hal_c2_oauth_callback, ^ref, callback_url}, 5_000

      assert callback_url ==
               "http://localhost:#{port}/callback?code=cluster-code&state=st-cluster"

      OAuthCallback.reply(ref, :ok)

      assert Task.await(task, 5_000) =~ "HTTP/1.1 200 OK"

      wait_until(fn ->
        :peer.call(peer, DynamicSupervisor, :which_children, [HalC2.OAuthCallback.Listeners]) ==
          []
      end)
    end

    test "a remote listener stops and notifies the owner when the cluster link drops", %{
      peer: peer,
      mc: mc
    } do
      port = free_port()

      assert {:ok, %{ref: ref, nodes: [^mc]}} =
               OAuthCallback.start(
                 port: port,
                 path: "/callback",
                 state: "st-drop",
                 nodes: [mc]
               )

      true = Node.disconnect(mc)

      assert_receive {:hal_c2_oauth_callback_closed, ^ref, :listeners_closed}, 5_000

      wait_until(fn ->
        :peer.call(peer, DynamicSupervisor, :which_children, [HalC2.OAuthCallback.Listeners]) ==
          []
      end)

      wait_until(fn -> not OAuthCallback.alive?(ref) end)
    end
  end

  describe "Host.oauth_callback/3 permission gating" do
    test "refuses a plugin without providers:configure permission" do
      assert {:error, message} =
               HalC2.Plugins.Host.oauth_callback("ungranted_plugin", "start", %{
                 "port" => free_port(),
                 "path" => "/callback",
                 "state" => "st-perm"
               })

      assert message =~ "providers:configure"
    end

    test "rejects unknown methods and non-reference refs cleanly" do
      assert {:error, message} =
               HalC2.Plugins.Host.oauth_callback("ungranted_plugin", "nope", %{})

      assert message =~ "oauthCallback has no method"

      assert {:error, message} =
               HalC2.Plugins.Host.oauth_callback("ungranted_plugin", "reply", %{
                 "ref" => "not-a-ref",
                 "result" => :ok
               })

      assert message =~ "oauthCallback has no method"

      assert {:error, message} =
               HalC2.Plugins.Host.oauth_callback("ungranted_plugin", "stop", %{
                 "ref" => "not-a-ref"
               })

      assert message =~ "oauthCallback has no method"
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp http_get(port, target) do
    http_raw(
      port,
      "GET #{target} HTTP/1.1\r\nHost: localhost:#{port}\r\nConnection: close\r\n\r\n"
    )
  end

  defp http_raw(port, request) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(socket, request)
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

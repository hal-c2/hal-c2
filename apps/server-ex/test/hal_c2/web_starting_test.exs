defmodule HalC2.WebStartingTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Wait
  alias HalC2.Web.Starting

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    for {key, value} <- [home: dir, port: 0] do
      previous = Application.fetch_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end)
    end

    :persistent_term.erase({HalC2.Web, :token})
    web = HalC2.Web.child_spec([])
    :ok = Starting.open(web)
    listener = Process.whereis(Starting)

    # Linked to the test, it ends with it.
    on_exit(fn ->
      ref = Process.monitor(listener)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, Wait.ms()
    end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(Starting)
    %{port: port}
  end

  test "the environment probe is told to come back", %{port: port} do
    answer = ask(port, "GET /.well-known/hal-c2/environment HTTP/1.1\r\nhost: mc\r\n\r\n")
    assert "HTTP/1.1 503 " <> _ = answer
    assert answer =~ ~r/\r\nretry-after: \d+\r\n/
    # A client reads any JSON object there as the MC's descriptor.
    assert [_, ""] = String.split(answer, "\r\n\r\n")
  end

  test "a probe that arrives in pieces is answered", %{port: port} do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, "GET /.well-known/hal-c2/environ")
    :ok = :gen_tcp.send(socket, "ment?at=1 HTTP/1.1\r\nhost: mc\r\n")
    :ok = :gen_tcp.send(socket, "\r\n")
    assert "HTTP/1.1 503 " <> _ = all(socket)
  end

  test "nothing else is answered", %{port: port} do
    for request <- [
          "GET / HTTP/1.1\r\nhost: mc\r\n\r\n",
          "GET /ws?token=t HTTP/1.1\r\nhost: mc\r\nupgrade: websocket\r\n\r\n",
          "POST /api/auth/websocket-ticket HTTP/1.1\r\nhost: mc\r\ncontent-length: 0\r\n\r\n",
          "POST /.well-known/hal-c2/environment HTTP/1.1\r\nhost: mc\r\n\r\n",
          "nonsense\r\n\r\n",
          "GET /.well-known/hal-c2/environment HTTP/1.1\r\n" <> String.duplicate("a", 20_000)
        ],
        do: assert(ask(port, request) == "", request)
  end

  test "Tailscale and pairing take it for an MC that is not up yet", %{port: port} do
    assert HalC2.TailscaleServe.descriptor_at("http://127.0.0.1:#{port}") ==
             {:error, {:unreachable, :starting}}
  end

  test "the listener takes the address once it closes", %{port: port} do
    waiting = connect(port)
    Application.put_env(:hal_c2, :port, port)
    assert Starting.close() == :ignore
    assert {:error, :closed} = :gen_tcp.recv(waiting, 0, Wait.ms())
    start_supervised!(HalC2.Web)
    assert HalC2.Web.port() == port
    # An MC updated in place has none: nothing to close.
    assert Starting.close() == :ignore
  end

  @tag :capture_log
  test "an address in use is left for the listener to report", %{port: port} do
    Application.put_env(:hal_c2, :port, port)
    Process.unregister(Starting)
    assert Starting.open(HalC2.Web.child_spec([])) == :ok
    assert Process.whereis(Starting) == nil
  end

  defp ask(port, request) do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, request)
    all(socket)
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    socket
  end

  # Everything until the other end closes, or drops, the connection.
  defp all(socket, read \\ "") do
    case :gen_tcp.recv(socket, 0, Wait.ms()) do
      {:ok, data} -> all(socket, read <> data)
      {:error, reason} when reason in [:closed, :econnreset] -> read
    end
  end
end

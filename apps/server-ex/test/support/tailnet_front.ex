defmodule HalC2.Test.TailnetFront do
  @moduledoc """
  What a device on the tailnet meets at a name `HalC2.Test.FakeTailscale` serves: a TLS
  listener with that name's own certificate that passes a request on to the target its
  state file maps the asked name and port to, and answers 502 when nothing is there.

  `start/3` returns the `:tailscale_probe` setting that sends `HalC2.TailscaleServe`'s
  probe to it, for this VM or a peer. It ends with the test process.
  """

  alias HalC2.Test.Mc.World

  @doc """
  Puts this VM's machine on a tailnet as `name` until the test ends: the fake
  `tailscale` over a state file in `dir` (`self`, `serve` and so on from `state`), and
  what answers at its name (`start/3`). Returns the state file's path.
  """
  def join(dir, name, state \\ %{}, answer \\ nil) do
    path = Path.join(dir, "tailscale.json")
    machine = Map.merge(%{"DNSName" => name <> "."}, state["self"] || %{})
    File.write!(path, JSON.encode!(Map.put(state, "self", machine)))
    World.put_app_env(:tailscale_command, HalC2.Test.FakeTailscale.command(path))
    World.put_app_env(:tailscale_probe, start(path, name, answer))
    path
  end

  @doc """
  Fronts the Serve mappings of the fake's `state` file for the machine called `name`.
  `answer` stands in for the target: `nil` passes on, a binary is the 200 body, and
  `{:late, body}` leaves the first connection hanging, as one made while the name still
  waits for its certificate, and gives `body` to those after it.
  """
  def start(state, name, answer \\ nil) do
    root = :public_key.pkix_test_root_cert(~c"fake tailnet CA", key: {:namedCurve, :secp256r1})
    names = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(name)}]}
    peer = [key: {:namedCurve, :secp256r1}, digest: :sha256, extensions: [names]]

    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: root, intermediates: [], peer: peer},
        client_chain: %{root: root, intermediates: [], peer: []}
      })

    {:ok, _} = Application.ensure_all_started(:ssl)
    options = [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}, reuseaddr: true]
    {:ok, listener} = :ssl.listen(0, options ++ Keyword.take(server, [:cert, :key, :cacerts]))
    {:ok, {_, port}} = :ssl.sockname(listener)
    spawn_link(fn -> accept(listener, state, answer) end)
    [connect: {"127.0.0.1", port}, cacerts: [root.cert]]
  end

  @doc """
  What a device on the tailnet gets for a GET of `url`, over the listener `join/4` or
  `start/3` made: `{status, body}`.
  """
  def get(url, path) do
    "https://" <> host = url
    [connect: {address, port}, cacerts: _] = Application.fetch_env!(:hal_c2, :tailscale_probe)

    {:ok, socket} =
      :ssl.connect(to_charlist(address), port, [:binary, active: false, verify: :verify_none])

    :ok = :ssl.send(socket, "GET #{path} HTTP/1.1\r\nhost: #{host}\r\nconnection: close\r\n\r\n")
    [head, body] = String.split(recv(socket, ""), "\r\n\r\n", parts: 2)
    <<"HTTP/1.1 ", status::binary-size(3), _::binary>> = head
    {String.to_integer(status), body}
  end

  defp recv(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, bytes} -> recv(socket, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp accept(listener, state, {:late, body}) do
    {:ok, _hanging} = :ssl.transport_accept(listener)
    accept(listener, state, body)
  end

  defp accept(listener, state, answer) do
    {:ok, socket} = :ssl.transport_accept(listener)

    with {:ok, socket} <- :ssl.handshake(socket, 5_000),
         {:ok, request} <- :ssl.recv(socket, 0, 5_000) do
      :ssl.send(socket, reply(request, state, answer))
      :ssl.close(socket)
    end

    accept(listener, state, answer)
  end

  defp reply(request, state, nil) do
    [_, host] = Regex.run(~r/^host: *(\S+)/im, request)
    host = if host =~ ":", do: host, else: host <> ":443"

    with %{^host => target} <- JSON.decode!(File.read!(state))["serve"],
         %URI{host: address, port: port} = URI.parse(target),
         {:ok, ip} <- :inet.getaddr(to_charlist(address), family(address)),
         {:ok, socket} <- :gen_tcp.connect(ip, port, [:binary, active: false]) do
      :ok = :gen_tcp.send(socket, request)
      read(socket, "")
    else
      _ -> "HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    end
  end

  defp reply(_request, _state, body),
    do:
      "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"

  defp family(address), do: if(address =~ ":", do: :inet6, else: :inet)

  # The probe asks for the connection to close after its one answer.
  defp read(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read(socket, acc <> bytes)
      {:error, _} -> acc
    end
  end
end

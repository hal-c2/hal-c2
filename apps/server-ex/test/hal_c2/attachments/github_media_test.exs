defmodule HalC2.Attachments.GitHubMediaTest do
  use ExUnit.Case, async: false
  import Plug.Conn

  alias HalC2.Attachments.GitHubMedia

  @moduletag :tmp_dir

  defmodule Upstream do
    @moduledoc false

    def init(opts), do: opts

    def call(conn, %{test: test, response: response}) do
      send(test, {:upstream_request, conn.request_path, conn.req_headers})
      response.(conn)
    end
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)

    HalC2.PersistentTerm.put(
      {GitHubMedia, :token},
      {System.system_time(:millisecond), "test-token"}
    )

    on_exit(fn ->
      Application.delete_env(:hal_c2, :github_media_origin)
      Application.delete_env(:hal_c2, :github_media_max_bytes)
      :persistent_term.erase({GitHubMedia, :token})
    end)

    {:ok, dir: dir}
  end

  defp start_upstream(response) do
    {:ok, pid} =
      Bandit.start_link(
        plug: {Upstream, %{test: self(), response: response}},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    Application.put_env(:hal_c2, :github_media_origin, "http://127.0.0.1:#{port}")
    pid
  end

  defp start_raw_upstream(response) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
      :ok = :gen_tcp.send(socket, response)
      :gen_tcp.close(socket)
      :gen_tcp.close(listener)
    end)

    Application.put_env(:hal_c2, :github_media_origin, "http://127.0.0.1:#{port}")
  end

  defp serve(dir, path, headers \\ %{}) do
    GitHubMedia.serve(
      %{
        "url" => "https://github.com" |> URI.merge(path) |> to_string(),
        "cwd" => dir,
        "expiresAt" => System.system_time(:millisecond) + 60_000
      },
      headers
    )
  end

  defp collect_stream({:stream, pid, ref}) do
    monitor = Process.monitor(pid)
    send(pid, {ref, :start, self()})
    collect_stream(pid, ref, monitor, [])
  end

  defp collect_stream(pid, ref, monitor, chunks) do
    receive do
      {^ref, :chunk, bytes} ->
        send(pid, {ref, :ack})
        collect_stream(pid, ref, monitor, [bytes | chunks])

      {^ref, :done} ->
        Process.demonitor(monitor, [:flush])
        chunks = Enum.reverse(chunks)
        {:ok, IO.iodata_to_binary(chunks), chunks}

      {^ref, :error, reason} ->
        Process.demonitor(monitor, [:flush])
        {:error, reason, Enum.reverse(chunks)}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        flunk("GitHub producer exited: #{inspect(reason)}")
    after
      5_000 ->
        details = Process.info(pid, [:messages, :current_stacktrace])
        flunk("GitHub stream stalled: #{inspect(details, pretty: true)}")
    end
  end

  test "a successful upstream body is forwarded in bounded chunks", %{dir: dir} do
    bytes = :crypto.strong_rand_bytes(3 * HalC2.Attachments.chunk_bytes() + 19)
    Application.put_env(:hal_c2, :github_media_max_bytes, byte_size(bytes))

    start_upstream(fn conn ->
      conn |> put_resp_content_type("image/png", nil) |> send_resp(200, bytes)
    end)

    assert {:ok, 200, headers, stream} = serve(dir, "/media.png")
    assert {"content-type", "image/png"} in headers
    assert {"content-length", Integer.to_string(byte_size(bytes))} in headers
    assert {:ok, ^bytes, chunks} = collect_stream(stream)
    assert length(chunks) > 1
    assert Enum.all?(chunks, &(byte_size(&1) <= HalC2.Attachments.chunk_bytes()))
  end

  test "a declared oversized upstream body is refused before it is served", %{dir: dir} do
    Application.put_env(:hal_c2, :github_media_max_bytes, 16)

    start_raw_upstream(
      "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 17\r\nConnection: close\r\n\r\nx"
    )

    assert {:ok, 413, _headers, "GitHub media is too large."} = serve(dir, "/large.png")
  end

  test "an upstream body cut short declares its length and ends in an error", %{dir: dir} do
    start_raw_upstream(
      "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 10\r\nConnection: close\r\n\r\n1234"
    )

    assert {:ok, 200, headers, stream} = serve(dir, "/short.png")
    assert {"content-length", "10"} in headers
    assert {:error, :upstream, chunks} = collect_stream(stream)
    assert chunks |> IO.iodata_to_binary() |> byte_size() < 10
  end

  test "an upstream body that grows past the cap is cut off", %{dir: dir} do
    Application.put_env(:hal_c2, :github_media_max_bytes, 16)

    start_upstream(fn conn ->
      conn = conn |> put_resp_content_type("image/png", nil) |> send_chunked(200)
      {:ok, conn} = chunk(conn, "12345678")
      {:ok, conn} = chunk(conn, "12345678")
      {:ok, conn} = chunk(conn, "12345678")
      conn
    end)

    case serve(dir, "/chunked.png") do
      {:ok, 413, _headers, "GitHub media is too large."} ->
        :ok

      {:ok, 200, _headers, stream} ->
        assert {:error, :too_large, chunks} = collect_stream(stream)
        assert chunks |> IO.iodata_to_binary() |> byte_size() <= 16
        assert Enum.all?(chunks, &(byte_size(&1) <= HalC2.Attachments.chunk_bytes()))
    end
  end

  test "range, if-range and validators survive the upstream hop", %{dir: dir} do
    start_upstream(fn conn ->
      conn
      |> put_resp_content_type("video/mp4", nil)
      |> put_resp_header("content-range", "bytes 2-3/10")
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("etag", ~s("v1"))
      |> put_resp_header("last-modified", "Wed, 21 Oct 2015 07:28:00 GMT")
      |> send_resp(206, "23")
    end)

    assert {:ok, 206, headers, stream} =
             serve(dir, "/range.mp4", %{"range" => "bytes=2-3", "if-range" => ~s("v1")})

    assert_received {:upstream_request, "/range.mp4", request_headers}
    assert {"range", "bytes=2-3"} in request_headers
    assert {"if-range", ~s("v1")} in request_headers
    assert {:ok, "23", _chunks} = collect_stream(stream)
    assert {"content-range", "bytes 2-3/10"} in headers
    assert {"accept-ranges", "bytes"} in headers
    assert {"etag", ~s("v1")} in headers
    assert {"last-modified", "Wed, 21 Oct 2015 07:28:00 GMT"} in headers
  end

  test "a non-media response is refused without streaming its body", %{dir: dir} do
    start_upstream(fn conn ->
      conn |> put_resp_content_type("text/html", nil) |> send_resp(200, "<html></html>")
    end)

    assert {:ok, 415, _headers, ""} = serve(dir, "/page")
  end

  # Each address is asked for by the redirect of the one before it.
  # Upstream #35466: a repository's file kept in Git LFS is answered with its pointer.
  test "a file kept in Git LFS is read from the LFS address", %{dir: dir} do
    start_upstream(fn
      %{request_path: "/media/acme/widgets/HEAD/notes.png"} = conn ->
        send_resp(conn, 404, "Not Found")

      %{request_path: "/media/acme/widgets/HEAD/logo.png"} = conn ->
        conn |> put_resp_content_type("image/png", nil) |> send_resp(200, "the image")

      %{request_path: "/acme/widgets/HEAD/" <> name} = conn ->
        status = if get_req_header(conn, "range") == [], do: 200, else: 416

        if name == "gone.png",
          do: send_resp(conn, 404, "Not Found"),
          else:
            conn
            |> put_resp_content_type("text/plain")
            |> send_resp(status, "version https://git-lfs.github.com/spec/v1\n")
    end)

    raw = &"https://raw.githubusercontent.com/acme/widgets/HEAD/#{&1}"

    for headers <- [%{}, %{"range" => "bytes=1000-"}] do
      assert {:ok, 200, answered, stream} = serve(dir, raw.("logo.png?token=1"), headers)
      assert {"content-type", "image/png"} in answered
      assert {:ok, "the image", _} = collect_stream(stream)
      assert_received {:upstream_request, "/acme/widgets/HEAD/logo.png", _}
      assert_received {:upstream_request, "/media/acme/widgets/HEAD/logo.png", sent}
      assert {"authorization", "Bearer test-token"} in sent
    end

    # Text under an image's name is still no image, and what is missing is asked for once.
    assert {:ok, 404, _, ""} = serve(dir, raw.("notes.png"))
    assert {:ok, 404, _, ""} = serve(dir, raw.("gone.png"))
    refute_received {:upstream_request, "/media/acme/widgets/HEAD/gone.png", _}
  end

  test "the sign-in goes to GitHub's own addresses over https on its port alone", %{dir: dir} do
    for {address, signed_in?} <- [
          {"https://github.com/there", true},
          {"https://raw.githubusercontent.com/there", true},
          {"https://media.githubusercontent.com/there", true},
          {"https://github.com:8443/there", false},
          {"https://raw.githubusercontent.com:444/there", false},
          {"https://www.github.com/there", false},
          {"https://gist.github.com/there", false},
          {"https://github.com.evil.example/there", false},
          {"https://objects.githubusercontent.com/there", false},
          {"https://GitHub.com:443/there", true}
        ] do
      upstream =
        start_upstream(fn
          %{request_path: "/there"} = conn ->
            conn |> put_resp_content_type("image/png", nil) |> send_resp(200, "png")

          conn ->
            conn |> put_resp_header("location", address) |> send_resp(302, "")
        end)

      assert {:ok, 200, _headers, _stream} = serve(dir, "/here")
      assert_received {:upstream_request, "/here", first}
      assert {"authorization", "Bearer test-token"} in first
      assert_received {:upstream_request, "/there", headers}
      assert {address, List.keymember?(headers, "authorization", 0)} == {address, signed_in?}
      GenServer.stop(upstream)
    end
  end

  test "a redirect to plain http is not followed", %{dir: dir} do
    start_upstream(fn conn ->
      conn |> put_resp_header("location", "http://github.com/there") |> send_resp(302, "")
    end)

    assert {:ok, 502, _headers, ""} = serve(dir, "/here")
    refute_received {:upstream_request, "/there", _headers}
  end

  test "the redirect limit still fails as a bad gateway", %{dir: dir} do
    start_upstream(fn conn ->
      number = conn.request_path |> Path.basename() |> String.to_integer()

      conn
      |> put_resp_header("location", "https://github.com/redirect/#{number + 1}")
      |> send_resp(302, "")
    end)

    assert {:ok, 502, _headers, ""} = serve(dir, "/redirect/0")

    for number <- 0..3 do
      path = "/redirect/#{number}"
      assert_received {:upstream_request, ^path, _headers}
    end
  end
end

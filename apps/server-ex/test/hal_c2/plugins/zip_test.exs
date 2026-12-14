defmodule HalC2.Plugins.ZipTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Zip
  alias HalC2.Test.PluginZips

  @moduletag :tmp_dir

  @manifest JSON.encode!(%{
              "id" => "demo",
              "name" => "Demo",
              "version" => "1.0.0",
              "apiVersion" => 1,
              "description" => "A package in a zip."
            })

  defp files, do: %{"demo/plugin.json" => @manifest, "demo/ui/Main.qml" => "Item {}\n"}

  defp unpack(zip, dir), do: Zip.unpack(zip, Path.join(dir, "into"))

  # Whatever `unpack/2` refused, it wrote nothing outside `into`.
  defp only_into(dir), do: File.ls!(dir) -- ["into"]

  test "a zip of one package unpacks to its folder", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "__MACOSX/demo/._plugin.json", "junk"))
    assert {:ok, package} = unpack(zip, dir)
    assert package == Path.join([dir, "into", "demo"])
    assert File.read!(Path.join(package, "ui/Main.qml")) == "Item {}\n"
    refute File.exists?(Path.join([dir, "into", "__MACOSX"]))
  end

  test "an entry that climbs out of the folder is refused before anything is written",
       %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo/../../escaped.txt", "out"))

    assert {:error, "demo/../../escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)

    refute File.exists?(Path.join(dir, "into"))
    assert only_into(dir) == []
  end

  test "an absolute entry is refused", %{tmp_dir: dir} do
    # `:zip.create/3` strips a leading slash, so the name is set in the zip's bytes.
    zip =
      files()
      |> Map.put("Xhal-c2-zip-test-escaped.txt", "out")
      |> PluginZips.zip()
      |> :binary.replace("Xhal-c2-zip-test-escaped.txt", "/hal-c2-zip-test-escaped.txt", [:global])

    assert {:error, "/hal-c2-zip-test-escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)

    refute File.exists?("/hal-c2-zip-test-escaped.txt")
    refute File.exists?(Path.join(dir, "into"))
  end

  test "an entry whose local header names another file than the zip lists is refused",
       %{tmp_dir: dir} do
    # `:zip.extract/2` writes the local header's name; the checks read the central
    # directory's. The local header comes first in the bytes, so only it is renamed.
    zip =
      files()
      |> Map.put("demo/esc_x.txt", "out")
      |> PluginZips.zip()
      |> :binary.replace("demo/esc_x.txt", "../escaped.txt")

    assert {:error, "demo/esc_x.txt is named ../escaped.txt inside the zip: " <> _} =
             unpack(zip, dir)

    refute File.exists?(Path.join(dir, "escaped.txt"))
    refute File.exists?(Path.join(dir, "into"))
    assert only_into(dir) == []
  end

  test "a zip that inflates past the cap is refused, whatever sizes it declares",
       %{tmp_dir: dir} do
    zip =
      files()
      |> Map.put("demo/big.txt", :binary.copy("0", 64 * 1024))
      |> PluginZips.zip()
      |> PluginZips.declare_size("demo/big.txt", 10)

    into = Path.join(dir, "into")

    assert {:error, "The zip unpacks to more than 4096 bytes."} =
             Zip.unpack(zip, into, max_unpacked_bytes: 4096)

    refute File.exists?(into)

    # Under the cap, a declared size that is not what it inflates to is refused too.
    assert {:error, "The zip could not be unpacked."} = Zip.unpack(zip, into)
    refute File.exists?(into)
  end

  test "a Windows path is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo\\..\\..\\escaped.txt", "out"))

    assert {:error, "demo\\..\\..\\escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)
  end

  test "a symbolic link is refused, wherever it points", %{tmp_dir: dir} do
    for target <- ["../../../etc/passwd", "ui/Main.qml"] do
      zip = PluginZips.zip(files(), %{"demo/link.txt" => target})

      assert {:error, "demo/link.txt is a link. A plugin zip holds files only."} =
               unpack(zip, dir)

      refute File.exists?(Path.join(dir, "into"))
    end
  end

  test "a file beside the folder is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "README.md", "hi"))
    assert {:error, "README.md lies outside the package's folder."} = unpack(zip, dir)
  end

  test "two packages in one zip are refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "other/plugin.json", @manifest))
    assert {:error, "The zip holds demo, other: one package per zip."} = unpack(zip, dir)
  end

  test "a folder without plugin.json is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.delete(files(), "demo/plugin.json"))
    assert {:error, "demo has no plugin.json."} = unpack(zip, dir)
  end

  test "a plugin.json that does not parse or names another id is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo/plugin.json", "{\"id\": "))
    assert {:error, message} = unpack(zip, dir)
    assert message =~ "plugin.json"

    File.rm_rf!(Path.join(dir, "into"))

    zip =
      PluginZips.zip(
        Map.put(files(), "demo/plugin.json", String.replace(@manifest, "demo", "other"))
      )

    assert {:error, message} = unpack(zip, dir)
    assert message =~ "other"
  end

  test "what is not a zip, or an empty one, is refused", %{tmp_dir: dir} do
    assert {:error, "The file is not a zip."} = unpack("not a zip", dir)
    assert {:error, "The zip is empty."} = unpack(PluginZips.zip(%{}), dir)
  end

  test "a download is over https, or plain http to this machine only" do
    assert {:error, "A plugin is downloaded over https."} =
             Zip.download("http://192.0.2.10/demo.zip")

    assert {:error, "A plugin is downloaded over https."} = Zip.download("file:///etc/passwd")
  end

  describe "download" do
    setup do
      port =
        serve(%{
          "/demo.zip" => {200, [{"content-length", "8"}], "zipbytes"},
          "/moved" => {302, [{"location", "/demo.zip"}], ""},
          "/away" => {302, [{"location", "http://192.0.2.10/demo.zip"}], ""},
          "/loop" => {302, [{"location", "/loop"}], ""},
          "/declared" => {:hang, [{"content-length", "100000"}], ""},
          "/endless" => {:endless, [{"transfer-encoding", "chunked"}], ""}
        })

      [url: "http://127.0.0.1:#{port}"]
    end

    test "follows a redirect to an address it may download from", %{url: url} do
      assert {:ok, "zipbytes"} = Zip.download(url <> "/moved")
    end

    test "refuses a redirect to an address it may not download from", %{url: url} do
      assert {:error,
              "#{url}/away redirects to http://192.0.2.10/demo.zip: " <>
                "a plugin is downloaded over https."} == Zip.download(url <> "/away")
    end

    test "stops following redirects after a few", %{url: url} do
      assert {:error, "#{url}/loop redirects too many times."} == Zip.download(url <> "/loop")
    end

    test "refuses a body that says it is too big before it arrives", %{url: url} do
      assert {:error, "#{url}/declared serves more than a plugin zip may be."} ==
               Zip.download(url <> "/declared", max_bytes: 1024)
    end

    # The server sends past the cap and never ends: only a download that counts what
    # arrives returns.
    test "stops a body once it passes the cap", %{url: url} do
      assert {:error, "#{url}/endless serves more than a plugin zip may be."} ==
               Zip.download(url <> "/endless", max_bytes: 1024)
    end
  end

  # Chunks a few at a time, as a body arrives over a network, until the client hangs up
  # (or `left` runs out, should it never).
  defp trickle(socket, 0), do: :gen_tcp.close(socket)

  defp trickle(socket, left) do
    with :ok <- :gen_tcp.send(socket, chunk(512)) do
      Process.sleep(5)
      trickle(socket, left - 1)
    end
  end

  defp chunk(size), do: Integer.to_string(size, 16) <> "\r\n" <> :binary.copy("x", size) <> "\r\n"

  # An http server on 127.0.0.1 answering `routes` (`%{path => {status, headers, body}}`).
  # A `:hang` status answers 200 and then never ends the response; `:endless` answers 200
  # and sends chunks until the client hangs up.
  defp serve(routes) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    acceptor = spawn_link(fn -> accept(listen, routes) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)
    on_exit(fn -> send(acceptor, :stop) end)
    port
  end

  defp accept(listen, routes) do
    case :gen_tcp.accept(listen, 100) do
      {:ok, socket} ->
        pid = spawn(fn -> answer(socket, routes, "") end)
        :gen_tcp.controlling_process(socket, pid)
        accept(listen, routes)

      {:error, :timeout} ->
        receive do
          :stop -> :gen_tcp.close(listen)
        after
          0 -> accept(listen, routes)
        end
    end
  end

  defp answer(socket, routes, buffered) do
    case :binary.split(buffered, "\r\n\r\n") do
      [head, rest] ->
        [_, path | _] = String.split(head, " ")
        {status, headers, body} = Map.fetch!(routes, path)
        code = if status in [:hang, :endless], do: 200, else: status
        reason = if code == 200, do: "OK", else: "Found"

        headers =
          if status in [:hang, :endless] or List.keymember?(headers, "content-length", 0),
            do: headers,
            else: [{"content-length", Integer.to_string(byte_size(body))} | headers]

        :gen_tcp.send(socket, [
          "HTTP/1.1 #{code} #{reason}\r\n",
          Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end),
          "\r\n",
          body
        ])

        # A hanging answer ends when the client hangs up.
        case status do
          :hang -> :gen_tcp.recv(socket, 0, 30_000) && :gen_tcp.close(socket)
          :endless -> trickle(socket, 4096)
          _ -> answer(socket, routes, rest)
        end

      [_] ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> answer(socket, routes, buffered <> data)
          {:error, _} -> :gen_tcp.close(socket)
        end
    end
  end
end

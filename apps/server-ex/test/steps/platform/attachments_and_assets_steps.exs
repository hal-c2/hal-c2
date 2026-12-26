defmodule HalC2.Steps.Platform.AttachmentsAndAssets do
  @moduledoc "Steps for features/mc/platform/attachments-and-assets.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @mb 1024 * 1024
  @png_magic <<137, 80, 78, 71, 13, 10, 26, 10>>
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)

  # --- helpers ---------------------------------------------------------------------

  defp png(size), do: @png_magic <> :crypto.strong_rand_bytes(size - byte_size(@png_magic))

  defp rpc(context, method, payload), do: World.call(context, method, payload, "paired")

  defp thread(context), do: World.thread_id(context, "main")
  defp root(context), do: World.project(context, "widgets").root

  # An upload URL for `size` bytes: `{attachment, relative_url}`.
  defp upload_url(context, type, name, mime, size, now \\ nil) do
    input = %{"type" => type, "name" => name, "mimeType" => mime, "sizeBytes" => size}

    {:ok, result} =
      if now,
        do: HalC2.Attachments.create_upload_url(input, now),
        else: elem(rpc(context, "attachments.createUploadUrl", input), 0)

    attachment = %{
      "type" => type,
      "id" => result["attachmentId"],
      "name" => name,
      "mimeType" => mime,
      "sizeBytes" => size
    }

    {attachment, result["relativeUrl"]}
  end

  # Uploads `bytes` and returns the attachment a message names.
  defp upload!(context, type, name, mime, bytes) do
    {attachment, url} = upload_url(context, type, name, mime, byte_size(bytes))
    assert {204, _, _} = Mc.request(context.mc, :post, url, body: bytes)
    attachment
  end

  defp send_message(context, attachments, id \\ "msg-#{System.unique_integer([:positive])}") do
    command = %{
      "type" => "message.dispatch",
      "threadId" => thread(context),
      "messageId" => id,
      "text" => "look at this",
      "attachments" => attachments,
      "dispatchMode" => %{"type" => "queue_after_active"}
    }

    {reply, context} = World.dispatch(context, command, "paired")
    context |> Map.put(:reply, reply) |> Map.put(:message_id, command["messageId"])
  end

  defp messages(thread_id),
    do:
      HalC2.StreamState.list(
        HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id)),
        "message"
      )

  defp message(context),
    do: Enum.find(messages(thread(context)), &(&1["id"] == context.message_id))

  defp create_url(context, resource) do
    {reply, context} = rpc(context, "assets.createUrl", %{"resource" => resource})
    Map.put(context, :asset, reply)
  end

  defp icon_url(context, app) do
    Mc.ensure(HalC2.Attachments.AppIcon)
    create_url(context, %{"_tag" => "native-app-icon", "app" => app})
  end

  defp asset_url!(context) do
    assert {:ok, %{"relativeUrl" => url}} = context.asset
    url
  end

  defp token(url),
    do: url |> String.replace_prefix("/api/assets/", "") |> String.split("/") |> hd()

  # Serves a signed URL as the router does: its token, under the name it carries.
  defp serve_url(url, headers \\ %{}) do
    {token, name} =
      case url |> String.replace_prefix("/api/assets/", "") |> String.split("/", parts: 2) do
        [token, name] -> {token, URI.decode(name)}
        [token] -> {token, nil}
      end

    HalC2.Attachments.serve(token, headers, name)
  end

  # A file on the host, outside the MC's directories, whose files are never served.
  defp host_dir(context) do
    dir = Mc.Host.path(context, "/tmp/host-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  defp host_file(context, name, bytes) do
    path = Path.join(host_dir(context), name)
    File.write!(path, bytes)
    path
  end

  defp claimed_image(context) do
    image = upload!(context, "image", "shot.png", "image/png", png(4096))
    context = send_message(context, [image])
    assert {:ok, _} = context.reply
    [claimed] = message(context)["attachments"]
    {claimed, context}
  end

  # A resource for each row of the feature's tables, as `{resource, bytes}`.
  defp resource(context, "a thread attachment") do
    {claimed, _context} = claimed_image(context)

    {%{
       "_tag" => "attachment",
       "attachmentId" => claimed["id"],
       "fileName" => "shot.png",
       "mimeType" => "image/png"
     }, File.read!(HalC2.Attachments.path(claimed))}
  end

  defp resource(context, "a file in the project") do
    File.write!(Path.join(root(context), "notes.md"), "# notes\n")

    {%{"_tag" => "workspace-file", "threadId" => thread(context), "path" => "notes.md"},
     "# notes\n"}
  end

  defp resource(context, "a file for a draft in the project") do
    File.write!(Path.join(root(context), "draft.md"), "# draft\n")

    {%{"_tag" => "draft-workspace-file", "cwd" => root(context), "path" => "draft.md"},
     "# draft\n"}
  end

  defp resource(context, "a media file an agent wrote on the host") do
    bytes = png(2048)

    {%{
       "_tag" => "media-file",
       "threadId" => thread(context),
       "path" => host_file(context, "chart.png", bytes)
     }, bytes}
  end

  defp resource(context, "an attachment that is gone"),
    do: {%{"_tag" => "attachment", "attachmentId" => "#{thread(context)}-gone"}, nil}

  defp resource(context, "a project file that is gone"),
    do: {%{"_tag" => "workspace-file", "threadId" => thread(context), "path" => "gone.md"}, nil}

  defp resource(context, "a media file that is gone"),
    do:
      {%{
         "_tag" => "media-file",
         "threadId" => thread(context),
         "path" => Path.join(host_dir(context), "gone.png")
       }, nil}

  defp resource(_context, "a project the MC does not know"),
    do: {%{"_tag" => "workspace-file", "threadId" => "th-unknown", "path" => "README.md"}, nil}

  defp resource(_context, "an asset kind this MC does not know"),
    do: {%{"_tag" => "hologram", "cwd" => "/"}, nil}

  # The file an earlier step put in the project, or the thread's attachment.
  defp resource(context, "it"), do: context.project_file

  defp resource(context, "the attachment") do
    claimed = context.claimed

    {%{"_tag" => "attachment", "attachmentId" => claimed["id"]},
     File.read!(HalC2.Attachments.path(claimed))}
  end

  defp fake_gh(context, rules) do
    home = context.mc.home
    World.put_app_env(:gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(home, "gh-rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(home, "gh.log"))
    :persistent_term.erase({HalC2.Attachments.GitHubMedia, :token})

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
      :persistent_term.erase({HalC2.Attachments.GitHubMedia, :token})
    end)

    File.write!(Path.join(home, "gh-rules.json"), JSON.encode!(rules))
  end

  # A stand-in for GitHub: serves `bytes` as a PNG to requests carrying `token`, 404
  # otherwise, and tells the test what each request carried.
  defmodule FakeGitHub do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{test: test, token: token, bytes: bytes}) do
      auth = get_req_header(conn, "authorization")
      send(test, {:github_request, conn.request_path, auth})

      if auth == ["Bearer " <> token],
        do: conn |> put_resp_content_type("image/png", nil) |> send_resp(200, bytes),
        else: send_resp(conn, 404, "Not Found")
    end
  end

  defp private_github_image(context, signed_in \\ true) do
    token = "gho_private#{System.unique_integer([:positive])}"
    fake_gh(context, if(signed_in, do: gh_signed_in(token), else: []))
    bytes = png(1024)
    github_origin(%{test: self(), token: token, bytes: bytes})

    context
    |> Map.put(:github, %{token: token, bytes: bytes})
    |> create_url(%{
      "_tag" => "github-media",
      "cwd" => root(context),
      "url" => "https://github.com/user-attachments/assets/0f3c1d2e-screenshot"
    })
  end

  defp gh_signed_in(token), do: [%{"args" => ["auth", "token"], "stdout" => token <> "\n"}]

  # Points the MC's GitHub media fetches at a local stand-in answering with `plug`.
  defp github_origin(opts, plug \\ FakeGitHub) do
    {:ok, pid} =
      Bandit.start_link(
        plug: {plug, opts},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :github_media_origin) end)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    Application.put_env(:hal_c2, :github_media_origin, "http://127.0.0.1:#{port}")
  end

  # A stand-in for GitHub's media hosts answering as `mode` says; it tells the test what
  # each request carried.
  defmodule FakeUpstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{test: test, mode: mode}) do
      send(test, {:upstream_request, conn.request_path, conn.req_headers})
      answer(conn, mode)
    end

    defp answer(conn, :not_found), do: send_resp(conn, 404, "Not Found")
    defp answer(conn, :server_error), do: send_resp(conn, 503, "Unavailable")

    defp answer(conn, :redirects) do
      n = conn.request_path |> String.split("/") |> List.last() |> Integer.parse()
      n = if match?({_, ""}, n), do: elem(n, 0), else: 0

      conn
      |> put_resp_header("location", "https://github.com/hop/#{n + 1}")
      |> send_resp(302, "")
    end

    defp answer(conn, :insecure_redirect),
      do: conn |> put_resp_header("location", "http://github.com/elsewhere") |> send_resp(302, "")

    # GitHub's answer for an asset: a signed address on a storage host, which then
    # serves the bytes.
    defp answer(%{request_path: "/signed/" <> _} = conn, :object_redirect),
      do: conn |> put_resp_content_type("image/png", nil) |> send_resp(200, "png bytes")

    defp answer(conn, :object_redirect) do
      conn
      |> put_resp_header("location", "https://objects.storage.example/signed/shot.png?sig=1")
      |> send_resp(302, "")
    end

    defp answer(conn, :svg) do
      conn
      |> put_resp_content_type("image/svg+xml", nil)
      |> send_resp(
        200,
        ~s{<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>}
      )
    end

    defp answer(conn, :html),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, "<html>sign in</html>")

    defp answer(conn, :octet_stream) do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> send_resp(200, "mp4 bytes")
    end

    defp answer(conn, {:video, bytes}) do
      case get_req_header(conn, "range") do
        ["bytes=100-199"] ->
          conn
          |> put_resp_content_type("video/mp4", nil)
          |> put_resp_header("content-range", "bytes 100-199/#{byte_size(bytes)}")
          |> put_resp_header("accept-ranges", "bytes")
          |> put_resp_header("etag", ~s("clip-v1"))
          |> put_resp_header("last-modified", "Wed, 21 Oct 2026 07:28:00 GMT")
          |> send_resp(206, binary_part(bytes, 100, 100))

        _ ->
          conn |> put_resp_content_type("video/mp4", nil) |> send_resp(200, bytes)
      end
    end
  end

  # An asset URL's signed claims, read without checking the signature.
  defp claims(url) do
    [payload | _] = url |> String.replace_prefix("/api/assets/", "") |> String.split(".")
    payload |> Base.url_decode64!(padding: false) |> JSON.decode!()
  end

  defp attachment_dir_count(context), do: length(thread_files(context))

  # The files the thread holds.
  defp thread_files(context),
    do:
      HalC2.Attachments.dir()
      |> Path.join(HalC2.Attachments.thread_segment(thread(context)) <> "-*")
      |> Path.wildcard()

  # --- a page and the files beside it ------------------------------------------------

  @page_types %{
    ".html" => "text/html",
    ".css" => "text/css",
    ".js" => "text/javascript",
    ".woff2" => "font/woff2",
    ".svg" => "image/svg+xml"
  }

  # "report.html" in the project with the files it is made of, by name.
  defp write_page(context) do
    files = %{
      "report.html" => ~s(<link rel="stylesheet" href="report.css"><h1>Report</h1>),
      "report.css" => "h1 { color: teal }",
      "sub/chart.js" => "draw()",
      "sub/body.woff2" => "font",
      "logo.svg" => "<svg xmlns=\"http://www.w3.org/2000/svg\"/>",
      "sub/more.html" => "<h1>More</h1>"
    }

    for {name, bytes} <- files do
      full = Path.join(root(context), name)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, bytes)
    end

    Map.put(context, :page_files, files)
  end

  defp read_beside(context, name),
    do: Mc.request(context.mc, :get, "/api/assets/#{token(asset_url!(context))}/#{name}")

  # A page and an SVG stay sandboxed under a page's URL, as they are under their own.
  defp assert_page_file(response, context, file) do
    expected = Map.fetch!(context.page_files, file)
    assert {200, headers, ^expected} = response
    type = Map.fetch!(@page_types, Path.extname(file))
    assert {"content-type", served} = List.keyfind(headers, "content-type", 0)
    assert String.starts_with?(served, type)
    assert {"x-content-type-options", "nosniff"} in headers

    if Path.extname(file) in [".html", ".svg"] do
      assert {_, policy} = List.keyfind(headers, "content-security-policy", 0)
      assert policy =~ ~r/default-src 'none'.*sandbox$/
    end
  end

  # --- images whose header says their size -------------------------------------------

  # The start of an image of `width` by `height`, as its format writes it.
  defp image("PNG", width, height),
    do: @png_magic <> <<13::32, "IHDR", width::32, height::32, 8, 6, 0, 0, 0, 0::32>>

  defp image("GIF", width, height),
    do: <<"GIF89a", width::little-16, height::little-16, 0, 0, 0, 0x3B>>

  defp image("WebP", width, height),
    do:
      <<"RIFF", 22::little-32, "WEBP", "VP8X", 10::little-32, 0::32, width - 1::little-24,
        height - 1::little-24>>

  defp image("JPEG whose metadata is large", width, height) do
    # A photo's thumbnail and colour profile: three segments of the most one can hold.
    segment = <<0xFF, 0xE2, 65_535::16, 0::size(65_533)-unit(8)>>
    jpeg(String.duplicate(segment, 3), width, height)
  end

  defp jpeg(metadata, width, height),
    do:
      <<0xFF, 0xD8, metadata::binary, 0xFF, 0xC0, 17::16, 8, height::16, width::16, 3,
        0::size(9)-unit(8), 0xFF, 0xD9>>

  # Exif metadata that only says how the photo is turned.
  defp exif(orientation) do
    tiff = <<"MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, orientation::16, 0::16, 0::32>>
    <<0xFF, 0xE1, byte_size(tiff) + 8::16, "Exif", 0, 0, tiff::binary>>
  end

  defp project_image(context, name, bytes, size \\ nil) do
    File.write!(Path.join(root(context), name), bytes)

    Map.merge(context, %{
      project_file:
        {%{"_tag" => "workspace-file", "threadId" => thread(context), "path" => name}, bytes},
      image_size: size
    })
  end

  defp assert_dimensions(context, width, height) do
    assert {:ok, %{"imageDimensions" => %{"width" => ^width, "height" => ^height}}} =
             context.asset

    context
  end

  # --- macOS stand-in: the commands the MC runs to find an application's icon -------

  @fake_mac Path.expand("../../support/fake_mac.sh", __DIR__)

  defp mac(context) do
    if context[:mac], do: context, else: Map.put(context, :mac, build_mac(context))
  end

  defp build_mac(context) do
    tools = Mc.tmp_dir(context.mc, "mac-tools")
    File.mkdir_p!(Path.join(tools, "used"))
    File.write!(Path.join(tools, "mdfind.out"), "")
    File.write!(Path.join(tools, "calls.log"), "")
    System.put_env("FAKE_MAC_DIR", tools)
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_MAC_DIR") end)

    bin = Path.join(tools, "bin")
    File.mkdir_p!(bin)
    for tool <- ~w(mdfind mdls plutil sips), do: File.ln_s!(@fake_mac, Path.join(bin, tool))
    World.put_app_env(:host_os, :darwin)
    World.put_app_env(:mac_tools_dir, bin)

    %{dir: tools, apps: Mc.tmp_dir(context.mc, "Applications")}
  end

  # An application bundle: `icon` is the file named by `plist`'s icon key, if any.
  defp mac_app(context, name, plist, resources) do
    bundle = Path.join(context.mac.apps, name)
    File.mkdir_p!(Path.join([bundle, "Contents", "Resources"]))
    File.write!(Path.join([bundle, "Contents", "Info.plist"]), plist)

    for {file, bytes} <- resources,
        do: File.write!(Path.join([bundle, "Contents", "Resources", file]), bytes)

    bundle
  end

  defp mac_calls(context),
    do:
      context.mac.dir |> Path.join("calls.log") |> File.read!() |> String.split("\n", trim: true)

  defp set_spotlight(context, bundles, used) do
    File.write!(Path.join(context.mac.dir, "mdfind.out"), Enum.join(bundles, "\n") <> "\n")

    for {bundle, date} <- Enum.zip(bundles, used),
        do: File.write!(Path.join([context.mac.dir, "used", Path.basename(bundle)]), date)
  end

  defp desktop_entry(dir, file, name, icon) do
    File.mkdir_p!(Path.join(dir, "applications"))

    File.write!(
      Path.join([dir, "applications", file]),
      "[Desktop Entry]\nType=Application\nName=#{name}\nExec=#{String.downcase(name)}\nIcon=#{icon}\n"
    )
  end

  defp xdg_data(context) do
    dir = Mc.tmp_dir(context.mc, "xdg")

    for var <- ["XDG_DATA_HOME", "XDG_DATA_DIRS"] do
      previous = System.get_env(var)
      System.put_env(var, dir)

      ExUnit.Callbacks.on_exit(fn ->
        if previous, do: System.put_env(var, previous), else: System.delete_env(var)
      end)
    end

    dir
  end

  defp read(context, url, headers \\ []),
    do: Map.put(context, :response, Mc.request(context.mc, :get, url, headers: headers))

  defp read_chunks(context, url) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", context.mc.port, mode: :passive)
    {:ok, conn, request} = Mint.HTTP.request(conn, "GET", url, [], nil)
    result = mint_response(conn, request, %{status: nil, headers: [], chunks: []})
    {:ok, _conn} = Mint.HTTP.close(conn)
    chunks = Enum.reverse(result.chunks)

    Map.put(context, :response, {result.status, result.headers, IO.iodata_to_binary(chunks)})
  end

  defp stream_pieces(pid, ref, pieces) do
    receive do
      {^ref, :chunk, bytes} ->
        send(pid, {ref, :ack})
        stream_pieces(pid, ref, [bytes | pieces])

      {^ref, :done} ->
        Enum.reverse(pieces)
    after
      5_000 -> flunk("the asset stream stalled")
    end
  end

  defp mint_response(conn, request, result) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {result, done} =
      Enum.reduce(responses, {result, false}, fn
        {:status, ^request, status}, {result, _} ->
          {%{result | status: status}, false}

        {:headers, ^request, headers}, {result, _} ->
          {%{result | headers: headers}, false}

        {:data, ^request, bytes}, {result, _} ->
          {%{result | chunks: [bytes | result.chunks]}, false}

        {:done, ^request}, {result, _} ->
          {result, true}
      end)

    if done, do: result, else: mint_response(conn, request, result)
  end

  step "the client reads the video without a range", context do
    read_chunks(context, asset_url!(context))
  end

  # Over the wire the body is length-delimited, so how it splits into reads is TCP's
  # business; the bound is on what the MC reads and holds per piece.
  step "the MC serves the whole video in bounded pieces", context do
    assert {200, headers, body} = context.response
    assert body == context.bytes
    assert {"content-length", Integer.to_string(byte_size(body))} in headers

    assert {:ok, 200, _headers, {:stream, pid, ref}} =
             serve_url(asset_url!(context))

    send(pid, {ref, :start, self()})
    pieces = stream_pieces(pid, ref, [])
    assert IO.iodata_to_binary(pieces) == context.bytes
    assert length(pieces) > 1
    assert Enum.all?(pieces, &(byte_size(&1) <= HalC2.Attachments.chunk_bytes()))
    context
  end

  # --- background ------------------------------------------------------------------

  step "a running MC with a project and a thread", context do
    context |> World.create_project("widgets") |> World.create_thread("main", "widgets")
  end

  # --- uploads ---------------------------------------------------------------------

  step "sends the image's bytes to that URL", context do
    Map.put(
      context,
      :response,
      Mc.request(context.mc, :post, context.upload_url, body: png(2 * @mb))
    )
  end

  step "the MC accepts the upload", context do
    assert {204, _, _} = context.response
    path = HalC2.Attachments.path(context.attachment)
    assert File.stat!(path).size == 2 * @mb
    context
  end

  step "an upload URL issued eleven minutes ago", context do
    now = System.system_time(:millisecond) - 11 * 60_000
    {attachment, url} = upload_url(context, "image", "shot.png", "image/png", 1024, now)
    Map.merge(context, %{attachment: attachment, upload_url: url})
  end

  step "the client sends bytes to it", context do
    Map.put(
      context,
      :response,
      Mc.request(context.mc, :post, context.upload_url, body: png(1024))
    )
  end

  step "the MC refuses the link as invalid or expired", context do
    assert {403, _, "The link is invalid or expired."} = context.response
    refute HalC2.Attachments.path(context.attachment)
    context
  end

  step ~r/^the client asks for an upload URL for (?:an|a) (?<size>\d+) MB (?<kind>image|document)$/,
       %{args: [size, kind]} = context do
    {type, name, mime} =
      if kind == "image",
        do: {"image", "shot.png", "image/png"},
        else: {"file", "report.pdf", "application/pdf"}

    input = %{
      "type" => type,
      "name" => name,
      "mimeType" => mime,
      "sizeBytes" => String.to_integer(size) * @mb
    }

    {reply, context} = rpc(context, "attachments.createUploadUrl", input)

    case reply do
      {:ok, %{"attachmentId" => id, "relativeUrl" => url}} ->
        Map.merge(context, %{reply: reply, attachment: Map.put(input, "id", id), upload_url: url})

      _ ->
        Map.put(context, :reply, reply)
    end
  end

  step ~r/^the MC refuses saying attachments may be at most (?<limit>\d+ MB)$/,
       %{args: [limit]} = context do
    assert {:error, message, _} = context.reply
    assert message == "Attachments may be at most #{limit}."
    context
  end

  step "the client sends more than 50 MB to an upload URL", context do
    {_attachment, url} =
      upload_url(context, "file", "big.bin", "application/octet-stream", 50 * @mb)

    body = :binary.copy(<<0>>, 50 * @mb + 1)
    Map.put(context, :response, Mc.request(context.mc, :post, url, body: body))
  end

  step "the MC answers that the upload is too large", context do
    assert {413, _, "The upload is too large."} = context.response
    context
  end

  step "an upload URL for a 2 MB file", context do
    {attachment, url} = upload_url(context, "file", "notes.txt", "text/plain", 2 * @mb)
    Map.merge(context, %{attachment: attachment, upload_url: url})
  end

  step "the client sends 1 MB to it", context do
    Map.put(
      context,
      :response,
      Mc.request(context.mc, :post, context.upload_url, body: :binary.copy("a", @mb))
    )
  end

  step "the MC answers that the body is the wrong size", context do
    assert {400, _, "The body is the wrong size."} = context.response
    refute HalC2.Attachments.path(context.attachment)
    context
  end

  step "the client sends bytes to an asset URL as if it were an upload URL", context do
    path = host_file(context, "chart.png", png(512))

    context =
      create_url(context, %{"_tag" => "media-file", "threadId" => thread(context), "path" => path})

    upload = "/api/attachments/upload/" <> token(asset_url!(context))
    Map.put(context, :response, Mc.request(context.mc, :post, upload, body: png(512)))
  end

  step "the MC refuses it as not an upload URL", context do
    assert {403, _, "Not an upload URL."} = context.response
    context
  end

  # --- claims ----------------------------------------------------------------------

  step "the client uploaded an image", context do
    Map.put(context, :attachment, upload!(context, "image", "shot.png", "image/png", png(4096)))
  end

  step "the client sends a message naming that upload", context do
    send_message(context, [context.attachment])
  end

  step "the image belongs to the thread", context do
    assert {:ok, _} = context.reply

    assert [%{"id" => id, "name" => "shot.png", "type" => "image"}] =
             message(context)["attachments"]

    refute String.starts_with?(id, "pending-")
    assert String.starts_with?(id, HalC2.Attachments.thread_segment(thread(context)) <> "-")
    context
  end

  step "the provider can read it", context do
    [claimed] = message(context)["attachments"]
    path = HalC2.Attachments.path(claimed)
    assert File.read!(path) == File.read!(HalC2.Attachments.path(context.attachment))

    assert HalC2.Attachments.prompt_text("look", [%{type: "image", name: "shot.png", path: path}]) =~
             path

    context
  end

  step "the thread has a message with an attached image and an attached text file", context do
    image = upload!(context, "image", "shot.png", "image/png", png(4096))
    text = upload!(context, "file", "notes.txt", "text/plain", "remember the milk\n")
    context = send_message(context, [image, text])
    assert {:ok, _} = context.reply
    context
  end

  step "the MC starts and the thread's history loads with both attachments", context do
    assert [image, text] = message(context)["attachments"]
    assert %{"type" => "image", "name" => "shot.png"} = image
    assert %{"type" => "file", "name" => "notes.txt"} = text
    assert File.read!(HalC2.Attachments.path(text)) == "remember the milk\n"
    assert File.regular?(HalC2.Attachments.path(image))
    context
  end

  step "the client sends a message naming an upload it never sent", context do
    ghost = %{
      "type" => "image",
      "id" => "pending-00000000-0000-4000-8000-000000000000",
      "name" => "ghost.png",
      "mimeType" => "image/png",
      "sizeBytes" => 10
    }

    send_message(context, [ghost])
  end

  step "the message fails saying the attachment was not uploaded", context do
    assert {:error, "Attachment 'ghost.png' was not uploaded.", _} = context.reply
    refute message(context)
    context
  end

  step "it sends a message naming that upload with another size", context do
    send_message(context, [%{context.attachment | "sizeBytes" => 99}])
  end

  step "the message fails saying the attachment does not match its upload", context do
    assert {:error, "Attachment 'shot.png' does not match its upload.", _} = context.reply
    refute message(context)
    context
  end

  step "an upload no message claimed for 25 hours", context do
    attachment = upload!(context, "image", "old.png", "image/png", png(256))
    path = HalC2.Attachments.path(attachment)
    File.touch!(path, System.os_time(:second) - 25 * 60 * 60)
    # The sweep runs at most every 15 minutes; this scenario starts a fresh window.
    :persistent_term.erase({HalC2.Attachments, :swept})
    Map.merge(context, %{attachment: attachment, old_path: path})
  end

  step "the MC has removed it", context do
    # Asking for an upload URL is what runs the sweep.
    fresh = upload!(context, "image", "new.png", "image/png", png(256))
    refute File.exists?(context.old_path)
    assert HalC2.Attachments.path(fresh)
    context
  end

  step "it deletes that upload", context do
    {reply, context} =
      rpc(context, "attachments.delete", %{"attachmentId" => context.attachment["id"]})

    assert {:ok, _} = reply
    context
  end

  step "the upload is gone", context do
    refute HalC2.Attachments.path(context.attachment)
    context
  end

  step "the client sends a message with pasted images inline", context do
    bytes = png(300)

    input = %{
      "threadId" => thread(context),
      "attachments" => [
        %{
          "name" => "paste-1.png",
          "mimeType" => "image/png",
          "dataUrl" => "data:image/png;base64," <> Base.encode64(bytes)
        },
        %{
          "name" => "paste-2.png",
          "mimeType" => "image/png",
          "dataUrl" => "data:image/png;base64," <> Base.encode64(bytes)
        }
      ]
    }

    {reply, context} = rpc(context, "assets.persistChatAttachments", input)
    Map.merge(context, %{reply: reply, pasted: bytes})
  end

  step "the MC stores them as thread attachments", context do
    assert {:ok, %{"attachments" => [first, second]}} = context.reply

    for {stored, name} <- [{first, "paste-1.png"}, {second, "paste-2.png"}] do
      assert %{"type" => "image", "name" => ^name, "sizeBytes" => 300} = stored

      assert String.starts_with?(
               stored["id"],
               HalC2.Attachments.thread_segment(thread(context)) <> "-"
             )

      assert File.read!(HalC2.Attachments.path(stored)) == context.pasted
    end

    context
  end

  # --- asset URLs ------------------------------------------------------------------

  step ~r/^the client asks for an asset URL for (?!the GitHub media address|"https?:|it with no thread$)(?<resource>.+)$/,
       %{args: [name]} = context do
    {resource, bytes} = resource(context, name)
    context |> Map.merge(%{resource: resource, bytes: bytes}) |> create_url(resource)
  end

  step "the MC returns a URL that serves the file", context do
    context = read(context, asset_url!(context))
    assert {200, _, body} = context.response
    assert body == context.bytes
    context
  end

  step "the URL stops working after an hour", context do
    assert {:ok, %{"expiresAt" => expires}} = context.asset
    assert_in_delta expires, System.system_time(:millisecond) + 60 * 60_000, 60_000
    # The same file signed an hour and a minute ago no longer serves.
    issued = System.system_time(:millisecond) - 61 * 60_000

    {:ok, %{"relativeUrl" => old}} =
      HalC2.Attachments.create_url(%{"resource" => context.resource}, issued)

    assert {403, _, "The link is invalid or expired."} = Mc.request(context.mc, :get, old)
    context
  end

  step "the client reads a signed asset URL", context do
    {resource, _bytes} = resource(context, "a thread attachment")
    context |> create_url(resource) |> then(&read(&1, asset_url!(&1)))
  end

  step "the response may be cached privately for an hour", context do
    assert {200, headers, _} = context.response
    assert {"cache-control", "private, max-age=3600"} in headers
    context
  end

  step "it names the file for download", context do
    {200, headers, _} = context.response
    assert {"content-disposition", ~s(attachment; filename="shot.png")} in headers
    context
  end

  step "the client asks for a media URL for a text file", context do
    path = host_file(context, "notes.txt", "plain text")
    create_url(context, %{"_tag" => "media-file", "threadId" => thread(context), "path" => path})
  end

  step "the MC refuses saying only media files are served", context do
    assert {:error, "Only media files are served.",
            %{"_tag" => "AssetPreviewTypeValidationError"}} =
             context.asset

    context
  end

  step ~r/^the MC fails with (?<tag>Asset\w+Error)$/, %{args: [tag]} = context do
    assert {:error, _message, %{"_tag" => ^tag} = detail} = context.asset
    # The GitHub media error carries nothing: it must not repeat the address.
    assert Map.get(detail, "resource", context.resource) == context.resource
    context
  end

  step "a signed URL for a project file", context do
    {resource, _} = resource(context, "a file in the project")
    context |> Map.put(:resource, resource) |> create_url(resource)
  end

  step "the file is deleted", context do
    File.rm!(Path.join(root(context), "notes.md"))
    context
  end

  step "the client reads the URL", context do
    read(context, asset_url!(context))
  end

  step "the MC answers that the file is gone", context do
    assert {404, _, "The file is gone."} = context.response
    context
  end

  step "an asset URL issued by another member", context do
    {mc, peer} = Mc.cluster(context.mc)
    bytes = png(3 * HalC2.Attachments.chunk_bytes() + 117)
    # Beside the peer's home: the MC serves no file inside its own directories.
    dir = peer.home <> "-fs"
    path = Path.join(dir, "peer-chart.png")
    File.mkdir_p!(dir)
    File.write!(path, bytes)

    resource = %{"_tag" => "media-file", "threadId" => "th-peer", "path" => path}

    {:ok, %{"relativeUrl" => url}} =
      :erpc.call(peer.name, HalC2.Attachments, :create_url, [%{"resource" => resource}])

    Map.merge(context, %{mc: mc, peer: peer, peer_url: url, bytes: bytes})
  end

  step "the client reads it through the MC it is connected to", context do
    read(context, context.peer_url)
  end

  step "the MC forwards the request to the issuer", context do
    assert {200, _, body} = context.response
    assert body == context.bytes
    assert {:ok, context.peer.name} == HalC2.Attachments.issuer(token(context.peer_url))
    context
  end

  step "only the issuer checks the signature", context do
    # This MC's own key does not verify the peer's signature; the peer's does.
    token = token(context.peer_url)
    assert {:error, 403, _} = HalC2.Attachments.serve(token)

    # The URL answers only to the signed file's name, so the issuer is asked by it.
    assert {:ok, 200, _, _} =
             :erpc.call(context.peer.name, HalC2.Attachments, :serve, [
               token,
               %{},
               "peer-chart.png"
             ])

    context
  end

  step "the MC fails saying files are not served by this MC yet", context do
    assert {:error, message, %{"_tag" => "AssetWorkspaceResolutionError"}} = context.asset
    assert message == "#{context.resource["_tag"]} files are not served by this MC yet."
    context
  end

  # --- favicons --------------------------------------------------------------------

  step "a project with a favicon in its repository", context do
    icon = "<svg xmlns=\"http://www.w3.org/2000/svg\"><circle r=\"4\"/></svg>"
    File.mkdir_p!(Path.join(root(context), "public"))
    File.write!(Path.join([root(context), "public", "favicon.svg"]), icon)
    Map.put(context, :bytes, icon)
  end

  step "a project with no favicon", context do
    Map.put(context, :bytes, nil)
  end

  step "a client asks for the project's favicon", context do
    context = create_url(context, %{"_tag" => "project-favicon", "cwd" => root(context)})
    read(context, asset_url!(context))
  end

  step "the MC serves that icon", context do
    assert {200, headers, body} = context.response
    assert body == context.bytes
    assert {"content-type", "image/svg+xml"} in headers
    assert asset_url!(context) =~ ~r/\/v[0-9a-f]{64}-favicon\.svg$/
    context
  end

  step "the client shows the default project icon", context do
    # The URL names the fallback marker, which the client reads as "draw the default".
    assert String.ends_with?(asset_url!(context), "/project-favicon-missing")
    context
  end

  # --- native app icons ------------------------------------------------------------

  step "a work log entry that names an application on the host", context do
    dir = xdg_data(context)
    icon = png(700)
    icons = Path.join([dir, "icons", "hicolor", "64x64", "apps"])
    File.mkdir_p!(icons)
    File.write!(Path.join(icons, "sketchpad.png"), icon)
    desktop_entry(dir, "org.example.Sketchpad.desktop", "Sketchpad", "sketchpad")

    Map.merge(context, %{
      app: %{"_tag" => "display-name", "displayName" => "Sketchpad"},
      bytes: icon
    })
  end

  step "a work log entry naming an application the host does not have", context do
    xdg_data(context)
    Map.put(context, :app, %{"_tag" => "app-id", "appId" => "org.example.Nowhere"})
  end

  step ~r/^a client asks for (?:that application's|its) icon$/, context do
    context = icon_url(context, context.app)
    read(context, asset_url!(context))
  end

  step "the MC serves the icon", context do
    assert {200, headers, body} = context.response
    assert body == context.bytes
    assert {"content-type", "image/png"} in headers
    context
  end

  step "the entry keeps its text", context do
    # Only the icon is missing: the URL was issued, so the entry renders with its label.
    assert {:ok, %{"relativeUrl" => "/api/assets/" <> _}} = context.asset
    assert {404, _, _} = context.response
    context
  end

  # --- GitHub media ----------------------------------------------------------------

  step "a pull request comment with an image in a private repository", context do
    private_github_image(context)
  end

  step "a client asks for that image", context do
    read(context, asset_url!(context))
  end

  step "the MC fetches it with the host's GitHub credentials and serves it", context do
    token = context.github.token

    assert_received {:github_request, "/user-attachments/assets/0f3c1d2e-screenshot",
                     ["Bearer " <> ^token]}

    assert {200, headers, body} = context.response
    assert body == context.github.bytes
    assert {"content-type", "image/png"} in headers
    context
  end

  step "a client reads proxied GitHub media", context do
    context = private_github_image(context)
    read(context, asset_url!(context))
  end

  step "the response carries no GitHub token", context do
    assert {200, headers, body} = context.response
    assert body == context.github.bytes
    refute Enum.any?(headers, fn {_k, v} -> String.contains?(v, context.github.token) end)
    refute String.contains?(asset_url!(context), context.github.token)
    context
  end

  # --- file identity and ranges ----------------------------------------------------

  step "a signed URL for a media file on the host", context do
    path = host_file(context, "chart.png", png(900))

    context =
      create_url(context, %{"_tag" => "media-file", "threadId" => thread(context), "path" => path})

    Map.put(context, :media_path, path)
  end

  step "the file is replaced atomically by another file", context do
    replacement = context.media_path <> ".tmp"
    File.write!(replacement, png(900))
    File.rename!(replacement, context.media_path)
    context
  end

  step "the old URL no longer serves it", context do
    assert {404, _, "The file is gone."} = Mc.request(context.mc, :get, asset_url!(context))
    context
  end

  step "editing the same file in place keeps the URL working", context do
    context =
      create_url(context, %{
        "_tag" => "media-file",
        "threadId" => thread(context),
        "path" => context.media_path
      })

    edited = png(900)
    {:ok, file} = File.open(context.media_path, [:write, :read, :binary])
    :ok = :file.pwrite(file, 0, edited)
    :ok = File.close(file)
    assert {200, _, body} = Mc.request(context.mc, :get, asset_url!(context))
    assert body == edited
    context
  end

  step "a signed URL for a video on the host", context do
    bytes = :crypto.strong_rand_bytes(200_000)
    path = host_file(context, "demo.mp4", bytes)

    context =
      create_url(context, %{"_tag" => "media-file", "threadId" => thread(context), "path" => path})

    Map.put(context, :bytes, bytes)
  end

  step "a player seeks into the video", context do
    read(context, asset_url!(context), [{"range", "bytes=150000-150999"}])
  end

  step "the MC serves the requested range", context do
    assert {206, headers, body} = context.response
    assert body == binary_part(context.bytes, 150_000, 1000)
    assert {"content-range", "bytes 150000-150999/200000"} in headers
    assert {"content-type", "video/mp4"} in headers
    context
  end

  # --- claims that fail or are refused ----------------------------------------------

  step "the client uploaded two images", context do
    first = upload!(context, "image", "one.png", "image/png", png(2048))
    second = upload!(context, "image", "two.png", "image/png", png(2048))
    Map.put(context, :attachments, [first, second])
  end

  step "the client sends a message naming both and the second cannot be claimed", context do
    [first, second] = context.attachments
    send_message(context, [first, %{second | "sizeBytes" => 99}])
  end

  step "the message fails naming the second image", context do
    assert {:error, "Attachment 'two.png' does not match its upload.", _} = context.reply
    context
  end

  step "the first image does not belong to the thread", context do
    assert attachment_dir_count(context) == 0
    context
  end

  step "both uploads can still be sent again", context do
    context = send_message(context, context.attachments)
    assert {:ok, _} = context.reply
    assert [%{"name" => "one.png"}, %{"name" => "two.png"}] = message(context)["attachments"]
    context
  end

  # A steer aimed at a run that does not exist is a delivery no provider can make.
  step "the client sends a message naming that upload and the MC refuses the message", context do
    command = %{
      "type" => "message.dispatch",
      "threadId" => thread(context),
      "messageId" => "msg-#{System.unique_integer([:positive])}",
      "text" => "look at this",
      "attachments" => [context.attachment],
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => "run-that-is-not-active"}
    }

    {reply, context} = World.dispatch(context, command, "paired")
    assert {:error, _, _} = reply
    Map.put(context, :reply, reply)
  end

  step "the image does not belong to the thread", context do
    assert attachment_dir_count(context) == 0
    context
  end

  step "the upload can still be sent again", context do
    context = send_message(context, [context.attachment])
    assert {:ok, _} = context.reply
    context
  end

  # One more than a message may carry, each with an upload of its own.
  step "the client uploaded more images than the thread's provider accepts in one message",
       context do
    attachments =
      for n <- 1..101, do: upload!(context, "image", "#{n}.png", "image/png", png(16))

    Map.put(context, :attachments, attachments)
  end

  step "the client sends a message naming all of them", context do
    send_message(context, context.attachments)
  end

  step "the message fails before any upload is claimed into the thread", context do
    assert {:error, "You can attach up to 100 files per message or question response.", _} =
             context.reply

    refute message(context)
    assert attachment_dir_count(context) == 0
    # One image fewer goes, so the uploads are as they were.
    context = send_message(context, tl(context.attachments))
    assert {:ok, _} = context.reply
    assert length(message(context)["attachments"]) == 100
    context
  end

  # The store cannot write the message, so its sender is not told whether it was taken.
  step "the client sends a message naming that upload and the send fails without a clear refusal",
       context do
    World.put_app_env(:store_hook, {__MODULE__, :disk_full, [thread(context)]})
    context = send_message(context, [context.attachment])
    Application.delete_env(:hal_c2, :store_hook)
    assert {:error, _, _} = context.reply
    refute message(context)
    context
  end

  step "the image stays with the thread", context do
    assert [copy] = thread_files(context)
    assert File.read!(copy) == File.read!(HalC2.Attachments.path(context.attachment))
    Map.put(context, :first_copy, copy)
  end

  step "sending the same message again does not store the image a second time", context do
    context = send_message(context, [context.attachment], context.message_id)
    assert {:ok, _} = context.reply
    assert [claimed] = message(context)["attachments"]
    assert HalC2.Attachments.path(claimed) == context.first_copy
    assert thread_files(context) == [context.first_copy]
    context
  end

  def disk_full(id, :append_change, id), do: raise("the disk is full")
  def disk_full(_id, _stage, _stream_id), do: :ok

  step ~r/^the agent asked two questions and the provider accepts (?<limit>\d+) MiB of images per message$/,
       %{args: [limit]} = context do
    context = context |> World.fake_codex() |> World.socket_message("main", "ask two")

    state =
      World.await_state(context, "main", fn s ->
        Enum.any?(HalC2.StreamState.list(s, "runtime-request"), &(&1["status"] == "pending"))
      end)

    [request] = HalC2.StreamState.list(state, "runtime-request")

    [%{"questions" => [%{"id" => first}, %{"id" => second}]}] =
      state
      |> HalC2.StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] == "user_input_request"))

    # The provider's limit is the one a message has: images of that size together are
    # within it, and a byte more is not.
    image = &%{"type" => "image", "sizeBytes" => &1}
    limit = String.to_integer(limit) * @mb
    assert :ok = HalC2.Attachments.within_limits([image.(limit)])
    assert {:error, _} = HalC2.Attachments.within_limits([image.(limit), image.(1)])

    Map.merge(context, %{request: request["id"], questions: [first, second]})
  end

  step "the user answers both, attaching five 10 MiB images to each", context do
    bytes = png(10 * @mb)

    by_question =
      Map.new(context.questions, fn question ->
        {question, for(n <- 1..5, do: upload!(context, "image", "#{n}.png", "image/png", bytes))}
      end)

    {reply, context} =
      World.dispatch(
        context,
        %{
          "type" => "runtime-request.respond",
          "threadId" => thread(context),
          "requestId" => context.request,
          "answers" => Map.new(context.questions, &{&1, "Red"}),
          "attachmentsByQuestionId" => by_question
        },
        "paired"
      )

    Map.merge(context, %{reply: reply, attachments: by_question |> Map.values() |> Enum.concat()})
  end

  step ~r/^the answer is refused naming the (?<limit>\d+ MiB) the images may add up to$/,
       %{args: [limit]} = context do
    assert {:error, message, _} = context.reply
    assert message =~ "Images can total up to #{limit} per message or question response."

    # The question still waits for an answer.
    assert [%{"status" => "pending"}] =
             HalC2.StreamState.list(HalC2.Streams.state(thread(context)), "runtime-request")

    context
  end

  step "none of the images is claimed into the thread", context do
    assert thread_files(context) == []
    assert Enum.all?(context.attachments, &HalC2.Attachments.path/1)
    context
  end

  # --- removing an upload ------------------------------------------------------------

  step "an upload that is still pending and the same image already stored with a thread",
       context do
    {claimed, context} = claimed_image(context)
    attachment = upload!(context, "image", "shot.png", "image/png", png(4096))
    Map.merge(context, %{attachment: attachment, claimed: claimed})
  end

  step "a client deletes the pending upload twice and then deletes the thread's attachment id",
       context do
    ids = [context.attachment["id"], context.attachment["id"], context.claimed["id"]]

    {replies, context} =
      Enum.map_reduce(ids, context, fn id, context ->
        rpc(context, "attachments.delete", %{"attachmentId" => id})
      end)

    Map.put(context, :replies, replies)
  end

  step "the pending upload is gone and both requests succeeded", context do
    refute HalC2.Attachments.path(context.attachment)
    assert Enum.all?(context.replies, &match?({:ok, _}, &1))
    context
  end

  step "the thread's copy is still there", context do
    assert File.regular?(HalC2.Attachments.path(context.claimed))
    context
  end

  # --- pasted images that are not what they claim -----------------------------------

  step ~r/^the client sends a message with a pasted image (?<problem>whose .+)$/,
       %{args: [problem]} = context do
    good = png(300)

    bad =
      case problem do
        "whose data is not a base64 image" ->
          %{"mimeType" => "image/png", "dataUrl" => "text:" <> Base.encode64(good)}

        "whose data is a different image type than its declared type" ->
          %{
            "mimeType" => "image/png",
            "dataUrl" => "data:image/jpeg;base64," <> Base.encode64(good)
          }

        "whose data is not valid base64" ->
          %{"mimeType" => "image/png", "dataUrl" => "data:image/png;base64,@@not base64@@"}

        "whose decoded size differs from its declared size" ->
          %{
            "mimeType" => "image/png",
            "sizeBytes" => 301,
            "dataUrl" => "data:image/png;base64," <> Base.encode64(good)
          }
      end

    input = %{
      "threadId" => thread(context),
      "attachments" => [
        %{
          "name" => "good.png",
          "mimeType" => "image/png",
          "dataUrl" => "data:image/png;base64," <> Base.encode64(good)
        },
        Map.put(bad, "name", "bad.png")
      ]
    }

    {reply, context} = rpc(context, "assets.persistChatAttachments", input)
    Map.put(context, :reply, reply)
  end

  step "the message fails naming the image", context do
    assert {:error, "Image 'bad.png' could not be saved.", _} = context.reply
    context
  end

  step "the MC stores none of the message's pasted images", context do
    assert attachment_dir_count(context) == 0
    context
  end

  # --- names the MC cannot trust ------------------------------------------------------

  step "the client uploads a file named {string}", %{args: [name]} = context do
    attachment = upload!(context, "file", name, "application/octet-stream", "some bytes")
    Map.put(context, :attachment, attachment)
  end

  step "the MC stores the file without an extension it cannot trust", context do
    assert {:ok, _} = context.reply
    [claimed] = message(context)["attachments"]
    assert String.ends_with?(HalC2.Attachments.path(claimed), "-bin.bin")
    Map.put(context, :claimed, claimed)
  end

  step "the provider and the user can still open it", context do
    path = HalC2.Attachments.path(context.claimed)
    assert File.read!(path) == "some bytes"

    context =
      create_url(context, %{
        "_tag" => "attachment",
        "attachmentId" => context.claimed["id"],
        "fileName" => context.claimed["name"]
      })

    context = read(context, asset_url!(context))
    assert {200, _, "some bytes"} = context.response
    context
  end

  # --- ids that point elsewhere --------------------------------------------------------

  step "a client asks for the attachment {string}", %{args: [id]} = context do
    # A file where a traversing id would land, to be read if the id were trusted.
    File.write!(Path.expand("../../settings.json", HalC2.Attachments.dir()), "{}")
    create_url(context, %{"_tag" => "attachment", "attachmentId" => id})
  end

  step "the MC answers that no such attachment exists", context do
    assert {:error, _message, %{"_tag" => "AssetAttachmentNotFoundError"}} = context.asset
    context
  end

  step "nothing outside the attachment store is read", context do
    refute match?({:ok, _}, context.asset)
    context
  end

  # --- signed URLs that were altered ----------------------------------------------------

  step ~r/^the client reads the URL with (?<change>.+)$/, %{args: [change]} = context do
    url = asset_url!(context)
    [_, token, name] = Regex.run(~r{^/api/assets/([^/]+)/(.+)$}, url)
    [payload, signature] = String.split(token, ".", parts: 2)

    other = host_file(context, "other.png", png(300))

    context =
      create_url(context, %{
        "_tag" => "media-file",
        "threadId" => thread(context),
        "path" => other
      })

    [other_payload | _] =
      context.asset
      |> elem(1)
      |> Map.fetch!("relativeUrl")
      |> String.replace_prefix("/api/assets/", "")
      |> String.split(".")

    altered =
      case change do
        "extra characters after the signature" -> payload <> "." <> signature <> "AAAA"
        "the signature removed" -> payload
        "its payload swapped for another URL's" -> other_payload <> "." <> signature
      end

    read(context, "/api/assets/#{altered}/#{name}")
  end

  step "the MC does not serve the file", context do
    assert {status, _, _} = context.response
    assert status in [403, 404]
    context
  end

  # --- the signing key ------------------------------------------------------------------

  step "the client reads the URL within its hour", context do
    read(context, asset_url!(context))
  end

  step "the MC serves the file", context do
    assert {200, _, "# notes\n"} = context.response
    context
  end

  step "a URL signed by a different MC's key is still refused", context do
    [_, token, name] = Regex.run(~r{^/api/assets/([^/]+)/(.+)$}, asset_url!(context))
    [payload, _signature] = String.split(token, ".", parts: 2)

    forged =
      :crypto.mac(:hmac, :sha256, :crypto.strong_rand_bytes(32), payload)
      |> Base.url_encode64(padding: false)

    assert {403, _, _} = Mc.request(context.mc, :get, "/api/assets/#{payload}.#{forged}/#{name}")
    context
  end

  # --- favicons ---------------------------------------------------------------------------

  defp favicon_file(context, svg) do
    File.mkdir_p!(Path.join(root(context), "public"))
    File.write!(Path.join([root(context), "public", "favicon.svg"]), svg)
  end

  # URLs are issued at a fixed moment, so a half-hour boundary cannot fall between asks.
  defp favicon_url(context, now) do
    {:ok, result} =
      HalC2.Attachments.create_url(
        %{"resource" => %{"_tag" => "project-favicon", "cwd" => root(context)}},
        now
      )

    result
  end

  @half_hour 30 * 60_000

  step "a signed URL for a project's favicon", context do
    favicon_file(context, "<svg xmlns=\"http://www.w3.org/2000/svg\"><circle r=\"4\"/></svg>")
    now = div(System.system_time(:millisecond), @half_hour) * @half_hour + 1_000
    Map.merge(context, %{issued: now, favicon: favicon_url(context, now)})
  end

  step "a client asks for the project's favicon URL again within half an hour", context do
    Map.put(context, :again, favicon_url(context, context.issued + 10 * 60_000))
  end

  step "it receives the same URL", context do
    assert context.again == context.favicon
    context
  end

  step "the icon file's contents change", context do
    favicon_file(context, "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"4\"/></svg>")
    Map.put(context, :changed, favicon_url(context, context.issued + 11 * 60_000))
  end

  step "the next URL ends in a different name", context do
    name = fn %{"relativeUrl" => url} -> url |> String.split("/") |> List.last() end
    assert name.(context.changed) != name.(context.favicon)
    context
  end

  step "the URL's expiry falls on a half-hour boundary, between one and two half-hours away",
       context do
    expires = context.favicon["expiresAt"]
    assert rem(expires, @half_hour) == 0
    assert expires > context.issued + @half_hour
    assert expires <= context.issued + 2 * @half_hour
    context
  end

  step "the user saved {string} as the project's icon", %{args: [path]} = context do
    File.write!(Path.join(root(context), "secret.txt"), "not an image")
    project = World.project(context, "widgets")

    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "projectId" => project.id,
        "faviconPath" => path
      })

    assert {:ok, _} = reply
    :ok = HalC2.Streams.flush_shell(project.id)
    context
  end

  step ~r/^a client asks for the project's favicon URL(?: with no hint| suggesting "(?<hint>[^"]+)")?$/,
       %{args: args} = context do
    resource =
      case args do
        [hint] when hint != "" ->
          %{"_tag" => "project-favicon", "cwd" => root(context), "faviconPath" => hint}

        _ ->
          %{"_tag" => "project-favicon", "cwd" => root(context)}
      end

    create_url(context, resource)
  end

  step "the MC refuses it saying only images are served as icons", context do
    assert {:error, "Only images are served as icons.",
            %{"_tag" => "AssetPreviewTypeValidationError"}} = context.asset

    context
  end

  # --- applications' icons ---------------------------------------------------------------

  step ~r/^the MC runs on macOS and Spotlight knows (?<apps>.+)$/, %{args: [apps]} = context do
    context = mac(context)
    [first | rest] = Regex.scan(~r/"([^"]+)"/, apps, capture: :all_but_first) |> List.flatten()

    {names, id} =
      if apps =~ "bundle id", do: {[first], List.first(rest)}, else: {[first | rest], nil}

    bundles =
      for name <- names do
        id_line = if id, do: "CFBundleIdentifier=#{id}\n", else: ""

        mac_app(context, name, id_line <> "CFBundleIconFile=icon\n", [
          {"icon.icns", "icon-of-#{name}"}
        ])
      end

    # Later names were used more recently when the row says so; otherwise one app.
    used = Enum.with_index(bundles) |> Enum.map(fn {_, i} -> "2026-01-0#{i + 1}" end)
    set_spotlight(context, bundles, used)
    context
  end

  step ~r/^a client asks for the icon of the application (?<reference>.+)$/,
       %{args: [reference]} = context do
    context = mac(context)

    app =
      case Regex.run(~r/^with the bundle id "([^"]+)"$/, reference) do
        [_, id] ->
          %{"_tag" => "app-id", "appId" => id}

        nil ->
          name =
            case reference do
              "named a name with a line break" -> "Review\nApp"
              "named a name with a NUL character" -> "Review\0App"
              "named " <> quoted -> String.trim(quoted, "\"")
            end

          %{"_tag" => "display-name", "displayName" => name}
      end

    context = icon_url(context, app)
    context |> Map.put(:app, app) |> then(&read(&1, asset_url!(&1)))
  end

  step ~r/^the MC serves the icon of "(?<app>[^"]+)"$/, %{args: [app]} = context do
    assert {200, headers, body} = context.response
    assert body == "icon-of-#{app}"
    assert {"content-type", "image/png"} in headers
    context
  end

  step "the MC does not search the host with it as part of a query", context do
    query = for "mdfind\t" <> query <- mac_calls(context), do: query

    case context.app["displayName"] do
      "Review * App" ->
        assert Enum.all?(query, &(&1 =~ ~S(Review \* App) and not (&1 =~ ~r/[^\\]\*/)))

      _ ->
        assert query == []
    end

    context
  end

  step "the star only matches a star, not any name", context do
    assert {404, _, _} = context.response
    context
  end

  # --- GitHub media addresses -------------------------------------------------------------

  step "the client asks for an asset URL for the GitHub media address {word}",
       %{args: [address]} = context do
    resource = %{"_tag" => "github-media", "cwd" => root(context), "url" => address}
    context |> Map.put(:resource, resource) |> create_url(resource)
  end

  step "the URL ends in the attachment's id", context do
    assert String.ends_with?(asset_url!(context), "/1a1842fb-6383-492f-873c-57aa0033fa6c")
    context
  end

  step "the MC will fetch it from raw.githubusercontent.com instead", context do
    assert claims(asset_url!(context))["url"] ==
             "https://raw.githubusercontent.com/owner/repo/main/docs/shot.png"

    context
  end

  step "the MC will fetch the older attachment address as it is", context do
    assert claims(asset_url!(context))["url"] ==
             "https://github.com/owner/repo/assets/45952064/1a1842fb"

    context
  end

  step "the MC will fetch the Git LFS address as it is", context do
    assert claims(asset_url!(context))["url"] ==
             "https://media.githubusercontent.com/media/owner/repo/main/a.mp4"

    context
  end

  step "the URL ends in {string}", %{args: [name]} = context do
    assert String.ends_with?(asset_url!(context), "/" <> name)
    context
  end

  step "the client asks for an asset URL for {string}", %{args: [address]} = context do
    resource = %{"_tag" => "github-media", "cwd" => root(context), "url" => address}
    context |> Map.put(:resource, resource) |> create_url(resource)
  end

  step "the failure does not contain the address or its token", context do
    assert {:error, _, _} = context.asset
    text = inspect(context.asset)
    refute text =~ "example.com"
    refute text =~ "private-media-token"
    context
  end

  step "the host's GitHub CLI is not signed in", context do
    token = "gho_private#{System.unique_integer([:positive])}"
    fake_gh(context, [])
    Map.put(context, :gh_token, token)
  end

  step "a private repository image is signed for a client", context do
    token = context.gh_token
    bytes = png(1024)
    github_origin(%{test: self(), token: token, bytes: bytes})

    context
    |> Map.put(:github, %{token: token, bytes: bytes})
    |> create_url(%{
      "_tag" => "github-media",
      "cwd" => root(context),
      "url" => "https://github.com/user-attachments/assets/0f3c1d2e-screenshot"
    })
  end

  step "the client reads it", context do
    read(context, asset_url!(context))
  end

  step "GitHub answers 404 and the client receives 404", context do
    assert_received {:github_request, _path, []}
    assert {404, _, _} = context.response
    context
  end

  step "the host signs in to GitHub", context do
    File.write!(
      Path.join(context.mc.home, "gh-rules.json"),
      JSON.encode!(gh_signed_in(context.github.token))
    )

    context
  end

  step "the client reads it again", context do
    read(context, asset_url!(context))
  end

  step "the MC sends the credential and serves the image", context do
    token = context.github.token
    assert_received {:github_request, _path, ["Bearer " <> ^token]}
    assert {200, _, body} = context.response
    assert body == context.github.bytes
    context
  end

  step "the next requests reuse the credential without asking the CLI again", context do
    asked = fn ->
      Path.join(context.mc.home, "gh.log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&(&1 =~ ~s("auth","token")))
    end

    before = asked.()
    context = read(context, asset_url!(context))
    assert {200, _, _} = context.response
    context = read(context, asset_url!(context))
    assert {200, _, _} = context.response
    assert asked.() == before
    context
  end

  # --- what GitHub answers ----------------------------------------------------------------

  step ~r/^GitHub answers a media request with (?<upstream>.+)$/, %{args: [upstream]} = context do
    {mode, name} =
      case upstream do
        "404, or any other status below 500" -> {:not_found, "shot.png"}
        "a 5xx status" -> {:server_error, "shot.png"}
        "four redirects in a row" -> {:redirects, "shot.png"}
        "a redirect to an address that is not https" -> {:insecure_redirect, "shot.png"}
        "an HTML page with status 200" -> {:html, "shot.png"}
        ~s("application/octet-stream" for a file named "clip.mp4") -> {:octet_stream, "clip.mp4"}
        "a redirect to a signed object address" -> {:object_redirect, "shot.png"}
      end

    fake_gh(context, if(mode == :object_redirect, do: gh_signed_in("gho_redirect"), else: []))
    github_origin(%{test: self(), mode: mode}, FakeUpstream)

    create_url(context, %{
      "_tag" => "github-media",
      "cwd" => root(context),
      "url" => "https://github.com/owner/repo/blob/main/#{name}"
    })
  end

  step "a client reads the media URL", context do
    read(context, asset_url!(context))
  end

  step ~r/^the MC answers (?<answer>that same status, with no body|200 with the type "video\/mp4")$/,
       %{args: [answer]} = context do
    assert {status, headers, body} = context.response

    case answer do
      "that same status, with no body" ->
        assert status == 404
        assert body == ""

      ~s(200 with the type "video/mp4") ->
        assert status == 200
        assert {"content-type", "video/mp4"} in headers
    end

    context
  end

  step "a signed URL for a video hosted on GitHub", context do
    bytes = :crypto.strong_rand_bytes(1000)
    fake_gh(context, [])
    github_origin(%{test: self(), mode: {:video, bytes}}, FakeUpstream)

    context
    |> Map.put(:bytes, bytes)
    |> create_url(%{
      "_tag" => "github-media",
      "cwd" => root(context),
      "url" => "https://github.com/owner/repo/blob/main/clip.mp4"
    })
  end

  step "a player asks for {string}", %{args: [range]} = context do
    read(context, asset_url!(context), [{"range", range}])
  end

  step "the MC forwards that range to GitHub", context do
    assert_received {:upstream_request, _path, headers}
    assert {"range", "bytes=100-199"} in headers
    context
  end

  step "answers with GitHub's range, length and validators", context do
    assert {206, headers, body} = context.response
    assert body == binary_part(context.bytes, 100, 100)
    assert {"content-range", "bytes 100-199/1000"} in headers
    assert {"content-length", "100"} in headers
    assert {"etag", ~s("clip-v1")} in headers
    assert {"last-modified", "Wed, 21 Oct 2026 07:28:00 GMT"} in headers
    context
  end

  step "the response may be cached privately for as long as the signed URL has left, and not at all once it has expired",
       context do
    assert {206, headers, _} = context.response
    {"cache-control", "private, max-age=" <> left} = List.keyfind(headers, "cache-control", 0)
    assert String.to_integer(left) in 3590..3600

    expired = %{
      claims(asset_url!(context))
      | "expiresAt" => System.system_time(:millisecond) - 1_000
    }

    assert {:ok, 200, headers, _} =
             HalC2.Attachments.GitHubMedia.serve(expired, %{})

    assert {"cache-control", "private, no-store"} in headers
    context
  end

  # --- answer attachment retries & queued message edits -----------------------------------

  step "the user answered a question attaching {string} and the answer was accepted",
       %{args: [name]} = context do
    context = World.fake_codex(context)
    bytes = png(1024)
    upload = upload!(context, "image", name, "image/png", bytes)

    context = World.socket_message(context, "main", "ask me")

    state =
      World.await_state(context, "main", fn s ->
        Enum.any?(
          HalC2.StreamState.list(s, "runtime-request"),
          &(&1["status"] == "pending")
        )
      end)

    request =
      state
      |> HalC2.StreamState.list("runtime-request")
      |> Enum.find(&(&1["status"] == "pending"))

    answer_command = %{
      "type" => "runtime-request.respond",
      "threadId" => thread(context),
      "requestId" => request["id"],
      "answers" => %{"color" => "Red"},
      "attachmentsByQuestionId" => %{"color" => [upload]}
    }

    {{:ok, _}, context} = World.dispatch(context, answer_command, "paired")

    state = World.await_runs(context, "main", ["completed"])

    [item] =
      state
      |> HalC2.StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] == "user_input_request"))

    [claimed] = item["questionAnswer"]["attachmentsByQuestionId"]["color"]

    Map.merge(context, %{
      answer_command: answer_command,
      first_claimed_answer: claimed,
      answer_name: name
    })
  end

  step "the client sends the same answer again", context do
    {reply, context} = World.dispatch(context, context.answer_command, "paired")
    Map.put(context, :retry_answer_reply, reply)
  end

  step "the thread holds one copy of {string}", %{args: [_name]} = context do
    assert {:error, _, _} = context.retry_answer_reply
    assert attachment_dir_count(context) == 1
    assert File.regular?(HalC2.Attachments.path(context.first_claimed_answer))
    context
  end

  step "the answer still names the copy saved the first time", context do
    state = HalC2.Streams.state(thread(context))

    [item] =
      state
      |> HalC2.StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] == "user_input_request"))

    assert [claimed] = item["questionAnswer"]["attachmentsByQuestionId"]["color"]
    assert claimed["id"] == context.first_claimed_answer["id"]
    context
  end

  step "the thread has a queued message and the client uploaded an image", context do
    context = World.fake_codex(context)
    context = World.socket_message(context, "main", "wait")

    World.await_state(context, "main", fn s ->
      Enum.any?(HalC2.StreamState.list(s, "run"), &(&1["status"] == "running"))
    end)

    queued_msg_id = "msg-queued-#{System.unique_integer([:positive])}"

    {{:ok, _}, context} =
      World.dispatch(
        context,
        %{
          "type" => "message.dispatch",
          "threadId" => thread(context),
          "messageId" => queued_msg_id,
          "text" => "follow up",
          "attachments" => [],
          "dispatchMode" => %{"type" => "queue_after_active"}
        },
        "paired"
      )

    state =
      World.await_state(context, "main", fn s ->
        Enum.any?(
          HalC2.StreamState.list(s, "run"),
          &(&1["status"] == "queued" and &1["userMessageId"] == queued_msg_id)
        )
      end)

    queued_run =
      state
      |> HalC2.StreamState.list("run")
      |> Enum.find(&(&1["status"] == "queued" and &1["userMessageId"] == queued_msg_id))

    upload = upload!(context, "image", "shot.png", "image/png", png(2048))

    Map.merge(context, %{
      queued_run_id: queued_run["id"],
      message_id: queued_msg_id,
      attachment: upload
    })
  end

  step "the client edits the queued message to attach that upload", context do
    {reply, context} =
      World.dispatch(
        context,
        %{
          "type" => "queued-run.edit",
          "threadId" => thread(context),
          "runId" => context.queued_run_id,
          "text" => "follow up with image",
          "attachments" => [context.attachment]
        },
        "paired"
      )

    Map.put(context, :reply, reply)
  end

  step "the queued message carries it", context do
    msg = message(context)
    assert [%{"id" => id, "name" => "shot.png", "type" => "image"} = claimed] = msg["attachments"]
    refute String.starts_with?(id, "pending-")
    assert File.regular?(HalC2.Attachments.path(claimed))
    context
  end

  # --- altered upload URLs ----------------------------------------------------------------

  step ~r/^the client sends the bytes to the URL with (?<change>.+)$/,
       %{args: [change]} = context do
    token = String.replace_prefix(context.upload_url, "/api/attachments/upload/", "")
    [payload, sig] = String.split(token, ".", parts: 2)

    altered =
      case change do
        "one character added to the payload" -> payload <> "A." <> sig
        "a third dot-separated segment" -> token <> ".extra"
        "a word that is not a token" -> "not-a-token"
      end

    Map.put(
      context,
      :response,
      Mc.request(context.mc, :post, "/api/attachments/upload/" <> altered, body: "bytes")
    )
  end

  step "nothing is stored", context do
    pending = Path.wildcard(Path.join(HalC2.Attachments.dir(), "pending-*"))
    assert pending == []
    refute HalC2.Attachments.path(context.attachment)
    context
  end

  # --- saved favicon precedence -----------------------------------------------------------

  step "the project has the automatic icon {string}", %{args: [file]} = context do
    auto = "<svg xmlns=\"http://www.w3.org/2000/svg\"><circle id=\"auto\" r=\"4\"/></svg>"
    path = Path.join(root(context), file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, auto)
    Map.put(context, :favicon_files, %{file => auto})
  end

  step ~r/^the user saved "(?<path>[^"]+)" as the icon$/, %{args: [path]} = context do
    svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect id=\"#{path}\"/></svg>"
    full = Path.join(root(context), path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, svg)

    # Also write a distractor hint file so we prove a client hint is ignored.
    hint_full = Path.join(root(context), "brand/hint.svg")
    File.mkdir_p!(Path.dirname(hint_full))
    File.write!(hint_full, "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect id=\"hint\"/></svg>")

    project = World.project(context, "widgets")

    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "projectId" => project.id,
        "faviconPath" => path
      })

    assert {:ok, _} = reply
    :ok = HalC2.Streams.flush_shell(project.id)
    update_in(context.favicon_files, &Map.put(&1, path, svg))
  end

  step "the user saved {string}, outside the project", %{args: [logical_path]} = context do
    bytes = png(512)
    external = host_file(context, Path.basename(logical_path), bytes)
    project = World.project(context, "widgets")

    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "projectId" => project.id,
        "faviconPath" => external
      })

    assert {:ok, _} = reply
    :ok = HalC2.Streams.flush_shell(project.id)
    update_in(context.favicon_files, &Map.put(&1, logical_path, bytes))
  end

  step "the user saved nothing", context do
    context
  end

  step ~r/^the MC serves "(?<file>[^"]+)"$/, %{args: [file]} = context do
    if context[:page_files] do
      # A file read under a page's URL.
      assert_page_file(context.response, context, file)
      context
    else
      expected = Map.fetch!(context.favicon_files, file)
      context = read(context, asset_url!(context))
      assert {200, _headers, ^expected} = context.response
      Map.put(context, :expected_favicon_bytes, expected)
    end
  end

  step "the URL answers only for that file, whatever name is asked for", context do
    tok = token(asset_url!(context))
    expected = context.expected_favicon_bytes

    for name <- ["other.svg", "favicon.svg", "hint.svg"] do
      assert {200, _headers, ^expected} =
               Mc.request(context.mc, :get, "/api/assets/#{tok}/#{name}")
    end

    context
  end

  # --- macOS application bundle icon conversion -------------------------------------------

  step ~r/^the application bundle (?<bundle>.+)$/, %{args: [bundle]} = context do
    context = mac(context)

    {app_bundle, expected} =
      case bundle do
        "names its icon in Info.plist and holds it in Resources" ->
          {mac_app(context, "Sample.app", "CFBundleIconFile=CustomIcon\n", [
             {"CustomIcon.icns", "custom-icon-bytes"}
           ]), "custom-icon-bytes"}

        ~s(has no icon name but holds "AppIcon.icns") ->
          {mac_app(context, "Sample.app", "", [{"AppIcon.icns", "app-icon-bytes"}]),
           "app-icon-bytes"}

        ~s(has no icon name and no "AppIcon.icns" but holds one other ".icns") ->
          {mac_app(context, "Sample.app", "", [{"Fallback.icns", "only-icns-bytes"}]),
           "only-icns-bytes"}

        "names an icon with a folder in its name" ->
          b = mac_app(context, "Sample.app", "CFBundleIconFile=sub/Evil.icns\n", [])
          sub = Path.join([b, "Contents", "Resources", "sub"])
          File.mkdir_p!(sub)
          File.write!(Path.join(sub, "Evil.icns"), "evil-bytes")
          {b, nil}

        "holds an icon that is a link to a file outside Resources" ->
          outside = host_file(context, "outside.icns", "secret-icon-bytes")
          b = mac_app(context, "Sample.app", "CFBundleIconFile=Escape\n", [])
          File.ln_s!(outside, Path.join([b, "Contents", "Resources", "Escape.icns"]))
          {b, nil}

        "holds no icon at all" ->
          {mac_app(context, "Sample.app", "", []), nil}
      end

    set_spotlight(context, [app_bundle], ["2026-01-01"])

    Map.merge(context, %{
      app: %{"_tag" => "display-name", "displayName" => "Sample"},
      expected_mac_icon: expected
    })
  end

  step "the MC serves it as a 64 by 64 PNG", context do
    assert {200, headers, body} = context.response
    assert body == context.expected_mac_icon
    assert {"content-type", "image/png"} in headers
    assert Enum.any?(mac_calls(context), &(&1 =~ ~r/^sips\t-z 64 64 -s format png /))
    context
  end

  step ~r/^the MC serves (?:"AppIcon\.icns"|that icon) as a PNG$/, context do
    assert {200, headers, body} = context.response
    assert body == context.expected_mac_icon
    assert {"content-type", "image/png"} in headers
    context
  end

  # --- symlink binding and swap races -----------------------------------------------------

  step ~s("alias.png" is a link to "actual.svg" and a signed URL was issued for "alias.png"),
       context do
    dir = host_dir(context)
    actual = Path.join(dir, "actual.svg")
    other = Path.join(dir, "other.svg")
    alias_path = Path.join(dir, "alias.png")

    File.write!(actual, "<svg>actual</svg>")
    File.write!(other, "<svg>other</svg>")
    File.ln_s!(actual, alias_path)

    context
    |> Map.merge(%{symlink_dir: dir, actual_svg: actual, other_svg: other, alias_png: alias_path})
    |> create_url(%{
      "_tag" => "media-file",
      "threadId" => thread(context),
      "path" => alias_path
    })
  end

  step ~s("alias.png" is made to point at "other.svg"), context do
    File.rm!(context.alias_png)
    File.ln_s!(context.other_svg, context.alias_png)
    context
  end

  step ~s(the URL still serves "actual.svg" as an SVG image), context do
    context = read(context, asset_url!(context))
    assert {200, headers, "<svg>actual</svg>"} = context.response
    assert {"content-type", "image/svg+xml"} in headers
    context
  end

  step ~s("actual.svg" is replaced by a link to "other.svg"), context do
    File.rm!(context.actual_svg)
    File.ln_s!(context.other_svg, context.actual_svg)
    context
  end

  step "the URL no longer serves anything", context do
    context = read(context, asset_url!(context))
    assert {404, _, _} = context.response
    context
  end

  step ~s(a signed URL for the video "recording.mp4", beside a private "secret.txt"), context do
    parent = host_dir(context)
    dir = Path.join(parent, "media")
    other_dir = Path.join(parent, "other")
    File.mkdir_p!(dir)
    File.mkdir_p!(other_dir)

    video = Path.join(dir, "recording.mp4")
    secret = Path.join(dir, "secret.txt")
    other_video = Path.join(other_dir, "recording.mp4")

    File.write!(video, "0123456789ABCDEF")
    File.write!(secret, "TOP-SECRET-BYTES")
    File.write!(other_video, "OTHER-FOLDER-VID")

    context
    |> Map.merge(%{
      swap_dir: dir,
      swap_other_dir: other_dir,
      swap_video: video,
      swap_secret: secret
    })
    |> create_url(%{
      "_tag" => "media-file",
      "threadId" => thread(context),
      "path" => video
    })
  end

  step ~r/^(?<swap>"recording\.mp4" is replaced by a link to "secret\.txt" (?:after|before) the MC (?:opened|opens) it|the folder holding "recording\.mp4" is swapped for a link to another folder) and the client reads the URL (?<range>in full|asking for bytes 2-5)$/,
       %{args: [swap, range]} = context do
    url = asset_url!(context)

    case swap do
      ~s("recording.mp4" is replaced by a link to "secret.txt" after the MC opened it) ->
        headers = if range == "asking for bytes 2-5", do: %{"range" => "bytes=2-5"}, else: %{}

        {:ok, status, resp_headers, {:stream, pid, ref}} =
          serve_url(url, headers)

        File.rm!(context.swap_video)
        File.ln_s!(context.swap_secret, context.swap_video)

        send(pid, {ref, :start, self()})
        body = pid |> stream_pieces(ref, []) |> IO.iodata_to_binary()
        Map.put(context, :response, {status, resp_headers, body})

      ~s("recording.mp4" is replaced by a link to "secret.txt" before the MC opens it) ->
        File.rm!(context.swap_video)
        File.ln_s!(context.swap_secret, context.swap_video)
        read(context, url)

      ~s(the folder holding "recording.mp4" is swapped for a link to another folder) ->
        File.rm_rf!(context.swap_dir)
        File.ln_s!(context.swap_other_dir, context.swap_dir)
        read(context, url)
    end
  end

  step ~r/^the MC serves (?<served>the video's own bytes|bytes 2-5 of the video|nothing)$/,
       %{args: [served]} = context do
    case served do
      "the video's own bytes" ->
        assert {200, _, "0123456789ABCDEF"} = context.response

      "bytes 2-5 of the video" ->
        assert {206, _, "2345"} = context.response

      "nothing" ->
        assert {status, _, body} = context.response
        assert status in [403, 404]
        refute body =~ "TOP-SECRET"
        refute body =~ "OTHER-FOLDER"
    end

    context
  end

  # --- draft workspace audio/video & symlink escape ---------------------------------------

  step ~r/^a draft in the project "\/work\/app" refers to "(?<file>[^"]+)"$/,
       %{args: [file]} = context do
    context = Map.put(context, :draft_file, file)

    if Path.extname(file) == ".html" do
      write_page(context)
    else
      bytes = :crypto.strong_rand_bytes(1024)
      full = Path.join(root(context), file)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, bytes)
      Map.put(context, :draft_bytes, bytes)
    end
  end

  step "{string} is replaced by a link to a file outside the project as its URL is made",
       %{args: [file]} = context do
    outside = host_file(context, "escape.mp4", "outside-video")
    full = Path.join(root(context), file)
    File.rm!(full)
    File.ln_s!(outside, full)
    context
  end

  step "the client asks for an asset URL for it with no thread", context do
    create_url(context, %{
      "_tag" => "draft-workspace-file",
      "cwd" => root(context),
      "path" => context.draft_file
    })
  end

  step "the MC serves {string} and lets a player seek through it", %{args: [_file]} = context do
    url = asset_url!(context)
    assert {200, headers, body} = Mc.request(context.mc, :get, url)
    assert body == context.draft_bytes
    assert {"accept-ranges", "bytes"} in headers

    assert {206, range_headers, part} =
             Mc.request(context.mc, :get, url, headers: [{"range", "bytes=10-29"}])

    assert part == binary_part(context.draft_bytes, 10, 20)
    assert {"content-range", "bytes 10-29/#{byte_size(context.draft_bytes)}"} in range_headers
    context
  end

  step "no URL is issued", context do
    assert {:error, _message, %{"_tag" => "AssetWorkspaceResolutionError"}} = context.asset
    context
  end

  # --- Windows home-relative paths ----------------------------------------------------------

  # A stand-in Windows host (`os_type`) whose user home is a folder of this one, holding a
  # picture; the project has no "~" folder.
  step "the MC runs on Windows and a file exists under the user's home directory", context do
    World.put_app_env(:os_type, {:win32, :nt})
    home = host_dir(context)
    World.put_os_env("HOME", home)
    bytes = png(2048)
    File.write!(Path.join(home, "photo.png"), bytes)
    Map.merge(context, %{user_home: home, home_bytes: bytes})
  end

  step ~r/^a client reads a file or requests a draft media asset using a "~\\" home-relative path$/,
       context do
    path = "~\\photo.png"

    {read, context} =
      rpc(context, "projects.readFile", %{
        "cwd" => root(context),
        "relativePath" => path,
        "encoding" => "base64"
      })

    context
    |> Map.put(:home_read, read)
    |> create_url(%{"_tag" => "draft-workspace-file", "cwd" => root(context), "path" => path})
  end

  step ~r/^the path expands to the user's home directory rather than a literal "~" folder in the workspace$/,
       context do
    assert {:ok, %{"contents" => contents}} = context.home_read
    assert Base.decode64!(contents) == context.home_bytes

    assert {200, _headers, body} = Mc.request(context.mc, :get, asset_url!(context))
    assert body == context.home_bytes
    refute File.exists?(Path.join(root(context), "~"))
    context
  end

  # --- suffix byte ranges -----------------------------------------------------------------

  step "a player asks for only the last bytes of the file", context do
    read(context, asset_url!(context), [{"range", "bytes=-500"}])
  end

  step "the MC serves exactly those bytes", context do
    size = byte_size(context.bytes)
    assert {206, headers, body} = context.response
    assert body == binary_part(context.bytes, size - 500, 500)
    assert {"content-range", "bytes #{size - 500}-#{size - 1}/#{size}"} in headers
    assert {"content-length", "500"} in headers
    context
  end

  # --- office documents -------------------------------------------------------------------

  step "a signed download URL for an uploaded Word, Excel or PowerPoint file", context do
    specs = [
      {"report.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
       "docx-bytes"},
      {"sheet.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
       "xlsx-bytes"},
      {"deck.pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation",
       "pptx-bytes"}
    ]

    uploads =
      for {name, mime, bytes} <- specs do
        upload!(context, "file", name, mime, bytes)
      end

    context = send_message(context, uploads)
    assert {:ok, _} = context.reply
    claimed = message(context)["attachments"]

    {urls, context} =
      Enum.map_reduce(Enum.zip(claimed, specs), context, fn {att, {name, mime, bytes}}, ctx ->
        ctx =
          create_url(ctx, %{
            "_tag" => "attachment",
            "attachmentId" => att["id"],
            "fileName" => name,
            "disposition" => "attachment"
          })

        {{asset_url!(ctx), name, mime, bytes}, ctx}
      end)

    [{first_url, _, _, _} | _] = urls

    context
    |> Map.put(:asset, {:ok, %{"relativeUrl" => first_url}})
    |> Map.put(:office_downloads, urls)
  end

  step "the MC serves it with its official document type", context do
    [{_first_url, first_name, first_mime, first_bytes} | rest] = context.office_downloads

    assert {200, headers, ^first_bytes} = context.response
    assert {"content-type", first_mime} in headers
    assert {"content-disposition", ~s(attachment; filename="#{first_name}")} in headers

    for {url, name, mime, bytes} <- rest do
      assert {200, h, ^bytes} = Mc.request(context.mc, :get, url)
      assert {"content-type", mime} in h
      assert {"content-disposition", ~s(attachment; filename="#{name}")} in h
    end

    context
  end

  # --- signing key --------------------------------------------------------------------

  defp signing_key_path,
    do: Path.join([HalC2.Paths.data_dir(), "secrets", "asset-signing-key"])

  step "the MC's signing key cannot be read or created", context do
    # The key is cached per VM: drop it, so this MC's own key file is read and made.
    :persistent_term.erase({HalC2.Attachments, :secret})
    {resource, _bytes} = resource(context, "a media file an agent wrote on the host")
    context = create_url(context, resource)
    earlier = asset_url!(context)
    assert {200, _, _} = Mc.request(context.mc, :get, earlier)

    # The key exists but cannot be read: the MC may neither use nor replace it.
    path = signing_key_path()
    key = File.read!(path)
    File.chmod!(path, 0o000)
    :persistent_term.erase({HalC2.Attachments, :secret})

    ExUnit.Callbacks.on_exit(fn ->
      File.chmod(path, 0o600)
      :persistent_term.erase({HalC2.Attachments, :secret})
    end)

    Map.merge(context, %{earlier_url: earlier, signing_key: key, resource: resource})
  end

  step "a client asks for an upload URL or an asset URL", context do
    {upload, context} =
      rpc(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => "shot.png",
        "mimeType" => "image/png",
        "sizeBytes" => 100
      })

    context = create_url(context, context.resource)
    Map.put(context, :upload_reply, upload)
  end

  step "the request fails with AttachmentUploadSigningKeyError or AssetSigningKeyLoadError",
       context do
    assert {:error, _, %{"_tag" => "AttachmentUploadSigningKeyError"}} = context.upload_reply
    assert {:error, _, %{"_tag" => "AssetSigningKeyLoadError"}} = context.asset
    context
  end

  step "an agent asking for an upload URL is told in words that the MC could not sign it",
       context do
    upload = %{
      "type" => "image",
      "name" => "shot.png",
      "mimeType" => "image/png",
      "sizeBytes" => 100
    }

    # The agent asks from a running turn, as only a live thread may.
    context = World.launch_titled(context, "agent", "widgets", "wait for it")
    World.await_runs(context, "agent", ["running"])

    assert {:error, "operation_failed", message} =
             World.mcp_tool(context, "agent", "hal_c2_attachment_prepare_upload", %{
               "upload" => upload
             })

    assert message == "Failed to load the attachment upload signing key."
    context
  end

  step "a URL signed earlier is not served until the key can be read", context do
    assert {403, _, _} = Mc.request(context.mc, :get, context.earlier_url)
    path = signing_key_path()
    File.chmod!(path, 0o600)
    # The unreadable key was kept, not replaced by a new one.
    assert File.read!(path) == context.signing_key
    assert {200, _, _} = Mc.request(context.mc, :get, context.earlier_url)
    context
  end

  # --- what a media URL may name ------------------------------------------------------------

  step ~r/^the host has "(?<name>[^"]+)", (?<what>a link to the text file "secret\.txt"|a text file)$/,
       %{args: [name, what]} = context do
    dir = host_dir(context)
    path = Path.join(dir, name)

    if what == "a text file" do
      File.write!(path, "private text")
    else
      File.write!(Path.join(dir, "secret.txt"), "private text")
      File.ln_s!(Path.join(dir, "secret.txt"), path)
    end

    Map.put(context, :media_path, path)
  end

  step "the client asks for a media URL for it", context do
    create_url(context, %{
      "_tag" => "media-file",
      "threadId" => thread(context),
      "path" => context.media_path
    })
  end

  step ~s(a signed URL for "icon.png" in a folder that also holds "other.png"), context do
    dir = host_dir(context)
    File.write!(Path.join(dir, "icon.png"), png(300))
    File.write!(Path.join(dir, "other.png"), png(300))

    create_url(context, %{
      "_tag" => "media-file",
      "threadId" => thread(context),
      "path" => Path.join(dir, "icon.png")
    })
  end

  # A `/` in step text is a cucumber alternation, so the names are parameters.
  step "the client asks the same URL for {string} or for {string}",
       %{args: [other, up]} = context do
    tok = token(asset_url!(context))
    # The URL as signed serves the file.
    assert {200, _, _} = Mc.request(context.mc, :get, "/api/assets/#{tok}/icon.png")

    answers =
      for name <- [other, up, "%2E%2E/icon.png", "sub/icon.png"],
          do: Mc.request(context.mc, :get, "/api/assets/#{tok}/#{name}")

    Map.put(context, :answers, answers)
  end

  step "the MC serves neither", context do
    for {status, _, _} <- context.answers, do: assert(status in [400, 403, 404])
    context
  end

  step "the URL without any name is not served either", context do
    tok = token(asset_url!(context))
    assert {404, _, _} = Mc.request(context.mc, :get, "/api/assets/#{tok}")
    context
  end

  # --- GitHub media hosts --------------------------------------------------------------

  step "a pull request comment with an SVG image in a repository", context do
    fake_gh(context, [])
    github_origin(%{test: self(), mode: :svg}, FakeUpstream)

    create_url(context, %{
      "_tag" => "github-media",
      "cwd" => root(context),
      "url" => "https://github.com/owner/repo/blob/main/logo.svg"
    })
  end

  step "the response is an SVG that runs no scripts and loads nothing from outside", context do
    assert {200, headers, _} = context.response
    assert {"content-type", "image/svg+xml"} in headers
    {"content-security-policy", csp} = List.keyfind(headers, "content-security-policy", 0)
    assert String.contains?(csp, "default-src 'none'")
    assert String.contains?(csp, "sandbox")
    refute String.contains?(csp, "allow-scripts")
    assert {"x-content-type-options", "nosniff"} in headers
    context
  end

  step "the MC follows the redirect", context do
    read(context, asset_url!(context))
  end

  step "the GitHub credential is not sent to the redirected address", context do
    assert {200, _, "png bytes"} = context.response
    assert_received {:upstream_request, "/owner/repo/" <> _, first}
    assert {"authorization", "Bearer gho_redirect"} in first
    assert_received {:upstream_request, "/signed/shot.png", redirected}
    refute List.keymember?(redirected, "authorization", 0)
    context
  end

  # --- byte ranges nothing can satisfy ----------------------------------------------------

  step "a signed URL for a video that is ten bytes long", context do
    bytes = "0123456789"
    path = host_file(context, "short.mp4", bytes)

    context
    |> create_url(%{"_tag" => "media-file", "threadId" => thread(context), "path" => path})
    |> Map.put(:bytes, bytes)
  end

  step ~r/^a player asks for (?<range>bytes starting at the end of the file|the last zero bytes of the file|bytes starting beyond any real file size)$/,
       %{args: [range]} = context do
    header =
      case range do
        "bytes starting at the end of the file" -> "bytes=10-"
        "the last zero bytes of the file" -> "bytes=-0"
        "bytes starting beyond any real file size" -> "bytes=99999999999999999999999-"
      end

    read(context, asset_url!(context), [{"range", header}])
  end

  step "the MC answers that the range cannot be satisfied", context do
    assert {416, _, ""} = context.response
    context
  end

  step "it says the file's real length", context do
    {416, headers, _} = context.response
    assert {"content-range", "bytes */10"} in headers
    context
  end

  # --- thread attachments as downloads ---------------------------------------------------

  # A file uploaded and claimed by a message: the claimed attachment.
  defp claimed_file(context, name, mime, bytes) do
    upload = upload!(context, "file", name, mime, bytes)
    context = send_message(context, [upload])
    assert {:ok, _} = context.reply
    [claimed] = message(context)["attachments"]
    claimed
  end

  defp header(headers, name) do
    {^name, value} = List.keyfind(headers, name, 0)
    value
  end

  step "a signed URL for an audio attachment of a thread", context do
    bytes = "RIFF" <> :crypto.strong_rand_bytes(4000)
    claimed = claimed_file(context, "voice.wav", "audio/wav", bytes)

    context
    |> create_url(%{
      "_tag" => "attachment",
      "attachmentId" => claimed["id"],
      "disposition" => "inline"
    })
    |> Map.put(:bytes, bytes)
  end

  step "a player reads it", context do
    read(context, asset_url!(context))
  end

  step "the response may not be stored by caches", context do
    assert {200, headers, _} = context.response
    assert {"cache-control", "private, no-store"} in headers
    context
  end

  step "it still accepts byte ranges", context do
    {200, headers, _} = context.response
    assert {"accept-ranges", "bytes"} in headers

    assert {206, _, body} =
             Mc.request(context.mc, :get, asset_url!(context), headers: [{"range", "bytes=0-9"}])

    assert body == binary_part(context.bytes, 0, 10)
    context
  end

  step "a signed download URL for an uploaded document", context do
    claimed = claimed_file(context, "Quarterly report.pdf", "application/pdf", "%PDF-1.7 bytes")

    create_url(context, %{
      "_tag" => "attachment",
      "attachmentId" => claimed["id"],
      "fileName" => "Quarterly report.pdf",
      "disposition" => "attachment"
    })
  end

  step "the MC serves it as an attachment that cannot run scripts", context do
    assert {200, headers, "%PDF-1.7 bytes"} = context.response
    assert String.starts_with?(header(headers, "content-disposition"), "attachment;")
    assert header(headers, "content-security-policy") == "default-src 'none'; sandbox"
    assert {"x-content-type-options", "nosniff"} in headers
    context
  end

  step "the file keeps its real name and type when those were claimed at upload", context do
    {200, headers, _} = context.response
    assert {"content-type", "application/pdf"} in headers
    assert {"content-disposition", ~s(attachment; filename="Quarterly report.pdf")} in headers
    context
  end

  step ~r/^a signed download URL for an uploaded file claimed as (?<type>.+)$/,
       %{args: [type]} = context do
    {name, mime, bytes} =
      case type do
        "HTML" -> {"page.html", "text/html", "<script>alert(1)</script>"}
        "XML" -> {"data.xml", "application/xml", "<?xml version=\"1.0\"?><a/>"}
        "SVG" -> {"logo.svg", "image/svg+xml", "<svg><script>alert(1)</script></svg>"}
        "XHTML" -> {"page.xhtml", "application/xhtml+xml", "<html><script/></html>"}
        "a malformed type" -> {"blob.weird", "text/html; x", "<script>alert(1)</script>"}
      end

    claimed = claimed_file(context, name, mime, bytes)

    context
    |> create_url(%{
      "_tag" => "attachment",
      "attachmentId" => claimed["id"],
      "fileName" => name,
      "mimeType" => mime,
      "disposition" => "attachment"
    })
    |> Map.put(:bytes, bytes)
  end

  step "the MC serves it as an opaque download", context do
    bytes = context.bytes
    assert {200, headers, ^bytes} = context.response
    assert {"content-type", "application/octet-stream"} in headers
    assert String.starts_with?(header(headers, "content-disposition"), "attachment;")
    assert header(headers, "content-security-policy") == "default-src 'none'; sandbox"
    assert {"x-content-type-options", "nosniff"} in headers
    context
  end

  step ~r/^a thread attachment stored as "?(?<ext>\.\w+)"?$/, %{args: [ext]} = context do
    bytes = "stored bytes #{ext}"
    claimed = claimed_file(context, "stored" <> ext, "application/octet-stream", bytes)
    Map.merge(context, %{stored: claimed, bytes: bytes})
  end

  step ~r/^the client asks for its URL with the name "(?<name>[^"]+)", the claimed type "(?<claimed>.+)" and (?<disposition>"inline"|"attachment"|no disposition)$/,
       %{args: [name, claimed, disposition]} = context do
    resource =
      %{
        "_tag" => "attachment",
        "attachmentId" => context.stored["id"],
        "fileName" => name,
        "mimeType" => claimed
      }

    resource =
      if disposition == "no disposition",
        do: resource,
        else: Map.put(resource, "disposition", String.trim(disposition, "\""))

    context |> create_url(resource) |> then(&read(&1, asset_url!(&1)))
  end

  step ~r/^the MC serves it as (?:"(?<type>[^"]+)", shown inline|(?<download>a download of its own type))$/,
       %{args: args} = context do
    bytes = context.bytes
    assert {200, headers, ^bytes} = context.response
    disposition = header(headers, "content-disposition")

    case args do
      [type | _] when is_binary(type) and type != "" ->
        assert String.starts_with?(disposition, "inline;")
        assert header(headers, "content-type") |> String.split(";") |> hd() == type

      _ ->
        assert String.starts_with?(disposition, "attachment;")
        assert header(headers, "content-type") == MIME.from_path(context.stored["id"] <> ".wav")
    end

    context
  end

  step "the page's own scripts may run in an origin of its own", context do
    {200, headers, _} = context.response
    policy = header(headers, "content-security-policy")
    assert policy =~ "script-src 'unsafe-inline';"
    # No other permission: not this origin, a popup, a form, a download or the window.
    assert policy |> String.split("; ") |> List.last() == "sandbox allow-scripts"
    context
  end

  step "it can load nothing by address, send nothing, and open or save nothing", context do
    {200, headers, _} = context.response
    policy = header(headers, "content-security-policy")

    for blocked <- ~w(default-src connect-src frame-src object-src base-uri form-action),
        do: assert(policy =~ "#{blocked} 'none'", blocked)

    refute policy =~ ~r/https?:|\*|'self'|allow-(same-origin|popups|forms|downloads|top)/
    context
  end

  step "the client asks for its URL claiming {string} and asks for it inline",
       %{args: [mime]} = context do
    context
    |> create_url(%{
      "_tag" => "attachment",
      "attachmentId" => context.stored["id"],
      "fileName" => "archive.zip",
      "mimeType" => mime,
      "disposition" => "inline"
    })
    |> then(&read(&1, asset_url!(&1)))
  end

  step "the MC serves it as a download", context do
    bytes = context.bytes
    assert {200, headers, ^bytes} = context.response
    assert String.starts_with?(header(headers, "content-disposition"), "attachment;")
    context
  end

  step "the type comes from the stored file, not from the claim", context do
    {200, headers, _} = context.response
    assert {"content-type", "application/zip"} in headers
    context
  end

  # --- active files from a project ---------------------------------------------------------

  step "a signed URL for an HTML file and one for an SVG file in the project", context do
    File.write!(Path.join(root(context), "page.html"), "<p>hé</p><script>alert(1)</script>")
    File.write!(Path.join(root(context), "logo.svg"), "<svg><script>alert(1)</script></svg>")

    urls =
      for file <- ["page.html", "logo.svg"] do
        context
        |> create_url(%{
          "_tag" => "workspace-file",
          "threadId" => thread(context),
          "path" => file
        })
        |> asset_url!()
      end

    Map.put(context, :active_urls, urls)
  end

  step "the client reads them", context do
    Map.put(context, :active, Enum.map(context.active_urls, &Mc.request(context.mc, :get, &1)))
  end

  step "the HTML is served as UTF-8 in a sandbox", context do
    [{200, headers, _}, _] = context.active
    assert {"content-type", "text/html; charset=utf-8"} in headers
    assert header(headers, "content-security-policy") =~ "sandbox"
    refute header(headers, "content-security-policy") =~ "allow-scripts"
    context
  end

  step "the SVG is served in a sandbox with no network or scripts", context do
    [_, {200, headers, _}] = context.active
    assert {"content-type", "image/svg+xml"} in headers

    assert header(headers, "content-security-policy") ==
             "default-src 'none'; style-src 'unsafe-inline'; sandbox"

    context
  end

  # --- download names -------------------------------------------------------------------------

  @odd_name ~s(Ár "plan"\r\nX-Injected: yes\\.pdf)

  step "an uploaded document whose name has quotes, line breaks or non-ASCII letters", context do
    claimed = claimed_file(context, "plan.pdf", "application/pdf", "%PDF plan")

    create_url(context, %{
      "_tag" => "attachment",
      "attachmentId" => claimed["id"],
      "fileName" => @odd_name,
      "disposition" => "attachment"
    })
  end

  step "the client reads its download URL", context do
    read(context, asset_url!(context))
  end

  step "the name is cleaned for the plain header", context do
    assert {200, headers, "%PDF plan"} = context.response
    refute List.keymember?(headers, "x-injected", 0)
    disposition = header(headers, "content-disposition")
    assert disposition =~ ~s(attachment; filename="_r _plan___X-Injected: yes_.pdf";)
    refute disposition =~ ~r/[\r\n]/
    context
  end

  step "the full name is carried in the encoded one", context do
    {200, headers, _} = context.response
    [_, encoded] = String.split(header(headers, "content-disposition"), "filename*=UTF-8''")
    refute encoded =~ ~r/[\s"]/
    assert URI.decode(encoded) == @odd_name
    context
  end

  # --- claims refused -----------------------------------------------------------------------

  step "the client sends a message naming that upload twice", context do
    send_message(context, [context.attachment, context.attachment])
  end

  step "the message fails with {string}", %{args: [message]} = context do
    assert {:error, ^message, _} = context.reply
    refute message(context)
    assert attachment_dir_count(context) == 0
    context
  end

  step "a client launches a thread attaching that upload without giving the thread an id",
       context do
    {reply, context} =
      World.launch_thread(context, "widgets", "look", %{
        "threadId" => nil,
        "initialMessage" => %{
          "messageId" => "msg-launch-#{System.unique_integer([:positive])}",
          "text" => "look",
          "attachments" => [context.attachment]
        }
      })

    Map.put(context, :reply, reply)
  end

  step "the launch fails with {string}", %{args: [message]} = context do
    assert {:error, ^message, _} = context.reply
    context
  end

  step "an image that belongs to one thread", context do
    {claimed, context} = claimed_image(context)
    Map.put(context, :claimed, claimed)
  end

  step "a client sends a message to another thread naming that image as an upload", context do
    context = World.create_thread(context, "other")

    command = %{
      "type" => "message.dispatch",
      "threadId" => World.thread_id(context, "other"),
      "messageId" => "msg-#{System.unique_integer([:positive])}",
      "text" => "look at this",
      "attachments" => [context.claimed],
      "dispatchMode" => %{"type" => "queue_after_active"}
    }

    {reply, context} = World.dispatch(context, command, "paired")
    Map.put(context, :reply, reply)
  end

  step "the message fails saying the attachment must be a pending upload", context do
    assert {:error, "Attachment 'shot.png' must be a pending upload.", _} = context.reply
    context
  end

  step "the image still belongs to its first thread", context do
    assert File.regular?(HalC2.Attachments.path(context.claimed))
    assert [%{"id" => id}] = message(context)["attachments"]
    assert id == context.claimed["id"]
    context
  end

  # --- unfinished uploads ---------------------------------------------------------------------

  step "an upload that began arriving more than an hour ago and never finished", context do
    dir = HalC2.Attachments.dir()
    File.mkdir_p!(dir)
    two_hours_ago = System.os_time(:second) - 2 * 60 * 60
    part = Path.join(dir, "pending-#{HalC2.Environment.uuid4()}.png.part")
    File.write!(part, "half")
    File.touch!(part, two_hours_ago)
    completed = upload!(context, "image", "done.png", "image/png", png(256))
    done = HalC2.Attachments.path(completed)
    File.touch!(done, two_hours_ago)
    sweep()
    Map.merge(context, %{part: part, done: done})
  end

  # The sweep runs when an upload URL is made, at most every 15 minutes; each call here
  # starts a fresh window.
  defp sweep do
    :persistent_term.erase({HalC2.Attachments, :swept})

    {:ok, _} =
      HalC2.Attachments.create_upload_url(%{
        "name" => "x.png",
        "mimeType" => "image/png",
        "sizeBytes" => 1
      })
  end

  step "the MC has removed the unfinished bytes", context do
    refute File.exists?(context.part)
    context
  end

  step "a completed upload from the same hour is kept until it is a day old", context do
    assert File.regular?(context.done)
    File.touch!(context.done, System.os_time(:second) - 25 * 60 * 60)
    sweep()
    refute File.exists?(context.done)
    context
  end

  # --- uploads that stop part-way ---------------------------------------------------------------

  step "an upload URL for a 6 byte image", context do
    {attachment, url} = upload_url(context, "image", "tiny.png", "image/png", 6)
    Map.merge(context, %{attachment: attachment, upload_url: url})
  end

  step ~r/^(?<arrival>the client sends 7 bytes in a streamed body|the client sends 3 bytes in a streamed body and stops|the client sends 3 bytes and the connection drops)$/,
       %{args: [arrival]} = context do
    sent = if arrival =~ "7 bytes", do: "7", else: "3"
    drops? = arrival =~ "drops"
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", context.mc.port, mode: :passive)
    bytes = :binary.copy("x", String.to_integer(sent))
    headers = if drops?, do: [{"content-length", "6"}], else: []
    {:ok, conn, request} = Mint.HTTP.request(conn, "POST", context.upload_url, headers, :stream)
    {:ok, conn} = Mint.HTTP.stream_request_body(conn, request, bytes)

    status =
      if drops? do
        {:ok, _conn} = Mint.HTTP.close(conn)
        :dropped
      else
        {:ok, conn} = Mint.HTTP.stream_request_body(conn, request, :eof)
        result = mint_response(conn, request, %{status: nil, headers: [], chunks: []})
        Mint.HTTP.close(conn)
        result.status
      end

    Map.put(context, :upload_status, status)
  end

  step "the upload is refused or abandoned", context do
    assert context.upload_status in [:dropped, 400, 413]
    context
  end

  step "no file for it, finished or partial, is in the attachment store", context do
    # A dropped connection ends its request process; the store holds nothing either way.
    assert Path.wildcard(Path.join(HalC2.Attachments.dir(), context.attachment["id"] <> "*")) ==
             []

    context
  end

  # --- pasted images sent again -----------------------------------------------------------------

  step "the client sent a message with a pasted image", context do
    input = %{
      "threadId" => thread(context),
      "messageId" => "msg-paste-#{System.unique_integer([:positive])}",
      "attachments" => [
        %{
          "name" => "paste.png",
          "mimeType" => "image/png",
          "dataUrl" => "data:image/png;base64," <> Base.encode64(png(300))
        }
      ]
    }

    {reply, context} = rpc(context, "assets.persistChatAttachments", input)
    assert {:ok, %{"attachments" => [first]}} = reply
    Map.merge(context, %{paste_input: input, first_paste: first})
  end

  step "the client sends the same message again after a lost reply", context do
    {reply, context} = rpc(context, "assets.persistChatAttachments", context.paste_input)
    assert {:ok, %{"attachments" => [second]}} = reply
    Map.put(context, :second_paste, second)
  end

  step "the thread has the image once", context do
    assert attachment_dir_count(context) == 1
    context
  end

  step "the second send finds the stored image under the same attachment id", context do
    assert context.second_paste["id"] == context.first_paste["id"]
    assert File.regular?(HalC2.Attachments.path(context.second_paste))
    context
  end

  # --- a page's neighbours ---------------------------------------------------------------

  step ~r/^a signed URL for "report\.html" in the project(?:, beside "report\.css" and "\.env")?$/,
       context do
    context = write_page(context)
    File.write!(Path.join(root(context), ".env"), "SECRET=1")

    create_url(context, %{
      "_tag" => "workspace-file",
      "threadId" => thread(context),
      "path" => "report.html"
    })
  end

  step "the client reads {string} under that URL", %{args: [name]} = context do
    root = root(context)
    # What the names of the scenario's rows would lead to, all of it there to be read.
    File.write!(Path.join(Path.dirname(root), "secret.txt"), "SECRET=1")
    context |> read_under(name) |> Map.put(:asked, [name])
  end

  step ~s(the client reads "notes.md", which is not a page, style, script, font or image under that URL),
       context do
    File.write!(Path.join(root(context), "notes.md"), "SECRET=1")
    read_under(context, "notes.md")
  end

  step "the client reads a name containing a NUL character under that URL", context do
    # A name cut at the NUL would be "report.css".
    read_under(context, "report.css%00.css")
  end

  step ~s(the client reads "link.css", a link to a file outside the project under that URL),
       context do
    outside = host_file(context, "outside.css", "SECRET=1")
    File.ln_s!(outside, Path.join(root(context), "link.css"))
    read_under(context, "link.css")
  end

  defp read_under(context, name), do: Map.put(context, :response, read_beside(context, name))

  step "the MC does not serve it", context do
    assert {404, _headers, body} = context.response
    refute body =~ "SECRET"
    # Written with its dots and slashes encoded, the name leads nowhere else.
    for name <- context[:asked] || [] do
      encoded = String.replace(name, [".", "/"], &%{"." => "%2e", "/" => "%2f"}[&1])
      assert {404, _headers, body} = read_beside(context, encoded)
      refute body =~ "SECRET"
    end

    # The same URL does serve what the page is made of.
    for name <- ["report.html", "report.css"],
        do: assert_page_file(read_beside(context, name), context, name)

    context
  end

  step "{string} itself is served under the same URL", %{args: [name]} = context do
    assert_page_file(read_beside(context, name), context, name)
    assert_page_file(Mc.request(context.mc, :get, asset_url!(context)), context, name)
    context
  end

  step "the MC serves {string} and the files next to it", %{args: [name]} = context do
    assert_page_file(Mc.request(context.mc, :get, asset_url!(context)), context, name)

    for {beside, _bytes} <- context.page_files,
        do: assert_page_file(read_beside(context, beside), context, beside)

    context
  end

  step "an absolute media path outside the project is served as that one file only", context do
    page = host_file(context, "summary.html", "<h1>Summary</h1>")
    File.write!(Path.join(Path.dirname(page), "summary.css"), "h1 { color: teal }")

    context =
      create_url(context, %{
        "_tag" => "draft-workspace-file",
        "cwd" => root(context),
        "path" => page
      })

    assert {200, _headers, "<h1>Summary</h1>"} =
             Mc.request(context.mc, :get, asset_url!(context))

    # Neither the file beside it nor the project's own.
    for name <- ["summary.css", "report.css"],
        do: assert({404, _headers, _body} = read_beside(context, name))

    # A file that is not media is not served from out there.
    {:ok, _} = File.copy(page, page <> ".txt")

    assert {{:error, "Only media files are served.", _}, _context} =
             rpc(context, "assets.createUrl", %{
               "resource" => %{
                 "_tag" => "draft-workspace-file",
                 "cwd" => root(context),
                 "path" => page <> ".txt"
               }
             })

    context
  end

  # --- image sizes -------------------------------------------------------------------------

  step ~r/^the project holds a (?<format>PNG|GIF|WebP|JPEG whose metadata is large) image$/,
       %{args: [format]} = context do
    extension = %{"PNG" => ".png", "GIF" => ".gif", "WebP" => ".webp"}[format] || ".jpg"
    project_image(context, "picture" <> extension, image(format, 640, 480), {640, 480})
  end

  step "the project holds a JPEG photo whose metadata says it is rotated a quarter turn",
       context do
    project_image(context, "photo.jpg", jpeg(exif(6), 4032, 3024), {4032, 3024})
  end

  step ~r/^the project holds (?<file>an SVG image|a PNG whose header is cut short|a file named like an image that is not one)$/,
       %{args: [file]} = context do
    case file do
      "an SVG image" ->
        svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"/>)
        project_image(context, "drawing.svg", svg)

      "a PNG whose header is cut short" ->
        project_image(context, "cut.png", binary_part(image("PNG", 640, 480), 0, 20))

      "a file named like an image that is not one" ->
        project_image(context, "fake.png", "These are words, and no picture at all.")
    end
  end

  step "the answer carries the image's width and height in pixels", context do
    {width, height} = context.image_size
    assert_dimensions(context, width, height)
  end

  step "the width and height are swapped from those stored in the file", context do
    {width, height} = context.image_size
    assert_dimensions(context, height, width)
  end

  step "the answer carries no width and height", context do
    assert {:ok, answer} = context.asset
    refute Map.has_key?(answer, "imageDimensions")
    context
  end

  step "the HAL-C2 home is reached through a symbolic link", context do
    link = Path.join(host_dir(context), "home")
    File.ln_s!(HalC2.Paths.data_dir() |> Path.dirname(), link)
    World.put_app_env(:home, link)
    assert HalC2.Workspace.real(HalC2.Attachments.dir()) != HalC2.Attachments.dir()
    context
  end

  step "a thread has a PNG image attachment of {int} by {int} pixels",
       %{args: [width, height]} = context do
    image = upload!(context, "image", "shot.png", "image/png", image("PNG", width, height))
    context = send_message(context, [image])
    assert {:ok, _} = context.reply
    [claimed] = message(context)["attachments"]
    Map.put(context, :claimed, claimed)
  end

  step(
    "the answer carries the width {int} and the height {int}",
    %{args: [width, height]} = context,
    do: assert_dimensions(context, width, height)
  )

  # --- the icons kept ------------------------------------------------------------------------

  step "a client asked for the icon of an application the host does not have", context do
    context = context |> mac() |> ask_icon("Nowhere")
    assert {404, _headers, _body} = context.response
    assert Enum.any?(mac_calls(context), &(&1 =~ ~r/^mdfind\t.*Nowhere/))
    Map.put(context, :searched, mac_calls(context))
  end

  step("a client asks for that icon again within the hour", context,
    do: ask_icon(context, "Nowhere")
  )

  step "the MC answers not found without searching the host again", context do
    assert {404, _headers, _body} = context.response
    assert mac_calls(context) == context.searched
    context
  end

  step "an icon that was found is rebuilt if its converted picture was deleted", context do
    bundle = mac_app(context, "Sample.app", "", [{"AppIcon.icns", "app-icon-bytes"}])
    set_spotlight(context, [bundle], ["2026-01-01"])
    converted = Path.join(HalC2.Paths.cache_dir(), "native-app-icons")
    conversions = fn -> Enum.count(mac_calls(context), &String.starts_with?(&1, "sips\t")) end

    # Found, and then kept: asked twice, converted once.
    for _ <- 1..2 do
      assert {200, _headers, "app-icon-bytes"} = ask_icon(context, "Sample").response
      assert conversions.() == 1
    end

    assert [picture] = Path.wildcard(Path.join(converted, "*.png"))
    File.rm!(picture)
    assert {200, _headers, "app-icon-bytes"} = ask_icon(context, "Sample").response
    assert conversions.() == 2
    assert [^picture] = Path.wildcard(Path.join(converted, "*.png"))
    context
  end

  defp ask_icon(context, name) do
    app = %{"_tag" => "display-name", "displayName" => name}
    context = icon_url(context, app)
    read(context, asset_url!(context))
  end
end

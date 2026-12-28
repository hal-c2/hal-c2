defmodule HalC2.PairTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, home)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)

    %{home: home}
  end

  test "minting ahead of a first start makes the store's directory", %{home: home} do
    refute File.exists?(home)

    assert {:ok, [link, _expires]} = HalC2.Pair.command(["http://127.0.0.1:3780"])
    assert String.starts_with?(link, "http://127.0.0.1:3780/pair#token=")
    assert File.exists?(Path.join(home, "hal-c2.sqlite"))
  end

  test "a refused address is echoed without its credentials" do
    assert {:error, message} = HalC2.Pair.command(["http://user:pass@127.0.0.1:3780"])
    assert message =~ "BASE_URL must be an http or https address"
    refute message =~ "user:pass"
    assert message =~ "redacted@127.0.0.1"
  end

  test "addresses that parse leniently are refused before any token is minted", %{home: home} do
    for address <- [
          "http://host:abc",
          "http://host:",
          "http://host:/path",
          "http://[::1]:",
          "http://[::1]3780",
          "http://host/%zz",
          "http://host/%2",
          "http://exa|mple.com",
          "http://host/\e[31mred"
        ] do
      assert {:error, message} = HalC2.Pair.command([address]), address
      assert message =~ "BASE_URL must be an http or https address", address
      refute message =~ "\e", address
    end

    refute File.exists?(Path.join(home, "hal-c2.sqlite"))
  end

  test "a non-UTF-8 argument is a refusal, not a crash", %{home: home} do
    assert {:error, message} = HalC2.Pair.command([<<0xFF, 0xFE>>])
    assert message =~ "BASE_URL must be an http or https address"
    assert message =~ "(withheld)"
    refute File.exists?(Path.join(home, "hal-c2.sqlite"))
  end

  test "a store that cannot be made is a one-line refusal, not a stack trace", %{tmp_dir: dir} do
    blocker = Path.join(dir, "blocker")
    File.write!(blocker, "a file, not a directory")
    Application.put_env(:hal_c2, :home, Path.join(blocker, "home"))

    assert {:error, message} = HalC2.Pair.command(["http://127.0.0.1:3780"])
    assert message =~ "Could not create a pairing token in"
  end

  test "a refused option is named, but echoed printable-only" do
    assert {:error, message} = HalC2.Pair.command(["--tailscale-serve-port=foo"])
    assert message =~ "--tailscale-serve-port=foo"

    assert {:error, message} = HalC2.Pair.command(["--tailscale-serve-port=\e[31mred"])
    assert message =~ "--tailscale-serve-port="
    refute message =~ "\e"
  end

  test "a refused address echoes neither scheme-less credentials nor a token in its query or fragment" do
    for {address, secret} <- [
          {"user:pass@127.0.0.1:3780", "user:pass"},
          {"https://box.example/?token=s3cret", "s3cret"},
          {"https://box.example/#s3cret", "s3cret"}
        ] do
      assert {:error, message} = HalC2.Pair.command([address]), address
      assert message =~ "BASE_URL must be an http or https address", address
      refute message =~ secret, address
    end
  end

  test "pairing the installed MC over Tailscale refuses a mapping that fronts the caller's MC",
       %{tmp_dir: dir} do
    caller_port = fake_mc("caller-id")
    {installed, _port} = cross_profile(dir, fn _ -> "http://127.0.0.2:#{caller_port}" end)

    assert {:error, message} = HalC2.Pair.command(["--release", "--tailscale"])
    assert message =~ "whose identity could not be verified as this one"
    refute File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
  end

  test "pairing the installed MC over Tailscale reuses a mapping that fronts it under another address",
       %{tmp_dir: dir} do
    {installed, _port} = cross_profile(dir, &"http://127.0.0.2:#{&1}")

    assert {:ok, [link, _expires, _note]} = HalC2.Pair.command(["--release", "--tailscale"])
    assert link =~ "https://box.tail.ts.net/pair#token="
    assert File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
  end

  test "a mint that fails after a Tailscale publish names the mapping left in place",
       %{tmp_dir: dir} do
    {installed, _port} = cross_profile(dir, &"http://127.0.0.2:#{&1}")

    # The installed MC's store cannot be opened: a directory stands in its place.
    File.mkdir_p!(Path.join(installed.data, "hal-c2.sqlite"))

    assert {:error, message} = HalC2.Pair.command(["--release", "--tailscale"])
    assert message =~ "Could not create a pairing token in"
    assert message =~ "Tailscale Serve on HTTPS port 443 maps to this MC and stays published"
    assert message =~ "`tailscale serve --https=443 off`"
  end

  test "a mapping answered from a non-loopback target is not reused on its word alone",
       %{tmp_dir: dir} do
    # The target answers with the installed MC's (public) id, but it is not a
    # loopback alias of the listener being published: its say-so is not proof.
    {installed, _port} = cross_profile(dir, &"http://0.0.0.0:#{&1}")

    assert {:error, message} = HalC2.Pair.command(["--release", "--tailscale"])
    assert message =~ "whose identity could not be verified as this one"
    refute File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
  end

  test "a stale record with a live pid does not pass for a running installed MC",
       %{tmp_dir: dir} do
    {installed, _port} = cross_profile(dir, &"http://127.0.0.2:#{&1}")

    # The record's pid (this test's) is alive, but nothing at its origin
    # answers as an MC: a listener that never replies.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, dead_port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)

    record_path = Path.join(installed.state, "server-runtime.json")
    record = record_path |> File.read!() |> JSON.decode!()

    File.write!(
      record_path,
      JSON.encode!(%{record | "origin" => "http://127.0.0.1:#{dead_port}"})
    )

    assert {:error, message} = HalC2.Pair.command(["--release"])
    assert message =~ "not running"
    refute File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
  end

  describe "an installed MC that is on its way" do
    setup %{tmp_dir: dir} do
      home = {:mc, Path.join(dir, "chosen")}
      Application.put_env(:hal_c2, :home, home)
      dirs = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home())
      File.mkdir_p!(dirs.data)
      test = self()

      # The command says once what it waits for, and only then does the MC come up.
      World.put_app_env(:pair_waiting, fn text ->
        send(test, {:waiting, text})
        File.mkdir_p!(dirs.state)
        # It has made its store by the time it answers.
        [] = HalC2.Auth.pairing_links(Path.join(dirs.data, "hal-c2.sqlite"))
        speaks(dirs, HalC2.Environment.protocol(), %{})
      end)

      %{dirs: dirs}
    end

    test "holds its home while it starts, and is waited for", %{dirs: dirs} do
      hold(dirs)

      assert {:ok, [link, _expires]} = HalC2.Pair.command(["--release"])
      assert_received {:waiting, "Waiting for the MC on " <> _}
      refute_received {:waiting, _}

      record = JSON.decode!(File.read!(Path.join(dirs.state, "server-runtime.json")))
      assert String.starts_with?(link, record["origin"] <> "/pair#token=")
    end

    test "is not waited for past the limit, and nothing is written", %{dirs: dirs} do
      hold(dirs)
      World.put_app_env(:pair_wait_ms, 0)

      assert {:error, message} = HalC2.Pair.command(["--release"])
      assert message =~ "Waited 0 seconds for the MC on #{dirs.data} to start"
      refute File.exists?(Path.join(dirs.data, "hal-c2.sqlite"))
    end

    test "is one the desktop app is updating, until the install is too old to be running",
         %{dirs: dirs} do
      install = Path.join([dirs.data, "upgrades", "desktop-install.json"])
      File.mkdir_p!(Path.dirname(install))
      File.write!(install, "{}")
      File.touch!(install, System.os_time(:second) - 3_600)

      assert {:error, message} = HalC2.Pair.command(["--release"])
      assert message =~ "No running server was found"
      refute_received {:waiting, _}

      File.touch!(install)
      assert {:ok, [_link, _expires]} = HalC2.Pair.command(["--release"])
      assert_received {:waiting, "Waiting for the HAL-C2 desktop app to install" <> _}
    end

    test "is none where the lock was left by one that ended", %{dirs: dirs} do
      assert HalC2.HomeLock.with_lock(HalC2.HomeLock.path(dirs.data), fn -> :held end) == :held

      assert {:error, message} = HalC2.Pair.command(["--release"])
      assert message =~ "No running server was found"
      refute_received {:waiting, _}
    end

    # Another connection's exclusive transaction, as another process's is.
    defp hold(dirs) do
      {:ok, db} = Exqlite.Sqlite3.open(HalC2.HomeLock.path(dirs.data))
      :ok = Exqlite.Sqlite3.execute(db, "BEGIN EXCLUSIVE")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
    end
  end

  # The command it suggests names the same variable that chose the home, so following it
  # pairs with what it starts.
  for {kind, var} <- [root: "HAL_C2_HOME", mc: "HAL_C2_MC_HOME"] do
    test "a chosen #{kind} home with no server running names #{var} in the start command",
         %{tmp_dir: dir} do
      chosen = Path.join(dir, "chosen")
      Application.put_env(:hal_c2, :home, {unquote(kind), chosen})

      assert {:error, message} = HalC2.Pair.command(["--release"])
      assert message =~ "No running server was found"
      assert message =~ "`#{unquote(var)}=#{chosen} hal-c2-service`"
      refute File.exists?(chosen)
    end
  end

  # The command names the home's own bytes, whatever they are: quoted while they print,
  # escaped byte by byte when one would not, never the `?` the message shows.
  test "the start command names a home that needs quoting exactly", %{tmp_dir: dir} do
    for {name, word} <- [
          {"équipe d'été", "'#{dir}/équipe d'\\''été'"},
          {"a\ebad", "$'#{dir}/a\\x1bbad'"},
          {<<"bad", 0xFF>>, "$'#{dir}/bad\\xff'"}
        ] do
      chosen = Path.join(dir, name)
      Application.put_env(:hal_c2, :home, {:mc, chosen})

      assert {:error, message} = HalC2.Pair.command(["--release"])
      assert [_, command] = Regex.run(~r/Start one with `([^`]+)`/, message)
      assert command == "HAL_C2_MC_HOME=#{word} hal-c2-service"
      refute message =~ "\e"
      # The shell reads the word back as the home itself.
      assert {^chosen, 0} = System.cmd("bash", ["-c", "printf %s " <> word])
    end
  end

  test "a mapping is not blessed when neither side has an identity to check", %{tmp_dir: dir} do
    # The installed MC's identity file is empty and it answers "" at its
    # origin, as does the mapping's target: "" must not match "".
    {installed, _port} = cross_profile(dir, &"http://127.0.0.2:#{&1}", "")

    # Refused before any Serve check now: an installed MC whose origin does
    # not answer with an identity does not pass for running either.
    assert {:error, message} = HalC2.Pair.command(["--release", "--tailscale"])
    assert message =~ "not running"
    refute File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
  end

  describe "an MC that speaks another protocol" do
    test "is refused with its own pairing command, and nothing is written", %{tmp_dir: dir} do
      {installed, _port} = cross_profile(dir, fn _ -> nil end)
      command = "/opt/hal c2/bin/hal-c2-service pair"
      speaks(installed, 2, %{"pairCommand" => command})
      before = written(dir)

      for args <- [[], ["--json"], ["--tailscale"]] do
        assert {:error, message} = HalC2.Pair.command(["--release" | args])
        assert message =~ "speaks protocol 2, and this command protocol 3"
        assert message =~ "`#{command}`"
      end

      assert written(dir) == before
    end

    test "that does not say how it was started is named by its home", %{tmp_dir: dir} do
      {_installed, _port} = cross_profile(dir, fn _ -> nil end)
      home = Path.join(dir, "Ana's MC")
      Application.put_env(:hal_c2, :home, {:mc, home})
      dirs = HalC2.Paths.mc_dirs({:mc, home}, System.get_env(), HalC2.Paths.user_home())
      File.mkdir_p!(dirs.state)

      # A command that would write to the terminal is no command to show.
      for extra <- [%{}, %{"pairCommand" => "\e[31mrm"}] do
        speaks(dirs, 4, extra)
        assert {:error, message} = HalC2.Pair.command([])
        assert message =~ "`hal-c2-service pair --home-dir '#{dir}/Ana'\\''s MC'`"
        refute message =~ "\e"
      end
    end
  end

  describe "what the command prints" do
    @link "https://box.tail.ts.net/pair#token=K7QX2MRP9TWC"

    test "is the link alone where standard output is captured" do
      assert [{:stdio, @link} | notes] = HalC2.Pair.show([@link, "Expires soon"], nil)
      assert notes == [{:stderr, "Expires soon"}]
    end

    test "is the link, its code and a QR code on a terminal wide enough for it" do
      {:ok, width, drawn} = HalC2.QrCode.draw(@link)

      assert HalC2.Pair.show([@link, "Expires soon"], width) ==
               for(
                 text <- [@link, "Expires soon", "Pairing code K7QX2MRP9TWC", drawn],
                 do: {:stdio, text}
               )

      printed = HalC2.Pair.show([@link], width - 1)
      assert {:stdio, message} = List.last(printed)
      assert message =~ "QR code is #{width} columns wide and this window #{width - 1}"
      refute inspect(printed) =~ "█"
    end

    test "is JSON as it is, wherever it goes" do
      # A label is the user's own text, a link's included.
      json = ~s({"label":"https://a.example/pair#token=x","token":"y"})

      for columns <- [nil, 200],
          do: assert(HalC2.Pair.show([json], columns) == [{:stdio, json}])
    end

    test "shares standard output with no log line, and the log gets its output back" do
      {:ok, %{config: %{type: :standard_io}}} = :logger.get_handler_config(:default)

      {during, 7} =
        HalC2.Pair.logging_to_stderr(fn ->
          {:ok, handler} = :logger.get_handler_config(:default)
          {handler.config.type, 7}
        end)

      assert during == :standard_error
      assert {:ok, %{config: %{type: :standard_io}}} = :logger.get_handler_config(:default)
    end

    # Upstream #30898.
    test "only errors are logged beside output a script reads, and the level is put back" do
      level = Logger.level()

      assert {:error, :standard_error} =
               HalC2.Pair.logging_errors_only(fn ->
                 {:ok, handler} = :logger.get_handler_config(:default)
                 {Logger.level(), handler.config.type}
               end)

      assert Logger.level() == level

      assert catch_throw(HalC2.Pair.logging_errors_only(fn -> throw(:stopped) end)) == :stopped
      assert Logger.level() == level
    end
  end

  # The MC `dirs` belongs to, answering with `protocol`; its record gains `extra`.
  defp speaks(dirs, protocol, extra) do
    {origin, _log} =
      HalC2.Test.FakeHttp.start(%{
        "/.well-known/hal-c2/environment" =>
          {200, %{"environmentId" => "installed-id", "orchestrationProtocolVersion" => protocol}}
      })

    record = %{
      "version" => 1,
      "pid" => String.to_integer(System.pid()),
      "port" => URI.parse(origin).port,
      "origin" => origin,
      "startedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    File.write!(
      Path.join(dirs.state, "server-runtime.json"),
      JSON.encode!(Map.merge(record, extra))
    )
  end

  defp written(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), File.regular?(path) do
      {path, File.read!(path)}
    end
  end

  # A caller in the dev profile (`HalC2.Environment.id/0` answers "caller-id")
  # and an installed MC under a fake user home: its runtime record, its
  # "installed-id" identity file, and a fake answering as it at its recorded
  # origin. Tailscale Serve on 443 already maps to `mapping_target` of the
  # installed MC's port. Returns the installed MC's dirs and port.
  defp cross_profile(dir, mapping_target, installed_id \\ "installed-id") do
    vars =
      ~w(HOME HAL_C2_HOME HAL_C2_MC_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME)

    saved = for name <- vars, do: {name, System.get_env(name)}
    caller_id = :persistent_term.get({HalC2.Environment, :id}, nil)

    on_exit(fn ->
      for {name, value} <- saved do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end

      if caller_id,
        do: :persistent_term.put({HalC2.Environment, :id}, caller_id),
        else: :persistent_term.erase({HalC2.Environment, :id})
    end)

    for name <- vars -- ["HOME"], do: System.delete_env(name)
    System.put_env("HOME", Path.join(dir, "user"))
    Application.put_env(:hal_c2, :home, :dev)
    :persistent_term.put({HalC2.Environment, :id}, "caller-id")

    installed_port = fake_mc(installed_id)
    dirs = HalC2.Paths.mc_dirs(nil, System.get_env(), HalC2.Paths.user_home())
    File.mkdir_p!(dirs.state)
    File.mkdir_p!(dirs.data)
    File.write!(Path.join(dirs.data, "environment-id"), "#{installed_id}\n")

    record = %{
      "version" => 1,
      "pid" => String.to_integer(System.pid()),
      "port" => installed_port,
      "origin" => "http://127.0.0.1:#{installed_port}",
      "startedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    File.write!(Path.join(dirs.state, "server-runtime.json"), JSON.encode!(record))

    HalC2.Test.TailnetFront.join(dir, "box.tail.ts.net", %{
      "serve" => %{"box.tail.ts.net:443" => mapping_target.(installed_port)}
    })

    {dirs, installed_port}
  end

  # A loopback HTTP server answering every request as an MC whose environment
  # id is `id`. Returns its port.
  defp fake_mc(id) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    body = JSON.encode!(%{"environmentId" => id})

    response =
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body

    {:ok, _pid} = Task.start(fn -> serve_fake(listen, response) end)
    on_exit(fn -> :gen_tcp.close(listen) end)
    port
  end

  defp serve_fake(listen, response) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        _ = :gen_tcp.recv(socket, 0, 5_000)
        :ok = :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)
        serve_fake(listen, response)

      {:error, _} ->
        :ok
    end
  end

  test "a lifetime of zero is refused however it is written" do
    for ttl <- ["0s", "00s", "000m"] do
      assert {:error, message} = HalC2.Pair.command(["--ttl", ttl])
      assert message =~ "`--ttl` is a count and a unit"
    end
  end
end

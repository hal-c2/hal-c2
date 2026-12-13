defmodule HalC2.PairTest do
  use ExUnit.Case, async: false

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
    assert String.starts_with?(link, "http://127.0.0.1:3780/?token=")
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
    assert link =~ "https://box.tail.ts.net/?token="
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
    tailscale = Application.get_env(:hal_c2, :tailscale_command)

    on_exit(fn ->
      for {name, value} <- saved do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end

      if caller_id,
        do: :persistent_term.put({HalC2.Environment, :id}, caller_id),
        else: :persistent_term.erase({HalC2.Environment, :id})

      if tailscale,
        do: Application.put_env(:hal_c2, :tailscale_command, tailscale),
        else: Application.delete_env(:hal_c2, :tailscale_command)
    end)

    # The interpreter the fake Tailscale runs under, found before HOME moves: a
    # version manager's shim (mise's) refuses to run under a home it doesn't trust.
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])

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

    state = Path.join(dir, "tailscale.json")

    File.write!(
      state,
      JSON.encode!(%{
        "self" => %{"DNSName" => "box.tail.ts.net."},
        "serve" => %{"box.tail.ts.net:443" => mapping_target.(installed_port)}
      })
    )

    Application.put_env(:hal_c2, :tailscale_command, [
      "env",
      "FAKE_TAILSCALE_STATE=#{state}",
      String.trim(python),
      Path.expand("../support/fake_tailscale.py", __DIR__)
    ])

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

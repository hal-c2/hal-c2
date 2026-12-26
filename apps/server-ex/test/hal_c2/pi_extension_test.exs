defmodule HalC2.PiExtensionTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.{Dispatcher, Env}

  @moduletag :tmp_dir

  test "the Pi extension carries the same orchestration instructions every provider gets", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    source = HalC2.Pi.extension_path() |> File.read!()

    assert source =~ JSON.encode!(HalC2.Mcp.instructions())
    refute source =~ "__HAL_C2_INSTRUCTIONS__"
  end

  # An unsandboxed code review's server (`HalC2.Mcp.kept_to/1`) has its plugin's tools
  # alone, so the extension adds no orchestration instructions for it.
  test "a Pi kept to its plugin's tools is told so, and an ordinary one is not", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    server = %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"}

    flag = fn mcp ->
      {:ok, _argv, env} = HalC2.Pi.launch("pi", mcp: mcp)
      Map.new(env)["HAL_C2_MCP_PLUGIN_TOOLS"]
    end

    assert flag.(Map.put(server, :report, true)) == "1"
    assert flag.(server) == ""
    assert flag.(nil) == ""
    assert File.read!(HalC2.Pi.extension_path()) =~ ~s(HAL_C2_MCP_PLUGIN_TOOLS === "1")
  end

  test "an untrusted workspace disables discovered extensions and MCP but keeps HAL-C2's", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    assert {:ok, argv, _env} = HalC2.Pi.launch("pi", trusted: false)
    assert "--no-extensions" in argv
    assert "--no-mcp" in argv
    assert "--no-context-files" in argv
    assert "--no-prompt-templates" in argv
    assert "--no-skills" in argv

    extension = Enum.find_index(argv, &(&1 == "--extension"))
    disabled = Enum.find_index(argv, &(&1 == "--no-extensions"))
    assert disabled < extension
    assert Enum.at(argv, extension + 1) == HalC2.Pi.extension_path()

    assert {:ok, trusted, _env} = HalC2.Pi.launch("pi")
    refute "--no-mcp" in trusted
  end

  # Pi keeps its own project trust (a folder approved before, or `defaultProjectTrust`),
  # which `--no-approve` overrides for the run; the user's `--approve` does not undo it.
  test "an untrusted workspace has Pi ignore project-local files over the user's --approve", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    start_supervised!(HalC2.Settings)
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"pi" => %{"launchArgs" => "--approve --name -a"}}},
        version
      )

    assert {:ok, argv, _env} = HalC2.Pi.launch("pi", trusted: false)
    assert "--no-approve" in argv
    refute "--approve" in argv
    assert ["--name", "-a"] in Enum.chunk_every(argv, 2, 1, :discard)

    assert {:ok, trusted, _env} = HalC2.Pi.launch("pi")
    assert "--approve" in trusted
    refute "--no-approve" in trusted
  end

  # `--no-approve` arrived in Pi 0.79.0; HAL-C2's floor (0.80.5) is above it.
  test "an untrusted launch below the Pi floor is refused naming the floor, a trusted one is not",
       %{tmp_dir: dir} do
    id = "pi"
    key = {HalC2.Acp, id, :pi_checked}
    installed([pi = pi(dir, "bin/pi", "", Path.join(dir, "ran"))])

    assert {:ok, _argv, _env} = HalC2.Pi.launch(id, trusted: false)

    for {version, below?} <- [
          {"0.79.0", true},
          {"0.80.4", true},
          {"0.80.5", false},
          {"1.7.0", false}
        ] do
      HalC2.PersistentTerm.put(key, {HalC2.ProviderCli.identity(pi), version})

      assert {:ok, _, _} = HalC2.Pi.launch(id, trusted: true)

      if below? do
        assert {:error, "Pi #{version} is unsupported. Update to Pi 0.80.5 or newer."} ==
                 HalC2.Pi.launch(id, trusted: false)
      else
        assert {:ok, argv, _} = HalC2.Pi.launch(id, trusted: false)
        assert "--no-approve" in argv
      end
    end
  end

  # The version is that of the program the check ran, so it says nothing of another one.
  test "the Pi floor is that of the program being started", %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)
    HalC2.Settings.update(fn _ -> %{"providers" => %{"pi" => %{"enabled" => true}}} end)
    ran = Path.join(dir, "ran")
    untrusted = fn -> HalC2.Pi.launch("pi", trusted: false) end
    refused = {:error, "Pi 0.79.0 is unsupported. Update to Pi 0.80.5 or newer."}

    old = pi(dir, "old/pi", "0.79.0", ran)
    installed([old])
    assert :ok = HalC2.Acp.load(["pi"])
    checks = File.read!(ran)
    assert untrusted.() == refused

    # Another copy comes ahead of it, whose version nothing has read yet.
    new = pi(dir, "new/pi", "0.80.5", ran)
    installed([new, old])
    assert {:ok, [^new | _], _env} = untrusted.()

    # Read, it is allowed, which says nothing for the old one either.
    assert :ok = HalC2.Acp.load(["pi"])
    assert {:ok, [^new | _], _env} = untrusted.()

    # A file put in its place is another program too.
    pi(dir, "new/next", "0.79.0", ran)
    File.rename!(Path.join(dir, "new/next"), new)
    assert {:ok, [^new | _], _env} = untrusted.()
    assert :ok = HalC2.Acp.load(["pi"])
    before = File.read!(ran)
    assert before != checks
    assert untrusted.() == refused

    # Asking never runs it.
    for _ <- 1..3, do: untrusted.()
    assert File.read!(ran) == before

    # An instance with a PATH of its own runs, and is checked by, the one found there.
    installed([new])
    instance = %{"driver" => "pi", "enabled" => true}
    path = [%{"name" => "PATH", "value" => Dispatcher.path([Path.dirname(old)])}]

    HalC2.Settings.update(fn _ ->
      %{"providerInstances" => %{"own" => Map.put(instance, "environment", path)}}
    end)

    on_exit(fn -> HalC2.Acp.forget("own") end)
    pi(dir, "new/pi", "0.80.5", ran)
    assert :ok = HalC2.Acp.load(["own"])
    assert HalC2.Pi.launch("own", trusted: false) == refused
  end

  # The copies of Pi there are, in the order they are found, and none of mise's.
  defp installed(files) do
    Env.put_app(:provider_cli_mise, "/nonexistent/mise")
    Env.put_system("PATH", Dispatcher.path(Enum.map(files, &Path.dirname/1)))
    HalC2.ProviderCli.forget()

    on_exit(fn ->
      HalC2.Acp.forget("pi")
      HalC2.ProviderCli.forget()
    end)
  end

  # A Pi that only says its version, and notes in `ran` that it was asked by a launch.
  defp pi(dir, name, version, ran) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      "#!/bin/sh\necho x >> '#{ran}'\n[ \"$1\" = --version ] && echo #{version}\n"
    )

    File.chmod!(path, 0o755)
    path
  end
end

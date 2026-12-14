defmodule HalC2.PiExtensionTest do
  use ExUnit.Case, async: false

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
  test "an untrusted launch below the Pi floor is refused naming the floor, a trusted one is not" do
    id = "pi-floor-test"
    key = {HalC2.Acp, id, :version}
    on_exit(fn -> :persistent_term.erase(key) end)

    assert {:ok, _argv, _env} = HalC2.Pi.launch(id, trusted: false)

    for {version, below?} <- [
          {"0.79.0", true},
          {"0.80.4", true},
          {"0.80.5", false},
          {"1.7.0", false}
        ] do
      :persistent_term.put(key, version)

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
end

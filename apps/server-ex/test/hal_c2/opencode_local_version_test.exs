defmodule HalC2.Acp.OpenCode.LocalVersionTest do
  @moduledoc """
  An OpenCode instance whose server the user runs on this machine: what a refresh asks the
  installed CLI and that server, and when the server is found behind the CLI.
  """
  use ExUnit.Case, async: false

  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    start_supervised!(HalC2.Settings)
    on_exit(fn -> HalC2.Acp.forget("opencode") end)

    {url, log} =
      FakeHttp.start(%{
        "/provider" => {200, %{"all" => []}},
        "/global/health" => {200, %{"healthy" => true, "version" => "1.14.19"}}
      })

    # Logs each time it is asked for its version, which is what `version` holds.
    cli = Path.join(dir, "opencode")

    File.write!(cli, """
    #!/bin/sh
    echo "$@" >> '#{dir}/asked'
    cat '#{dir}/version'
    """)

    File.chmod!(cli, 0o755)
    install(dir, "1.14.19")
    configure(cli, url)
    %{cli: cli, url: url, log: log}
  end

  defp install(dir, version), do: File.write!(Path.join(dir, "version"), version)

  defp configure(cli, url) do
    opencode = %{"enabled" => true, "binaryPath" => cli, "serverUrl" => url}
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"providers" => %{"opencode" => opencode}}, version)
  end

  defp asked(dir),
    do: dir |> Path.join("asked") |> File.read!() |> String.split("\n", trim: true) |> length()

  defp paths(log), do: for(request <- FakeHttp.requests(log), do: request["path"])

  test "a refresh asks the CLI its version once, and the server only for its models",
       %{tmp_dir: dir, log: log} do
    for _ <- 1..3, do: assert(HalC2.Acp.periodic_check(["opencode"]) == [])

    assert HalC2.Acp.version("opencode") == "1.14.19"
    assert asked(dir) == 1
    assert paths(log) == ["/provider", "/provider", "/provider"]
  end

  test "a refresh by hand asks the CLI again, and the next ones keep its answer",
       %{tmp_dir: dir, log: log} do
    HalC2.Acp.periodic_check(["opencode"])
    install(dir, "1.15.0")
    HalC2.Acp.reload("opencode")
    assert HalC2.Acp.version("opencode") == "1.15.0"

    HalC2.Acp.periodic_check(["opencode"])
    assert HalC2.Acp.version("opencode") == "1.15.0"
    assert asked(dir) == 2
    assert Enum.uniq(paths(log)) == ["/provider"]
  end

  test "a CLI that did not say its version is asked again", %{tmp_dir: dir} do
    install(dir, "")
    HalC2.Acp.periodic_check(["opencode"])
    assert HalC2.Acp.version("opencode") == nil

    install(dir, "1.14.19")
    HalC2.Acp.periodic_check(["opencode"])
    assert HalC2.Acp.version("opencode") == "1.14.19"
  end

  test "a server is behind once the CLI was updated under it", %{tmp_dir: dir} do
    HalC2.Acp.reload("opencode")
    refute HalC2.Acp.server_behind?("opencode")

    install(dir, "1.15.0")
    HalC2.Acp.reload("opencode")
    assert HalC2.Acp.server_behind?("opencode")
  end

  test "an instance with no server on this machine has none behind", %{cli: cli, log: log} do
    for url <- ["", "http://opencode.invalid:4096"] do
      configure(cli, url)
      refute HalC2.Acp.server_behind?("opencode")
    end

    assert paths(log) == []
  end
end

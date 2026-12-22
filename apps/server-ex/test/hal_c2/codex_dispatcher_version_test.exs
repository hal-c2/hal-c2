defmodule HalC2.CodexDispatcherVersionTest do
  # A Codex behind Omarchy's account dispatcher is known by the CLI the dispatcher runs.
  use ExUnit.Case, async: false

  alias HalC2.Codex.Provider
  alias HalC2.ProviderCli
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  test "a Codex updated since it was read as broken is read again", %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)

    Env.put_app(:provider_compatibility, [
      %{
        "driver" => "codex",
        "halC2Range" => ">=0",
        "ranges" => [
          %{"range" => "<0.150.0", "status" => "broken"},
          %{"range" => ">=0.150.0", "status" => "supported"}
        ]
      }
    ])

    codex = script(dir, "bin/codex", "echo \"codex-cli $(cat '#{dir}/version')\"")
    dispatcher = script(dir, "omarchy/agent-accounts/bin/codex", "exec '#{codex}' \"$@\"")
    dirs = Enum.map([dispatcher, codex], &Path.dirname/1)
    Env.put_app(:codex_command, ["codex", "app-server"])
    Env.put_system("PATH", Enum.join(dirs ++ [System.get_env("PATH")], ":"))
    ProviderCli.forget()

    File.write!(Path.join(dir, "version"), "0.140.0")
    assert {"0.140.0", _} = Provider.broken_version("codex")

    File.write!(Path.join(dir, "version"), "0.160.0")
    assert Provider.broken_version("codex") == nil
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end
end

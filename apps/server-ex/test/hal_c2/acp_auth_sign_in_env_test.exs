defmodule HalC2.Acp.AuthSignInEnvTest do
  # Changes PATH and the release root for the whole VM.
  use ExUnit.Case, async: false

  alias HalC2.Acp.Auth

  setup do
    dir = Path.join(System.tmp_dir!(), "acp-sign-in-#{System.unique_integer([:positive])}")
    release = Path.join(dir, "release")

    for bin <- [Path.join(release, "bin"), Path.join(dir, "agent")] do
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "acme-login"), "#!/bin/sh\n")
      File.chmod!(Path.join(bin, "acme-login"), 0o755)
    end

    path = System.get_env("PATH")
    System.put_env("PATH", Path.join(release, "bin") <> ":" <> path)
    System.put_env("RELEASE_NODE", "hal_c2@here")
    Application.put_env(:hal_c2, :release_root, release)

    on_exit(fn ->
      System.put_env("PATH", path)
      System.delete_env("RELEASE_NODE")
      Application.delete_env(:hal_c2, :release_root)
      File.rm_rf!(dir)
    end)

    %{dir: dir, release: release}
  end

  test "the login command never resolves to, or inherits, the release's own", %{
    release: release
  } do
    {[program | args], env} =
      Auth.terminal_command(["acme-login"], [{"A", "1"}], %{
        "args" => ["--code", 1],
        "env" => %{"B" => "2"}
      })

    assert program == "acme-login"
    assert args == ["--code"]
    refute Map.has_key?(env, "RELEASE_NODE")
    refute env["PATH"] =~ release
    assert {env["A"], env["B"]} == {"1", "2"}
  end

  test "the login command is found on a PATH the agent passes", %{dir: dir} do
    agent = Path.join(dir, "agent")
    {[program], env} = Auth.terminal_command(["acme-login"], [{"PATH", agent}], %{})

    assert program == Path.join(agent, "acme-login")
    assert env["PATH"] == agent
  end
end

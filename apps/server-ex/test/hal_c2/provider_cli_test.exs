defmodule HalC2.ProviderCliTest do
  use ExUnit.Case, async: false

  alias HalC2.ProviderCli
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    dirs = for name <- ["one", "two"], do: Path.join(dir, name)
    Env.put_system("PATH", Enum.join(dirs ++ [System.get_env("PATH")], ":"))
    ProviderCli.forget()
    :ok
  end

  test "a copy replaced by a file of the same size and time is checked again", %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 1")
    second = cli(dir, "two/grok", "exit 0")
    File.touch!(first, 1_000_000_000)
    assert ProviderCli.command("grok", ["grok", "agent"]) == [second, "agent"]

    # As npm unpacks a release: every file has the same time.
    cli(dir, "one/new", "exit 0")
    File.rename!(Path.join(dir, "one/new"), first)
    File.touch!(first, 1_000_000_000)
    assert ProviderCli.command("grok", ["grok", "agent"]) == [first, "agent"]
  end

  test "a start that took too long, or was refused, is no reason to change copies",
       %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 0")
    second = cli(dir, "two/grok", "exit 0")
    argv = [first, "agent"]

    assert ProviderCli.failover("grok", argv, {:timeout, "initialize"}) == :none
    assert ProviderCli.failover("grok", argv, %{"message" => "Sign in first"}) == :none
    assert ProviderCli.command("grok", ["grok", "agent"]) == argv

    assert ProviderCli.failover("grok", argv, {:shutdown, {:exited, 1, "Error: gone"}}) == :next
    assert ProviderCli.command("grok", ["grok", "agent"]) == [second, "agent"]
    # A second start that began with the first copy moves on as well.
    assert ProviderCli.failover("grok", argv, {:shutdown, {:exited, 1, ""}}) == :next
  end

  test "the only copy is run without a check", %{tmp_dir: dir} do
    only = cli(dir, "one/grok", ~s(touch "#{dir}/checked"; exit 1))
    assert ProviderCli.command("grok", ["grok", "agent"]) == [only, "agent"]
    assert ProviderCli.status("grok", [only, "agent"]) == {:ok, ProviderCli.binary(only, [])}
    refute File.exists?(Path.join(dir, "checked"))
  end

  test "the mise copy comes right after Omarchy's dispatchers on the PATH", %{tmp_dir: dir} do
    mise = cli(dir, "mise/bin/claude", "exit 0")
    Env.put_app(:provider_cli_mise, cli(dir, "bin/mise", ~s(echo "#{mise}")))
    dispatchers = Path.join(dir, "omarchy/agent-accounts/bin")
    cli(dispatchers, "claude", "exit 0")
    Env.put_system("PATH", "#{dispatchers}:#{System.get_env("PATH")}")

    assert ["#{dispatchers}/claude"] == ProviderCli.command("claudeAgent", ["claude"])
    assert ProviderCli.target("#{dispatchers}/claude") == mise

    assert ProviderCli.dispatch_path("/project/bin:#{dispatchers}:/usr/bin") ==
             "/project/bin:#{dispatchers}:#{Path.dirname(mise)}:/usr/bin"

    assert ProviderCli.dispatch_path("/project/bin:/usr/bin") == "/project/bin:/usr/bin"
  end

  defp cli(dir, name, body) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end
end

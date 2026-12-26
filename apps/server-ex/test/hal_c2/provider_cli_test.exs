defmodule HalC2.ProviderCliTest do
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.Carried
  alias HalC2.ProviderCli
  alias HalC2.Test.{Dispatcher, Env}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    dirs = for name <- ["one", "two"], do: Path.join(dir, name)
    Env.put_system("PATH", Dispatcher.path(dirs))
    ProviderCli.forget()
    # What mise answers here is not where the tests after these find grok.
    on_exit(fn -> :persistent_term.erase({ProviderCli, :mise, "grok"}) end)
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
    started = ProviderCli.starting("grok", [first, "agent"])

    assert ProviderCli.failover(started, {:timeout, "initialize"}) == :none
    assert ProviderCli.failover(started, %{"message" => "Sign in first"}) == :none
    assert runs() == first

    assert ProviderCli.failover(started, died("gone")) == :next
    assert runs() == second
    # A second start that began with the first copy moves on as well.
    assert ProviderCli.failover(started, died("")) == :next
  end

  test "a start that opens counts for the copy it ran, though another start passed it over",
       %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 0")
    second = cli(dir, "two/grok", "exit 0")
    [one, other] = for _ <- 1..2, do: ProviderCli.starting("grok", [first, "agent"])

    assert ProviderCli.failover(other, died("out of memory")) == :next
    assert runs() == second
    ProviderCli.worked(one)
    assert runs() == first
    assert ProviderCli.failure(first) == nil
  end

  test "a copy that opened a session and then dies as it starts has to prove itself again",
       %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 0")
    cli(dir, "two/grok", "exit 0")
    started = ProviderCli.starting("grok", [first, "agent"])
    assert ProviderCli.unproven?(started)
    ProviderCli.worked(started)
    refute ProviderCli.unproven?(started)

    assert ProviderCli.failover(started, died("gone")) == :next
    ProviderCli.forget()
    assert runs() == first
    assert ProviderCli.unproven?(ProviderCli.starting("grok", [first, "agent"]))
  end

  test "a copy updated while it started is not blamed for the old one's end", %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 0")
    cli(dir, "two/grok", "exit 0")
    started = ProviderCli.starting("grok", [first, "agent"])

    cli(dir, "one/new", "exit 0 # updated")
    File.rename!(Path.join(dir, "one/new"), first)
    assert ProviderCli.failover(started, died("gone")) == :next
    assert runs() == first
    assert ProviderCli.failure(first) == nil

    # Nor does the old one's session say anything of the new one.
    ProviderCli.worked(started)
    assert ProviderCli.unproven?(ProviderCli.starting("grok", [first, "agent"]))
  end

  test "when every copy died as it started, the first runs on and the provider stays",
       %{tmp_dir: dir} do
    first = cli(dir, "one/grok", "exit 0")
    second = cli(dir, "two/grok", "exit 0")

    assert "grok" |> ProviderCli.starting([first]) |> ProviderCli.failover(died("no disk")) ==
             :next

    assert "grok" |> ProviderCli.starting([second]) |> ProviderCli.failover(died("no disk")) ==
             :none

    assert runs() == first
    assert ProviderCli.status("grok", [first, "agent"]) == {:ok, ProviderCli.binary(first, [])}
  end

  test "a copy passed over, and what mise said, are asked again after ten minutes",
       %{tmp_dir: dir} do
    clock = :counters.new(1, [])
    # The VM's own clock starts far below zero.
    :counters.put(clock, 1, -500_000_000)
    Env.put_app(:provider_cli_clock, fn -> :counters.get(clock, 1) end)
    :persistent_term.erase({ProviderCli, :mise, "grok"})

    first = cli(dir, "one/grok", ~s([ -f "#{dir}/mended" ] || exit 1))
    mise = Path.join(dir, "mise/bin/grok")
    Env.put_app(:provider_cli_mise, cli(dir, "bin/mise", ~s([ -f "#{mise}" ] && echo "#{mise}")))
    second = cli(dir, "two/grok", "exit 0")

    assert runs() == second
    File.touch!(Path.join(dir, "mended"))
    cli(dir, "mise/bin/grok", "exit 1")

    :counters.add(clock, 1, 10 * 60_000 - 1)
    assert runs() == second
    :counters.add(clock, 1, 1)
    assert runs() == first
    # Mise named its copy this time, which does not work.
    assert {:ok, %{"skipped" => skipped}} = ProviderCli.status("grok", [first, "agent"])
    assert skipped =~ "mise/bin/grok: exited with code 1"
  end

  test "mise is asked at the first look, whatever the clock says", %{tmp_dir: dir} do
    Env.put_app(:provider_cli_clock, fn -> 0 end)
    :persistent_term.erase({ProviderCli, :mise, "grok"})
    mise = cli(dir, "mise/bin/grok", "exit 0")
    Env.put_app(:provider_cli_mise, cli(dir, "bin/mise", ~s(echo "#{mise}")))
    cli(dir, "one/grok", "exit 0")
    assert runs() == mise
  end

  test "the only copy is run without a check", %{tmp_dir: dir} do
    only = cli(dir, "one/grok", ~s(touch "#{dir}/checked"; exit 1))
    assert ProviderCli.command("grok", ["grok", "agent"]) == [only, "agent"]
    assert ProviderCli.status("grok", [only, "agent"]) == {:ok, ProviderCli.binary(only, [])}
    refute File.exists?(Path.join(dir, "checked"))
  end

  test "Omarchy's dispatcher stays the program, whichever copy it runs", %{tmp_dir: dir} do
    dispatcher = dispatcher(dir, "claude")
    first = cli(dir, "one/claude", "exit 1")
    second = cli(dir, "two/claude", "exit 0")
    [one, two] = for path <- [first, second], do: Path.dirname(path)

    # Its own --version is no measure: it answers with whatever copy it finds first.
    assert ProviderCli.command("claudeAgent", ["claude"]) == [dispatcher]
    assert ProviderCli.target("claudeAgent", dispatcher) == second

    assert {:ok, %{"path" => path, "skipped" => _}} =
             ProviderCli.status("claudeAgent", [dispatcher])

    assert path == ProviderCli.binary(second, [])["path"]

    # Ahead of the project's own copy and the broken one, for this CLI alone.
    project = Path.dirname(cli(dir, "project/claude", "exit 0"))
    env = [{"A", "1"}, {"PATH", "/tools:#{Path.dirname(dispatcher)}:#{project}:#{one}:#{two}"}]

    assert ProviderCli.env([dispatcher], env) == [
             {"A", "1"},
             {"PATH", "/tools:#{Path.dirname(dispatcher)}:#{two}:#{project}:#{one}"}
           ]

    assert ProviderCli.env(["env", "-u", "B", dispatcher], env) ==
             ProviderCli.env([dispatcher], env)

    # A project's PATH on its way into the sandbox finds it too, under the name it travels by.
    carried = Carried.hide([{"PATH", "/project:#{one}:#{two}"}])

    assert ProviderCli.env([dispatcher], carried ++ env) ==
             Carried.hide([{"PATH", "/project:#{two}:#{one}"}]) ++
               ProviderCli.env([dispatcher], env)

    assert ProviderCli.env([second], env) == env
    assert ProviderCli.env(["git", "status"], env) == env
  end

  test "a dispatcher named as the binary path finds its CLI on the instance's own PATH",
       %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)

    dispatcher = dispatcher(dir, "claude")
    cli(dir, "one/claude", "echo one")
    own = Path.dirname(cli(dir, "own/claude", "echo own"))
    path = "#{Path.dirname(dispatcher)}:#{own}:#{Path.join(dir, "one")}:/usr/bin:/bin"

    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "work" => %{
            "driver" => "claudeAgent",
            "environment" => [%{"name" => "PATH", "value" => path}],
            "config" => %{"binaryPath" => dispatcher}
          }
        })
      )

    env = Enum.to_list(HalC2.Settings.instance_env("work"))
    assert ProviderCli.env([dispatcher], env) == env

    {:ok, %{reader: reader}} = HalC2.Subprocess.start([dispatcher], env: env, scope: false)
    assert_receive {:subprocess_lines, ^reader, ["own"]}, 5_000

    # Settings, an update and the check for a replaced file mean that copy too.
    own = Path.join(own, "claude")
    assert ProviderCli.target("work", dispatcher) == own
    assert ProviderCli.status("work", [dispatcher]) == {:ok, ProviderCli.binary(own, [])}
    assert HalC2.ProviderUpdates.executable("claudeAgent", "work") == own

    assert HalC2.Codex.Installation.fingerprint("work", [dispatcher]) ==
             HalC2.Codex.Installation.fingerprint("work", [own])

    # A project's PATH is no instance's: the copy that runs still goes ahead there.
    project = [{"PATH", path <> ":/project"}]
    assert ProviderCli.env([dispatcher], project) != project
  end

  test "a dispatcher with no CLI behind it is not shown as one", %{tmp_dir: dir} do
    dispatcher(dir, "claude")
    argv = ProviderCli.command("claudeAgent", ["claude"])
    assert ProviderCli.status("claudeAgent", argv) == nil
  end

  test "a dispatcher's program runs the chosen copy, with no other CLI's folder on its PATH",
       %{tmp_dir: dir} do
    mise = cli(dir, "mise/claude/claude", ~s(echo "mise $PATH"))
    codex = cli(dir, "mise/codex/codex", "exit 0")

    Env.put_app(
      :provider_cli_mise,
      cli(dir, "bin/mise", ~s([ "$2" = codex ] && echo "#{codex}" || echo "#{mise}"))
    )

    dispatcher = dispatcher(dir, "claude")
    cli(dir, "one/claude", "echo one")

    {:ok, %{reader: reader}} = HalC2.Subprocess.start([dispatcher], scope: false)
    assert_receive {:subprocess_lines, ^reader, ["mise " <> path]}, 5_000
    assert Path.dirname(mise) in String.split(path, ":")
    refute path =~ Path.dirname(codex)
  end

  test "a start through the dispatcher runs the copy it is judged by, whatever is chosen since",
       %{tmp_dir: dir} do
    dispatcher = dispatcher(dir, "claude")
    first = cli(dir, "one/claude", "[ \"$1\" = --version ] || echo one")
    second = cli(dir, "two/claude", "[ \"$1\" = --version ] || echo two")
    [one, other] = for _ <- 1..2, do: ProviderCli.starting("claudeAgent", [dispatcher])

    assert ProviderCli.failover(other, died("out of memory")) == :next
    assert ProviderCli.target("claudeAgent", dispatcher) == second

    {:ok, %{reader: reader}} = HalC2.Subprocess.start([dispatcher], cli: one, scope: false)
    assert_receive {:subprocess_lines, ^reader, ["one"]}, 5_000
    assert one.cli == first

    # A start that notes another CLI, as an agent's that runs through this one, does not.
    env = ProviderCli.env([dispatcher], [], %{cli: "/opt/bridge/agent", id: nil})
    assert env == ProviderCli.env([dispatcher], [])
  end

  defmodule Bare do
    # An agent sandbox's driver that shows what it was given and contains nothing.
    def proxy_port(_spec), do: 1

    def wrap(argv, env, %{test: test}) do
      send(test, {:wrapped, argv, Map.new(env)["PATH"]})
      argv
    end
  end

  test "a dispatcher in an agent sandbox runs the chosen copy", %{tmp_dir: dir} do
    dispatcher = dispatcher(dir, "claude")
    cli(dir, "one/claude", "exit 1")
    second = cli(dir, "two/claude", "[ \"$1\" = --version ] || echo two")

    spec = %{
      driver: Bare,
      hosts: [],
      endpoint: nil,
      ssh: false,
      review: false,
      provider: "claudeAgent",
      workspace: dir,
      writable: [],
      test: self()
    }

    {:ok, %{reader: reader}} =
      HalC2.Subprocess.start([dispatcher], contain: spec, scope: false)

    assert_receive {:wrapped, [^dispatcher], path}, 5_000
    assert [_dispatchers, chosen | _] = String.split(path, ":")
    assert chosen == Path.dirname(second)
    assert_receive {:subprocess_lines, ^reader, ["two"]}, 5_000
  end

  test "a one-off run past env -u takes the dispatcher to the chosen copy", %{tmp_dir: dir} do
    dispatcher = dispatcher(dir, "claude")
    cli(dir, "one/claude", "exit 1")
    cli(dir, "two/claude", "[ \"$1\" = --version ] || echo two")

    assert HalC2.TextGeneration.run_cli(["env", "-u", "B", dispatcher], dir, "") == {:ok, "two\n"}
  end

  # Omarchy's own, less the account: the next CLI of its name on the PATH.
  defp dispatcher(dir, name) do
    path = Dispatcher.write(dir, name)
    Env.put_system("PATH", "#{Path.dirname(path)}:#{System.get_env("PATH")}")
    path
  end

  defp runs, do: "grok" |> ProviderCli.command(["grok", "agent"]) |> hd()
  defp died(said), do: {:shutdown, {:exited, 1, if(said == "", do: "", else: "Error: #{said}")}}

  # A save between the caller's reading of the settings and this one must not mix the two.
  test "what an instance runs is told by the settings given, not by those saved since",
       %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)
    first = cli(dir, "one/grok", "exit 0")
    own = cli(dir, "own/grok", "exit 0")

    entry = &%{"providerInstances" => %{"work" => Map.put(&1, "driver", "grok")}}
    path = [%{"name" => "PATH", "value" => Path.dirname(own)}]

    all = [
      {entry.(%{}), first},
      {entry.(%{"config" => %{"binaryPath" => own}}), own},
      {Map.put(entry.(%{}), "providers", %{"grok" => %{"binaryPath" => own}}), own},
      {entry.(%{"environment" => path}), "grok"}
    ]

    for {saved, _} <- all, {given, runs} <- all do
      HalC2.Settings.update(fn _ -> saved end)
      assert {given, HalC2.Acp.binary_path("work", given)} == {given, runs}
    end
  end

  defp cli(dir, name, body) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end
end

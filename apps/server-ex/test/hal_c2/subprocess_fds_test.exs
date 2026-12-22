defmodule HalC2.SubprocessFdsTest do
  # hal-c2/hal-c2#3646: however the MC starts a program, it has its stdio and nothing
  # else. One of the port's pipes among its fds would pass to every helper it leaves, and
  # Exile sees no exit while one of those holds it (hal-c2/hal-c2#3301). In a sandbox:
  # `HalC2.ReviewLaunchTest`.
  use ExUnit.Case, async: false

  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.{Env, FakeSystemd, Shell}

  @moduletag capture_log: true

  setup do
    home = Path.join(System.tmp_dir!(), "fds#{System.unique_integer([:positive])}")
    Env.put_app(:home, home)
    if Process.whereis(Orphans) == nil, do: start_supervised!(Orphans)

    on_exit(fn ->
      FakeSystemd.uninstall!()
      Scopes.reset()
      File.rm_rf!(home)
    end)

    %{home: home}
  end

  @starts [
    {"unscoped", [scope: false]},
    {"unscoped, stderr kept", [scope: false, stderr_tail: true]},
    {"unscoped, stderr on stdout", [scope: false, stderr: :redirect_to_stdout]},
    {"agent", []},
    {"agent, stderr read", [stderr_prefix: "err: "]},
    {"durable", [durable: "fds"]},
    {"durable, stderr read", [durable: "fds", stderr_prefix: "err: "]}
  ]

  for {name, opts} <- @starts, scopes <- [:none, :fake] do
    test "a program has its stdio alone: #{name} (scopes: #{scopes})" do
      probe = if unquote(scopes) == :fake, do: :ok, else: {:error, "none here"}
      FakeSystemd.install!(probe: probe)
      stdio_alone(unquote(opts), unquote(scopes) == :fake)
    end
  end

  for {name, opts} <- @starts do
    @tag :systemd_scope
    test "a program has its stdio alone: #{name} (scopes: systemd's)", %{home: home} do
      Env.put_app(:scope_runner, :real)
      Scopes.reset()

      on_exit(fn ->
        with {:ok, units} <- Scopes.list(home), do: Enum.each(units, &Scopes.stop(&1, :kill))
      end)

      stdio_alone(unquote(opts), true)
    end
  end

  test "a program started through env has its stdio alone" do
    assert said(["env", "-u", "HAL_C2_NOT_SET"], scope: false) == "fds 0 1 2"
  end

  # Without a shell in between, no program starts at all: a refused start, which the device
  # hub and a sandbox report, not a program that exits 127 or 126 (nor a raise or an exit
  # of the caller, which is the hub's own server).
  test "a program that is not there, or may not be run, is a refused start", %{home: home} do
    File.mkdir_p!(home)
    plain = Path.join(home, "plain")
    File.write!(plain, "#!/bin/sh\n")
    File.chmod!(plain, 0o644)

    for program <- [Path.join(home, "absent"), "hal-c2-absent", plain] do
      assert Subprocess.start([program, "an argument"], scope: false) ==
               {:error, "command not found: #{inspect(program)}"}
    end
  end

  defp stdio_alone(opts, scopes?) do
    Env.put_app(:durable_programs, true)
    assert said([], opts, scopes? and Keyword.get(opts, :scope, true)) == "fds 0 1 2"
  end

  # What the program says of its fds, started through `launcher`.
  defp said(launcher, opts, scoped? \\ false) do
    argv = launcher ++ ["sh", "-c", Shell.fds() <> "; read _"]
    {:ok, sub} = Subprocess.start(argv, opts)
    assert is_binary(sub.scope) == scoped?
    assert is_map(sub.durable) == Keyword.has_key?(opts, :durable)
    reader = sub.reader
    assert_receive {:subprocess_lines, ^reader, [line]}, 10_000
    Subprocess.ack(sub)
    Subprocess.stop(sub)
    String.trim(line)
  end
end

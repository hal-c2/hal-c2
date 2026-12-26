defmodule HalC2.ReviewLaunchTest do
  @moduledoc """
  A review's program started the whole way: its scope, the nice prelude, the sandbox's
  driver and the program (hal-c2/hal-c2#3631). The review's environment blanks what the
  MC inherited of the user's session, which `systemd-run --user` needs to reach the user
  manager: blanked for it too, no scoped review started.
  """
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.{Bubblewrap, Proxy}
  alias HalC2.ReviewSandbox
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.{Dispatcher, Env, FakeSystemd}

  @moduletag capture_log: true

  # The session's variables as the program sees them, and whether it can reach the bus's
  # folder all the same. The folder is part of the script, not an argument: a launch shows
  # the program what its arguments name.
  defp report(runtime) do
    """
    echo "runtime=${XDG_RUNTIME_DIR-unset} bus=${DBUS_SESSION_BUS_ADDRESS-unset}"
    if [ -e #{HalC2.Test.Shell.sh(runtime)} ]; then echo reachable; else echo hidden; fi
    #{HalC2.Test.Shell.fds()}
    read _
    """
  end

  @bwrap (case Bubblewrap.check() do
            :ok -> false
            {:error, why} -> why
          end)
  @moduletag skip: @bwrap

  setup do
    dir = Path.join(System.tmp_dir!(), "rl#{System.unique_integer([:positive])}")
    checkout = Path.join(dir, "checkout")
    File.mkdir_p!(checkout)
    # A review asks the mise of the shims on its PATH, which are not to be the developer's.
    Env.put_system("PATH", Dispatcher.path([]))
    Env.put_app(:home, Path.join(dir, "mc"))
    Env.put_app(:agent_sandbox_socket_dir, Path.join(dir, "s"))
    if Process.whereis(Proxy) == nil, do: start_supervised!(Proxy)
    if Process.whereis(ReviewSandbox) == nil, do: start_supervised!(ReviewSandbox)
    if Process.whereis(Orphans) == nil, do: start_supervised!(Orphans)
    Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "test-key"})

    on_exit(fn ->
      FakeSystemd.uninstall!()
      Scopes.reset()
      File.rm_rf!(dir)
    end)

    thread = "review-launch-#{System.unique_integer([:positive])}"
    on_exit(fn -> ReviewSandbox.close(thread, nil, "code-review") end)

    {:ok, _} =
      ReviewSandbox.open(%{
        thread_id: thread,
        owner: "code-review",
        tier: "os",
        instance: "claudeAgent",
        checkout: checkout,
        minutes: 10,
        tokens: 1_000
      })

    {:ok, spec} =
      ReviewSandbox.for_turn(%{
        ids: %{thread: thread, driver: "claudeAgent", instance: "claudeAgent"}
      })

    %{dir: dir, spec: spec, thread: thread}
  end

  for {kind, durable?} <- [durable: true, owned: false] do
    test "a scoped review's #{kind} program starts, with none of the user's session", context do
      session(context.dir)
      FakeSystemd.install!()
      starts_without_session(context, unquote(durable?))
    end

    @tag :systemd_scope
    test "a review's #{kind} program starts in a real scope, with none of the user's session",
         context do
      Env.put_app(:scope_runner, :real)
      Scopes.reset()
      home = Application.get_env(:hal_c2, :home)

      on_exit(fn ->
        with {:ok, units} <- Scopes.list(home), do: Enum.each(units, &Scopes.stop(&1, :kill))
      end)

      starts_without_session(context, unquote(durable?))
    end
  end

  # A login session's variables, whatever this machine has.
  defp session(dir) do
    runtime = Path.join(dir, "run")
    File.mkdir_p!(runtime)

    for {name, value} <- [
          {"XDG_RUNTIME_DIR", runtime},
          {"DBUS_SESSION_BUS_ADDRESS", "unix:path=#{runtime}/bus"}
        ],
        do: Env.put_system(name, value)
  end

  defp starts_without_session(%{spec: spec, thread: thread}, durable?) do
    Env.put_app(:durable_programs, durable?)
    argv = ["sh", "-c", report(System.fetch_env!("XDG_RUNTIME_DIR"))]
    {:ok, sub} = Subprocess.start(argv, durable: thread, contain: spec)
    on_exit(fn -> if sub.scope, do: Scopes.stop(sub.scope, :kill) end)

    assert is_binary(sub.scope)
    assert is_map(sub.durable) == durable?
    assert heard(sub, []) == ["runtime=unset bus=unset", "hidden", "fds 0 1 2"]
    Subprocess.stop(sub)
  end

  # What the program wrote, up to its third line or its end.
  defp heard(_sub, [_, _, _ | _] = lines), do: lines

  defp heard(sub, lines) do
    receive do
      {:subprocess_lines, _, more} ->
        Subprocess.ack(sub)
        heard(sub, lines ++ more)

      {:subprocess_eof, _} ->
        lines
    after
      10_000 -> lines
    end
  end
end

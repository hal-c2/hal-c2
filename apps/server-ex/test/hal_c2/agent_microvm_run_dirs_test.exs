defmodule HalC2.AgentMicroVMRunDirsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.RunDirs
  alias HalC2.Test.{Env, FakeMicroVM}

  @moduletag :tmp_dir

  # In every request here, and never in a log.
  @secret "hunter2-token"

  setup %{tmp_dir: dir} do
    workspace = Path.join(dir, "workspace")
    File.mkdir_p!(workspace)
    # Short, since sockets lie in it.
    root = Path.join(System.tmp_dir!(), "r#{System.unique_integer([:positive])}")

    on_exit(fn ->
      File.chmod(root, 0o700)
      File.rm_rf!(root)
    end)

    Env.put_app(:home, Path.join(dir, "mc"))
    Env.put_app(:system_architecture, "x86_64-pc-linux-gnu")
    use_launcher(dir, :locking, root)
    {:ok, workspace: workspace, root: root, dir: dir}
  end

  for kind <- [:locking, :earlier] do
    test "a killed launch leaves nothing, and a running one keeps its folder (#{kind})",
         context do
      %{root: root, workspace: workspace, dir: dir} = context
      use_launcher(dir, unquote(kind), root)
      start_supervised!(RunDirs)
      launcher = FakeMicroVM.start(wrap(workspace))
      assert [folder] = File.ls!(root)

      FakeMicroVM.age(root)
      sweep()
      assert File.ls!(root) == [folder]

      FakeMicroVM.stop(launcher, :kill)
      FakeMicroVM.age(root)
      assert File.ls!(root) == [folder]
      sweep()
      assert File.ls!(root) == []
    end

    test "an MC's start spares running launches and removes the others (#{kind})", context do
      %{root: root, workspace: workspace, dir: dir} = context
      use_launcher(dir, unquote(kind), root)
      killed = wrap(workspace)
      FakeMicroVM.stop(FakeMicroVM.start(killed), :kill)
      never_started = wrap(workspace)
      assert File.read!(List.last(never_started)) =~ @secret
      running = wrap(workspace)
      launcher = FakeMicroVM.start(running)
      FakeMicroVM.age(root)
      # Made a moment ago, its launcher not started yet.
      made = wrap(workspace)

      log =
        capture_log(fn ->
          # Its own first sweep, over once it answers.
          :sys.get_state(start_supervised!(RunDirs))
        end)

      assert Enum.sort(File.ls!(root)) == Enum.sort([folder(running), folder(made)])
      assert log == ""

      FakeMicroVM.stop(FakeMicroVM.start(made), :end)
      FakeMicroVM.stop(launcher, :end)
      assert File.ls!(root) == []
    end
  end

  test "a caller that dies before the start leaves nothing, with no one asking", context do
    :telemetry_test.attach_event_handlers(self(), [[:hal_c2, :agent_microvm, :removed]])
    start_supervised!({RunDirs, every_ms: 20})
    {pid, ref} = spawn_monitor(fn -> exit({:made, wrap(context.workspace)}) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:made, [_launcher, request]}}, 10_000
    dir = Path.dirname(request)
    # Too young to go, however often it was swept by now.
    assert File.read!(request) =~ @secret

    FakeMicroVM.age(context.root)
    assert_receive {[:hal_c2, :agent_microvm, :removed], _, _, %{dir: ^dir}}, 10_000
    refute File.exists?(dir)
  end

  test "a launch that cannot be written leaves nothing and tells nothing of it", context do
    %{root: root, workspace: workspace, dir: dir} = context

    for env <- [[{"TOKEN", @secret <> <<255>>}], [{"TOKEN" <> <<255>>, @secret}]] do
      error = assert_raise ArgumentError, fn -> MicroVM.wrap(["agent"], env, spec(workspace)) end
      assert error.message =~ "could not write its launch request"
      refute error.message =~ @secret
      assert File.ls!(root) == []
    end

    long = Path.join(root, String.duplicate("long", 25))
    use_launcher(dir, :locking, long)
    assert {:error, reason} = MicroVM.request(["agent"], [], spec(workspace))
    assert reason =~ "too long"
    assert File.ls!(long) == []
  end

  test "what is not a run folder of ours stays, named once", %{root: root, dir: dir} do
    outside = Path.join(dir, "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "kept"), "")
    File.mkdir_p!(root)
    link = Path.join(root, folder_name())
    File.ln_s!(outside, link)
    file = Path.join(root, folder_name())
    File.write!(file, @secret)
    named = Path.join(root, "notes")
    File.mkdir_p!(named)
    ours = Path.join(root, folder_name())
    File.mkdir_p!(ours)
    # A link in a folder of ours goes with it, and what it names does not.
    File.ln_s!(outside, Path.join(ours, "link"))
    # The link itself, which `age/1` leaves alone.
    {_, 0} = System.cmd("touch", ["-h", "-d", "@1", link])
    FakeMicroVM.age(root)

    log =
      capture_log(fn ->
        start_supervised!(RunDirs)
        sweep()
        sweep()
      end)

    assert Enum.sort(File.ls!(root)) == Enum.sort(Enum.map([link, file, named], &Path.basename/1))
    assert File.ls!(outside) == ["kept"]
    for path <- [link, file, named], do: assert(length(String.split(log, path)) == 2)
    refute log =~ ours
    refute log =~ @secret
  end

  test "a root that is a link, or another user's, is left alone", %{root: root, dir: dir} do
    elsewhere = Path.join(dir, "elsewhere")
    left = Path.join(elsewhere, folder_name())
    File.mkdir_p!(left)
    FakeMicroVM.age(elsewhere)
    File.ln_s!(elsewhere, root)

    log = capture_log(fn -> sweep(start_supervised!(RunDirs)) end)
    assert File.dir?(left)
    assert length(String.split(log, "left #{root} alone")) == 2

    use_launcher(dir, :locking, "/")
    # Root's own, unless the tests run as root.
    unless File.stat!("/proc/self").uid == 0,
      do: assert(capture_log(fn -> sweep() end) =~ "left / alone")
  end

  test "a folder that cannot be removed stops neither the MC nor a launch", context do
    %{root: root, workspace: workspace} = context
    [_launcher, request] = wrap(workspace)
    dir = Path.dirname(request)
    locked = Path.join(dir, "locked")
    File.mkdir_p!(locked)
    File.write!(Path.join(locked, "file"), "")
    File.chmod!(locked, 0o500)
    on_exit(fn -> File.chmod(locked, 0o700) end)
    FakeMicroVM.age(root)

    log =
      capture_log(fn ->
        start_supervised!(RunDirs)
        sweep()
        FakeMicroVM.age(root)
        sweep()
        FakeMicroVM.stop(FakeMicroVM.start(wrap(workspace)), :end)
      end)

    assert File.ls!(root) == [Path.basename(dir)]
    assert length(String.split(log, "could not remove #{dir}")) == 2
    refute log =~ @secret

    File.chmod!(locked, 0o700)
    FakeMicroVM.age(root)
    sweep()
    assert File.ls!(root) == []

    File.chmod!(root, 0o300)
    assert capture_log(fn -> sweep() end) =~ "could not read #{root}"
    FakeMicroVM.stop(FakeMicroVM.start(wrap(workspace)), :end)
  end

  # One sweep of the running service, over when this returns.
  defp sweep(pid \\ Process.whereis(RunDirs)) do
    send(pid, :sweep)
    :sys.get_state(pid)
  end

  # New each time: a name in any process's arguments, a test's command included, is in use.
  defp folder_name, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp folder([_launcher, request]), do: request |> Path.dirname() |> Path.basename()

  defp wrap(workspace), do: MicroVM.wrap(["agent"], [{"TOKEN", @secret}], spec(workspace))

  defp use_launcher(dir, kind, root),
    do: Env.put_app(:agent_microvm, [run_dir: root] ++ FakeMicroVM.image(dir, kind))

  defp spec(workspace) do
    %{
      driver: MicroVM,
      tier: "microvm",
      provider: "unknown",
      workspace: workspace,
      writable: [],
      readable: [],
      protected: [],
      no_delete: [],
      hosts: [],
      endpoint: %{socket: "/run/egress/s"},
      mc_port: 3780,
      key: "key"
    }
  end
end

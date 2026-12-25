defmodule HalC2.CheckpointTurnIndexTest do
  # The private index of a turn's captures, from the one before it to what
  # `HalC2.Checkpoint.TurnStart` puts back in it at its end: the sweep of left ones
  # (`HalC2.Checkpoint.IndexFiles`) never takes it while in use, and nothing leaves it.
  # Not async: the held git is the app's `:git_command` for the whole node.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Checkpoint
  alias HalC2.Checkpoint.IndexFiles
  alias HalC2.Subprocess.Orphans

  @moduletag :tmp_dir

  # The turn's capture stages the files; at its end it also puts back, in the same
  # index, what a merge brought in.
  @start ~s(*" add "*)
  @finish ~s(*" update-index -z --replace --index-info "*)

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    File.mkdir_p!(dir)
    git!(dir, ~w(init -q -b main))
    git!(dir, ~w(config user.name t))
    git!(dir, ~w(config user.email t@t))
    git!(dir, ~w(commit -q --allow-empty -m init))
    git!(dir, ~w(checkout -q -b side))
    File.write!(Path.join(dir, "brought.txt"), "brought\n")
    git!(dir, ~w(add -A))
    git!(dir, ~w(commit -q -m side))
    git!(dir, ~w(checkout -q main))

    test = self()
    handler = {__MODULE__, make_ref()}
    events = for name <- [:swept, :capture_stopped], do: [:hal_c2, :checkpoint, name]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.relay/4, test)
    on_exit(fn -> :telemetry.detach(handler) end)
    %{dir: dir, git: Path.join(dir, ".git"), scope: Checkpoint.scope_id("t")}
  end

  @doc false
  def relay([_, _, name], _measurements, metadata, pid), do: send(pid, {name, metadata})

  test "a sweep leaves the index of the capture before a turn alone", context do
    %{dir: dir, git: git, scope: scope} = context
    put_env(:checkpoint_baseline_timeout_ms, 60_000)
    {_, held} = hold(context, @start, fn -> Checkpoint.baseline(dir, scope, 0) end)

    in_use = left(git)
    assert "hal-c2-checkpoint-index-" <> _ = Enum.find(in_use, &(not String.contains?(&1, ".")))
    assert sweep(git) == []
    assert left(git) == in_use

    assert release(held) == :ok
    assert Checkpoint.exists?(dir, Checkpoint.ref(scope, 0))
    assert left(git) == []
  end

  test "a sweep leaves the index a turn's diff is worked out in alone", context do
    %{dir: dir, git: git, scope: scope} = context
    merged_turn!(context)
    {_, held} = hold(context, @finish, fn -> finish(dir, scope) end)

    in_use = left(git)
    assert [_ | _] = in_use
    assert sweep(git) == []
    assert left(git) == in_use

    # Without the index the file the merge brought would show as the turn's too.
    assert %{"status" => "ready", "files" => [%{"path" => "mine.txt"}]} = release(held)
    assert left(git) == []
  end

  test "a turn stopped while its diff is worked out leaves no index behind", context do
    %{dir: dir, git: git, scope: scope} = context
    merged_turn!(context)
    {worker, _held} = hold(context, @finish, fn -> finish(dir, scope) end)

    Process.exit(worker, :kill)
    assert_receive {:capture_stopped, %{operation: :capture}}, 15_000
    assert left(git) == []
    refute Checkpoint.exists?(dir, Checkpoint.ref(scope, 1))
  end

  # Out of time, the diff's git is only told to stop, by a guard of its own, and the
  # capture goes on. One still at work once the capture had removed the index wrote it
  # again, under the name of an MC that runs, which no sweep takes.
  @tag :capture_log
  test "a git out of time in a turn's diff is gone before the capture's index is", context do
    %{dir: dir, git: git, scope: scope} = context
    merged_turn!(context)
    {worker, held} = hold(context, @finish, fn -> finish(dir, scope) end)

    # The worker waits on the task the time is given to; that is ended as at a timeout,
    # with the guard that stops its git held up, as on a busy machine.
    assert {:links, [task]} = Process.info(worker, :links)
    assert {:monitored_by, watching} = Process.info(task, :monitored_by)
    assert [guard] = watching -- [worker]
    :erlang.suspend_process(guard)
    Process.exit(task, :kill)

    assert_receive {:finished, %{"status" => "ready", "files" => files}}, 30_000
    assert Enum.map(files, & &1["path"]) == ["brought.txt", "mine.txt"]
    assert Orphans.gone?(held.pid)
    assert left(git) == []
    :erlang.resume_process(guard)
  end

  test "a turn's capture sweeps the repository of a submodule it captures", context do
    %{dir: dir, git: git, scope: scope, tmp_dir: tmp} = context
    lib = Path.join(tmp, "lib")
    File.mkdir_p!(lib)
    git!(lib, ~w(init -q -b main))
    File.write!(Path.join(lib, "lib.txt"), "lib\n")
    git!(lib, ~w(add -A))
    git!(lib, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))
    git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [lib, "vendor/lib"])
    git!(dir, ~w(commit -q -m lib))
    module = Path.join(git, "modules/vendor/lib")

    live = cat()
    killed = cat()

    # Killed while it still starts, a port exits with `:epipe` and takes the test along.
    for port <- [live, killed] do
      Port.command(port, "up\n")
      assert_receive {^port, {:data, "up\n"}}, 15_000
    end

    [kept, left] = for port <- [live, killed], do: leave(module, IndexFiles.id(os_pid(port)))
    {_, 0} = System.cmd("kill", ["-KILL", os_pid(killed)])
    assert_receive {^killed, {:exit_status, _}}, 15_000

    start_supervised!({IndexFiles, stale_s: 0})
    assert %{"status" => "ready"} = Checkpoint.capture_run(dir, scope, 0, nil, "n", "t", nil)
    for _ <- 1..2, do: assert_receive({:swept, _}, 15_000)
    assert left(module) == [kept]
    refute left in left(module)
  end

  # A turn that merges a branch with `brought.txt` and writes `mine.txt`, which its end
  # takes out of the index to say what the turn started from.
  defp merged_turn!(%{dir: dir, scope: scope}) do
    # What `Checkpoint.baseline/3` takes, without the 5 s it has: a busy disk outlasts them.
    %{"status" => "ready"} = Checkpoint.capture_run(dir, scope, 0, nil, "n", "t", nil)
    git!(dir, ~w(merge -q side))
    File.write!(Path.join(dir, "mine.txt"), "mine\n")
  end

  defp finish(dir, scope), do: Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

  # Runs `fun` in a process of its own and holds it in the first git on a private index
  # that `pattern` matches: `{worker, held}`. `release/1` lets that git do its work, and
  # it ignores being asked to stop. `{:finished, result}` says how `fun` ended.
  defp hold(%{tmp_dir: tmp}, pattern, fun) do
    [notify, gate] = for name <- ~w(notify gate), do: Path.join(tmp, name)
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(tmp, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      case " $* " in #{pattern})
        if mkdir #{sh(Path.join(tmp, "once"))} 2>/dev/null; then
          trap '' TERM
          : > "$GIT_INDEX_FILE.lock"
          echo $$ > #{sh(notify)}; read _ < #{sh(gate)}
          rm "$GIT_INDEX_FILE.lock"
        fi;;
      esac;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    put_env(:git_command, script)
    # Lets the held git go when the test failed before it did.
    on_exit(fn -> open(gate) end)

    test = self()
    worker = spawn(fn -> send(test, {:finished, fun.()}) end)

    # `cat` hears the held git as soon as it speaks: a receipt, not a poll.
    port = cat([notify])

    receive do
      {^port, {:data, pid}} -> {worker, %{pid: String.trim(pid), gate: gate}}
      {:finished, result} -> flunk("nothing was held: #{inspect(result)}")
    after
      30_000 -> flunk("nothing was held")
    end
  end

  defp release(%{gate: gate}) do
    File.write!(gate, "\n")
    assert_receive {:finished, result}, 30_000
    result
  end

  defp open(fifo), do: System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", fifo])

  # What a sweep of `git` by an MC that just started removes: with no file too young,
  # only its owner saves one.
  defp sweep(git) do
    start_supervised!({IndexFiles, stale_s: 0})
    :ok = IndexFiles.sweep(git, Path.join(git, "objects"))
    assert_receive {:swept, %{removed: removed}}, 15_000
    removed
  end

  defp leave(git, id) do
    name = "hal-c2-checkpoint-index-#{id}"
    File.write!(Path.join(git, name), "")
    name
  end

  # What a git directory, and its objects, hold with a name like ours.
  defp left(git) do
    for dir <- [git, Path.join(git, "objects")],
        name <- Enum.sort(File.ls!(dir)),
        String.starts_with?(name, "hal-c2-"),
        do: name
  end

  defp cat(args \\ []),
    do:
      Port.open({:spawn_executable, System.find_executable("cat")}, [
        :binary,
        :exit_status,
        args: args
      ])

  defp os_pid(port) do
    {:os_pid, pid} = Port.info(port, :os_pid)
    "#{pid}"
  end

  defp put_env(key, value) do
    before = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case before do
        {:ok, was} -> Application.put_env(:hal_c2, key, was)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  # The machine's own git settings are not the test's.
  defp git!(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end
end

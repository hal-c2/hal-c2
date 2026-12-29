defmodule HalC2.Prop do
  @moduledoc """
  Shared pieces of the stateful property tests in `prop/` (GPL-3.0, see
  `prop/LICENSE.md`): how many cases a property runs, a scratch home for the services
  under test, and the services one case runs against, and the report a failed state machine prints.
  """

  @doc """
  The number of cases a property runs: `default`, or `PROPCHECK_NUMTESTS` when set,
  so a long soak and a quick edit loop use the same tests.
  """
  def numtests(default) do
    case System.get_env("PROPCHECK_NUMTESTS") do
      nil -> default
      n -> String.to_integer(n)
    end
  end

  @doc """
  Points the MC at a fresh directory under `tmp/prop` for one case and returns it.
  Every file a service writes lands there, never in a real HAL-C2 home.

  The directory sits inside the checkout, so git would find the checkout from it and a
  git action would commit and push the developer's work. `GIT_CEILING_DIRECTORIES` stops
  that: git discovery gives up at `tmp`, so the folder is no repository unless the case
  makes one (`scratch_repo/1`).
  """
  def scratch_home(name) do
    tmp = Path.expand("../../tmp", __DIR__)
    put_system_env("GIT_CEILING_DIRECTORIES", tmp)

    # The OS pid keeps two runs in one checkout out of each other's homes.
    dir = Path.join(tmp, "prop/#{name}-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    put_env(:home, dir)
    Process.put({__MODULE__, :homes}, [dir | Process.get({__MODULE__, :homes}, [])])
    dir
  end

  @doc """
  `scratch_home/1` for `setup_all`, whose process ends before the tests run and whose
  own `restore_env/0` nobody calls: the settings go back once the module is done. Call
  it before `start_supervised!/1`, so they go back after the services stop.
  """
  def scratch_home_for_module(name) do
    home = scratch_home(name)
    saved = Process.delete({__MODULE__, :env})

    ExUnit.Callbacks.on_exit(fn ->
      Process.put({__MODULE__, :env}, saved)
      restore_env()
    end)

    home
  end

  @doc """
  For `setup_all`: sets the `claude_command` and `codex_command` for the whole module
  (the fakes in `test/support`, unless `commands` gives another) and puts a recording
  `claude` and `codex` on the PATH that fail the module if either is ever run. The Shell
  reads every provider, so a module that fakes only one still needs the other. A case that
  sets and deletes the command leaves gaps in which the Shell's provider reads fall back to
  the real CLI on the PATH (#2347); a command set here is never deleted, and a case that
  needs another one sets it and leaves it.
  """
  def trap_real_clis(commands \\ []) do
    fakes = Path.expand("../../test/support", __DIR__)

    commands =
      Keyword.merge(
        [
          claude_command: ["python3", "-u", Path.join(fakes, "fake_claude.py")],
          codex_command: ["python3", "-u", Path.join(fakes, "fake_codex.py")]
        ],
        commands
      )

    # Not `scratch_home/1`: that sets `:home` and GIT_CEILING_DIRECTORIES in this
    # setup_all process, where no case's `restore_env/0` would undo them.
    dir =
      Path.expand(
        "../../tmp/prop/real-cli-trap-#{System.pid()}-#{System.unique_integer([:positive])}/bin",
        __DIR__
      )

    called = Path.join(dir, "called")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    for name <- ~w(claude codex) do
      shim = Path.join(dir, name)
      File.write!(shim, "#!/bin/sh\necho \"#{name} $@\" >> '#{called}'\nexit 1\n")
      File.chmod!(shim, 0o755)
    end

    path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> path)
    for {key, command} <- commands, do: Application.put_env(:hal_c2, key, command)

    ExUnit.Callbacks.on_exit(fn ->
      System.put_env("PATH", path)
      for {key, _} <- commands, do: Application.delete_env(:hal_c2, key)

      if File.exists?(called),
        do: ExUnit.Assertions.flunk("a real CLI ran: #{File.read!(called)}")
    end)
  end

  @doc """
  A scratch home holding a throwaway git repository on `main` with one commit, cloned
  from a bare `origin.git` beside it, so commit and push stay in the scratch home.
  Returns `{home, repo}`.
  """
  def scratch_repo(name) do
    home = scratch_home(name)
    origin = Path.join(home, "origin.git")
    repo = Path.join(home, "repo")
    git!(home, ["init", "-q", "--bare", "-b", "main", origin])
    git!(home, ["clone", "-q", origin, repo])
    git!(repo, ~w(config user.name t))
    git!(repo, ~w(config user.email t@t))
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    git!(repo, ~w(push -q -u origin main))
    {home, repo}
  end

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end

  @doc """
  `Application.put_env(:hal_c2, key, value)` for one case; `restore_env/0` puts every
  key it set back as it was (unset stays unset), so a case leaves no setting behind
  for the tests that run after it.
  """
  def put_env(key, value) do
    remember({:app, key}, Application.fetch_env(:hal_c2, key))
    Application.put_env(:hal_c2, key, value)
  end

  @doc "`System.put_env/2` (or `System.delete_env/1` for nil) for one case; see `put_env/2`."
  def put_system_env(name, value) do
    remember({:system, name}, System.fetch_env(name))
    if value, do: System.put_env(name, value), else: System.delete_env(name)
  end

  # Only the first setting of a key in a case is what to go back to.
  defp remember(key, prior) do
    saved = Process.get({__MODULE__, :env}, [])

    if not List.keymember?(saved, key, 0),
      do: Process.put({__MODULE__, :env}, [{key, prior} | saved])
  end

  @doc """
  Undoes what `put_env/2`, `put_system_env/2` and `scratch_home/1` set in this case, and
  takes back a store refusing changes (`:store_hook`), however the case set it
  (`HalC2.Test.Machines.refuse_changes/1` included): a store left refusing fails every
  case after it before its first command.
  """
  def restore_env do
    for {key, prior} <- Process.delete({__MODULE__, :env}) || [] do
      case {key, prior} do
        {{:app, key}, {:ok, value}} -> Application.put_env(:hal_c2, key, value)
        {{:app, key}, :error} -> Application.delete_env(:hal_c2, key)
        {{:system, name}, {:ok, value}} -> System.put_env(name, value)
        {{:system, name}, :error} -> System.delete_env(name)
      end
    end

    Application.delete_env(:hal_c2, :store_hook)
  end

  @doc """
  Starts `specs` under a supervisor of their own for one case and returns it.

  PropEr runs every case in a process of its own, where ExUnit's `start_supervised`
  is not available, so a case starts its services with this and stops them with
  `stop_services/0` before it returns. The supervisor is kept in the process
  dictionary, where the commands of the case find it (`restart_service/1`).

  Cases run one at a time, so services still running are an earlier case's that never
  reached `stop_services/0` (its setup raised): they are stopped first, or every case
  after it would fail to start its own.
  """
  def start_services(specs) do
    if sup = Process.whereis(__MODULE__.Services), do: stop_supervisor(sup)

    {:ok, sup} =
      Supervisor.start_link(specs,
        strategy: :one_for_one,
        max_restarts: 0,
        name: __MODULE__.Services
      )

    Process.unlink(sup)
    Process.put({__MODULE__, :services}, sup)
    sup
  end

  @doc """
  Stops what `start_services/1` started, waiting for every child to exit, then
  `restore_env/0`: the case is over, and a `scratch_home/1` it set must not outlive it.
  Services that already went (a crash past `max_restarts: 0`) are stopped already.

  The durable programs (`HalC2.Subprocess.Durable`) of the case's scratch homes end too.
  They outlive a session that was killed, which in a running MC
  `HalC2.Subprocess.Orphans` answers, and one that stopped while the MC was leaving
  (`Recovery.leaving/1`), which this takes back.
  """
  def stop_services do
    HalC2.Orchestration.Recovery.leaving(false)

    case Process.delete({__MODULE__, :services}) do
      nil -> :ok
      sup -> stop_supervisor(sup)
    end

    # Only homes `scratch_home/1` made: the configured one may be the developer's.
    for home <- Process.delete({__MODULE__, :homes}) || [],
        do: HalC2.Subprocess.Durable.stop_all(Path.join(home, "durable"))

    :ok
  after
    restore_env()
  end

  # The plugins' runs are a child of the host's supervisor, so they have stopped, and
  # cannot save into the home of the next case, once this returns.
  defp stop_supervisor(sup) do
    Supervisor.stop(sup)
  catch
    :exit, :noproc -> :ok
  end

  @doc """
  Stops the service `id` and starts it again, as a crash or an upgrade would, running
  `between` while it is down.
  """
  def restart_service(id, between \\ fn -> :ok end) do
    sup = Process.get({__MODULE__, :services})
    :ok = Supervisor.terminate_child(sup, id)
    between.()
    {:ok, _} = Supervisor.restart_child(sup, id)
    :ok
  end

  @doc "The spec of a service for `start_services/1` that a case crashes with `crash_service/1`."
  def crashable(module), do: Supervisor.child_spec(module, restart: :temporary)

  @doc """
  Kills the service `module`, listed as `crashable/1`, and starts it again, as
  `HalC2.Supervisor` does when it alone crashes: what monitors or is linked to it sees a
  crash, where `restart_service/2` stops it in good order.
  """
  def crash_service(module) do
    pid = Process.whereis(module)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok)
    start_crashed(Process.get({__MODULE__, :services}), module, pid)
  end

  # Until the supervisor has heard of the crash itself, it answers with the dead service.
  defp start_crashed(sup, module, dead) do
    case Supervisor.start_child(sup, crashable(module)) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, ^dead}} -> start_crashed(sup, module, dead)
    end
  end

  @doc "Stops the service `id` and leaves it down, for a case that acts while it is gone."
  def stop_service(id) do
    sup = Process.get({__MODULE__, :services})
    :ok = Supervisor.terminate_child(sup, id)
    :ok
  end

  @doc "Starts the service `id` again after `stop_service/1`."
  def start_service(id) do
    sup = Process.get({__MODULE__, :services})
    {:ok, _} = Supervisor.restart_child(sup, id)
    :ok
  end

  @doc """
  Runs `body`, a case's checks, and answers the property it answers; a case that
  raises, exits or throws, or that a process linked to it left abnormally, fails
  instead, printing what happened and `context.()`, taken at once, while the case's
  services still run. They are then stopped (`stop_services/0`), as the body may not
  have come to it.

  PropEr says why a case failed (an exception, a linked process going) only outside
  quiet mode, which ExUnit runs in, and `when_fail` acts only for a property that
  answered. Without this such a case fails printing nothing but its input, and a
  shrunk case that passes on PropEr's last rerun prints nothing at all.
  """
  def explain(body, context) do
    trapping = Process.flag(:trap_exit, true)

    try do
      result = body.()

      case linked_exits() do
        [] -> result
        exits -> explained({:linked_exits, exits}, context)
      end
    catch
      kind, reason ->
        failed = explained({kind, Exception.format(kind, reason, __STACKTRACE__)}, context)
        stop_services()
        failed
    after
      Process.flag(:trap_exit, trapping)
    end
  end

  defp explained({how, what}, context) do
    message = """
    The case stopped (#{how}):
    #{if is_binary(what), do: what, else: inspect(what, pretty: true, limit: :infinity)}

    #{context_report(context)}
    """

    :proper.whenfail(fn -> IO.puts(message) end, fn -> false end)
  end

  defp context_report(context) do
    inspect(context.(), pretty: true, limit: :infinity)
  catch
    kind, reason -> "(its context failed too: #{Exception.format(kind, reason)})"
  end

  # The abnormal exits of linked processes that reached the case while it trapped them.
  defp linked_exits do
    receive do
      {:EXIT, pid, reason} when reason != :normal ->
        [{pid, reason} | linked_exits()]
    after
      0 -> []
    end
  end

  @doc """
  The message a failed run prints: the commands, the model and the result of each step,
  and why it failed. For `run_parallel_commands/2`, pass the commands, the sequential
  history and the parallel histories it returned in place of the history and state.
  """
  def report({prefix, branches}, sequential, parallel, result) do
    """
    Sequential prefix:
    #{inspect(prefix, pretty: true, limit: :infinity)}

    Parallel branches:
    #{inspect(branches, pretty: true, limit: :infinity)}

    Prefix history (model state and result after each step):
    #{inspect(sequential, pretty: true, limit: :infinity)}

    Branch histories (each step and its result):
    #{inspect(parallel, pretty: true, limit: :infinity)}

    Result: #{inspect(result, pretty: true)}
    """
  end

  def report(cmds, history, state, result) do
    """
    Commands:
    #{inspect(cmds, pretty: true, limit: :infinity)}

    History (each command with the model state before it and its result):
    #{inspect(Enum.zip(runnable(cmds), history), pretty: true, limit: :infinity)}

    Final model state:
    #{inspect(state, pretty: true, limit: :infinity)}

    Result: #{inspect(result, pretty: true)}
    """
  end

  # The commands a history entry each stands for: `commands/2` puts an
  # `{:init, state}` first, which `run_commands/2` consumes to seed the model
  # rather than runs, so it has no entry; `commands/1` has none to drop.
  defp runnable([{:init, _state} | cmds]), do: cmds
  defp runnable(cmds), do: cmds
end

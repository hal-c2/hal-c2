defmodule HalC2.SubprocessOomPropTest do
  @moduledoc """
  State-machine property test for out-of-memory kills of agents in their scopes
  (`HalC2.Subprocess.oom_killed?/1`, `HalC2.Subprocess.Scopes`), on
  `HalC2.Test.FakeSystemd`, whose `oom_kill/1` plays the kernel's kill of a scope.

  Programs start, are killed for using too much memory, exit on their own, or are
  stopped, in any order. After every step a program reads as killed for memory exactly
  when its own scope was killed and no waiting stop has reset that scope since: a kill
  marks only the session it ended, never a program started before or after it in a
  scope of its own, and an owner's exit handling (`Subprocess.exit_status/2`, a stop
  that does not wait) keeps the verdict for the owner to read.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.FakeSystemd

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  unless match?({:unix, :linux}, :os.type()),
    do: @moduletag(skip: "needs Linux /proc")

  @max_live 3

  property "an out-of-memory kill marks only the program whose scope it ended",
    numtests: HalC2.Prop.numtests(20),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                HalC2.Prop.scratch_home("oom")
                FakeSystemd.install!(probe: :ok)
                {:ok, _} = GenServer.start(Orphans, [], name: Orphans)
                run_commands(__MODULE__, cmds)
              after
                cleanup()
                FakeSystemd.uninstall!()
                HalC2.Prop.stop_services()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------------

  # Each program is :live, :killed (its scope died for memory), :exited (on its own) or
  # :stopped (a waiting stop of its scope ran).
  def initial_state, do: %{next: 1, programs: %{}}

  def command(state) do
    with_status = fn status ->
      for {id, ^status} <- state.programs, do: id
    end

    live = with_status.(:live)
    ended = with_status.(:killed) ++ with_status.(:exited)

    choices =
      [{if(length(live) < @max_live, do: 4, else: 0), {:call, __MODULE__, :start, [state.next]}}] ++
        if(live != [],
          do: [
            {4, {:call, __MODULE__, :oom_kill, [oneof(live)]}},
            {2, {:call, __MODULE__, :exits, [oneof(live)]}},
            {2, {:call, __MODULE__, :stop, [oneof(live)]}}
          ],
          else: []
        ) ++
        if(ended != [], do: [{3, {:call, __MODULE__, :reset, [oneof(ended)]}}], else: [])

    frequency(Enum.filter(choices, fn {weight, _} -> weight > 0 end))
  end

  def precondition(state, {:call, _, :start, [id]}),
    do: id == state.next and Enum.count(state.programs, &(elem(&1, 1) == :live)) < @max_live

  def precondition(state, {:call, _, name, [id]}) when name in [:oom_kill, :exits, :stop],
    do: state.programs[id] == :live

  def precondition(state, {:call, _, :reset, [id]}),
    do: state.programs[id] in [:killed, :exited]

  def next_state(state, _res, {:call, _, :start, [id]}),
    do: %{state | next: id + 1, programs: Map.put(state.programs, id, :live)}

  def next_state(state, _res, {:call, _, :oom_kill, [id]}), do: put(state, id, :killed)
  def next_state(state, _res, {:call, _, :exits, [id]}), do: put(state, id, :exited)
  def next_state(state, _res, {:call, _, :stop, [id]}), do: put(state, id, :stopped)
  def next_state(state, _res, {:call, _, :reset, [id]}), do: put(state, id, :stopped)

  # Every command answers each program's verdict after it; a fresh start's scope is new.
  def postcondition(state, {:call, _, :start, _} = call, %{fresh: fresh, oom: oom}),
    do: fresh and oom == expected(next_state(state, oom, call))

  def postcondition(state, call, %{oom: oom}), do: oom == expected(next_state(state, oom, call))

  defp put(state, id, status), do: %{state | programs: Map.put(state.programs, id, status)}

  defp expected(state),
    do: Map.new(state.programs, fn {id, status} -> {id, status == :killed} end)

  # --- commands ----------------------------------------------------------------------

  def start(id) do
    scopes = for {{:sub, _}, sub} <- Process.get(), do: Subprocess.scope(sub)
    {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; read _"])
    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, ["ready"]} -> Subprocess.ack(sub)
    after
      5_000 -> raise "program #{id} did not start"
    end

    Process.put({:sub, id}, sub)
    scope = Subprocess.scope(sub)
    %{fresh: is_binary(scope) and scope not in scopes, oom: verdicts()}
  end

  # The kernel kills the scope; its owner takes the exit as a provider's connection does.
  def oom_kill(id) do
    sub = Process.get({:sub, id})
    :ok = FakeSystemd.oom_kill(Subprocess.scope(sub))
    {:ok, status} = take_exit(sub)
    %{status: status, oom: verdicts()}
  end

  # The program reads a line and exits 0.
  def exits(id) do
    sub = Process.get({:sub, id})
    :ok = Subprocess.write_line(sub, "bye")
    {:ok, 0} = take_exit(sub)
    %{oom: verdicts()}
  end

  def stop(id) do
    {:ok, _} = Subprocess.stop(Process.get({:sub, id}))
    %{oom: verdicts()}
  end

  # Its owner's waiting stop of the scope, once it has read the verdict.
  def reset(id) do
    :ok = Scopes.stop(Subprocess.scope(Process.get({:sub, id})))
    %{oom: verdicts()}
  end

  # --- helpers -----------------------------------------------------------------------

  defp take_exit(sub) do
    ref = sub.proc.exit_ref

    receive do
      {^ref, {:ok, _}} = exited -> Subprocess.exit_status(sub, exited)
    after
      5_000 -> :running
    end
  end

  defp verdicts do
    for {{:sub, id}, sub} <- Process.get(), into: %{}, do: {id, Subprocess.oom_killed?(sub)}
  end

  defp cleanup do
    for {{:sub, _} = key, sub} <- Process.get() do
      Process.delete(key)

      try do
        FakeSystemd.stop_scope(Subprocess.scope(sub), :kill)
        Exile.Process.kill(sub.proc, :sigkill)
      catch
        _, _ -> :ok
      end
    end

    if pid = Process.whereis(Orphans) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> raise "Orphans did not stop"
      end
    end

    :persistent_term.erase(Orphans)
    Scopes.reset()
  end
end

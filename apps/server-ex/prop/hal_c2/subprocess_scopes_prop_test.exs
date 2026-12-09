defmodule HalC2.SubprocessScopesPropTest do
  @moduledoc """
  State-machine property test for `HalC2.Subprocess`, `HalC2.Subprocess.Orphans`,
  `HalC2.Subprocess.Durable`, and `HalC2.Subprocess.Scopes` (hal-c2/hal-c2#1480).

  Models owned and durable agent programs running inside systemd scopes (via
  `HalC2.Test.FakeSystemd`), each spawning a detached `setsid` helper outside its own
  process group:

    * Starting an owned or durable agent places it in a scope under this MC home's slice.
    * Stopping an agent, or the agent exiting on its own, ends both the agent and its
      detached `setsid` helper and removes its scope.
    * Restarting `Orphans` inside a live MC spares every live owned and durable scope,
      including durable programs that have not yet saved a snapshot.
    * When the MC dies and a fresh MC boots, the boot reap stops every owned program's
      scope and its detached helpers, and `Durable.survivors/0` (as Recovery calls it
      before resuming) those of durable programs without a snapshot; checkpointed
      survivors and their helpers keep running, and a second MC home's scopes are never
      touched.
    * Adopting a durable survivor keeps its scope and detached helper alive; rejecting it
      ends both.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Durable, Orphans, Scopes}
  alias HalC2.Test.FakeSystemd

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # A small interactive agent that spawns a detached `setsid` helper, prints its PID on
  # line 1, then replies "pong" to "ping" or exits 0 on "exit" (leaving its detached
  # helper behind until the scope is stopped).
  defp program do
    [
      "sh",
      "-c",
      """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $!
      while IFS= read -r line; do
        case "$line" in
          exit) exit 0 ;;
          ping) echo pong ;;
        esac
      done
      """
    ]
  end

  setup do
    prev_home = Application.get_env(:hal_c2, :home)
    prev_durable = Application.get_env(:hal_c2, :durable_programs)

    on_exit(fn ->
      Recovery.leaving(false)
      FakeSystemd.uninstall!()

      if prev_home,
        do: Application.put_env(:hal_c2, :home, prev_home),
        else: Application.delete_env(:hal_c2, :home)

      if prev_durable == nil,
        do: Application.delete_env(:hal_c2, :durable_programs),
        else: Application.put_env(:hal_c2, :durable_programs, prev_durable)
    end)

    :ok
  end

  property "scopes contain owned, durable, exiting, and surviving agents across boots",
    numtests: HalC2.Prop.numtests(20),
    max_size: 16 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        home = HalC2.Prop.scratch_home("scopes")
        other_home = Path.join(home, "other-mc")
        File.mkdir_p!(other_home)
        Application.put_env(:hal_c2, :durable_programs, true)
        FakeSystemd.install!(probe: :ok)
        Process.put(:other_home, other_home)
        start_other_mc_agent!(other_home)

        {history, state, result} = run_commands(__MODULE__, cmds)
        cleanup()
        FakeSystemd.uninstall!()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- model -------------------------------------------------------------------------

  def initial_state do
    %{
      up: false,
      next: 1,
      owned: %{},
      durable: %{},
      survivors: %{},
      orphans: %{}
    }
  end

  def command(%{up: false}) do
    {:call, __MODULE__, :boot, []}
  end

  def command(state) do
    owned_ids = Map.keys(state.owned)
    durable_ids = Map.keys(state.durable)
    survivor_ids = Map.keys(state.survivors)
    total_live = map_size(state.owned) + map_size(state.durable) + map_size(state.survivors)

    choices =
      [
        {if(total_live < 3, do: 4, else: 0), {:call, __MODULE__, :start_owned, [state.next]}},
        {if(total_live < 3, do: 4, else: 0),
         {:call, __MODULE__, :start_durable, [state.next, boolean()]}},
        {2, {:call, __MODULE__, :restart_service, []}},
        {2, {:call, __MODULE__, :die, []}}
      ] ++
        if(owned_ids != [],
          do: [
            {3, {:call, __MODULE__, :stop_owned, [oneof(owned_ids)]}},
            {2, {:call, __MODULE__, :owned_exits, [oneof(owned_ids)]}}
          ],
          else: []
        ) ++
        if(durable_ids != [],
          do: [
            {3, {:call, __MODULE__, :stop_durable, [oneof(durable_ids)]}},
            {2, {:call, __MODULE__, :durable_exits, [oneof(durable_ids)]}}
          ],
          else: []
        ) ++
        if(survivor_ids != [],
          do: [
            {3, {:call, __MODULE__, :adopt_survivor, [oneof(survivor_ids)]}},
            {3, {:call, __MODULE__, :reject_survivor, [oneof(survivor_ids)]}}
          ],
          else: []
        )

    frequency(Enum.filter(choices, fn {w, _} -> w > 0 end))
  end

  def precondition(%{up: false}, {:call, _, :boot, []}), do: true
  def precondition(%{up: false}, _), do: false
  def precondition(%{up: true}, {:call, _, :boot, []}), do: false
  def precondition(state, {:call, _, :stop_owned, [id]}), do: Map.has_key?(state.owned, id)
  def precondition(state, {:call, _, :owned_exits, [id]}), do: Map.has_key?(state.owned, id)
  def precondition(state, {:call, _, :stop_durable, [id]}), do: Map.has_key?(state.durable, id)
  def precondition(state, {:call, _, :durable_exits, [id]}), do: Map.has_key?(state.durable, id)

  def precondition(state, {:call, _, :adopt_survivor, [id]}),
    do: Map.has_key?(state.survivors, id)

  def precondition(state, {:call, _, :reject_survivor, [id]}),
    do: Map.has_key?(state.survivors, id)

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :boot, []}) do
    %{state | up: true, orphans: %{}}
  end

  def next_state(state, _res, {:call, _, :start_owned, [id]}) do
    %{state | next: id + 1, owned: Map.put(state.owned, id, :running)}
  end

  def next_state(state, _res, {:call, _, :start_durable, [id, snapshot?]}) do
    %{state | next: id + 1, durable: Map.put(state.durable, id, %{snapshot: snapshot?})}
  end

  def next_state(state, _res, {:call, _, :stop_owned, [id]}) do
    %{state | owned: Map.delete(state.owned, id)}
  end

  def next_state(state, _res, {:call, _, :owned_exits, [id]}) do
    %{state | owned: Map.delete(state.owned, id)}
  end

  def next_state(state, _res, {:call, _, :stop_durable, [id]}) do
    %{state | durable: Map.delete(state.durable, id)}
  end

  def next_state(state, _res, {:call, _, :durable_exits, [id]}) do
    %{state | durable: Map.delete(state.durable, id)}
  end

  def next_state(state, _res, {:call, _, :adopt_survivor, [id]}) do
    %{
      state
      | survivors: Map.delete(state.survivors, id),
        durable: Map.put(state.durable, id, %{snapshot: true})
    }
  end

  def next_state(state, _res, {:call, _, :reject_survivor, [id]}) do
    %{state | survivors: Map.delete(state.survivors, id)}
  end

  def next_state(state, _res, {:call, _, :restart_service, []}), do: state

  def next_state(state, _res, {:call, _, :die, []}) do
    {checkpointed, uncheckpointed} =
      Enum.split_with(state.durable, fn {_id, %{snapshot: snap?}} -> snap? end)

    new_survivors =
      Map.merge(
        state.survivors,
        Map.new(checkpointed, fn {id, _} -> {id, :detached} end)
      )

    new_orphans =
      state.orphans
      |> Map.merge(state.owned)
      |> Map.merge(Map.new(uncheckpointed, fn {id, _} -> {id, :uncheckpointed} end))

    %{
      state
      | up: false,
        owned: %{},
        durable: %{},
        survivors: new_survivors,
        orphans: new_orphans
    }
  end

  # --- postconditions ----------------------------------------------------------------

  def postcondition(state, {:call, _, :boot, []}, result) do
    expected_scopes = expected_scopes(%{state | up: true, orphans: %{}})

    result.orphans_dead == Enum.sort(Map.keys(state.orphans)) and
      result.survivors_alive == Enum.sort(Map.keys(state.survivors)) and
      result.other_mc_alive == true and
      result.active_scopes == expected_scopes
  end

  def postcondition(state, {:call, _, :start_owned, [id]} = call, result) do
    next = next_state(state, result, call)

    result.scoped == true and result.helper_alive == true and
      result.active_scopes == expected_scopes(next) and
      Process.get({:scope, id}) != nil
  end

  def postcondition(state, {:call, _, :start_durable, [_id, _snap]} = call, result) do
    next = next_state(state, result, call)

    result.scoped == true and result.helper_alive == true and
      result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :stop_owned, [_id]} = call, result) do
    next = next_state(state, result, call)
    result.helper_dead == true and result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :owned_exits, [_id]} = call, result) do
    next = next_state(state, result, call)
    result.helper_dead == true and result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :stop_durable, [_id]} = call, result) do
    next = next_state(state, result, call)
    result.helper_dead == true and result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :durable_exits, [_id]} = call, result) do
    next = next_state(state, result, call)
    result.helper_dead == true and result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :adopt_survivor, [_id]} = call, result) do
    next = next_state(state, result, call)

    result.scope_preserved == true and result.helper_alive == true and
      result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :reject_survivor, [_id]} = call, result) do
    next = next_state(state, result, call)
    result.helper_dead == true and result.active_scopes == expected_scopes(next)
  end

  def postcondition(state, {:call, _, :restart_service, []}, result) do
    result.all_live_alive == true and result.other_mc_alive == true and
      result.active_scopes == expected_scopes(state)
  end

  def postcondition(_state, {:call, _, :die, []}, result), do: result == :ok

  # --- commands ----------------------------------------------------------------------

  def boot do
    new_mc()
    start_service()
    _ = Durable.survivors()

    orphan_ids = Process.delete(:orphan_ids) || []

    orphans_dead =
      for id <- orphan_ids,
          helper = Process.delete({:helper, id}),
          await_gone(helper, 100) do
        Process.delete({:scope, id})
        Process.delete({:dir, id})
        Process.delete({:sub, id})
        id
      end
      |> Enum.sort()

    survivor_ids = Process.get(:survivor_ids, [])

    survivors_alive =
      for(
        id <- survivor_ids,
        helper = Process.get({:helper, id}),
        not Orphans.gone?(helper),
        do: id
      )
      |> Enum.sort()

    %{
      orphans_dead: orphans_dead,
      survivors_alive: survivors_alive,
      other_mc_alive: other_mc_alive?(),
      active_scopes: active_scopes()
    }
  end

  def start_owned(id) do
    {:ok, sub} = Subprocess.start(program())
    helper = read_helper_pid!(sub)
    scope = Subprocess.scope(sub)

    Process.put({:sub, id}, sub)
    Process.put({:helper, id}, helper)
    Process.put({:scope, id}, scope)
    Process.put({:kind, id}, :owned)

    %{
      scoped: is_binary(scope),
      helper_alive: not Orphans.gone?(helper),
      active_scopes: active_scopes()
    }
  end

  def start_durable(id, snapshot?) do
    {:ok, sub} = Subprocess.start(program(), durable: "t-#{id}")
    helper = read_helper_pid!(sub)
    scope = Subprocess.scope(sub)
    dir = sub.durable.dir

    if snapshot? do
      File.write!(
        Path.join(dir, "snapshot"),
        :erlang.term_to_binary(%{format: 1, runtime: HalC2.Codex.ThreadRuntime, state: %{}})
      )
    end

    Process.put({:sub, id}, sub)
    Process.put({:helper, id}, helper)
    Process.put({:scope, id}, scope)
    Process.put({:dir, id}, dir)
    Process.put({:snapshot, id}, snapshot?)
    Process.put({:kind, id}, :durable)

    %{
      scoped: is_binary(scope),
      helper_alive: not Orphans.gone?(helper),
      active_scopes: active_scopes()
    }
  end

  def stop_owned(id) do
    sub = Process.delete({:sub, id})
    helper = Process.delete({:helper, id})
    Process.delete({:scope, id})
    Process.delete({:kind, id})

    _ = Subprocess.stop(sub)
    _ = :sys.get_state(Orphans)

    %{
      helper_dead: await_gone(helper, 100),
      active_scopes: active_scopes()
    }
  end

  def owned_exits(id) do
    sub = Process.delete({:sub, id})
    helper = Process.delete({:helper, id})
    Process.delete({:scope, id})
    Process.delete({:kind, id})
    reader = sub.reader

    :ok = Subprocess.write_line(sub, "exit")

    receive do
      {:subprocess_eof, ^reader} -> :ok
    after
      5_000 -> raise "owned agent did not reach EOF"
    end

    _ = :sys.get_state(Orphans)

    %{
      helper_dead: await_gone(helper, 100),
      active_scopes: active_scopes()
    }
  end

  def stop_durable(id) do
    sub = Process.delete({:sub, id})
    helper = Process.delete({:helper, id})
    Process.delete({:scope, id})
    Process.delete({:dir, id})
    Process.delete({:snapshot, id})
    Process.delete({:kind, id})

    _ = Subprocess.stop(sub)
    _ = :sys.get_state(Orphans)

    %{
      helper_dead: await_gone(helper, 100),
      active_scopes: active_scopes()
    }
  end

  def durable_exits(id) do
    sub = Process.delete({:sub, id})
    helper = Process.delete({:helper, id})
    Process.delete({:scope, id})
    Process.delete({:dir, id})
    Process.delete({:snapshot, id})
    Process.delete({:kind, id})
    reader = sub.reader

    :ok = Subprocess.write_line(sub, "exit")

    receive do
      {:subprocess_eof, ^reader} -> :ok
    after
      5_000 -> raise "durable agent did not reach EOF"
    end

    _ = :sys.get_state(Orphans)

    %{
      helper_dead: await_gone(helper, 100),
      active_scopes: active_scopes()
    }
  end

  def adopt_survivor(id) do
    dir = Process.get({:dir, id})
    expected_scope = Process.get({:scope, id})
    helper = Process.get({:helper, id})
    {:ok, sub} = Subprocess.adopt(dir, 0)
    # Drain the initial helper-pid line written before MC death.
    _ = read_helper_pid!(sub)

    Process.put({:sub, id}, sub)
    Process.put({:kind, id}, :durable)
    Process.put(:survivor_ids, List.delete(Process.get(:survivor_ids, []), id))

    %{
      scope_preserved: Subprocess.scope(sub) == expected_scope,
      helper_alive: not Orphans.gone?(helper),
      active_scopes: active_scopes()
    }
  end

  def reject_survivor(id) do
    dir = Process.delete({:dir, id})
    helper = Process.delete({:helper, id})
    Process.delete({:scope, id})
    Process.delete({:snapshot, id})
    Process.put(:survivor_ids, List.delete(Process.get(:survivor_ids, []), id))

    Durable.kill_dir(dir)

    %{
      helper_dead: await_gone(helper, 100),
      active_scopes: active_scopes()
    }
  end

  def restart_service do
    kill_service()
    start_service()

    all_live_alive =
      for {{:helper, _id}, helper} <- Process.get(), reduce: true do
        acc -> acc and not Orphans.gone?(helper)
      end

    %{
      all_live_alive: all_live_alive,
      other_mc_alive: other_mc_alive?(),
      active_scopes: active_scopes()
    }
  end

  def die do
    # Detach durable programs cleanly while Recovery.stopping?() is true, simulating an MC
    # shutdown/restart where durable agents survive; leave owned programs running as dead-MC
    # orphans.
    Recovery.leaving(true)

    durable_entries =
      for {{:kind, id}, :durable} <- Process.get() do
        sub = Process.delete({:sub, id})
        Process.delete({:kind, id})
        snap? = Process.get({:snapshot, id}, false)
        :detached = Subprocess.stop(sub)
        {id, snap?}
      end

    owned_ids =
      for {{:kind, id}, :owned} <- Process.get() do
        Process.delete({:kind, id})
        id
      end

    kill_service()
    Recovery.leaving(false)

    mc = Process.delete(:mc)
    :ok = Exile.Process.kill(mc, :sigkill)
    {:ok, _} = Exile.Process.await_exit(mc)
    :persistent_term.erase(Orphans)
    Scopes.reset()

    new_survivors = for {id, true} <- durable_entries, do: id
    uncheckpointed = for {id, false} <- durable_entries, do: id

    Process.put(:survivor_ids, (Process.get(:survivor_ids, []) ++ new_survivors) |> Enum.uniq())

    Process.put(
      :orphan_ids,
      (Process.get(:orphan_ids, []) ++ owned_ids ++ uncheckpointed) |> Enum.uniq()
    )

    :ok
  end

  # --- helpers -----------------------------------------------------------------------

  defp read_helper_pid!(sub) do
    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, [line | _]} ->
        Subprocess.ack(sub)
        line |> String.trim() |> String.to_integer()
    after
      5_000 -> raise "agent did not emit helper pid"
    end
  end

  defp new_mc do
    {:ok, mc} = Exile.Process.start_link(["sleep", "600"], stderr: :disable)
    {:ok, os_pid} = Exile.Process.os_pid(mc)
    started = Orphans.started(os_pid)
    Process.put(:mc, mc)
    Process.put(:owner, %{"pid" => os_pid, "started" => started})
  end

  defp start_service do
    owner = Process.get(:owner)
    {:ok, _} = GenServer.start(Orphans, [owner: fn -> owner end], name: Orphans)
    :ok
  end

  defp kill_service do
    if pid = Process.whereis(Orphans) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    end
  end

  defp start_other_mc_agent!(other_home) do
    pid_file = Path.join(other_home, "helper.pid")
    unit = Scopes.new_unit(other_home)
    slice = Scopes.slice(other_home)

    argv =
      FakeSystemd.wrap_argv(
        [
          "sh",
          "-c",
          "setsid sh -c 'echo $$ > \"$1\"; exec sleep 60' _ \"$1\" >/dev/null 2>&1 & sleep 60",
          "_",
          pid_file
        ],
        unit,
        slice
      )

    {:ok, proc} = Exile.Process.start_link(argv, stderr: :disable)
    helper = await_pid_file!(pid_file, 200)
    Process.put(:other_mc, %{proc: proc, unit: unit, home: other_home, helper: helper})
  end

  defp other_mc_alive? do
    case Process.get(:other_mc) do
      %{unit: unit, home: home, helper: helper} ->
        not Orphans.gone?(helper) and Scopes.list(home) == {:ok, [unit]}

      nil ->
        false
    end
  end

  defp active_scopes do
    {:ok, scopes} = Scopes.list()
    Enum.sort(scopes)
  end

  defp expected_scopes(state) do
    ids =
      Map.keys(state.owned) ++
        Map.keys(state.durable) ++
        Map.keys(state.survivors) ++
        Map.keys(state.orphans)

    ids
    |> Enum.map(&Process.get({:scope, &1}))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  defp await_gone(pid, 0), do: Orphans.gone?(pid)

  defp await_gone(pid, tries) do
    if Orphans.gone?(pid) do
      true
    else
      Process.sleep(10)
      await_gone(pid, tries - 1)
    end
  end

  defp await_pid_file!(path, tries) when tries > 0 do
    case File.read(path) do
      {:ok, content} when content != "" ->
        content |> String.trim() |> String.to_integer()

      _ ->
        Process.sleep(10)
        await_pid_file!(path, tries - 1)
    end
  end

  defp cleanup do
    Recovery.leaving(false)
    kill_service()

    for {{:scope, _id}, scope} <- Process.get(), is_binary(scope) do
      FakeSystemd.stop_scope(scope, :kill)
    end

    for {{:dir, _id}, dir} <- Process.get(), is_binary(dir) do
      Durable.kill_dir(dir)
    end

    for {{:sub, _id}, sub} <- Process.get() do
      try do
        Subprocess.stop(sub, 200)
      catch
        :exit, _ -> :ok
      end
    end

    case Process.get(:other_mc) do
      %{proc: proc, unit: unit} ->
        FakeSystemd.stop_scope(unit, :kill)
        Exile.Process.kill(proc, :sigkill)
        Exile.Process.await_exit(proc, 1_000)

      _ ->
        :ok
    end

    if mc = Process.get(:mc) do
      Exile.Process.kill(mc, :sigkill)
      Exile.Process.await_exit(mc, 1_000)
    end

    :persistent_term.erase(Orphans)
    Scopes.reset()

    for {key, _} <- Process.get(),
        match?({:sub, _}, key) or match?({:helper, _}, key) or match?({:scope, _}, key) or
          match?({:dir, _}, key) or match?({:snapshot, _}, key) or match?({:kind, _}, key) or
          key in [:mc, :owner, :other_mc, :other_home, :survivor_ids, :orphan_ids],
        do: Process.delete(key)
  end
end

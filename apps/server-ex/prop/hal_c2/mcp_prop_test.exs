defmodule HalC2.McpPropTest do
  @moduledoc """
  `HalC2.Mcp` against a model of its promises: a thread's credential answers
  until it is revoked or the MC restarts, through a crash of the server alone
  (`crash`, which may revoke a thread while the server is down: that revocation
  holds once it is back); `initialize` always answers 200
  for a live credential and opens a session, `server/discover` (`discover_as`) answers
  the same credentials and opens none; a session lives until the
  credential that opened it ends it, its credential is revoked, or the server
  restarts, except one a reattached program holds (`save` checkpoints a thread's
  durable program; `reattach_restart` takes the MC down with those programs saving as
  they go, after the server's table went, and the next MC restores what they saved —
  never a credential revoked since the save before; `break_tombstone` makes a program's
  record of revocations unwritable, unreadable, or its whole dir read-only (`:frozen`),
  and `heal` undoes it. A program then restores none once a revocation missed it; while
  unreadable, none until a later restore can read it, its saves keeping them meanwhile;
  and while frozen, the revocation waits, kept out of every save until one can write it,
  and out of every restore, through a reattach or a `durable_restart` of the process
  that remembers it, which forgets what it held back, even one that starts with the
  programs' dirs out of sight (`:blind`) or after a crash tore the last line of its
  record (`tear_ledger`)). Code loaded over the
  running server (`reload`, a `code_change` as a release upgrade runs) and a server
  whose sessions table was never made (`lose_sessions_table`, as one started
  before sessions were kept) must not break the handshake: sessions are lost,
  never the connect.

  A caller is a `{thread, instance}` from a small pool; a handle (an integer)
  names each session, so a counterexample reads `initialize({"t-a", "codex"})`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity

  @threads ["t-a", "t-b"]
  @instances ["codex", "claudeAgent"]

  property "credentials and sessions keep their promises",
    numtests: HalC2.Prop.numtests(300),
    max_size: 50 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run_case(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The counterexample of hal-c2/hal-c2#2149, run whole every time: the stop's save
  # came from what the runtime kept before a revocation whose record then went
  # unreadable, so the next MC held the revoked credential back and saved it again.
  test "a revocation whose record goes unreadable leaves the stop's save" do
    replay([
      {:mint, [{"t-a", "claudeAgent"}]},
      {:save, ["t-a"]},
      {:revoke, ["t-a"]},
      {:break_tombstone, ["t-a", :unreadable]},
      {:reattach_restart, []},
      {:save, ["t-a"]}
    ])
  end

  # hal-c2/hal-c2#2111: a read-only dir took no record of the revocation, and the MC
  # (or what remembered it) went before the dir was writable again.
  test "a revocation a read-only dir refused is not restored after a restart" do
    for {torn, restarts} <- [
          {[], []},
          {[], [{:durable_restart, [:seeing]}]},
          {[], [{:durable_restart, [:blind]}]},
          {[{:tear_ledger, []}], [{:durable_restart, [:seeing]}]}
        ] do
      replay(
        [
          {:mint, [{"t-a", "claudeAgent"}]},
          {:save, ["t-a"]},
          {:break_tombstone, ["t-a", :frozen]}
        ] ++
          torn ++
          [{:revoke, ["t-a"]}] ++
          restarts ++
          [{:reattach_restart, []}, {:heal, ["t-a"]}, {:ping_as, [{"t-a", "claudeAgent"}]}]
      )
    end
  end

  defp replay(steps) do
    Process.flag(:trap_exit, true)

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    {history, state, result} = run_case(cmds)
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  defp run_case(cmds) do
    home = HalC2.Prop.scratch_home("mcp")
    Process.put(:mcp_home, home)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      Durable,
      HalC2.Mcp
    ])

    {:ok, registry} =
      Agent.start_link(fn -> %{auth: %{}, sessions: %{}, next: 1, programs: %{}} end)

    Process.put(:mcp_registry, registry)
    {history, state, result} = run_commands(__MODULE__, cmds)
    Enum.each(programs(), fn {_thread, pid} -> Agent.stop(pid) end)
    heal_all()
    Agent.stop(registry)
    HalC2.Prop.stop_services()
    {history, state, result}
  end

  # --- wrappers the commands call ------------------------------------------------

  defp registry, do: Process.get(:mcp_registry)

  defp auth(caller),
    do: Agent.get(registry(), & &1.auth[caller]) || "Bearer [REDACTED]"

  defp request(caller, method, params \\ %{}) do
    body =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    HalC2.Mcp.handle_request(auth(caller), %{}, body)
  end

  def mint({thread, instance} = caller) do
    %{authorization: authorization} = HalC2.Mcp.server(thread, instance)
    Agent.update(registry(), &%{&1 | auth: Map.put(&1.auth, caller, authorization)})
    :ok
  end

  def initialize(caller) do
    case request(caller, "initialize", %{"protocolVersion" => "2025-06-18"}) do
      {200, %{"mcp-session-id" => session_id}, _} ->
        handle =
          Agent.get_and_update(registry(), fn state ->
            {state.next,
             %{
               state
               | sessions: Map.put(state.sessions, state.next, session_id),
                 next: state.next + 1
             }}
          end)

        {:ok, handle}

      {status, _, _} ->
        {:error, status}
    end
  end

  def ping_as(caller) do
    {status, _, _} = request(caller, "ping")
    status
  end

  # A request of MCP 2026-07-28 and whether it opened a session, which it never does.
  def discover_as(caller) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    request = %{"id" => 1, "method" => "server/discover", "params" => %{"_meta" => meta}}
    headers = HalC2.Mcp.Protocol.headers(request)
    {status, answered, _} = HalC2.Mcp.handle_request(auth(caller), headers, JSON.encode!(request))
    {status, Map.has_key?(answered, "mcp-session-id")}
  end

  def session_live(handle) do
    session_id = Agent.get(registry(), & &1.sessions[handle]) || "no-such-session"
    HalC2.Mcp.session?(session_id)
  end

  # A `DELETE /mcp` for session `handle`, carrying `caller`'s credential.
  def end_session(caller, handle) do
    session_id = Agent.get(registry(), & &1.sessions[handle]) || "no-such-session"
    HalC2.Mcp.end_session(auth(caller), session_id)
  end

  def revoke(thread), do: HalC2.Mcp.revoke(thread)

  # A server started before sessions were kept: the table its newer code
  # answers initialize with was never made.
  def lose_sessions_table do
    if :ets.whereis(HalC2.Mcp.Sessions) != :undefined, do: :ets.delete(HalC2.Mcp.Sessions)
    :ok
  end

  # Code loaded over the running server, as a release upgrade migrates it.
  def reload do
    pid = Process.whereis(HalC2.Mcp)
    :sys.suspend(pid)
    :ok = :sys.change_code(pid, HalC2.Mcp, nil, :hot)
    :sys.resume(pid)
    :ok
  end

  # The server alone stops and starts again, its heir holding its tables meanwhile, and
  # `thread` (unless nil) is revoked in that gap.
  def crash(thread) do
    :ok = Supervisor.terminate_child(HalC2.Mcp.Supervisor, HalC2.Mcp)
    if thread, do: HalC2.Mcp.revoke(thread)
    {:ok, _} = Supervisor.restart_child(HalC2.Mcp.Supervisor, HalC2.Mcp)
    :ok
  end

  # The MC restarts with no durable program: those it ran go with it.
  def restart do
    Enum.each(programs(), fn {_thread, pid} -> Agent.stop(pid) end)
    Agent.update(registry(), &%{&1 | programs: %{}})
    heal_all()
    HalC2.Prop.restart_service(HalC2.Mcp, fn -> HalC2.Prop.restart_service(Durable) end)
  end

  defp programs, do: Agent.get(registry(), & &1.programs)

  # A durable program of `thread` checkpoints: its runtime saves, with the server up,
  # answering whose credentials the save on disk holds.
  # Each program is an Agent holding its runtime's state and dir, so what `Durable`
  # keeps in the runtime's process stays in it.
  def save(thread) do
    pid =
      programs()[thread] ||
        tap(program(thread), fn pid ->
          Agent.update(registry(), &put_in(&1.programs[thread], pid))
        end)

    Agent.get_and_update(pid, fn {state, dir} ->
      point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
      state = Durable.checkpoint(point, __MODULE__, state, & &1)
      {saved(dir), {state, dir}}
    end)
  end

  # Whose credentials a program's save on disk holds.
  defp saved(dir) do
    case File.read(Path.join(dir, "snapshot")) do
      {:ok, binary} ->
        MapSet.new(:erlang.binary_to_term(binary).mcp, fn {_, c, _} ->
          {c.thread_id, c.instance}
        end)

      {:error, _} ->
        MapSet.new()
    end
  end

  # The MC stops with its durable programs: each runtime saves again on the way down,
  # after the server (and its table) went, and the next MC, which remembers nothing of
  # this one, reattaches to it, restoring the credentials that save holds. The programs
  # run on.
  def reattach_restart do
    runtimes = Map.values(programs())

    HalC2.Prop.restart_service(HalC2.Mcp, fn ->
      HalC2.Orchestration.Recovery.leaving(true)

      Enum.each(runtimes, &leave/1)

      HalC2.Orchestration.Recovery.leaving(false)
      HalC2.Prop.restart_service(Durable)
    end)

    Enum.each(runtimes, fn pid ->
      Agent.update(pid, fn {state, dir} ->
        snapshot = :erlang.binary_to_term(File.read!(Path.join(dir, "snapshot")))
        state = Durable.restored(state, :conn, nil, snapshot)
        # The flush a runtime would take for what the program wrote meanwhile.
        receive(do: (:flush -> :ok), after: (0 -> :ok))
        {state, dir}
      end)
    end)
  end

  # `Durable` alone restarts, the MC and its runtimes running on; `:blind`, with the
  # programs' dirs out of its sight (their parent unreadable) while it starts.
  def durable_restart(:seeing), do: HalC2.Prop.restart_service(Durable)

  def durable_restart(:blind) do
    HalC2.Prop.restart_service(Durable, fn ->
      File.mkdir_p!(Durable.root())
      File.chmod!(Durable.root(), 0o000)
    end)
  after
    File.chmod!(Durable.root(), 0o755)
  end

  # A crash mid-append leaves the ledger of refused revocations ending in a torn line.
  def tear_ledger do
    File.mkdir_p!(HalC2.Paths.data_dir())
    File.write!(Path.join(HalC2.Paths.data_dir(), "durable-revoked"), "torn", [:append])
  end

  defp leave(pid),
    do:
      Agent.update(pid, fn {state, dir} -> {Durable.leaving(state, &Function.identity/1), dir} end)

  defp program(thread) do
    {:ok, pid} =
      Agent.start(fn ->
        dir = Durable.new_dir(thread)
        File.mkdir_p!(dir)
        File.touch!(Path.join(dir, "mcp"))
        {%{thread_id: thread, buffer: %{}}, dir}
      end)

    pid
  end

  # The disk under a program's record of revocations fails: `:unwritable` (a full disk),
  # `:unreadable`, or `:frozen`, its whole dir read-only.
  def break_tombstone(thread, how) do
    dir = program_dir(thread)
    heal_dir(dir)
    path = Path.join(dir, "revoked")
    unless File.exists?(path), do: File.write!(path, "")

    case how do
      :unwritable -> File.chmod!(path, 0o444)
      :unreadable -> File.chmod!(path, 0o000)
      :frozen -> with :ok <- File.chmod(path, 0o444), do: File.chmod!(dir, 0o555)
    end
  end

  def heal(thread), do: heal_dir(program_dir(thread))

  defp program_dir(thread), do: Agent.get(programs()[thread], &elem(&1, 1))

  defp heal_dir(dir) do
    File.chmod!(dir, 0o755)
    path = Path.join(dir, "revoked")
    if File.exists?(path), do: File.chmod!(path, 0o644), else: :ok
  end

  # So the scratch home can be removed, and an earlier program's dir takes revocations.
  defp heal_all do
    case File.ls(Durable.root()) do
      {:ok, names} -> Enum.each(names, &heal_dir(Path.join(Durable.root(), &1)))
      {:error, _} -> :ok
    end
  end

  # --- the model -------------------------------------------------------------------

  def initial_state,
    do: %{
      creds: MapSet.new(),
      sessions: %{},
      next: 1,
      kept: true,
      programs: %{},
      last: %{},
      held: %{},
      broken: %{},
      dropped: MapSet.new(),
      unsaved: MapSet.new()
    }

  defp caller, do: {oneof(@threads), oneof(@instances)}

  def command(state) do
    handles = Enum.to_list(1..max(state.next, 1))

    frequency([
      {4, {:call, __MODULE__, :mint, [caller()]}},
      {4, {:call, __MODULE__, :initialize, [caller()]}},
      {3, {:call, __MODULE__, :ping_as, [caller()]}},
      {2, {:call, __MODULE__, :discover_as, [caller()]}},
      {3, {:call, __MODULE__, :session_live, [oneof(handles)]}},
      {2, {:call, __MODULE__, :end_session, [caller(), oneof(handles)]}},
      {2, {:call, __MODULE__, :revoke, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :lose_sessions_table, []}},
      {1, {:call, __MODULE__, :reload, []}},
      {1, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :crash, [oneof([nil | @threads])]}},
      {3, {:call, __MODULE__, :save, [oneof(@threads)]}},
      {3, {:call, __MODULE__, :reattach_restart, []}},
      {2, {:call, __MODULE__, :durable_restart, [oneof([:seeing, :blind])]}},
      {1, {:call, __MODULE__, :tear_ledger, []}},
      {3,
       {:call, __MODULE__, :break_tombstone,
        [oneof(@threads), oneof([:unwritable, :unreadable, :frozen])]}},
      {2, {:call, __MODULE__, :heal, [oneof(@threads)]}}
    ])
  end

  def precondition(state, {:call, _, :initialize, [caller]}),
    do: MapSet.member?(state.creds, caller)

  def precondition(state, {:call, _, :break_tombstone, [thread, _how]}),
    do: Map.has_key?(state.programs, thread)

  def precondition(state, {:call, _, :heal, [thread]}),
    do: Map.has_key?(state.programs, thread)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :mint, [caller]}),
    do: %{state | creds: MapSet.put(state.creds, caller)}

  def next_state(state, _result, {:call, _, :initialize, [caller]}) do
    sessions =
      if state.kept, do: Map.put(state.sessions, state.next, caller), else: state.sessions

    %{state | sessions: sessions, next: state.next + 1}
  end

  def next_state(state, _result, {:call, _, :end_session, [caller, handle]} = call) do
    if may_end?(state, call) and state.sessions[handle] == caller,
      do: %{state | sessions: Map.delete(state.sessions, handle)},
      else: state
  end

  # A revoked credential is gone for good: no program that saved it before restores it,
  # one whose record of it failed restores none, and one whose dir is read-only keeps
  # it in memory until a save can record it. Credentials a program holds back go with
  # any revocation of its thread.
  def next_state(state, _result, {:call, _, :revoke, [thread]}) do
    revoked? =
      Map.has_key?(state.programs, thread) and
        (Enum.any?(state.creds, &(elem(&1, 0) == thread)) or
           MapSet.size(Map.get(state.held, thread, MapSet.new())) > 0)

    state =
      case revoked? && state.broken[thread] do
        how when how in [:unwritable, :unreadable] ->
          %{state | dropped: MapSet.put(state.dropped, thread)}

        :frozen ->
          %{state | unsaved: MapSet.put(state.unsaved, thread)}

        _recorded ->
          state
      end

    %{
      state
      | creds: MapSet.reject(state.creds, &(elem(&1, 0) == thread)),
        sessions: Map.reject(state.sessions, fn {_, {t, _}} -> t == thread end),
        programs: Map.new(state.programs, fn {t, saved} -> {t, forget(saved, thread)} end),
        last: Map.new(state.last, fn {t, kept} -> {t, forget(kept, thread)} end),
        held: Map.delete(state.held, thread)
    }
  end

  # Credentials and sessions outlive the crash, and a table the server never made it
  # makes as it starts again.
  def next_state(state, _result, {:call, _, :crash, [nil]}), do: %{state | kept: true}

  def next_state(state, result, {:call, m, :crash, [thread]}),
    do:
      next_state(
        next_state(state, result, {:call, m, :revoke, [thread]}),
        result,
        {:call, m, :crash, [nil]}
      )

  def next_state(state, _result, {:call, _, :lose_sessions_table, []}),
    do: %{state | sessions: %{}, kept: false}

  def next_state(state, _result, {:call, _, :reload, []}), do: %{state | kept: true}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{
      state
      | creds: MapSet.new(),
        sessions: %{},
        kept: true,
        programs: %{},
        last: %{},
        held: %{},
        broken: %{},
        dropped: MapSet.new(),
        unsaved: MapSet.new()
    }

  # A program saves the thread's live credentials and those it holds back, unless its
  # dir is read-only; its runtime keeps the live ones for its last save either way.
  def next_state(state, _result, {:call, _, :save, [thread]}) do
    state = settle(state, thread)
    live = MapSet.filter(state.creds, &(elem(&1, 0) == thread))
    state = put_in(state.last[thread], live)

    if state.broken[thread] == :frozen,
      do: state,
      else: put_in(state.programs[thread], MapSet.union(live, held(state, thread)))
  end

  def next_state(state, _result, {:call, _, :break_tombstone, [thread, how]}),
    do: put_in(state.broken[thread], how)

  def next_state(state, _result, {:call, _, :heal, [thread]}),
    do: %{state | broken: Map.delete(state.broken, thread)}

  # Each program saves what its runtime kept on the way down, unless its dir is
  # read-only; the next MC holds what they saved and can hand back, and nothing else.
  def next_state(state, _result, {:call, _, :reattach_restart, []}) do
    state = Enum.reduce(Map.keys(state.programs), state, &settle(&2, &1))

    saved =
      Map.new(state.programs, fn {thread, saved} ->
        if state.broken[thread] == :frozen,
          do: {thread, saved},
          else: {thread, MapSet.union(state.last[thread] || MapSet.new(), held(state, thread))}
      end)

    restored =
      Map.new(saved, fn {thread, saved} ->
        cond do
          thread in state.dropped -> {thread, {MapSet.new(), MapSet.new()}}
          state.broken[thread] == :unreadable -> {thread, {MapSet.new(), saved}}
          true -> {thread, {saved, MapSet.new()}}
        end
      end)

    %{
      state
      | creds:
          Enum.reduce(restored, MapSet.new(), fn {_, {now, _}}, acc -> MapSet.union(acc, now) end),
        sessions: %{},
        kept: true,
        programs: saved,
        last: Map.new(restored, fn {thread, {now, _}} -> {thread, now} end),
        held: Map.new(restored, fn {thread, {_, later}} -> {thread, later} end)
    }
  end

  # What `Durable` held back is gone with it, and no runtime's save from before it can
  # be told from one that kept a credential revoked since: a stop saves none of them.
  # The revocations a dir refused are back from the MC's ledger.
  def next_state(state, _result, {:call, _, :durable_restart, [_how]}),
    do: %{state | held: %{}, last: %{}}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :initialize, [_caller]}, result),
    do: result == {:ok, state.next}

  def postcondition(state, {:call, _, :ping_as, [caller]}, result),
    do: result == if(MapSet.member?(state.creds, caller), do: 200, else: 401)

  def postcondition(state, {:call, _, :discover_as, [caller]}, result),
    do: result == {if(MapSet.member?(state.creds, caller), do: 200, else: 401), false}

  def postcondition(state, {:call, _, :session_live, [handle]}, result),
    do: result == Map.has_key?(state.sessions, handle)

  def postcondition(state, {:call, _, :end_session, _} = call, result),
    do: result == if(may_end?(state, call), do: :ok, else: :error)

  # A save holds the thread's live credentials and those its program holds back.
  def postcondition(state, {:call, _, :save, [thread]}, result) do
    state = settle(state, thread)
    live = MapSet.filter(state.creds, &(elem(&1, 0) == thread))
    state.broken[thread] == :frozen or result == MapSet.union(live, held(state, thread))
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp forget(saved, thread), do: MapSet.reject(saved, &(elem(&1, 0) == thread))

  defp held(state, thread), do: Map.get(state.held, thread, MapSet.new())

  # A save first retries the revocation its dir refused: recorded once its dir is
  # writable, or by dropping `mcp` once only `revoked` is broken.
  defp settle(state, thread) do
    case thread in state.unsaved && state.broken[thread] do
      false ->
        state

      :frozen ->
        state

      nil ->
        %{state | unsaved: MapSet.delete(state.unsaved, thread)}

      _broken ->
        %{
          state
          | unsaved: MapSet.delete(state.unsaved, thread),
            dropped: MapSet.put(state.dropped, thread)
        }
    end
  end

  # Only a live credential ends a session, and only one it opened: a session this
  # MC no longer has ends for any live credential.
  defp may_end?(state, {:call, _, :end_session, [caller, handle]}),
    do: MapSet.member?(state.creds, caller) and state.sessions[handle] in [nil, caller]
end

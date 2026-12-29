defmodule HalC2.ShellPropTest do
  @moduledoc """
  `HalC2.Shell` against a model of the cluster sidebar: this MC's rows and its
  `{epoch, rev}` version, a few simulated members with versions of their own, and
  clients that subscribe from what they hold and resume after a disconnect.

  Members are played by this test through `:shell_transport` (`Wire`): the shell's
  casts to a member arrive here, and the member answers as a real one would. After
  every command the test settles the exchange: it syncs with the shell, answers
  what the shell sent, and repeats until nothing is left, so the model can say what
  every party holds at rest.

  The promises checked:

    * the shell holds this MC's rows, as the store has them after a restart, save
      those of streams an import has not finished, and every connected member's rows
      as that member has them;
    * a member holds this MC's rows as of the shell's version;
    * a client resuming from a version is sent exactly the rows changed after it,
      or everything with `reset` when the version is of another epoch, and from then
      on holds what the shell holds, never seeing a version go back within an epoch;
    * a client with a settled limit, whenever an MC's rows reach it whole, lacks just
      the older settled threads of each project that are neither pinned nor snoozed,
      is told how many of each, and is sent each of them once it changes;
    * a client that omits idle subagents lacks just the idle ones (`s3`/`r3` not
      running) of an MC it is sent whole, and is sent each of them once it
      changes — a resume from what it holds (`have`) is never filtered, so a
      subagent that went idle while it was away still replaces its held row;
    * a plain subscriber is sent the rows of every member the shell holds, even
      when it has none;
    * a forgotten member's rows are gone and stay gone;
    * subscribers hear whether discovery still tries a member (`link/2`) only of a
      member the shell knows and that is not connected;
    * subscribers stay subscribed across a restart of the shell;
    * a reader of the table, during a restart or a member's reset, never finds a
      row missing that is there before and after;
    * `Shell.query/1` agrees with filtering `Shell.rows/0` by the same MC, id,
      kind, equal fields and present fields, on every state the model reaches.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Shell, Store}

  @moduletag timeout: :infinity

  @streams ~w(s1 s2 s3)
  # A stream an import left unfinished before the shell first started: its row is
  # stored, and the shell does not show it.
  @importing "s4"
  @peers [:"pa@prop.invalid", :"pb@prop.invalid"]
  @clients [:c1, :c2]
  # The settled limit a limited client asks for, and when each settled title settled
  # ("sp" is pinned, "sz" snoozed, "sg" started by a plugin).
  @limit 1
  @settled %{"s1" => 1, "sp" => 1, "sz" => 1, "s2" => 2, "sg" => 2}

  defmodule Wire do
    @moduledoc false
    # Stands in for Erlang distribution: casts to a connected member come to the
    # test process as `{:wire, peer, message}`.

    def connected do
      [{_, peers}] = :ets.lookup(__MODULE__, :connected)
      peers
    end

    def cast(peer, message) do
      [{_, owner}] = :ets.lookup(__MODULE__, :owner)
      if peer in connected(), do: send(owner, {:wire, peer, message})
      :ok
    end
  end

  property "the shell's rows, versions and subscribers keep its promises",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # rows: this MC's rows as the shell holds them, `id => {kind_row, rev}`; stored:
  # the store's. peers: each member's own rows and whether it is connected. held:
  # what the shell holds of a member, `%{v: {epoch, rev}, rows:}`. clients: `:off`,
  # `:on`, or `{:held, view}` with the shell's view when it went away. trim: each
  # client's settled `limit` (or nil), and by MC the ids it was `left_out` of the
  # rows it was last sent whole and not sent since, and the counts it was `told`.
  def initial_state do
    initial = Map.new(@streams, &{&1, {initial_row(&1), 0}})
    stored = Map.new([@importing | @streams], &{&1, initial_row(&1)})

    %{
      run: 0,
      rev: 0,
      rows: initial,
      stored: stored,
      unfinished: MapSet.new([@importing]),
      peers: Map.new(@peers, &{&1, %{run: 0, rev: 0, rows: %{}, connected: false}}),
      held: %{},
      clients: Map.new(@clients, &{&1, :off}),
      trim: Map.new(@clients, &{&1, %{limit: nil, left_out: %{}, told: %{}}})
    }
  end

  def command(state) do
    connected = for {p, %{connected: true}} <- state.peers, do: p
    down = @peers -- connected
    off = for {c, status} <- state.clients, status != :on, do: c
    on = for {c, :on} <- state.clients, do: c

    frequency(
      [
        {6, {:call, __MODULE__, :put_local, [oneof([@importing | @streams]), title()]}},
        {1, {:call, __MODULE__, :put_stored_only, [oneof([@importing | @streams]), title()]}},
        {2, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :import_unfinished, [oneof([@importing | @streams])]}},
        {1, {:call, __MODULE__, :import_finished, [oneof([@importing | @streams])]}},
        {5, {:call, __MODULE__, :peer_put, [oneof(@peers), stream_id(), title()]}},
        {1, {:call, __MODULE__, :peer_restart, [oneof(@peers)]}},
        {3, {:call, __MODULE__, :check, []}},
        {1, {:call, __MODULE__, :link, [oneof(@peers), boolean()]}}
      ] ++
        if(down != [], do: [{3, {:call, __MODULE__, :peer_up, [oneof(down)]}}], else: []) ++
        if(connected != [],
          do: [
            {1, {:call, __MODULE__, :peer_down, [oneof(connected)]}},
            {1, {:call, __MODULE__, :peer_put_lost, [oneof(connected), stream_id(), title()]}},
            {1, {:call, __MODULE__, :peer_other_version, [oneof(connected), other_message()]}},
            {1, {:call, __MODULE__, :announce, []}}
          ],
          else: []
        ) ++
        if(state.held != %{},
          do: [{1, {:call, __MODULE__, :forget, [oneof(Map.keys(state.held))]}}],
          else: []
        ) ++
        if(off != [],
          do: [
            {3, {:call, __MODULE__, :subscribe, [oneof(off), boolean(), boolean(), boolean()]}}
          ],
          else: []
        ) ++
        if(on != [], do: [{2, {:call, __MODULE__, :disconnect, [oneof(on)]}}], else: [])
    )
  end

  defp title, do: oneof(["a", "b", "c" | Map.keys(@settled)])

  # What a member on another HAL-C2 version may send: a message this one does not know,
  # or one it knows with other fields.
  defp other_message do
    oneof([
      {:peer_rows, "m", []},
      {:peer_hello, "m"},
      {:peer_rows, "m", :new, [], %{}},
      {:peer_hello, "m", %{}, :yes, :extra},
      {:put_row, "r1"},
      {:rows_from_the_future, "m", 1}
    ])
  end

  defp stream_id, do: oneof(["r1", "r2", "r3"])

  def precondition(state, {:call, _, :peer_up, [p]}), do: not state.peers[p].connected
  def precondition(state, {:call, _, :peer_down, [p]}), do: state.peers[p].connected
  def precondition(state, {:call, _, :peer_put_lost, [p, _, _]}), do: state.peers[p].connected
  def precondition(state, {:call, _, :forget, [p]}), do: Map.has_key?(state.held, p)
  def precondition(state, {:call, _, :subscribe, [c, _, _, _]}), do: state.clients[c] != :on
  def precondition(state, {:call, _, :disconnect, [c]}), do: state.clients[c] == :on
  # An import marks a stream before the shell is told of it, and the shell is told
  # only once the import is done (`HalC2.Import.PreviousInstall`).
  def precondition(state, {:call, _, :import_unfinished, [id]}),
    do: not Map.has_key?(state.rows, id)

  def precondition(state, {:call, _, :put_local, [id, _]}), do: id not in state.unfinished
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put_local, [id, title]}) do
    kind_row = row(id, title)
    state = put_in(state.stored[id], kind_row)

    case state.rows[id] do
      {^kind_row, _} ->
        state

      _ ->
        rev = state.rev + 1

        %{state | rev: rev, rows: Map.put(state.rows, id, {kind_row, rev})}
        |> changed(:local, [id])
    end
  end

  def next_state(state, _result, {:call, _, :put_stored_only, [id, title]}),
    do: put_in(state.stored[id], row(id, title))

  def next_state(state, _result, {:call, _, :import_unfinished, [id]}),
    do: %{state | unfinished: MapSet.put(state.unfinished, id)}

  def next_state(state, _result, {:call, _, :import_finished, [id]}),
    do: %{state | unfinished: MapSet.delete(state.unfinished, id)}

  def next_state(state, _result, {:call, _, :restart, []}) do
    rows =
      for {id, kind_row} <- state.stored, id not in state.unfinished, into: %{} do
        {id, {kind_row, 0}}
      end

    %{state | run: state.run + 1, rev: 0, rows: rows}
    |> whole(:local, rows)
    |> sync_connected()
  end

  def next_state(state, _result, {:call, _, :peer_up, [p]}),
    do: state |> put_in([:peers, p, :connected], true) |> sync(p)

  def next_state(state, _result, {:call, _, :peer_down, [p]}),
    do: put_in(state.peers[p].connected, false)

  def next_state(state, _result, {:call, _, :peer_put, [p, id, title]}) do
    # An unchanged row is not sent, so whatever was lost stays lost.
    kind_row = row(id, title)

    case state.peers[p].rows[id] do
      {^kind_row, _} -> state
      _ -> state |> peer_change(p, id, title) |> sync(p)
    end
  end

  def next_state(state, _result, {:call, _, :peer_put_lost, [p, id, title]}),
    do: peer_change(state, p, id, title)

  def next_state(state, _result, {:call, _, :peer_restart, [p]}) do
    peer = state.peers[p]
    rows = Map.new(peer.rows, fn {id, {kind_row, _}} -> {id, {kind_row, 0}} end)
    state |> put_in([:peers, p], %{peer | run: peer.run + 1, rev: 0, rows: rows}) |> sync(p)
  end

  def next_state(state, _result, {:call, _, :forget, [p]}) do
    %{state | held: Map.delete(state.held, p)}
    |> put_in([:peers, p, :connected], false)
  end

  def next_state(state, _result, {:call, _, :subscribe, [c, keep?, limit?, omit?]}) do
    old =
      case state.clients[c] do
        {:held, _view} when keep? -> state.trim[c]
        _ -> %{left_out: %{}, told: %{}}
      end

    limit = if limit?, do: @limit

    trim =
      Enum.reduce(sending(state, c, keep?), %{limit: limit, left_out: %{}, told: %{}}, fn
        {mc, %{reset: true, all: all}}, t ->
          {out, told} = if limit, do: model_trim(all), else: {MapSet.new(), nil}
          # Idle subagents join what an MC sent whole left out; a resume delta
          # (below) is never filtered, so one that went idle is sent and leaves.
          out = if omit?, do: MapSet.union(out, model_idle(all)), else: out
          %{t | left_out: Map.put(t.left_out, mc, out), told: Map.put(t.told, mc, told)}

        {mc, %{reset: false, sent: sent}}, t ->
          out = MapSet.difference(Map.get(old.left_out, mc, MapSet.new()), MapSet.new(sent))
          %{t | left_out: Map.put(t.left_out, mc, out), told: Map.put(t.told, mc, old.told[mc])}
      end)

    %{state | clients: Map.put(state.clients, c, :on), trim: Map.put(state.trim, c, trim)}
  end

  def next_state(state, _result, {:call, _, :disconnect, [c]}),
    do: put_in(state.clients[c], {:held, shell_view(state)})

  def next_state(state, _result, _call), do: state

  defp peer_change(state, p, id, title) do
    peer = state.peers[p]
    kind_row = row(id, title)

    case peer.rows[id] do
      {^kind_row, _} ->
        state

      _ ->
        rev = peer.rev + 1
        put_in(state.peers[p], %{peer | rev: rev, rows: Map.put(peer.rows, id, {kind_row, rev})})
    end
  end

  # A connected member's rows reach the shell whole, whatever was lost on the way:
  # all of them in a reset when the shell holds none of this run of the member, else
  # those after what it holds.
  defp sync(state, p) do
    peer = state.peers[p]
    epoch = peer_epoch(p, peer.run)

    if peer.connected do
      state =
        case state.held[p] do
          %{v: {^epoch, held}} ->
            changed(state, p, for({id, {_, rev}} <- peer.rows, rev > held, do: id))

          _ ->
            whole(state, p, peer.rows)
        end

      put_in(state.held[p], %{v: {epoch, peer.rev}, rows: peer.rows})
    else
      state
    end
  end

  # Subscribed clients are sent all of `mc`'s rows: a limited one lacks the older
  # settled threads and is told how many.
  defp whole(state, mc, rows) do
    on_clients(state, fn t ->
      {out, told} = if t.limit, do: model_trim(rows), else: {MapSet.new(), nil}
      %{t | left_out: Map.put(t.left_out, mc, out), told: Map.put(t.told, mc, told)}
    end)
  end

  # Subscribed clients are sent the rows `ids` of `mc`, left out before or not.
  defp changed(state, mc, ids) do
    on_clients(state, fn t ->
      out = MapSet.difference(Map.get(t.left_out, mc, MapSet.new()), MapSet.new(ids))
      put_in(t.left_out[mc], out)
    end)
  end

  defp on_clients(state, fun) do
    trim =
      Map.new(state.trim, fn {c, t} ->
        {c, if(state.clients[c] == :on, do: fun.(t), else: t)}
      end)

    %{state | trim: trim}
  end

  # The settled threads past `@limit` in each project (the user's and the plugins'
  # apart), newest first by when they
  # settled then by id, that are neither pinned nor snoozed: their ids, and how many
  # of each project. Subagents (`s3`/`r3`) are never on the shelf.
  defp model_trim(rows) do
    out =
      rows
      |> Enum.flat_map(fn {id, {{_kind, row}, _rev}} ->
        if Map.has_key?(@settled, row["title"]) and id not in ["s3", "r3"],
          do: [{id, row["title"]}],
          else: []
      end)
      |> Enum.group_by(&model_shelf/1)
      |> Enum.flat_map(fn {_shelf, shelf} ->
        shelf
        |> Enum.sort_by(fn {id, title} -> {@settled[title], id} end, :desc)
        |> Enum.drop(@limit)
        |> Enum.reject(fn {_id, title} -> title in ["sp", "sz"] end)
      end)

    {MapSet.new(out, &elem(&1, 0)), Enum.frequencies_by(out, &model_shelf/1)}
  end

  defp model_shelf({id, "sg"}), do: {:plugin, project(id)}
  defp model_shelf({id, _title}), do: project(id)

  # What subscribing client `c` is sent of each MC the shell knows: `reset` with
  # `all` its rows, or the ids `sent` after the version it holds.
  defp sending(state, c, keep?) do
    have =
      case state.clients[c] do
        {:held, view} when keep? -> view
        _ -> %{}
      end

    Map.new(shell_view(state), fn {mc, %{v: {epoch, rev}, rows: rows}} ->
      case have[mc] do
        %{v: {^epoch, held}} when epoch != nil and held <= rev ->
          {mc, %{reset: false, sent: for({id, {_, r}} <- rows, r > held, do: id)}}

        _ ->
          {mc, %{reset: true, all: rows}}
      end
    end)
  end

  defp sync_connected(state), do: Enum.reduce(@peers, state, &sync(&2, &1))

  # Every MC the shell knows, as `%{v: {epoch, rev}, rows: id => {kind_row, rev}}`.
  defp shell_view(state),
    do: Map.put(state.held, :local, %{v: {{:local, state.run}, state.rev}, rows: state.rows})

  def postcondition(state, {:call, _, :subscribe, [c, keep?, limit?, omit?]}, reply) do
    view = shell_view(state)

    expected =
      Map.new(sending(state, c, keep?), fn {mc, sending} ->
        %{v: v, rows: rows} = view[mc]

        {ids, told} =
          case sending do
            %{reset: true} ->
              {out, told} = if limit?, do: model_trim(rows), else: {MapSet.new(), nil}
              out = if omit?, do: MapSet.union(out, model_idle(rows)), else: out
              {Map.keys(rows) -- MapSet.to_list(out), told}

            %{sent: sent} ->
              {sent, nil}
          end

        sent = Map.new(ids, fn id -> {id, elem(rows[id], 0)} end)
        {mc, %{v: v, reset: sending.reset, rows: sent, told: told}}
      end)

    ok?(reply.sent == expected and reply.errors == [], {:subscribe, expected, reply})
  end

  def postcondition(state, {:call, _, :check, []}, actual) do
    view = shell_view(state)

    plain_rows = fn %{rows: rows} ->
      Map.new(rows, fn {id, {kind_row, _}} -> {id, kind_row} end)
    end

    rows = for {mc, entry} <- view, entry.rows != %{}, into: %{}, do: {mc, plain_rows.(entry)}
    local = view.local

    # A limited client lacks what it was left out of and not sent since.
    client_view = fn t ->
      Map.new(view, fn {mc, e} ->
        out = Map.get(t.left_out, mc, MapSet.new())
        {mc, %{v: e.v, rows: Map.drop(plain_rows.(e), MapSet.to_list(out)), told: t.told[mc]}}
      end)
    end

    clients =
      for {c, :on} <- state.clients,
          into: %{},
          do: {c, %{view: client_view.(state.trim[c]), errors: []}}

    peers_hold =
      for {p, %{connected: true}} <- state.peers,
          into: %{},
          do: {p, %{v: local.v, rows: plain_rows.(local)}}

    expected = %{
      version: local.v,
      rows: rows,
      query_errors: [],
      mcs: Enum.sort(Map.keys(view)),
      clients: clients,
      plain: %{
        rows: plain_rows.(local),
        heard: state.held |> Map.keys() |> Enum.sort(),
        errors: []
      },
      peers_hold: peers_hold
    }

    ok?(actual == expected, {:check, expected, actual})
  end

  # Readers never find a row missing that is there before and after.
  def postcondition(_state, {:call, _, cmd, _}, %{reader: reader})
      when cmd in [:restart, :peer_up, :peer_restart],
      do: ok?(reader == %{missing: [], crashes: 0}, {:reader, reader})

  # Every connected member is told this MC's environment again, and no one else.
  def postcondition(state, {:call, _, :announce, []}, told) do
    connected = for {p, %{connected: true}} <- state.peers, do: p
    ok?(Enum.sort(told) == Enum.sort(connected), {:announced, told, connected})
  end

  def postcondition(state, {:call, _, :link, [p, trying]}, heard) do
    expected =
      if Map.has_key?(state.held, p) and not state.peers[p].connected,
        do: [{:mc, p, if(trying, do: :down, else: :offline)}],
        else: []

    ok?(heard == expected, {:link, expected, heard})
  end

  def postcondition(_state, {:call, _, :peer_other_version, _}, result),
    do: ok?(result == :ignored, {:other_version, result})

  def postcondition(_state, _call, result), do: result == :ok

  defp ok?(true, _detail), do: true

  defp ok?(false, detail) do
    IO.puts("postcondition failed: #{inspect(detail, pretty: true, limit: :infinity)}")
    false
  end

  # --- system under test --------------------------------------------------------

  defp initial_row(id), do: row(id, "init")
  # A thread of its project; settled titles are settled threads (`@settled`).
  defp row(id, title) do
    settled =
      case @settled[title] do
        nil ->
          %{}

        day ->
          %{"settledOverride" => "settled", "settledAt" => "2026-01-0#{day}T00:00:00.000Z"}
      end

    held =
      case title do
        "sp" -> %{"pinnedAt" => "2026-01-01T00:00:00.000Z"}
        "sz" -> %{"snoozedUntil" => "2999-01-01T00:00:00.000Z"}
        "sg" -> %{"plugin" => %{"id" => "code-review"}}
        _ -> %{}
      end

    # `s3` and `r3` are subagents: running while their title is "a", idle (a leaf
    # with nothing waiting) otherwise, so a put can take one from running to idle.
    subagent =
      if id in ["s3", "r3"] do
        running = title == "a"

        %{
          "status" => if(running, do: "running", else: "completed"),
          "activeRunId" => if(running, do: "run-#{id}"),
          "activityRunStatus" => if(running, do: "running"),
          "pendingRuntimeRequest" => nil,
          "pendingBackgroundTasks" => [],
          "lineage" => %{
            "parentThreadId" => "parent-#{id}",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "parent-#{id}"
          }
        }
      else
        %{}
      end

    {"thread",
     Map.merge(%{"id" => id, "title" => title, "projectId" => project(id)}, settled)
     |> Map.merge(held)
     |> Map.merge(subagent)}
  end

  # The idle subagents among `rows` (`id => {kind_row, rev}`), as `Shell` leaves
  # them out of an MC sent whole to a client that asks.
  defp model_idle(rows) do
    MapSet.new(
      for {id, {{_kind, row}, _rev}} <- rows,
          id in ["s3", "r3"],
          row["title"] != "a",
          do: id
    )
  end

  defp project(id) when id in ["s1", "r1"], do: "p1"
  defp project(_id), do: "p2"
  defp peer_epoch(p, run), do: "#{p}:#{run}"
  defp descriptor(p), do: %{"environmentId" => "env-#{p}", "label" => "#{p}"}

  defp setup_case do
    HalC2.Prop.scratch_home("shell")
    Application.put_env(:hal_c2, :shell_transport, Wire)
    if :ets.whereis(Wire) != :undefined, do: :ets.delete(Wire)
    :ets.new(Wire, [:named_table, :public])
    :ets.insert(Wire, [{:owner, self()}, {:connected, []}])

    sup = HalC2.Prop.start_services([{Store, path: Store.home_path()}])

    for id <- [@importing | @streams] do
      {:ok, _} = Store.append([{:thread, id, [{"thread", id, %{"s" => %{"id" => id}}}]}])
      :ok = Store.put_shell(id, 1, initial_row(id))
    end

    :ok = import_unfinished(@importing)

    {:ok, _} = Supervisor.start_child(sup, Shell)

    peers =
      Map.new(@peers, &{&1, %{run: 0, rev: 0, rows: %{}, local: nil}})

    plain = spawn_collector(:plain, Map.new(@streams, &{&1, initial_row(&1)}))
    send(plain, {:subscribe_plain, self()})
    assert_receive :subscribed, 5_000

    Process.put(:world, %{
      peers: peers,
      clients: %{},
      plain: plain,
      epochs: %{elem(Shell.version(), 0) => 0},
      run: 0,
      seq: 1
    })
  end

  defp teardown_case do
    world = Process.delete(:world)
    for {_, %{pid: pid}} when pid != nil <- world.clients, do: Process.exit(pid, :kill)
    Process.exit(world.plain, :kill)
    HalC2.Prop.stop_services()
    :ets.delete(Wire)
    Application.delete_env(:hal_c2, :shell_transport)
    flush_wire()
  end

  defp flush_wire do
    receive do
      {:wire, _, _} -> flush_wire()
    after
      0 -> :ok
    end
  end

  defp world, do: Process.get(:world)
  defp update_world(fun), do: Process.put(:world, fun.(world()))

  # A stream server's way: the row is stored, then the shell is told.
  def put_local(id, title) do
    store(id, title)
    Shell.put_row(id, row(id, title))
    settle()
  end

  # The row reached the store, and the shell went down before it was told.
  def put_stored_only(id, title) do
    store(id, title)
    :ok
  end

  defp store(id, title) do
    update_world(&%{&1 | seq: &1.seq + 1})
    :ok = Store.put_shell(id, world().seq, row(id, title))
  end

  # An import of the stream stopped partway, or a retry made it whole: the store's
  # mark `HalC2.Import.PreviousInstall` keeps.
  def import_unfinished(id), do: Store.put_meta("import.thread." <> id, "files:project-1")
  def import_finished(id), do: Store.delete_meta("import.thread." <> id)

  # The server alone stops and starts again, as a crash would.
  def restart do
    reading(fn ->
      :ok = Supervisor.terminate_child(HalC2.Shell.Supervisor, Shell)
      {:ok, _} = Supervisor.restart_child(HalC2.Shell.Supervisor, Shell)
      {epoch, 0} = Shell.version()
      update_world(&%{&1 | run: &1.run + 1, epochs: Map.put(&1.epochs, epoch, &1.run + 1)})
      settle()
    end)
  end

  def peer_up(p) do
    reading(fn ->
      :ets.insert(Wire, {:connected, [p | Wire.connected()]})
      send(Shell, {:nodeup, p})
      # The member sees this MC come up too.
      peer_cast(p, {:peer_hello, p, peer(p).local && elem(peer(p).local, 0), false})
      settle()
    end)
  end

  def peer_down(p) do
    :ets.insert(Wire, {:connected, Wire.connected() -- [p]})
    send(Shell, {:nodedown, p})
    settle()
  end

  def peer_put(p, id, title), do: member_change(p, id, title, true)
  def peer_put_lost(p, id, title), do: member_change(p, id, title, false)

  defp member_change(p, id, title, deliver?) do
    peer = peer(p)
    kind_row = row(id, title)

    case peer.rows[id] do
      {^kind_row, _} ->
        :ok

      _ ->
        rev = peer.rev + 1
        put_peer(p, %{peer | rev: rev, rows: Map.put(peer.rows, id, {kind_row, rev})})

        if deliver?,
          do:
            peer_cast(
              p,
              {:peer_rows, p, {peer_epoch(p, peer.run), rev}, peer.rev, [{id, kind_row, rev}],
               false}
            )

        settle()
    end
  end

  # This MC moved to another version in place and tells its members its environment.
  def announce do
    Shell.announce()
    Shell.version()
    told = collect_environments([])
    settle()
    told
  end

  defp collect_environments(told) do
    receive do
      {:wire, p, {:peer_environment, _mc, _descriptor}} -> collect_environments([p | told])
    after
      0 -> told
    end
  end

  # A member on another HAL-C2 version sends what this shell does not know. It stays
  # connected (`HalC2.Cluster`), so the shell ignores the message rather than crash.
  def peer_other_version(p, message) do
    pid = Process.whereis(Shell)
    peer_cast(p, message)
    settle()
    if Process.whereis(Shell) == pid, do: :ignored, else: :crashed
  end

  # The member's shell starts again: a new epoch, its rows at rev 0, and nothing
  # held of this MC. A connected one says hello and asks to be told back.
  def peer_restart(p) do
    reading(fn ->
      peer = peer(p)
      rows = Map.new(peer.rows, fn {id, {kind_row, _}} -> {id, {kind_row, 0}} end)
      put_peer(p, %{peer | run: peer.run + 1, rev: 0, rows: rows, local: nil})
      peer_cast(p, {:peer_hello, p, nil, true})
      settle()
    end)
  end

  # The member is removed from the cluster; rows it had already sent arrive after
  # the shell forgot it, then the connection goes.
  # What a subscriber that joins just for it hears of the link to `p`.
  def link(p, trying) do
    parent = self()

    listener =
      spawn(fn ->
        :ok = Shell.subscribe(self())
        send(parent, :listening)
        receive do: (:done -> :ok)
        {:messages, messages} = Process.info(self(), :messages)
        heard = for {:hal_c2_shell, {:mc, _, _} = m} <- messages, do: m
        send(parent, {:heard, heard})
      end)

    assert_receive :listening, 5_000
    Shell.link("env-#{p}", trying)
    # Whatever the link made the shell send, it sent before answering this.
    Shell.version()
    send(listener, :done)
    assert_receive {:heard, heard}, 5_000
    heard
  end

  def forget(p) do
    Shell.forget("env-#{p}")
    peer = peer(p)

    all = for {id, {kind_row, rev}} <- peer.rows, do: {id, kind_row, rev}
    peer_cast(p, {:peer_environment, p, descriptor(p)})
    peer_cast(p, {:peer_rows, p, {peer_epoch(p, peer.run), peer.rev}, 0, all, true})
    put_peer(p, %{peer | local: nil})
    :ets.insert(Wire, {:connected, Wire.connected() -- [p]})
    send(Shell, {:nodedown, p})
    settle()
  end

  # A client connects with what it kept (or nothing), and is sent what it lacks; a
  # limited one asks for the settled limit, an omitting one to leave idle
  # subagents out of what it is sent whole.
  def subscribe(c, keep?, limit?, omit?) do
    view =
      case world().clients[c] do
        %{view: view} when keep? -> view
        _ -> %{}
      end

    pid = spawn_collector(:client, view)
    send(pid, {:subscribe, self(), if(limit?, do: @limit), omit?})
    assert_receive {:subscribed, ^pid, sent, errors}, 5_000
    update_world(&put_in(&1.clients[c], %{pid: pid, view: nil}))
    settle()
    %{sent: translate_sent(sent), errors: errors}
  end

  def disconnect(c) do
    %{pid: pid} = world().clients[c]
    %{view: view} = collector_view(pid)
    Process.exit(pid, :kill)
    update_world(&put_in(&1.clients[c], %{pid: nil, view: view}))
    :ok
  end

  def check do
    settle()

    rows =
      Shell.rows()
      |> Enum.group_by(fn {{mc, _}, _} -> mc_key(mc) end, fn {{_, id}, kind_row} ->
        {id, kind_row}
      end)
      |> Map.new(fn {mc, rows} -> {mc, Map.new(rows)} end)

    clients =
      for {c, %{pid: pid}} when pid != nil <- world().clients, into: %{} do
        %{view: view, errors: errors} = collector_view(pid)
        {c, %{view: translate_view(view), errors: errors}}
      end

    %{view: plain, errors: plain_errors} = collector_view(world().plain)
    {heard, plain} = Map.split_with(plain, &match?({{:heard, _}, _}, &1))

    peers_hold =
      for p <- Wire.connected(), into: %{} do
        {version, rows} = peer(p).local || {nil, %{}}
        {p, %{v: translate_version(version), rows: rows}}
      end

    %{
      version: translate_version(Shell.version()),
      rows: rows,
      query_errors: query_errors(),
      mcs: Shell.environments() |> Enum.map(&mc_key(elem(&1, 0))) |> Enum.sort(),
      clients: clients,
      plain: %{
        rows: plain,
        heard: heard |> Enum.map(fn {{:heard, mc}, _} -> mc end) |> Enum.sort(),
        errors: plain_errors
      },
      peers_hold: peers_hold
    }
  end

  # `query/1` against filtering `rows/0` by hand, for a fixed spread of options;
  # the option lists on which they disagree (none, when the shell keeps its word).
  defp query_errors do
    all = Shell.rows()

    combos = [
      [],
      [mc: :local],
      [mc: hd(@peers)],
      [kind: "thread"],
      [kind: "project"],
      [mc: :local, kind: "thread"],
      [id: "s1"],
      [id: "r2", kind: "thread"],
      [present: "activeRunId"],
      [present: ["pinnedAt", "settledAt"]],
      [where: %{"title" => "a"}],
      [where: %{"projectId" => "p1"}],
      [kind: "thread", where: %{"projectId" => "p2"}, present: "activeRunId"],
      # A field in both `where` and `present` must satisfy both, `present`
      # fields may repeat, and a map value matches only that exact map
      # (`s3`/`r3` rows carry a three-entry lineage).
      [where: %{"title" => "a"}, present: "title"],
      [where: %{"activeRunId" => nil}, present: "activeRunId"],
      [where: %{"title" => "a"}, present: ["title", "title", "activeRunId"]],
      [present: ["activeRunId", "activeRunId"]],
      [where: %{"lineage" => %{}}],
      [where: %{"lineage" => %{"parentThreadId" => "parent-s3"}}],
      [
        where: %{
          "lineage" => %{
            "parentThreadId" => "parent-s3",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "parent-s3"
          }
        },
        present: ["lineage", "lineage"]
      ]
    ]

    unequal =
      Enum.reject(combos, fn opts ->
        Enum.sort(Shell.query(opts)) == all |> Enum.filter(&query_match?(&1, opts)) |> Enum.sort()
      end)

    limited = Shell.query(kind: "thread", limit: 1)
    threads = Enum.filter(all, &match?({_, {"thread", _}}, &1))

    if length(limited) == min(1, length(threads)) and Enum.all?(limited, &(&1 in threads)),
      do: unequal,
      else: [:limit | unequal]
  end

  defp query_match?({{mc, id}, {kind, row}}, opts) do
    wanted_mc =
      case Keyword.get(opts, :mc) do
        nil -> mc
        :local -> node()
        wanted -> wanted
      end

    mc == wanted_mc and id == Keyword.get(opts, :id, id) and
      kind == Keyword.get(opts, :kind, kind) and
      Enum.all?(Keyword.get(opts, :where, %{}), fn {field, value} ->
        Map.fetch(row, field) == {:ok, value}
      end) and
      Enum.all?(List.wrap(Keyword.get(opts, :present, [])), &(row[&1] != nil))
  end

  # --- simulated members ----------------------------------------------------------

  defp peer(p), do: world().peers[p]
  defp put_peer(p, peer), do: update_world(&put_in(&1.peers[p], peer))
  # A member that is not connected reaches nobody.
  defp peer_cast(p, message), do: if(p in Wire.connected(), do: GenServer.cast(Shell, message))

  # Syncs with the shell, which has then handled everything sent to it and sent
  # its own casts, answers those as the members would, and repeats until quiet.
  defp settle do
    Shell.version()

    receive do
      {:wire, p, message} ->
        on_wire(p, message)
        settle()
    after
      0 -> :ok
    end
  end

  defp on_wire(_p, {:peer_environment, _mc, _descriptor}), do: :ok

  defp on_wire(p, {:peer_hello, _mc, have, ask_back?}) do
    peer = peer(p)
    peer_cast(p, {:peer_environment, p, descriptor(p)})
    version = {peer_epoch(p, peer.run), peer.rev}

    {from, reset?} =
      case have do
        {epoch, held} when epoch == elem(version, 0) and held <= peer.rev -> {held, false}
        _ -> {0, true}
      end

    rows = for {id, {kind_row, rev}} <- peer.rows, reset? or rev > from, do: {id, kind_row, rev}
    peer_cast(p, {:peer_rows, p, version, from, rows, reset?})
    if ask_back?, do: peer_cast(p, {:peer_hello, p, peer.local && elem(peer.local, 0), false})
  end

  defp on_wire(p, {:peer_rows, _mc, {epoch, rev}, from, rows, reset?}) do
    peer = peer(p)
    {{held_epoch, held_rev}, held_rows} = peer.local || {{nil, 0}, %{}}
    plain = Map.new(rows, fn {id, kind_row, _} -> {id, kind_row} end)

    cond do
      reset? ->
        put_peer(p, %{peer | local: {{epoch, rev}, plain}})

      epoch == held_epoch and from <= held_rev ->
        put_peer(p, %{peer | local: {{epoch, max(rev, held_rev)}, Map.merge(held_rows, plain)}})

      true ->
        peer_cast(p, {:peer_hello, p, {held_epoch, held_rev}, false})
    end
  end

  # --- clients and readers ------------------------------------------------------

  # A subscriber that applies what it is sent to its view of every MC's rows, and
  # records anything that breaks the promises: a version going back within an
  # epoch, or rows of another epoch without a reset.
  defp spawn_collector(kind, view) do
    spawn(fn -> gather(kind, view, []) end)
  end

  defp gather(:plain = kind, view, errors) do
    receive do
      {:subscribe_plain, parent} ->
        :ok = Shell.subscribe(self())
        send(parent, :subscribed)
        gather(kind, view, errors)

      {:hal_c2_shell, message} ->
        gather(kind, plain_message(view, message), errors)

      {:view, parent} ->
        {view, errors} = drain(kind, view, errors)
        send(parent, {:view, self(), %{view: view, errors: errors}})
        gather(kind, view, errors)
    end
  end

  defp gather(:client = kind, view, errors) do
    receive do
      {:subscribe, parent, limit, omit?} ->
        have = Map.new(view, fn {mc, %{epoch: e, rev: r}} -> {Atom.to_string(mc), {e, r}} end)

        %{mcs: mcs, rows: rows} =
          Shell.subscribe(self(), have, settled_limit: limit, omit_idle_subagents: omit?)

        by_mc = Enum.group_by(rows, &elem(&1, 0), fn {_, id, kind, row} -> {id, {kind, row}} end)

        {view, errors} =
          Enum.reduce(mcs, {%{}, errors}, fn mc, {acc, errors} ->
            sent = Map.new(Map.get(by_mc, mc.mc, []))
            held = view[mc.mc]

            {base, told, errors} =
              cond do
                mc.reset ->
                  {%{}, mc[:settled_left_out], errors}

                held == nil ->
                  {%{}, nil, [{:resumed_unknown, mc.mc} | errors]}

                held.epoch != mc.epoch or held.rev > mc.rev ->
                  {held.rows, held.told, [{:resumed_back, mc} | errors]}

                true ->
                  {held.rows, held.told, errors}
              end

            entry = %{epoch: mc.epoch, rev: mc.rev, rows: Map.merge(base, sent), told: told}
            {Map.put(acc, mc.mc, entry), errors}
          end)

        sent =
          Map.new(mcs, fn mc ->
            {mc.mc,
             %{
               epoch: mc.epoch,
               rev: mc.rev,
               reset: mc.reset,
               rows: Map.new(Map.get(by_mc, mc.mc, [])),
               told: mc[:settled_left_out]
             }}
          end)

        send(parent, {:subscribed, self(), sent, errors})
        gather(kind, view, errors)

      {:hal_c2_shell, message} ->
        {view, errors} = apply_message(view, errors, message)
        gather(kind, view, errors)

      {:view, parent} ->
        {view, errors} = drain(kind, view, errors)
        send(parent, {:view, self(), %{view: view, errors: Enum.reverse(errors)}})
        gather(kind, view, errors)
    end
  end

  # Syncs with the shell, which has then sent this process everything before, and
  # applies it.
  defp drain(kind, view, errors) do
    Shell.version()
    drain_messages(kind, view, errors)
  end

  defp drain_messages(kind, view, errors) do
    receive do
      {:hal_c2_shell, message} when kind == :plain ->
        drain_messages(kind, plain_message(view, message), errors)

      {:hal_c2_shell, message} when kind == :client ->
        {view, errors} = apply_message(view, errors, message)
        drain_messages(kind, view, errors)

      {:hal_c2_shell, _} ->
        drain_messages(kind, view, errors)
    after
      0 -> {view, errors}
    end
  end

  defp apply_message(
         view,
         errors,
         {:rows, mc, rows, %{epoch: epoch, rev: rev, reset: reset?} = v}
       ) do
    held = view[mc]

    {base, told, errors} =
      cond do
        reset? ->
          {%{}, v[:settled_left_out], errors}

        held == nil ->
          {%{}, nil, [{:rows_of_unknown, mc} | errors]}

        # Only rows sent whole say what was left out.
        Map.has_key?(v, :settled_left_out) ->
          {held.rows, held.told, [{:left_out_without_reset, mc} | errors]}

        held.epoch != epoch ->
          {held.rows, held.told, [{:epoch_without_reset, mc, held.epoch, epoch} | errors]}

        rev < held.rev ->
          {held.rows, held.told, [{:went_back, mc, held.rev, rev} | errors]}

        true ->
          {held.rows, held.told, errors}
      end

    entry = %{epoch: epoch, rev: rev, rows: Map.merge(base, Map.new(rows)), told: told}
    {Map.put(view, mc, entry), errors}
  end

  defp apply_message(view, errors, {:mc, mc, :removed}), do: {Map.delete(view, mc), errors}
  defp apply_message(view, errors, _other), do: {view, errors}

  # A plain subscriber's view: this MC's rows, and `{:heard, mc}` for each member whose
  # rows it was sent, none among them or not.
  defp plain_message(view, {:rows, mc, rows}) when mc == node(),
    do: Map.merge(view, Map.new(rows))

  defp plain_message(view, {:rows, mc, _rows}), do: Map.put(view, {:heard, mc}, true)
  defp plain_message(view, {:mc, mc, :removed}), do: Map.delete(view, {:heard, mc})
  defp plain_message(view, _other), do: view

  defp collector_view(pid) do
    send(pid, {:view, self()})
    assert_receive {:view, ^pid, view}, 5_000
    view
  end

  # Runs `fun` while another process reads the table as fast as it can, and returns
  # `fun`'s result, or `%{reader: ...}` with the rows found missing that were there
  # before and after, and how many reads raised.
  defp reading(fun) do
    before = keys()
    parent = self()

    reader =
      spawn_link(fn ->
        send(parent, {:reading, self()})
        read(parent, before, MapSet.new(), 0)
      end)

    assert_receive {:reading, ^reader}, 5_000
    :ok = fun.()
    send(reader, :stop)
    assert_receive {:read, ^reader, missing, crashes}, 5_000
    required = MapSet.intersection(before, keys())

    %{
      reader: %{
        missing: missing |> MapSet.intersection(required) |> Enum.sort(),
        crashes: crashes
      }
    }
  end

  defp keys, do: MapSet.new(Shell.rows(), &elem(&1, 0))

  defp read(parent, keys, missing, crashes) do
    {missing, crashes} =
      try do
        present = keys()
        local = for {mc, id} <- keys, mc == node(), Shell.row(mc, id) == nil, do: {mc, id}

        {missing
         |> MapSet.union(MapSet.difference(keys, present))
         |> MapSet.union(MapSet.new(local)), crashes}
      rescue
        _ -> {missing, crashes + 1}
      end

    receive do
      :stop -> send(parent, {:read, self(), missing, crashes})
    after
      0 -> read(parent, keys, missing, crashes)
    end
  end

  # --- translation to the model's terms -------------------------------------------

  defp mc_key(mc), do: if(mc == node(), do: :local, else: mc)

  defp translate_version(nil), do: nil

  defp translate_version({epoch, rev}) do
    case world().epochs do
      %{^epoch => run} -> {{:local, run}, rev}
      _ -> {epoch, rev}
    end
  end

  defp translate_view(view) do
    Map.new(view, fn {mc, %{epoch: e, rev: r, rows: rows, told: told}} ->
      {mc_key(mc), %{v: translate_version({e, r}), rows: rows, told: told}}
    end)
  end

  defp translate_sent(sent) do
    Map.new(sent, fn {mc, %{epoch: e, rev: r, reset: reset?, rows: rows, told: told}} ->
      {mc_key(mc), %{v: translate_version({e, r}), reset: reset?, rows: rows, told: told}}
    end)
  end
end

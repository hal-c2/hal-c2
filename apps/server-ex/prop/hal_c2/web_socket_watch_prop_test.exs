defmodule HalC2.WebSocketWatchPropTest do
  @moduledoc """
  Shapes that watch an MC-wide service (`HalC2.Watchers`) on one client socket, against
  a model of what they promise: every subscription the socket holds to one (a page in
  each window of one client) is told every change of the service under its own id,
  from its sub until its own unsub, whatever the others, on that shape or another, do.
  Two shapes stand for them all: `slack` (`HalC2.Test.FakeSlack`), whose change is a
  sequence of states, and `pullRequestRefreshes`, whose change is one revision. A third,
  `old`, is `pullRequestRefreshes` on a cluster member from before refs
  (`HalC2.Test.OldMc`), which the socket watches without one: its subscriptions share
  one watch, and the member must be told to let go of it with the last of them, never
  before.

  Commands subscribe and unsubscribe ids from a small pool per shape, unsubscribe an id
  and subscribe it again with the unsubscribe reaching the service only after the new
  subscribe (as an `:erpc.cast` may), the same while the service changes before the new
  subscribe is answered (the changes sent for the old subscription still waiting in the
  socket's mailbox), and change a service. After every step, the frames of both shapes
  the socket sent before the pong answering a ping must be exactly the model's: a
  snapshot for a sub, nothing for an unsub, each step of a change for each subscription
  to that shape, and only where it ended for one made during it.

  A service can also be slower to answer a subscribe than the socket's patience
  (`sub_slow/4`, as a checkout's watch waiting on a git slow to start): the socket answers
  pings meanwhile, and once the service answers, the subscription gets its snapshot
  and then each change the service sent before the socket heard the answer, in order;
  one unsubscribed meanwhile gets nothing.

  An MC that parted from the socket's comes back (`ready/1`, as the socket hears of
  the old member once it can answer): every subscription watching it, and every one
  that failed there (`away`: its Slack, which it doesn't run), is told to resync and
  forgotten, and no other is told anything. A watch that fails between the socket
  hearing of the member and the member's services answering (`sub_starting/2`) is one
  of them, whether or not anything was watched there before it.

  The socket is upgraded in place from before it heard MCs come back (`upgrade/1`): on
  its first message it treats the old member as just back for what it watches there,
  and no longer knows what had failed there, which that version didn't keep. It also
  goes back in place to code that stops its node news and keeps its state, and up again
  (`reinstall/1`): the install ending has it treat the old member as just back, for all
  it watches and all that had failed there.

  A client also offers its browser to agents on that member (`offer/1`, a `previewAutomation`
  subscription, whose broker there is this release's): each subscription is one client's
  browser, registered there from its sub until its unsub. After every step that touches
  one, the member holds exactly the browsers offered, each under the connection its client
  was last told, and an agent there reaches one of them (`agent/0`). The member loses them
  all when the MCs part (`part_browsers/0`) and is offered them again once: those
  still subscribed resync with everything else when it comes back, and one unsubscribed
  meanwhile does not. The broker restarting alone has the socket offer them again itself
  (`restart_broker/0`), and the unsubscribe of an earlier subscription landing after the
  next one leaves it registered (`offer_again/1`).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Refreshes
  alias HalC2.Test.{FakeSlack, LateUnsubscribe, OldMc, WsClient}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @kinds [:slack, :refreshes, :old]
  @ids %{slack: [1, 2, 3], refreshes: [4, 5, 6], old: [7, 8], away: [9, 10], browser: [11, 12]}
  # The kinds the socket watches under refs; an old member's late unsubscribe is its own.
  @late [:slack, :refreshes]
  @services %{slack: HalC2.Slack, refreshes: Refreshes}

  setup do
    saved = for key <- [:port, :home], do: {key, Application.fetch_env(:hal_c2, key)}

    on_exit(fn ->
      :persistent_term.erase({HalC2.Web, :token})

      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  property "each subscription to a watched service follows it until its own unsub",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    {_peer, old} = OldMc.start(self())
    :ok = OldMc.start_supervisor(old)
    :persistent_term.put({__MODULE__, :old}, old)

    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                stop()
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

  defp start do
    Application.put_env(:hal_c2, :port, 0)
    HalC2.Prop.scratch_home("web-socket-watch")
    :persistent_term.erase({HalC2.Web, :token})
    Process.put({__MODULE__, :fake}, FakeSlack.start_unsupervised())
    :ok = OldMc.reset(old(), self())
    :ok = OldMc.start_broker(old(), self())
    # Clients of this case's own: a socket closing may let go of its browsers late.
    Process.put({__MODULE__, :run}, System.unique_integer([:positive]))
    Process.put({__MODULE__, :browsers}, %{})

    sup =
      HalC2.Prop.start_services([
        HalC2.Slack,
        Refreshes,
        Supervisor.child_spec(HalC2.Web, id: HalC2.Web)
      ])

    [port] =
      for {HalC2.Web, pid, _, _} <- Supervisor.which_children(sup) do
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        Process.put({__MODULE__, :web}, pid)
        port
      end

    gates = Map.new(@services, fn {kind, name} -> {kind, LateUnsubscribe.install(name)} end)
    Process.put({__MODULE__, :gates}, gates)
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)
    Process.put({__MODULE__, :client}, client)
  end

  defp stop do
    Process.delete({__MODULE__, :client})

    for {_, gate} <- Process.delete({__MODULE__, :gates}) || %{},
        do: LateUnsubscribe.uninstall(gate)

    HalC2.Prop.stop_services()
    if stop = Process.delete({__MODULE__, :fake}), do: stop.()
  end

  # --- model ------------------------------------------------------------------------

  # subs: the ids subscribed to each shape. values: each service's state, the Slack
  # status's or the refresh revision. unreached: the ids whose watch failed on the old member.
  # browsers: the ids whose browser is offered there, `:held` or, the MCs parted since, `:lost`.
  def initial_state,
    do: %{
      subs: %{slack: [], refreshes: [], old: []},
      values: %{slack: "off", refreshes: 0, old: 0},
      unreached: [],
      browsers: %{}
    }

  defp held(state), do: Enum.sort(for {id, :held} <- state.browsers, do: id)

  # All the old member's: what it watched, what failed there and the browsers offered.
  defp back(state),
    do: %{put_in(state.subs.old, []) | unreached: [], browsers: %{}}

  def command(state) do
    held = for kind <- @late, id <- state.subs[kind], do: {kind, id}

    free =
      for kind <- @kinds, id <- @ids[kind], id not in state.subs[kind], do: {kind, id}

    free_late = for {kind, _id} = free <- free, kind in @late, do: free
    offered = Map.keys(state.browsers)
    unoffered = @ids.browser -- offered

    frequency(
      [
        {1, {:call, __MODULE__, :ready, [state.subs.old != []]}},
        {1, {:call, __MODULE__, :upgrade, [state.subs.old != []]}},
        {1, {:call, __MODULE__, :reinstall, [state.subs.old != []]}},
        {2, let(id <- oneof(@ids.away), do: {:call, __MODULE__, :sub_away, [id]})},
        {2,
         let(
           id <- oneof(@ids.away),
           do: {:call, __MODULE__, :sub_starting, [id, state.subs.old != []]}
         )},
        {3,
         let(kind <- oneof(@kinds), do: {:call, __MODULE__, :change, [kind, state.values[kind]]})},
        {2, {:call, __MODULE__, :agent, []}}
      ] ++
        if(unoffered != [],
          do: [{4, let(id <- oneof(unoffered), do: {:call, __MODULE__, :offer, [id]})}],
          else: []
        ) ++
        if(offered != [],
          do: [
            {2, let(id <- oneof(offered), do: {:call, __MODULE__, :withdraw, [id]})},
            {2, let(id <- oneof(offered), do: {:call, __MODULE__, :offer_again, [id]})},
            {2, {:call, __MODULE__, :part_browsers, []}},
            {1, {:call, __MODULE__, :restart_broker, []}}
          ],
          else: []
        ) ++
        if(free != [],
          do: [{3, let({kind, id} <- oneof(free), do: {:call, __MODULE__, :sub, [kind, id]})}],
          else: []
        ) ++
        if(free_late != [],
          do: [
            {2,
             let(
               [{kind, id} <- oneof(free_late), unsub <- boolean()],
               do: {:call, __MODULE__, :sub_slow, [kind, id, state.values[kind], unsub]}
             )}
          ],
          else: []
        ) ++
        if(held != [],
          do: [
            {2, let({kind, id} <- oneof(held), do: {:call, __MODULE__, :unsub, [kind, id]})},
            {2, let({kind, id} <- oneof(held), do: {:call, __MODULE__, :resub, [kind, id]})},
            {2,
             let(
               {kind, id} <- oneof(held),
               do: {:call, __MODULE__, :resub_changing, [kind, id, state.values[kind]]}
             )}
          ],
          else: []
        ) ++
        if(state.unreached != [],
          do: [{1, let(id <- oneof(state.unreached), do: {:call, __MODULE__, :unsub_away, [id]})}],
          else: []
        ) ++
        if(state.subs.old != [],
          do: [
            {2,
             let(
               id <- oneof(state.subs.old),
               do: {:call, __MODULE__, :unsub_old, [id, length(state.subs.old) == 1]}
             )}
          ],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :sub, [kind, id]}), do: id not in state.subs[kind]

  def precondition(state, {:call, _, :unsub, [kind, id]}),
    do: kind in @late and id in state.subs[kind]

  def precondition(state, {:call, _, :unsub_old, [id, last]}),
    do: id in state.subs.old and last == (length(state.subs.old) == 1)

  def precondition(state, {:call, _, :resub, [kind, id]}), do: id in state.subs[kind]

  def precondition(state, {:call, _, :sub_slow, [kind, id, value, _unsub]}),
    do: kind in @late and id not in state.subs[kind] and value == state.values[kind]

  def precondition(state, {:call, _, :resub_changing, [kind, id, value]}),
    do: id in state.subs[kind] and value == state.values[kind]

  def precondition(state, {:call, _, :change, [kind, value]}), do: value == state.values[kind]
  def precondition(state, {:call, _, :ready, [held]}), do: held == (state.subs.old != [])
  def precondition(state, {:call, _, :upgrade, [held]}), do: held == (state.subs.old != [])
  def precondition(state, {:call, _, :reinstall, [held]}), do: held == (state.subs.old != [])
  def precondition(state, {:call, _, :sub_away, [id]}), do: id not in state.unreached
  def precondition(state, {:call, _, :unsub_away, [id]}), do: id in state.unreached

  def precondition(state, {:call, _, :sub_starting, [id, held]}),
    do: id not in state.unreached and held == (state.subs.old != [])

  def precondition(state, {:call, _, :offer, [id]}), do: not is_map_key(state.browsers, id)

  def precondition(state, {:call, _, call, [id]}) when call in [:withdraw, :offer_again],
    do: is_map_key(state.browsers, id)

  def precondition(_state, {:call, _, call, []})
      when call in [:agent, :part_browsers, :restart_broker],
      do: true

  def next_state(state, _result, {:call, _, call, [id]}) when call in [:offer, :offer_again],
    do: put_in(state.browsers[id], :held)

  def next_state(state, _result, {:call, _, :withdraw, [id]}),
    do: %{state | browsers: Map.delete(state.browsers, id)}

  def next_state(state, _result, {:call, _, :part_browsers, []}),
    do: %{state | browsers: Map.new(state.browsers, fn {id, _} -> {id, :lost} end)}

  def next_state(state, _result, {:call, _, call, []}) when call in [:agent, :restart_broker],
    do: state

  def next_state(state, _result, {:call, _, :sub, [kind, id]}),
    do: update_in(state.subs[kind], &[id | &1])

  def next_state(state, _result, {:call, _, :unsub, [kind, id]}),
    do: update_in(state.subs[kind], &List.delete(&1, id))

  def next_state(state, _result, {:call, _, :unsub_old, [id, _last]}),
    do: update_in(state.subs.old, &List.delete(&1, id))

  def next_state(state, _result, {:call, _, :resub, _}), do: state

  def next_state(state, _result, {:call, _, :sub_slow, [kind, id, value, unsub]}) do
    state = put_in(state.values[kind], List.last(steps(kind, value)))
    if unsub, do: state, else: update_in(state.subs[kind], &[id | &1])
  end

  def next_state(state, _result, {:call, _, back, [_held]})
      when back in [:ready, :upgrade, :reinstall],
      do: back(state)

  def next_state(state, _result, {:call, _, :sub_away, [id]}),
    do: %{state | unreached: [id | state.unreached]}

  def next_state(state, _result, {:call, _, :sub_starting, _}), do: back(state)

  def next_state(state, _result, {:call, _, :unsub_away, [id]}),
    do: %{state | unreached: List.delete(state.unreached, id)}

  def next_state(state, _result, {:call, _, :resub_changing, [kind, _, value]}),
    do: put_in(state.values[kind], List.last(steps(kind, value)))

  def next_state(state, _result, {:call, _, :change, [kind, value]}),
    do: put_in(state.values[kind], List.last(steps(kind, value)))

  def postcondition(state, {:call, _, :sub, [kind, id]}, frames),
    do: frames == [{kind, id, state.values[kind]}]

  def postcondition(_state, {:call, _, :unsub, _}, frames), do: frames == []

  # Nothing for the id until the service answers, then its snapshot and the change.
  def postcondition(state, {:call, _, :sub_slow, [kind, id, value, unsub]}, result) do
    steps = steps(kind, value)
    others = for other <- state.subs[kind], step <- steps, do: {kind, other, step}

    own =
      if unsub,
        do: [],
        else: [{kind, id, state.values[kind]} | for(s <- steps, do: {kind, id, s})]

    result == {[], own, Enum.sort(others)}
  end

  # The old member lets go of the socket with its last subscription, and not before.
  def postcondition(_state, {:call, _, :unsub_old, [_id, last]}, result),
    do: result == {[], last}

  def postcondition(state, {:call, _, :resub, [kind, id]}, frames),
    do: frames == [{kind, id, state.values[kind]}]

  def postcondition(state, {:call, _, :change, [kind, value]}, frames),
    do:
      frames ==
        Enum.sort(for id <- state.subs[kind], step <- steps(kind, value), do: {kind, id, step})

  # The resubscribed id sees only where the change ended; the others, each step of it.
  def postcondition(state, {:call, _, :resub_changing, [kind, id, value]}, frames) do
    others =
      for other <- state.subs[kind],
          other != id,
          step <- steps(kind, value),
          do: {kind, other, step}

    frames == Enum.sort([{kind, id, List.last(steps(kind, value))} | others])
  end

  # Each told once, and the member left holding none of the browsers.
  def postcondition(state, {:call, _, back, [held]}, result) when back in [:ready, :reinstall],
    do: result == {resyncs(state.subs.old ++ state.unreached ++ offered(state)), held, []}

  def postcondition(state, {:call, _, :upgrade, [held]}, result),
    do: result == {resyncs(state.subs.old ++ offered(state)), held, []}

  # Registered, its earlier unsubscribe landing late or not.
  def postcondition(state, {:call, _, call, [id]}, result) when call in [:offer, :offer_again],
    do: result == {[{:browser, id, :connected}], Enum.sort(Enum.uniq([id | held(state)]))}

  def postcondition(state, {:call, _, :withdraw, [id]}, result),
    do: result == {[], held(state) -- [id]}

  def postcondition(_state, {:call, _, :part_browsers, []}, result), do: result == {[], []}

  # Only what the member held is offered it again: the socket hears nothing while apart.
  def postcondition(state, {:call, _, :restart_broker, []}, result),
    do: result == {for(id <- held(state), do: {:browser, id, :connected}), held(state)}

  def postcondition(state, {:call, _, :agent, []}, result) do
    case held(state) do
      [] -> result == :no_host
      held -> match?({:answered, id} when is_integer(id), result) and elem(result, 1) in held
    end
  end

  def postcondition(_state, {:call, _, :sub_away, [id]}, frames), do: frames == [{:error, id}]
  def postcondition(_state, {:call, _, :unsub_away, _}, frames), do: frames == []

  def postcondition(state, {:call, _, :sub_starting, [id, held]}, result) do
    resyncs = resyncs([id | state.subs.old ++ state.unreached ++ offered(state)])
    result == {[{:error, id}], resyncs, held, []}
  end

  defp offered(state), do: Map.keys(state.browsers)
  defp resyncs(ids), do: Enum.sort(for id <- ids, do: {:resync, id})

  defp steps(:slack, "off"), do: ["connecting", "connected"]
  defp steps(:slack, _connected), do: ["off"]
  defp steps(kind, revision) when kind in [:refreshes, :old], do: [revision + 1]

  # --- commands ---------------------------------------------------------------------

  def sub(kind, id), do: send_frame(%{"t" => "sub", "id" => id, "shape" => shape(kind)})

  def unsub(_kind, id), do: send_frame(%{"t" => "unsub", "id" => id})

  # The unsub's frames, then the sub's, the unsubscribe held back until the sub is in.
  def resub(kind, id) do
    LateUnsubscribe.arm(gate(kind))
    client = WsClient.send_json(Process.get({__MODULE__, :client}), %{"t" => "unsub", "id" => id})
    Process.put({__MODULE__, :client}, client)
    await(:unsubscribe_held)
    unsubbed = frames()
    unsubbed ++ sub(kind, id)
  end

  # Subs `id` with the service taking the subscribe only after the socket's patience (0
  # here) is out, and the change after it answered but before the socket hears that,
  # its caller suspended meanwhile. With `unsub`, `id` is unsubscribed before the service
  # takes it. Answers {the frames before the service took it, `id`'s since in the order
  # sent, the others' since}.
  def sub_slow(kind, id, value, unsub) do
    gate = gate(kind)
    LateUnsubscribe.arm(gate, hold: :alone)
    patience = Application.fetch_env(:hal_c2, :watch_patience_ms)
    Application.put_env(:hal_c2, :watch_patience_ms, 0)

    try do
      client = Process.get({__MODULE__, :client})
      frame = %{"t" => "sub", "id" => id, "shape" => shape(kind)}
      Process.put({__MODULE__, :client}, WsClient.send_json(client, frame))
      await(:subscribe_held)
    after
      restore(:watch_patience_ms, patience)
    end

    waiting = frames() ++ if(unsub, do: unsub(kind, id), else: [])
    caller = LateUnsubscribe.caller(gate)
    true = :erlang.suspend_process(caller)

    try do
      LateUnsubscribe.release(gate)
      :sys.get_state(@services[kind])
      change!(kind, value)
      :sys.get_state(@services[kind])
    after
      true = :erlang.resume_process(caller)
    end

    answered =
      if unsub do
        raw_frames()
      else
        own? = &(&1["id"] == id)

        {snapshot, before, client} =
          WsClient.recv_until(Process.get({__MODULE__, :client}), own?, 10_000)

        Process.put({__MODULE__, :client}, client)
        values(before ++ [snapshot]) ++ raw_frames()
      end

    {own, others} = Enum.split_with(answered, &(elem(&1, 1) == id and elem(&1, 0) == kind))
    {waiting, own, Enum.sort(others)}
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:hal_c2, key, value)
  defp restore(key, :error), do: Application.delete_env(:hal_c2, key)

  # Unsubs `id`, then subs it again with the subscribe held at the service until it has
  # changed, as if the change landed while the socket waited on its answer.
  def resub_changing(kind, id, value) do
    gate = gate(kind)
    LateUnsubscribe.arm(gate, hold: true)
    unsubbed = unsub(kind, id)

    client = Process.get({__MODULE__, :client})

    Process.put(
      {__MODULE__, :client},
      WsClient.send_json(client, %{"t" => "sub", "id" => id, "shape" => shape(kind)})
    )

    await(:subscribe_held)
    change!(kind, value)
    LateUnsubscribe.release(gate)
    unsubbed ++ frames()
  end

  # The unsub's frames, and whether the old member was told to let go of the socket:
  # waited for when it is the last, else taken if it came already.
  def unsub_old(id, last) do
    frames = unsub(:old, id)
    wait = if last, do: 10_000, else: 0

    told =
      receive do
        {:old_mc_unsubscribed, _socket} -> true
      after
        wait -> false
      end

    {frames, told}
  end

  # Offers the browser of `id`'s client to the old member's agents: what the client is
  # told once registered, and the browsers the member then holds.
  def offer(id) do
    host = %{"clientId" => client_id(id), "environmentId" => "env"}
    shape = %{"type" => "previewAutomation", "mc" => Atom.to_string(old()), "host" => host}
    send_unread(%{"t" => "sub", "id" => id, "shape" => shape})
    {connected([id]) ++ frames(), browsers()}
  end

  def withdraw(id) do
    frames = unsub(:browser, id)
    _request = let_go(id)
    {frames, browsers()}
  end

  # The unsubscribe's request lands again once the next subscribe is registered, as it
  # does alone when its cast is slow.
  def offer_again(id) do
    unsubbed = unsub(:browser, id)
    request = let_go(id)
    {connected, _browsers} = offer(id)
    :ok = GenServer.cast({HalC2.PreviewAutomation, old()}, request)
    ^request = let_go_request(id)
    {unsubbed ++ connected, browsers()}
  end

  # Neither side sees the other's process any more, and the socket has heard so.
  def part_browsers do
    :ok = OldMc.part_browsers(old())
    socket = socket()
    {_io, %{connection: %{websock_state: state}}} = :sys.get_state(socket)

    for {ref, {_id, _mc, HalC2.PreviewAutomation, _}} <- state.services,
        do: send(socket, {:DOWN, ref, :process, self(), :noconnection})

    {frames(), browsers()}
  end

  # The browsers the member held, each registered again by the socket alone.
  def restart_broker do
    held = browsers()
    :ok = OldMc.restart_broker(old(), self())
    {Enum.sort(connected(held) ++ frames()), browsers()}
  end

  # A new agent session on the member asks for the browser's status.
  def agent do
    scope = %{thread_id: "th-#{System.unique_integer([:positive])}", instance: "codex"}
    held = browsers()
    member = old()

    asked =
      Task.async(fn ->
        :erpc.call(member, HalC2.PreviewAutomation, :invoke, [scope, "status", %{}])
      end)

    if held == [] do
      {:error, %{"_tag" => "PreviewAutomationNoAvailableHostError"}} = Task.await(asked)
      :no_host
    else
      request? = &(&1["event"]["type"] == "request")
      {frame, [], client} = WsClient.recv_until(client(), request?, 10_000)
      Process.put({__MODULE__, :client}, client)
      %{"id" => id, "event" => %{"connectionId" => connection, "request" => request}} = frame

      :ok =
        :erpc.call(member, HalC2.PreviewAutomation, :respond, [
          %{
            "clientId" => client_id(id),
            "connectionId" => connection,
            "requestId" => request["requestId"],
            "ok" => true,
            "result" => %{"for" => id}
          }
        ])

      {:ok, %{"for" => ^id}} = Task.await(asked)
      if connection == Process.get({__MODULE__, :browsers})[id], do: {:answered, id}, else: frame
    end
  end

  defp client_id(id), do: "desk-#{Process.get({__MODULE__, :run})}-#{id}"

  # The ids whose browser the member holds under the connection its client was last told;
  # any other as the member has it.
  defp browsers do
    told = Process.get({__MODULE__, :browsers})
    ids = Map.new(@ids.browser, &{client_id(&1), &1})

    for {client_id, connection} <- OldMc.browsers(old()) do
      id = ids[client_id]
      if id && told[id] == connection, do: id, else: {client_id, connection}
    end
    |> Enum.sort()
  end

  # Waits until the clients of `ids` are told they are registered, in any order; the
  # frames up to there.
  defp connected([]), do: []

  defp connected(ids) do
    connected? = &(&1["id"] in ids and &1["event"]["type"] == "connected")
    {frame, before, client} = WsClient.recv_until(client(), connected?, 10_000)
    Process.put({__MODULE__, :client}, client)
    values(before ++ [frame]) ++ connected(List.delete(ids, frame["id"]))
  end

  # The member was asked to drop `id`'s browser, which it is no longer offered.
  defp let_go(id) do
    request = let_go_request(id)
    Process.put({__MODULE__, :browsers}, Map.delete(Process.get({__MODULE__, :browsers}), id))
    request
  end

  defp let_go_request(id) do
    client_id = client_id(id)

    receive do
      {:browser_let_go, request} when elem(request, 1) == client_id -> request
    after
      10_000 -> exit({:never_let_go, id})
    end
  end

  # Every browser offered is let go of, as after a resync; those the member then holds.
  defp let_go_all do
    for {id, _} <- Process.get({__MODULE__, :browsers}), do: let_go(id)
    browsers()
  end

  def sub_away(id) do
    shape = %{"type" => "slack", "mc" => Atom.to_string(old())}
    send_frame(%{"t" => "sub", "id" => id, "shape" => shape})
  end

  def unsub_away(id), do: send_frame(%{"t" => "unsub", "id" => id})

  # The socket hears the old member come back, and `id`'s watch fails there before its
  # supervisor answers: what it was told of each, and whether the member was let go of.
  def sub_starting(id, held) do
    socket = socket()
    :ok = :erpc.call(old(), :sys, :suspend, [HalC2.Supervisor])

    failed =
      try do
        send(socket, {:nodeup, old(), []})
        frames() ++ sub_away(id)
      after
        :ok = :erpc.call(old(), :sys, :resume, [HalC2.Supervisor])
      end

    client = Process.get({__MODULE__, :client})
    resync? = &(&1["t"] == "resync" and &1["id"] == id)
    {resync, before, client} = WsClient.recv_until(client, resync?, 10_000)
    Process.put({__MODULE__, :client}, client)
    told = for frame <- before ++ [resync], value = value(frame), value != nil, do: value
    wait = if held, do: 10_000, else: 0

    let_go =
      receive do
        {:old_mc_unsubscribed, _socket} -> true
      after
        wait -> false
      end

    {failed, Enum.sort(told ++ frames()), let_go, let_go_all()}
  end

  # The socket hears that the old member can answer again, and whether it was told
  # to let go of it: `held` says it watched something there. Then the browsers it holds.
  def ready(held) do
    socket = socket()
    send(socket, {:hal_c2_mc_ready, old()})
    frames = frames()
    wait = if held, do: 10_000, else: 0

    told =
      receive do
        {:old_mc_unsubscribed, _socket} -> true
      after
        wait -> false
      end

    {frames, told, let_go_all()}
  end

  # The socket's state as version 12 kept it, and its browsers as the member's broker did,
  # then its first message on this code. The old member is asked first, so what it was
  # told to let go of comes before the frames.
  def upgrade(held) do
    socket = socket()

    :sys.replace_state(socket, fn {io, %{connection: connection} = handler} ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      v12 = connection.websock_state |> Map.delete(:unreached) |> Map.put(:v, 12)
      {io, %{handler | connection: %{connection | websock_state: without_refs(v12)}}}
    end)

    :ok = OldMc.forget_browser_refs(old())
    hears_back(socket, held, fn -> send(socket, :after_upgrade) end)
  end

  # Browsers were kept by client, each with its one subscription, unmonitored.
  defp without_refs(state) do
    kept = fn
      {:preview_automation, mc, %{"clientId" => id}} -> {:preview_automation, mc, id}
      shape -> shape
    end

    by_terminal =
      Map.new(state.by_terminal, fn
        {{:preview_automation, _, _} = key, %{} = ids} -> {key, ids |> Map.keys() |> hd()}
        entry -> entry
      end)

    services = Map.reject(state.services, &match?({_, {_, _, HalC2.PreviewAutomation, _}}, &1))
    subs = Map.new(state.subs, fn {id, shape} -> {id, kept.(shape)} end)
    %{state | subs: subs, by_terminal: by_terminal, services: services}
  end

  # Older code stops the socket's node news and keeps its state, then an install ends.
  def reinstall(held) do
    socket = socket()

    :sys.replace_state(socket, fn state ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      state
    end)

    hears_back(socket, held, &HalC2.Web.Socket.code_installed/0)
  end

  defp hears_back(socket, held, installed) do
    :erlang.trace(socket, true, [:receive])
    installed.()
    # It asks whether or not it watches anything there, so the answer is waited for.
    member = old()

    receive do
      {:trace, ^socket, :receive, {:hal_c2_mc_ready, ^member}} -> :ok
    after
      10_000 -> exit({:never, :ready})
    end

    untrace(socket)
    wait = if held, do: 10_000, else: 0

    told =
      receive do
        {:old_mc_unsubscribed, _socket} -> true
      after
        wait -> false
      end

    {frames(), told, let_go_all()}
  end

  defp untrace(socket) do
    :erlang.trace(socket, false, [:receive])
    delivered = :erlang.trace_delivered(socket)

    receive do
      {:trace_delivered, ^socket, ^delivered} -> drop_traced(socket)
    end
  end

  defp drop_traced(socket) do
    receive do
      {:trace, ^socket, :receive, _} -> drop_traced(socket)
    after
      0 -> :ok
    end
  end

  def change(kind, value) do
    change!(kind, value)
    frames()
  end

  defp change!(:slack, "off") do
    {:ok, _} =
      HalC2.Slack.connect(%{
        "botToken" => FakeSlack.bot_token(),
        "appToken" => FakeSlack.app_token()
      })
  end

  defp change!(:slack, _connected), do: {:ok, _} = HalC2.Slack.disconnect()
  defp change!(:refreshes, _revision), do: Refreshes.bump()
  defp change!(:old, _revision), do: OldMc.bump(old())

  defp shape(:slack), do: %{"type" => "slack", "mc" => mc()}
  defp shape(:refreshes), do: %{"type" => "pullRequestRefreshes", "mc" => mc()}
  defp shape(:old), do: %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(old())}

  defp old, do: :persistent_term.get({__MODULE__, :old})

  defp gate(kind), do: Map.fetch!(Process.get({__MODULE__, :gates}), kind)

  defp await(message) do
    receive do
      ^message -> :ok
    after
      10_000 -> exit({:never, message})
    end
  end

  defp mc, do: Atom.to_string(node())

  defp send_frame(frame) do
    send_unread(frame)
    frames()
  end

  defp send_unread(frame),
    do: Process.put({__MODULE__, :client}, WsClient.send_json(client(), frame))

  defp client, do: Process.get({__MODULE__, :client})

  defp socket, do: WsClient.server_socket(Process.get({__MODULE__, :web}))

  # Both shapes' frames sent before the pong answering a ping sent now, sorted, as
  # {kind, id, value}. A service may answer a change before it tells the socket (a
  # bump is a cast), so the ping waits for both to finish what they were sent first;
  # the socket reads its frames in order, so everything a step caused is in.
  defp frames, do: Enum.sort(raw_frames())

  # `frames/0` in the order the socket sent them.
  defp raw_frames do
    HalC2.Slack.status()
    :sys.get_state(Refreshes)
    client = WsClient.send_json(Process.get({__MODULE__, :client}), %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 10_000)
    Process.put({__MODULE__, :client}, client)
    values(frames)
  end

  defp values(frames), do: for(frame <- frames, value = value(frame), value != nil, do: value)

  defp value(%{"t" => "slack", "id" => id, "status" => status}), do: {:slack, id, status["state"]}

  defp value(%{"t" => "pullRequestRefreshes", "id" => id, "revision" => revision}),
    do: {if(id in @ids.old, do: :old, else: :refreshes), id, revision}

  # The connection the client answers under from here on.
  defp value(%{"t" => "previewAutomation", "id" => id, "event" => %{"type" => type} = event}) do
    if type == "connected" do
      told = Map.put(Process.get({__MODULE__, :browsers}), id, event["connectionId"])
      Process.put({__MODULE__, :browsers}, told)
    end

    {:browser, id, String.to_atom(type)}
  end

  defp value(%{"t" => "resync", "id" => id}), do: {:resync, id}
  defp value(%{"t" => "error", "id" => id}), do: {:error, id}
  defp value(_frame), do: nil
end

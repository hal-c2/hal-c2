defmodule HalC2.WebSocketMembersPropTest do
  @moduledoc """
  One client socket following streams of the same ids on two cluster members, against
  what the socket promises: a subscription is to one stream on one member, and is told
  that stream's changes and no other's. Members name their own streams, so the same id
  is a different stream on each (every member's `flows` index, a plugin's flow id); a
  client showing the whole cluster follows it on each at once.

  This MC (`a`) and a peer (`b`, an MC of its own on a `:peer` VM) each hold two streams
  under the same two ids. Commands subscribe an id from a small pool to a stream on a
  member, unsubscribe it, and commit to a stream on a member. After every step every
  subscription has reached its stream's head on its member with nothing sent twice, each
  change it was told is its member's (each carries the member's name), and the socket
  answers a ping with nothing more for anyone. A sub refused (`already subscribed` for
  the same id on the other member) is an error frame, which fails it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Test.{PeerEnv, WsClient}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @mcs [:a, :b]
  @streams ["x", "y"]
  @ids [1, 2, 3, 4]

  setup_all do
    {owner, b} = start_peer()
    :persistent_term.put({__MODULE__, :peer}, b)

    on_exit(fn ->
      :persistent_term.erase({__MODULE__, :peer})
      stop_peer(owner)
    end)
  end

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

  property "a socket follows the same stream id on two members, each told only its own",
    numtests: HalC2.Prop.numtests(40),
    max_size: 25 do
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

  # A peer stops with the process that started it, and `setup_all`'s ends before the
  # property runs, so the peer belongs to a process of its own until `stop_peer/1`.
  defp start_peer do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_prop_members#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    end

    home = Path.expand("../../tmp/prop/web-socket-members-b-#{System.pid()}", __DIR__)
    File.rm_rf!(home)
    File.mkdir_p!(home)
    driver = self()

    owner =
      spawn(fn ->
        {:ok, peer, b} =
          :peer.start(%{
            name: :"hal_c2_members_b#{System.unique_integer([:positive])}",
            host: ~c"127.0.0.1",
            longnames: true,
            args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
          })

        send(driver, {:peer, self(), b})

        receive do
          :stop -> :peer.stop(peer)
        end
      end)

    b =
      receive do
        {:peer, ^owner, b} -> b
      after
        60_000 -> raise "the peer never started"
      end

    # Without PropCheck, which starts only under Mix.
    :ok = :erpc.call(b, HalC2.Prop.ThreadMoveCluster, :load_mc, [])
    PeerEnv.start_mc(&:erpc.call(b, &1, &2, &3), start_mc: true, home: home, port: 0)
    {owner, b}
  end

  defp stop_peer(owner) do
    ref = Process.monitor(owner)
    send(owner, :stop)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end
  end

  defp start do
    Application.put_env(:hal_c2, :port, 0)
    home = HalC2.Prop.scratch_home("web-socket-members")
    :persistent_term.erase({HalC2.Web, :token})

    sup =
      HalC2.Prop.start_services([
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        Supervisor.child_spec(HalC2.Web, id: HalC2.Web)
      ])

    [port] =
      for {HalC2.Web, pid, _, _} <- Supervisor.which_children(sup) do
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        port
      end

    # Ids of this case's own: `b`'s store outlives the case.
    run = System.unique_integer([:positive])
    put(:run, run)
    put(:heads, %{})

    for mc <- @mcs, stream <- @streams, do: committed(mc, stream, do_commit(mc, stream))

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)

    put(:client, client)
    put(:subs, %{})
    put(:seen, %{})
  end

  defp stop do
    for key <- [:client, :heads, :subs, :seen, :run], do: Process.delete({__MODULE__, key})
    HalC2.Prop.stop_services()
  end

  # --- model ------------------------------------------------------------------------

  # subs: id => {member, stream}.
  def initial_state, do: %{subs: %{}}

  def command(state) do
    free = @ids -- Map.keys(state.subs)

    open =
      for mc <- @mcs,
          stream <- @streams,
          {mc, stream} not in Map.values(state.subs),
          do: {mc, stream}

    frequency(
      [{3, {:call, __MODULE__, :commit, [oneof(@mcs), oneof(@streams)]}}] ++
        if(free != [] and open != [],
          do: [{4, {:call, __MODULE__, :sub, [oneof(free), oneof(open)]}}],
          else: []
        ) ++
        if(state.subs != %{},
          do: [{2, {:call, __MODULE__, :unsub, [oneof(Map.keys(state.subs))]}}],
          else: []
        )
    )
  end

  # One subscription per stream on a member, as the clients keep it.
  def precondition(state, {:call, _, :sub, [id, target]}),
    do: not Map.has_key?(state.subs, id) and target not in Map.values(state.subs)

  def precondition(state, {:call, _, :unsub, [id]}), do: Map.has_key?(state.subs, id)
  def precondition(_state, {:call, _, :commit, _}), do: true

  def next_state(state, _result, {:call, _, :sub, [id, target]}),
    do: put_in(state.subs[id], target)

  def next_state(state, _result, {:call, _, :unsub, [id]}),
    do: %{state | subs: Map.delete(state.subs, id)}

  def next_state(state, _result, {:call, _, :commit, _}), do: state

  def postcondition(_state, _call, result), do: result == :ok

  # --- commands ---------------------------------------------------------------------

  def sub(id, {mc, stream} = target) do
    shape = %{"type" => "stream", "mc" => Atom.to_string(node_of(mc)), "stream" => id_of(stream)}
    send_frame(%{"t" => "sub", "id" => id, "shape" => shape})
    put(:subs, Map.put(get(:subs), id, target))
    put(:seen, Map.put(get(:seen), id, nil))
    settle()
  end

  def unsub(id) do
    send_frame(%{"t" => "unsub", "id" => id})
    put(:subs, Map.delete(get(:subs), id))
    put(:seen, Map.delete(get(:seen), id))
    settle()
  end

  def commit(mc, stream) do
    committed(mc, stream, do_commit(mc, stream))
    settle()
  end

  defp do_commit(mc, stream) do
    change = {"turn-item", "i1", %{"s" => %{"text" => "#{mc}-#{:rand.uniform(1000)}"}}}

    {:ok, seq} =
      :erpc.call(node_of(mc), HalC2.Streams, :commit, [id_of(stream), :thread, [change]])

    seq
  end

  # --- checking ---------------------------------------------------------------------

  # Takes frames until every subscription is at its head, then pings: the pong must
  # come, with nothing more for anyone. :ok or what went wrong.
  defp settle do
    with :ok <- take_until_heads(System.monotonic_time(:millisecond) + 5_000) do
      client = WsClient.send_json(get(:client), %{"t" => "ping"})

      case recv_until_pong(client, 2_000) do
        {:ok, frames, client} ->
          put(:client, client)
          Enum.reduce_while(frames, :ok, fn frame, :ok -> check(frame) end)

        :timeout ->
          {:no_pong, get(:subs)}
      end
    end
  end

  defp take_until_heads(deadline) do
    behind =
      for {id, target} <- get(:subs),
          get(:seen)[id] != get(:heads)[target],
          do: {id, target, get(:seen)[id], get(:heads)[target]}

    left = deadline - System.monotonic_time(:millisecond)

    cond do
      behind == [] ->
        :ok

      left <= 0 ->
        {:behind, behind}

      true ->
        case recv(get(:client), left) do
          {:ok, frame, client} ->
            put(:client, client)

            case check(frame) do
              {:cont, :ok} -> take_until_heads(deadline)
              {:halt, wrong} -> wrong
            end

          :timeout ->
            {:behind, behind}
        end
    end
  end

  # A frame for a subscription that moves it forward with its own member's changes,
  # or what is wrong with it.
  defp check(%{"id" => id} = frame) do
    target = get(:subs)[id]
    seen = get(:seen)[id]

    cond do
      target == nil ->
        {:halt, {:stray, frame}}

      not own?(target, frame) ->
        {:halt, {:other_members, target, frame}}

      frame["t"] == "snapshot" ->
        {:cont, :ok}

      frame["t"] == "live" and (seen == nil or frame["offset"] >= seen) ->
        advance(id, frame["offset"])

      frame["t"] == "events" and seen != nil and frame["offset"] > seen ->
        advance(id, frame["offset"])

      true ->
        {:halt, {:out_of_order, seen, frame}}
    end
  end

  defp check(frame), do: {:halt, {:unexpected, frame}}

  # Every text the frame carries names the subscription's member.
  defp own?({mc, _}, frame) do
    texts =
      case frame do
        %{"t" => "snapshot", "rows" => rows} ->
          for ["turn-item", _, %{"text" => text}] <- rows, do: text

        %{"t" => "events", "events" => events} ->
          for [_seq, "turn-item", _, %{"s" => %{"text" => text}}, _at] <- events, do: text

        _ ->
          []
      end

    Enum.all?(texts, &String.starts_with?(&1, "#{mc}-"))
  end

  defp advance(id, offset) do
    put(:seen, Map.put(get(:seen), id, offset))
    {:cont, :ok}
  end

  defp recv(client, timeout) do
    {frame, client} = WsClient.recv(client, timeout)
    {:ok, frame, client}
  rescue
    RuntimeError -> :timeout
  end

  defp recv_until_pong(client, timeout) do
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), timeout)
    {:ok, frames, client}
  rescue
    RuntimeError -> :timeout
  end

  defp send_frame(frame), do: put(:client, WsClient.send_json(get(:client), frame))

  defp committed(mc, stream, seq),
    do: put(:heads, Map.update(get(:heads), {mc, stream}, seq, &max(&1, seq)))

  defp node_of(:a), do: node()
  defp node_of(:b), do: :persistent_term.get({__MODULE__, :peer})
  defp id_of(stream), do: "wm-#{get(:run)}-#{stream}"

  defp get(key), do: Process.get({__MODULE__, key})
  defp put(key, value), do: Process.put({__MODULE__, key}, value)
end

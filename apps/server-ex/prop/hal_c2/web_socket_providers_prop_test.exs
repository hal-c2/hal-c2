defmodule HalC2.WebSocketProvidersPropTest do
  @moduledoc """
  Provider status changes on one client socket's config subscriptions, against what
  the socket promises: tellings of a change that queue up while it is busy are answered
  with one `config.providers` per subscription, holding the list as it is now, never
  one per telling. `HalC2.Settings` gathers a burst of changes into one telling
  (`notify_providers/0`), so the property tells the socket as Settings does once each
  burst has passed.

  A small pool of config subscription ids on one socket (id 0 always held, so the
  socket stays a settings watcher). Commands subscribe an id, unsubscribe it, and
  hold the socket busy (`:sys.suspend/1`) while `n` tellings of a provider change reach
  it (`burst`), or with their subscriptions as an upgrade in place leaves them, holding no
  ref, told without refs as `HalC2.Watchers.tell/3` tells those (`legacy_burst`). After
  every step the socket must answer a ping with nothing else pending, and after a burst
  every held subscription must have received exactly one update.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Test.WsClient

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids [1, 2, 3]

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

  property "a burst of provider changes reaches each config subscription as one update",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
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
    home = HalC2.Prop.scratch_home("web-socket-providers")
    :persistent_term.erase({HalC2.Web, :token})

    sup =
      HalC2.Prop.start_services([
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Settings,
        Supervisor.child_spec(HalC2.Web, id: HalC2.Web)
      ])

    [port] =
      for {HalC2.Web, pid, _, _} <- Supervisor.which_children(sup) do
        {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
        port
      end

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)
    put(:client, client)
    :ok = subscribe(0)

    [socket] =
      Enum.uniq(
        for [pid] <- :ets.match(HalC2.Settings.Watchers, {{:sub, :"$1", :_}, :_}), do: pid
      )

    put(:socket, socket)
  end

  defp stop do
    for key <- [:client, :socket], do: Process.delete({__MODULE__, key})
    HalC2.Prop.stop_services()
  end

  # --- model ------------------------------------------------------------------------

  def initial_state, do: %{subs: []}

  def command(state) do
    free = @ids -- state.subs

    Enum.concat([
      [{3, {:call, __MODULE__, :burst, [[0 | state.subs], range(1, 4)]}}],
      [{1, {:call, __MODULE__, :legacy_burst, [[0 | state.subs], range(1, 4)]}}],
      if(free != [], do: [{3, {:call, __MODULE__, :sub, [oneof(free)]}}], else: []),
      if(state.subs != [], do: [{2, {:call, __MODULE__, :unsub, [oneof(state.subs)]}}], else: [])
    ])
    |> frequency()
  end

  def precondition(state, {:call, _, :sub, [id]}), do: id not in state.subs
  def precondition(state, {:call, _, :unsub, [id]}), do: id in state.subs

  def precondition(state, {:call, _, burst, [ids, _]}) when burst in [:burst, :legacy_burst],
    do: ids == [0 | state.subs]

  def next_state(state, _result, {:call, _, :sub, [id]}), do: %{state | subs: [id | state.subs]}

  def next_state(state, _result, {:call, _, :unsub, [id]}),
    do: %{state | subs: List.delete(state.subs, id)}

  def next_state(state, _result, {:call, _, burst, _}) when burst in [:burst, :legacy_burst],
    do: state

  def postcondition(_state, _call, result), do: result == :ok

  # --- commands ---------------------------------------------------------------------

  def sub(id), do: subscribe(id)

  def unsub(id) do
    put(:client, WsClient.send_json(get(:client), %{"t" => "unsub", "id" => id}))

    case until_pong() do
      [] -> :ok
      frames -> {:after_unsub, frames}
    end
  end

  # `n` tellings of a provider change reach the socket while it takes nothing, each as
  # Settings sends it to its watchers; `ids` are the config subscriptions it holds.
  # Each must get one `config.providers`, nothing more.
  def burst(ids, n) do
    :ok = :sys.suspend(get(:socket))
    watchers = :sys.get_state(HalC2.Settings).watchers

    for _ <- 1..n,
        do: HalC2.Watchers.notify(watchers, {:hal_c2_providers_changed, node()})

    :ok = :sys.resume(get(:socket))
    one_each(ids, n)
  end

  # `burst/2` to subscriptions holding no ref, as an upgrade in place leaves those made
  # before it: their tellings come without refs, as `HalC2.Watchers.tell/3` sends them to
  # a watcher holding only those. The refs are put back after, for the commands that follow.
  def legacy_burst(ids, n) do
    socket = get(:socket)
    :ok = :sys.suspend(socket)
    key = {:settings, node()}

    refs =
      update_socket(socket, fn by_terminal ->
        {by_terminal[key],
         Map.update!(by_terminal, key, &Map.new(&1, fn {id, _} -> {id, nil} end))}
      end)

    for _ <- 1..n, do: send(socket, {:hal_c2_providers_changed, node()})
    :ok = :sys.resume(socket)
    result = one_each(ids, n)
    update_socket(socket, &{:ok, Map.put(&1, key, refs)})
    result
  end

  # Updates the socket's `by_terminal` with `fun`, returning what `fun` returns with it.
  defp update_socket(socket, fun) do
    me = self()

    :sys.replace_state(socket, fn {io, %{connection: connection} = handler} ->
      websock = connection.websock_state
      {result, by_terminal} = fun.(websock.by_terminal)
      send(me, {__MODULE__, :replaced, result})
      websock = %{websock | by_terminal: by_terminal}
      {io, %{handler | connection: %{connection | websock_state: websock}}}
    end)

    receive do
      {__MODULE__, :replaced, result} -> result
    end
  end

  defp one_each(ids, n) do
    frames = until_pong()
    got = frames |> Enum.filter(&(&1["t"] == "config.providers")) |> Enum.map(& &1["id"])

    if Enum.sort(got) == Enum.sort(ids) and length(frames) == length(got),
      do: :ok,
      else: {:not_one_each, ids, n, frames}
  end

  # --- checking ---------------------------------------------------------------------

  defp subscribe(id) do
    shape = %{"type" => "config", "mc" => Atom.to_string(node())}
    put(:client, WsClient.send_json(get(:client), %{"t" => "sub", "id" => id, "shape" => shape}))

    case until_pong() |> Enum.map(&{&1["t"], &1["id"]}) do
      [{"config", ^id}, {"config.themes", ^id}, {"config.usageLimitSources", ^id}] -> :ok
      frames -> {:sub, id, frames}
    end
  end

  # The frames the socket sends before it answers a ping.
  defp until_pong do
    client = WsClient.send_json(get(:client), %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 5_000)
    put(:client, client)
    frames
  end

  defp get(key), do: Process.get({__MODULE__, key})
  defp put(key, value), do: Process.put({__MODULE__, key}, value)
end

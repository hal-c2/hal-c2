defmodule HalC2.Space.Presence do
  @moduledoc """
  Who has a page open right now (the `spacePresence` shape). Nothing here is stored: it
  lives as long as the connections and turns it describes, so a restart forgets it.

  Subscribing is what puts a client on the page. The socket names its device, since only
  its own MC knows its session, and leaves by unsubscribing or by exiting, which the
  monitor (`HalC2.Watchers`) sees at once; a connection that dies silently goes when the
  socket's idle timeout ends it, with no traffic beyond the pings clients already send.

  Agents have no connection. One is on the page it last read or wrote, until it touches
  another, its turn ends (`agent_done/1`), or `@agent_idle` passes without a touch.

  A client may say which block it is at and whether it types there (`place/6`), which
  is kept with its subscription and goes with it, or with the block (`blocks_gone/2`).
  Typing lapses by itself `@typing_idle` after a client last said so, so a client says it
  again every few seconds while it lasts; saying again what is known tells nobody.

  Watchers get `{:hal_c2_space_presence, space, page, view}` only when that page's view
  changes, `view` being `%{devices: [device], agents: [agent], places: [place]}` with
  every device; each socket leaves itself out of what it sends on.
  """

  use GenServer

  alias HalC2.Watchers

  # Long enough for an agent to think between two edits of a page.
  @agent_idle :timer.minutes(2)

  # Longer than the pause a client leaves between two times it says it is typing.
  @typing_idle :timer.seconds(6)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Puts `pid` on a page as `device` (`%{key:, label:}`) under `ref`; returns the page's view.
  """
  def subscribe(pid, space, page, device, ref \\ nil),
    do: GenServer.call(__MODULE__, {:subscribe, pid, {space, page}, device, ref})

  def unsubscribe(pid, space, page, _device, ref \\ nil),
    do: GenServer.cast(__MODULE__, {:unsubscribe, pid, {space, page}, ref})

  @doc """
  Says `pid`, on this page on the MC `mc`, is at `block_id` (nil for no block) and whether
  it is `typing` there. Only a process on the page has a place on it, so a pid that is not
  is passed over. A plain message, which keeps the order they are sent in and which an MC
  from before it passes over.
  """
  def place(mc, pid, space, page, block_id, typing) do
    send({__MODULE__, mc}, {:hal_c2_space_place, pid, {space, page}, block_id, typing})
    :ok
  end

  @doc "These blocks of the Space were deleted: nobody is at them any more."
  def blocks_gone(space, block_ids),
    do: GenServer.cast(__MODULE__, {:blocks_gone, space, block_ids})

  @doc "The agent of `thread_id`, called `title`, read or wrote this page."
  def agent_touched(thread_id, title, space, page),
    do: GenServer.cast(__MODULE__, {:agent_touched, thread_id, title, {space, page}})

  @doc "The agent of `thread_id` finished its turn."
  def agent_done(thread_id), do: GenServer.cast(__MODULE__, {:agent_gone, thread_id})

  @doc "What the viewers of a page look like now."
  def view(space, page), do: GenServer.call(__MODULE__, {:view, {space, page}})

  @impl true
  def init(nil), do: {:ok, %{pages: %{}, agents: %{}}}

  @impl true
  def handle_call({:subscribe, pid, key, device, ref}, _from, state) do
    # The subscriber has what it is told in the reply, so only the others hear of it.
    state =
      changing(
        state,
        key,
        fn state ->
          viewers = Map.get(state.pages, key, %{watchers: %{}, devices: %{}})

          viewers = %{
            watchers: Watchers.add(viewers.watchers, pid, ref),
            devices: Map.update(viewers.devices, pid, device, &Map.merge(&1, device))
          }

          put_in(state.pages[key], viewers)
        end,
        pid
      )

    {:reply, view_of(state, key), state}
  end

  def handle_call({:view, key}, _from, state), do: {:reply, view_of(state, key), state}

  @impl true
  def handle_cast({:unsubscribe, pid, key, ref}, state) do
    state =
      changing(state, key, fn state ->
        update_viewers(state, key, &Watchers.remove(&1, pid, ref), pid)
      end)

    {:noreply, state}
  end

  def handle_cast({:agent_touched, thread_id, title, key}, state) do
    {:noreply, agent_on(state, thread_id, title, key)}
  end

  def handle_cast({:agent_gone, thread_id}, state), do: {:noreply, agent_off(state, thread_id)}

  def handle_cast({:blocks_gone, space, ids}, state) do
    at =
      for {{^space, _} = key, %{devices: devices}} <- state.pages,
          {pid, %{place: %{block: block}}} <- devices,
          block in ids,
          do: {key, pid}

    state =
      for {key, clients} <- Enum.group_by(at, &elem(&1, 0), &elem(&1, 1)), reduce: state do
        state ->
          changing(state, key, fn state ->
            Enum.reduce(clients, state, &put_place(&2, key, &1, nil))
          end)
      end

    {:noreply, state}
  end

  @impl true
  def handle_info({:hal_c2_space_place, pid, key, block_id, typing}, state) do
    case state.pages do
      %{^key => %{devices: %{^pid => device}}} ->
        place = place_at(device[:place], key, pid, block_id, typing)
        {:noreply, changing(state, key, &put_place(&1, key, pid, place), pid)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:typing_idle, pid, key, stamp}, state) do
    case state.pages do
      %{^key => %{devices: %{^pid => %{place: %{typing: {^stamp, _}} = place}}}} ->
        {:noreply, changing(state, key, &put_place(&1, key, pid, %{place | typing: nil}))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:agent_idle, thread_id, timer}, state) do
    case state.agents do
      %{^thread_id => %{timer: ^timer}} -> {:noreply, agent_off(state, thread_id)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    keys = for {key, %{devices: %{^pid => _}}} <- state.pages, do: key

    state =
      Enum.reduce(keys, state, fn key, state ->
        changing(state, key, fn state ->
          update_viewers(state, key, &Watchers.down(&1, monitor, pid), pid)
        end)
      end)

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Tells the page's watchers, those `change` left but `except`, if it changed what they see.
  defp changing(state, key, change, except \\ nil) do
    before = view_of(state, key)
    state = change.(state)
    now = view_of(state, key)

    with true <- now != before,
         %{watchers: watchers} <- state.pages[key] do
      {space, page} = key
      Watchers.notify(Map.delete(watchers, except), {:hal_c2_space_presence, space, page, now})
    end

    state
  end

  # Changes a page's watchers; a pid with no subscription left is off the page.
  defp update_viewers(state, key, change, pid) do
    case state.pages do
      %{^key => viewers} ->
        watchers = change.(viewers.watchers)

        devices =
          if is_map_key(watchers, pid),
            do: viewers.devices,
            else: Map.delete(viewers.devices, pid)

        if watchers == %{},
          do: %{state | pages: Map.delete(state.pages, key)},
          else: put_in(state.pages[key], %{watchers: watchers, devices: devices})

      _ ->
        state
    end
  end

  # Where a client is now, given where it `was`. A block is looked up when the client comes
  # to it: one deleted since is no place, and one deleted later is heard of.
  defp place_at(was, {space, page} = key, pid, block_id, typing) do
    with %{typing: {_, timer}} <- was, do: Process.cancel_timer(timer)
    known = block_id != nil and (was[:block] == block_id or on_page?(space, page, block_id))

    if known, do: %{block: block_id, typing: if(typing, do: typing_until(pid, key))}
  end

  defp typing_until(pid, key) do
    stamp = make_ref()
    {stamp, Process.send_after(self(), {:typing_idle, pid, key, stamp}, typing_idle())}
  end

  defp on_page?(space, page, block_id) do
    match?(%{"pageId" => ^page}, HalC2.Space.block(space, block_id))
  catch
    # The Space cannot be read now: nobody's place is worth the service.
    :exit, _ -> false
  end

  defp put_place(state, key, pid, place),
    do: put_in(state.pages[key].devices[pid][:place], place)

  defp typing_idle, do: Application.get_env(:hal_c2, :presence_typing_idle, @typing_idle)

  defp agent_on(state, thread_id, title, key) do
    from = get_in(state.agents, [thread_id, :page])
    state = if from && from != key, do: agent_off(state, thread_id), else: state
    if timer = get_in(state.agents, [thread_id, :cancel]), do: Process.cancel_timer(timer)

    stamp = make_ref()
    cancel = Process.send_after(self(), {:agent_idle, thread_id, stamp}, agent_idle())
    agent = %{page: key, title: title, timer: stamp, cancel: cancel}

    changing(state, key, &put_in(&1.agents[thread_id], agent))
  end

  defp agent_off(state, thread_id) do
    case state.agents do
      %{^thread_id => %{page: key, cancel: cancel}} ->
        Process.cancel_timer(cancel)
        changing(state, key, &%{&1 | agents: Map.delete(&1.agents, thread_id)})

      _ ->
        state
    end
  end

  defp agent_idle, do: Application.get_env(:hal_c2, :presence_agent_idle, @agent_idle)

  # Devices by key, agents by thread and places by device and block, sorted, so an equal
  # view compares equal. Two clients of a device at one block are one place, which is typed
  # in while either types; a device kept from before places has none.
  defp view_of(state, key) do
    clients =
      case state.pages do
        %{^key => %{devices: devices}} -> Map.values(devices)
        _ -> []
      end

    devices = clients |> Enum.uniq_by(& &1.key) |> Enum.map(&Map.take(&1, [:key, :label]))

    places =
      for %{place: %{block: block, typing: typing}} = client <- clients, reduce: %{} do
        places ->
          place = %{key: client.key, label: client.label, block: block, typing: typing != nil}

          Map.update(places, {client.key, block}, place, fn other ->
            %{other | typing: other.typing or place.typing}
          end)
      end

    agents =
      for {thread_id, %{page: ^key, title: title}} <- state.agents,
          do: %{thread_id: thread_id, title: title}

    %{
      devices: Enum.sort_by(devices, & &1.key),
      agents: Enum.sort_by(agents, & &1.thread_id),
      places: places |> Enum.sort() |> Enum.map(&elem(&1, 1))
    }
  end
end

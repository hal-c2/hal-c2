defmodule HalC2.SpacePresencePropTest.Viewer do
  @moduledoc "A client's process: it keeps what it is sent until asked for it."
  use GenServer

  @impl true
  def init(seen), do: {:ok, seen}

  @impl true
  def handle_call(:drain, _from, seen), do: {:reply, seen, []}

  @impl true
  def handle_info({:hal_c2_watched, _refs, message}, seen), do: {:noreply, [message | seen]}
end

defmodule HalC2.SpacePresencePropTest do
  @moduledoc """
  A state machine over who is on the pages of a Space (`HalC2.Space.Presence`): sockets
  subscribing and letting go under refs of their own, sockets dying, agents touching
  pages, finishing and going idle, sockets saying which block they are at and whether they
  type there, typing lapsing, blocks deleted, stale timers, and the service restarting.

  After each command every page's view is read back and each viewer's mailbox emptied:

  - a page's view is the devices with a socket on it, each once, and the agents whose
    last touched page it is, and no socket is on a page after its last ref or its death;
  - a socket is told of a page only while on it, once for each change of its view, and
    never of what it just subscribed to; a change nobody can see tells nobody;
  - a socket on a page is at the block it last said, once per device and block, while that
    block is on the page; one that is not on the page is at none; it is typing there until
    it says otherwise or its typing lapses, and is not itself told where it is;
  - a restart forgets everyone and tells no one.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Space
  alias HalC2.Space.Presence

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @pages ~w(p1 p2 p3)
  @blocks %{"b1" => "p1", "b2" => "p1", "b3" => "p2"}
  @threads ~w(t1 t2)
  # The first two are two connections of one device.
  @devices %{"v1" => "d1", "v2" => "d1", "v3" => "d2", "v4" => "d3"}
  @viewers Map.keys(@devices)

  property "who is on a page follows the model",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            # Lapsed only by the commands, however slow the run.
            Application.put_env(:hal_c2, :presence_typing_idle, :timer.hours(1))
            home = HalC2.Prop.scratch_home("space-presence")
            store = {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")}
            HalC2.Prop.start_services([store, HalC2.Streams, Presence])
            make_space()
            for viewer <- @viewers, do: spawn_viewer(viewer)
            {history, state, result} = run_commands(__MODULE__, cmds)
            for viewer <- @viewers, do: Process.exit(pid(viewer), :kill)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :presence_typing_idle)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # on: {viewer, page} => its refs; agents: thread => the page it last touched;
  # at: {viewer, page} => {block, typing}; gone: the deleted blocks.
  def initial_state, do: %{on: %{}, agents: %{}, at: %{}, gone: []}

  def command(_s) do
    viewer = oneof(@viewers)
    page = oneof(@pages)
    ref = oneof(~w(a b))
    thread = oneof(@threads)
    block = oneof(Map.keys(@blocks))

    oneof([
      {:call, __MODULE__, :open, [viewer, page, ref]},
      {:call, __MODULE__, :open, [viewer, page, ref]},
      {:call, __MODULE__, :leave, [viewer, page, ref]},
      {:call, __MODULE__, :die, [viewer]},
      {:call, __MODULE__, :touch, [thread, page]},
      {:call, __MODULE__, :finish, [thread]},
      {:call, __MODULE__, :idle, [thread]},
      {:call, __MODULE__, :stale_idle, [thread]},
      {:call, __MODULE__, :place, [viewer, page, oneof([nil, block]), boolean()]},
      {:call, __MODULE__, :place, [viewer, page, block, boolean()]},
      {:call, __MODULE__, :place, [viewer, page, block, true]},
      {:call, __MODULE__, :typing_idle, [viewer, page]},
      {:call, __MODULE__, :stale_typing_idle, [viewer, page]},
      {:call, __MODULE__, :delete_block, [block]},
      {:call, __MODULE__, :restart, []}
    ])
  end

  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :open, [viewer, page, ref]}) do
    update_in(s.on[{viewer, page}], &Enum.uniq([ref | &1 || []]))
  end

  def next_state(s, _res, {:call, _, :leave, [viewer, page, ref]}) do
    case List.delete(s.on[{viewer, page}] || [], ref) do
      [] -> %{s | on: Map.delete(s.on, {viewer, page}), at: Map.delete(s.at, {viewer, page})}
      refs -> put_in(s.on[{viewer, page}], refs)
    end
  end

  def next_state(s, _res, {:call, _, :die, [viewer]}) do
    mine? = fn {{on, _}, _} -> on == viewer end
    %{s | on: Map.reject(s.on, mine?), at: Map.reject(s.at, mine?)}
  end

  def next_state(s, _res, {:call, _, :touch, [thread, page]}), do: put_in(s.agents[thread], page)

  def next_state(s, _res, {:call, _, name, [thread]}) when name in [:finish, :idle] do
    %{s | agents: Map.delete(s.agents, thread)}
  end

  def next_state(s, _res, {:call, _, :place, [viewer, page, block, typing]}) do
    cond do
      not is_map_key(s.on, {viewer, page}) ->
        s

      @blocks[block] == page and block not in s.gone ->
        put_in(s.at[{viewer, page}], {block, typing})

      true ->
        %{s | at: Map.delete(s.at, {viewer, page})}
    end
  end

  def next_state(s, _res, {:call, _, :typing_idle, [viewer, page]}) do
    case s.at do
      %{{^viewer, ^page} => {block, _}} -> put_in(s.at[{viewer, page}], {block, false})
      _ -> s
    end
  end

  def next_state(s, _res, {:call, _, :delete_block, [block]}) do
    at = Map.reject(s.at, fn {_, {at, _}} -> at == block end)
    %{s | at: at, gone: Enum.uniq([block | s.gone])}
  end

  def next_state(s, _res, {:call, _, stale, _}) when stale in [:stale_idle, :stale_typing_idle],
    do: s

  def next_state(s, _res, {:call, _, :restart, []}), do: %{initial_state() | gone: s.gone}

  def postcondition(s, {:call, _, name, args} = call, res) do
    next = next_state(s, res, call)

    views_match = res.views == Map.new(@pages, &{&1, model_view(next, &1)})
    replied = name != :open or res.reply == model_view(next, Enum.at(args, 1))
    told = res.inbox == expected_inbox(s, next, name, args)
    views_match and replied and told
  end

  # Each viewer on a page whose view changed hears the new one, but for the one that
  # subscribed or said where it is.
  defp expected_inbox(s, next, name, args) do
    for viewer <- @viewers, into: %{} do
      told =
        for page <- @pages,
            model_view(s, page) != model_view(next, page),
            is_map_key(next.on, {viewer, page}),
            not (name in [:open, :place] and Enum.at(args, 0) == viewer) do
          {:hal_c2_space_presence, id("space"), id(page), model_view(next, page)}
        end

      {viewer, Enum.sort(told)}
    end
  end

  defp model_view(s, page) do
    devices =
      for({{viewer, ^page}, _} <- s.on, uniq: true, do: @devices[viewer])
      |> Enum.sort()
      |> Enum.map(&%{key: &1, label: label(&1)})

    agents =
      for({thread, ^page} <- s.agents, do: thread)
      |> Enum.sort()
      |> Enum.map(&%{thread_id: &1, title: title(&1)})

    at = for {{viewer, ^page}, {block, typing}} <- s.at, do: {@devices[viewer], id(block), typing}

    places =
      for {device, block} <-
            at |> Enum.map(fn {d, b, _} -> {d, b} end) |> Enum.uniq() |> Enum.sort() do
        %{key: device, label: label(device), block: block, typing: {device, block, true} in at}
      end

    %{devices: devices, agents: agents, places: places}
  end

  # --- commands -------------------------------------------------------------------

  def open(viewer, page, ref) do
    reply = Presence.subscribe(pid(viewer), id("space"), id(page), device(viewer), ref)
    observed() |> Map.put(:reply, reply)
  end

  def leave(viewer, page, ref) do
    Presence.unsubscribe(pid(viewer), id("space"), id(page), device(viewer), ref)
    observed()
  end

  # Waits for the service to see the death: its monitor and this test's race.
  def die(viewer) do
    gone = pid(viewer)
    Process.exit(gone, :kill)
    spawn_viewer(viewer)
    await_forgotten(gone)
    observed()
  end

  def touch(thread, page) do
    Presence.agent_touched(thread, title(thread), id("space"), id(page))
    observed()
  end

  def finish(thread) do
    Presence.agent_done(thread)
    observed()
  end

  def idle(thread) do
    case :sys.get_state(Presence).agents do
      %{^thread => %{timer: timer}} -> send(Presence, {:agent_idle, thread, timer})
      _ -> :ok
    end

    observed()
  end

  def stale_idle(thread) do
    send(Presence, {:agent_idle, thread, make_ref()})
    observed()
  end

  def place(viewer, page, block, typing) do
    Presence.place(node(), pid(viewer), id("space"), id(page), block && id(block), typing)
    observed()
  end

  def typing_idle(viewer, page) do
    key = {id("space"), id(page)}
    pid = pid(viewer)

    case :sys.get_state(Presence).pages do
      %{^key => %{devices: %{^pid => %{place: %{typing: {stamp, _}}}}}} ->
        send(Presence, {:typing_idle, pid, key, stamp})

      _ ->
        :ok
    end

    observed()
  end

  def stale_typing_idle(viewer, page) do
    send(Presence, {:typing_idle, pid(viewer), {id("space"), id(page)}, make_ref()})
    observed()
  end

  def delete_block(block) do
    Space.delete_block(id("space"), id(block))
    observed()
  end

  def restart do
    HalC2.Prop.restart_service(Presence)
    observed()
  end

  defp await_forgotten(pid) do
    known = for {_, %{devices: %{^pid => _}}} <- :sys.get_state(Presence).pages, do: pid

    if known != [] do
      :erlang.yield()
      await_forgotten(pid)
    end
  end

  # Every page's view, then what each viewer was sent: both are past what came before.
  defp observed do
    views = Map.new(@pages, &{&1, Presence.view(id("space"), id(&1))})
    %{views: views, inbox: Map.new(@viewers, &{&1, drain(pid(&1))})}
  end

  defp drain(viewer), do: viewer |> GenServer.call(:drain) |> Enum.sort()

  defp spawn_viewer(name) do
    {:ok, pid} = GenServer.start(__MODULE__.Viewer, [])
    Process.put({:viewer, name}, pid)
  end

  # A Space with the pages and blocks of the model; `id/1` is what the MC calls each.
  defp make_space do
    {:ok, %{"id" => space}} = Space.create("Prop")
    Process.put({:id, "space"}, space)

    for page <- @pages do
      {:ok, %{"id" => id}} = Space.create_page(space, page, nil)
      Process.put({:id, page}, id)
    end

    for {block, page} <- @blocks do
      spec = %{"kind" => "paragraph", "text" => block}
      {:ok, %{"id" => id}} = Space.insert_block(space, id(page), spec, :last)
      Process.put({:id, block}, id)
    end
  end

  defp id(name), do: Process.get({:id, name})
  defp pid(name), do: Process.get({:viewer, name})
  defp device(viewer), do: %{key: @devices[viewer], label: label(@devices[viewer])}
  defp label(device), do: "name of #{device}"
  defp title(thread), do: "title of #{thread}"
end

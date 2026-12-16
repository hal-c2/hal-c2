defmodule HalC2.WebSocketServiceRestartPropTest do
  @moduledoc """
  A watched service (`HalC2.Web.Socket`'s `@services`) restarting alone under its
  supervisor, against a model of what a client socket promises: every subscription it
  holds to the service is sent the new server's state as its next frame, and then
  follows it as before; a service that does not come back is an error for each, as an
  unreached MC is, and the subscriptions are gone. `pullRequestRefreshes` stands for
  them all: its state is a revision, which a new server starts again at 0.

  Commands subscribe and unsubscribe ids, bump the revision, kill the server (its
  supervisor starts it again), kill it while its supervisor is held and unsubscribe an
  id before it is let go (that id hears nothing more), stop it for good, and start it
  again. After every step, the frames the socket sent before the pong answering a ping,
  and those a restart was awaited for, must be exactly the model's.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Refreshes
  alias HalC2.Test.WsClient

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids [1, 2, 3]
  @inner :refreshes_supervisor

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

  property "each subscription to a watched service hears the new server after a restart",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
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
    HalC2.Prop.scratch_home("web-socket-service-restart")
    :persistent_term.erase({HalC2.Web, :token})

    # The service under a supervisor of its own that restarts it; the outer one stops
    # the case at any crash.
    inner = %{
      id: @inner,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [[Refreshes], [strategy: :one_for_one, max_restarts: 1_000, max_seconds: 1]]}
    }

    sup = HalC2.Prop.start_services([inner, Supervisor.child_spec(HalC2.Web, id: HalC2.Web)])

    for {id, pid, _, _} <- Supervisor.which_children(sup) do
      case id do
        HalC2.Web ->
          {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
          {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
          {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)
          Process.put({__MODULE__, :client}, client)

        @inner ->
          Process.put({__MODULE__, :inner}, pid)
      end
    end
  end

  defp stop do
    Process.delete({__MODULE__, :client})
    Process.delete({__MODULE__, :inner})
    HalC2.Prop.stop_services()
  end

  # --- model ------------------------------------------------------------------------

  # subs: the ids subscribed. revision: the service's. up: whether it runs.
  def initial_state, do: %{subs: [], revision: 0, up: true}

  def command(%{up: false} = state) do
    oneof(
      [
        {:call, __MODULE__, :start_again, []},
        let(id <- oneof(@ids), do: {:call, __MODULE__, :sub, [id]})
      ] ++ unsubs(state)
    )
  end

  def command(state) do
    free = @ids -- state.subs

    frequency(
      [
        {3, {:call, __MODULE__, :bump, []}},
        {3, {:call, __MODULE__, :restart, [state.subs]}},
        {1, {:call, __MODULE__, :stop_for_good, [state.subs]}}
      ] ++
        if(free != [],
          do: [{3, let(id <- oneof(free), do: {:call, __MODULE__, :sub, [id]})}],
          else: []
        ) ++
        if(state.subs != [],
          do: [
            {2,
             let(
               id <- oneof(state.subs),
               do: {:call, __MODULE__, :restart_unsub, [id, state.subs]}
             )}
          ],
          else: []
        ) ++ Enum.map(unsubs(state), &{2, &1})
    )
  end

  defp unsubs(%{subs: []}), do: []
  defp unsubs(state), do: [let(id <- oneof(state.subs), do: {:call, __MODULE__, :unsub, [id]})]

  def precondition(state, {:call, _, :sub, [id]}), do: id not in state.subs
  def precondition(state, {:call, _, :unsub, [id]}), do: id in state.subs
  def precondition(state, {:call, _, :bump, []}), do: state.up
  def precondition(state, {:call, _, :restart, [subs]}), do: state.up and subs == state.subs

  def precondition(state, {:call, _, :restart_unsub, [id, subs]}),
    do: state.up and subs == state.subs and id in subs

  def precondition(state, {:call, _, :stop_for_good, [subs]}),
    do: state.up and subs == state.subs

  def precondition(state, {:call, _, :start_again, []}), do: not state.up

  def next_state(%{up: true} = state, _result, {:call, _, :sub, [id]}),
    do: %{state | subs: [id | state.subs]}

  def next_state(state, _result, {:call, _, :sub, _}), do: state

  def next_state(state, _result, {:call, _, :unsub, [id]}),
    do: %{state | subs: List.delete(state.subs, id)}

  def next_state(state, _result, {:call, _, :bump, []}),
    do: %{state | revision: state.revision + 1}

  def next_state(state, _result, {:call, _, :restart, _}), do: %{state | revision: 0}

  def next_state(state, _result, {:call, _, :restart_unsub, [id, _]}),
    do: %{state | revision: 0, subs: List.delete(state.subs, id)}

  def next_state(state, _result, {:call, _, :stop_for_good, _}),
    do: %{state | subs: [], up: false}

  def next_state(state, _result, {:call, _, :start_again, []}),
    do: %{state | revision: 0, up: true}

  def postcondition(%{up: true} = state, {:call, _, :sub, [id]}, frames),
    do: frames == [{id, state.revision}]

  def postcondition(_state, {:call, _, :sub, [id]}, frames), do: frames == [{:error, id}]
  def postcondition(_state, {:call, _, :unsub, _}, frames), do: frames == []

  def postcondition(state, {:call, _, :bump, []}, frames),
    do: frames == Enum.sort(for id <- state.subs, do: {id, state.revision + 1})

  def postcondition(state, {:call, _, :restart, _}, frames),
    do: frames == Enum.sort(for id <- state.subs, do: {id, 0})

  def postcondition(state, {:call, _, :restart_unsub, [gone, _]}, frames),
    do: frames == Enum.sort(for id <- state.subs, id != gone, do: {id, 0})

  def postcondition(state, {:call, _, :stop_for_good, _}, frames),
    do: frames == Enum.sort(for id <- state.subs, do: {:error, id})

  def postcondition(_state, {:call, _, :start_again, []}, frames), do: frames == []

  # --- commands ---------------------------------------------------------------------

  def sub(id),
    do:
      send_frame(%{
        "t" => "sub",
        "id" => id,
        "shape" => %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(node())}
      })

  def unsub(id), do: send_frame(%{"t" => "unsub", "id" => id})

  def bump do
    Refreshes.bump()
    frames()
  end

  # Killed, the server is started again by its supervisor: a frame for each
  # subscription is awaited, then anything more.
  def restart(subs) do
    kill!()
    back!()
    await_frames(length(subs))
  end

  # Killed while its supervisor is held, so `id`'s unsubscribe lands before the
  # service is back.
  def restart_unsub(id, subs) do
    inner = Process.get({__MODULE__, :inner})
    :ok = :sys.suspend(inner)

    unsubbed =
      try do
        kill!()
        unsub(id)
      after
        :ok = :sys.resume(inner)
      end

    back!()
    unsubbed ++ await_frames(length(subs) - 1)
  end

  # Taken out of its supervisor: an error for each subscription.
  def stop_for_good(subs) do
    :ok = Supervisor.terminate_child(Process.get({__MODULE__, :inner}), Refreshes)
    await_frames(length(subs))
  end

  def start_again do
    {:ok, _} = Supervisor.restart_child(Process.get({__MODULE__, :inner}), Refreshes)
    frames()
  end

  defp kill! do
    pid = Process.whereis(Refreshes)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, :killed} -> :ok
    after
      5_000 -> exit({:never, :killed})
    end
  end

  # The supervisor has started the server again, so what the test sends it next lands.
  defp back! do
    true = HalC2.Web.Socket.await_service(Refreshes, Process.get({__MODULE__, :inner}))
  end

  # `count` frames the socket sends on its own, then those before the next pong.
  defp await_frames(count) do
    awaited =
      for _ <- List.duplicate(nil, count) do
        client = Process.get({__MODULE__, :client})
        {frame, before, client} = WsClient.recv_until(client, &(value(&1) != nil), 10_000)
        Process.put({__MODULE__, :client}, client)
        for f <- before ++ [frame], value = value(f), value != nil, do: value
      end

    Enum.sort(List.flatten(awaited) ++ frames())
  end

  defp send_frame(frame) do
    Process.put(
      {__MODULE__, :client},
      WsClient.send_json(Process.get({__MODULE__, :client}), frame)
    )

    frames()
  end

  # The frames sent before the pong answering a ping sent now, sorted. A bump is a
  # cast, so the service is asked first, and has told the socket by the time it answers.
  defp frames do
    if Process.whereis(Refreshes), do: :sys.get_state(Refreshes)
    client = WsClient.send_json(Process.get({__MODULE__, :client}), %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 10_000)
    Process.put({__MODULE__, :client}, client)

    Enum.sort(for frame <- frames, value = value(frame), value != nil, do: value)
  end

  defp value(%{"t" => "pullRequestRefreshes", "id" => id, "revision" => revision}),
    do: {id, revision}

  defp value(%{"t" => "error", "id" => id}), do: {:error, id}
  defp value(_frame), do: nil
end

defmodule HalC2.OAuthCallbackPropTest do
  @moduledoc """
  Stateful property model of `HalC2.OAuthCallback` over sequences of starts,
  invalid specs, rejected HTTP callbacks, non-owner calls, valid deliveries
  with `:ok` / `:pending` / `{:error, _}` replies, explicit stops, listener
  kills, TTL expiries, and owner exits.

  Every wait is event-driven on process monitors and callback messages, never
  a sleep.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.OAuthCallback

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "callback sessions deliver at most once and always free their listeners",
    numtests: HalC2.Prop.numtests(40) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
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

  # -- Model -------------------------------------------------------------------

  def initial_state, do: %{slots: %{}}

  def command(%{slots: slots}) do
    active = Map.keys(slots)

    base = [
      {4, {:call, __MODULE__, :start_slot, [slot_gen(), state_gen(), path_gen()]}},
      {2, {:call, __MODULE__, :start_invalid, [invalid_kind_gen()]}},
      {2, {:call, __MODULE__, :expire_session, [state_gen()]}},
      {2, {:call, __MODULE__, :kill_owner_session, [state_gen()]}}
    ]

    active_cmds =
      if active == [] do
        []
      else
        [
          {4, {:call, __MODULE__, :bad_http, [oneof(active), bad_http_gen()]}},
          {2, {:call, __MODULE__, :non_owner_ops, [oneof(active)]}},
          {5, {:call, __MODULE__, :deliver_slot, [oneof(active), reply_kind_gen()]}},
          {3, {:call, __MODULE__, :stop_slot, [oneof(active)]}},
          {3, {:call, __MODULE__, :kill_listener_slot, [oneof(active)]}}
        ]
      end

    frequency(base ++ active_cmds)
  end

  def precondition(%{slots: slots}, {:call, _, :start_slot, [slot, _, _]}),
    do: not Map.has_key?(slots, slot)

  def precondition(%{slots: slots}, {:call, _, fun, [slot | _]})
      when fun in [:bad_http, :non_owner_ops, :deliver_slot, :stop_slot, :kill_listener_slot],
      do: Map.has_key?(slots, slot)

  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :start_slot, [slot, token, path]}) do
    put_in(s, [:slots, slot], %{state: token, path: path})
  end

  def next_state(s, _res, {:call, _, fun, [slot | _]})
      when fun in [:deliver_slot, :stop_slot, :kill_listener_slot] do
    update_in(s.slots, &Map.delete(&1, slot))
  end

  def next_state(s, _res, _call), do: s

  def postcondition(_s, _call, :ok), do: true
  def postcondition(_s, _call, _other), do: false

  # -- Generators --------------------------------------------------------------

  defp slot_gen, do: oneof([1, 2])
  defp state_gen, do: oneof(["st-alpha", "st-beta", "st-gamma"])
  defp path_gen, do: oneof(["/callback", "/oauth/callback", "/"])

  defp invalid_kind_gen,
    do: oneof([:bad_nodes, :huge_ttl, :bad_host, :relative_path, :portless_url])

  defp bad_http_gen,
    do: oneof([:wrong_path, :wrong_state, :missing_code, :post_method, :aborted])

  defp reply_kind_gen, do: oneof([:ok, :pending, :error_html])

  # -- Case lifecycle ----------------------------------------------------------

  defp begin_case do
    {:ok, sup} = Supervisor.start_link([HalC2.OAuthCallback], strategy: :one_for_one)
    {:ok, bag} = Agent.start_link(fn -> %{} end)
    Process.put(:oauth_prop_sup, sup)
    Process.put(:oauth_prop_bag, bag)
  end

  defp end_case do
    if bag = Process.delete(:oauth_prop_bag) do
      if Process.alive?(bag) do
        for {_slot, %{ref: ref}} <- Agent.get(bag, & &1), do: OAuthCallback.stop(ref)
        Agent.stop(bag)
      end
    end

    if sup = Process.delete(:oauth_prop_sup) do
      if Process.alive?(sup), do: Supervisor.stop(sup)
    end

    drain_mailbox()
  end

  defp bag, do: Process.get(:oauth_prop_bag)

  # -- Commands ----------------------------------------------------------------

  def start_slot(slot, token, path) do
    {:ok, %{ref: ref, nodes: [local], port: port}} =
      OAuthCallback.start(port: 0, path: path, state: token, nodes: [node()])

    true = local == node()
    true = is_integer(port) and port > 0
    true = OAuthCallback.alive?(ref)

    [{coord, _}] = Registry.lookup(HalC2.OAuthCallback.Registry, ref)
    mon = Process.monitor(coord)

    Agent.update(
      bag(),
      &Map.put(&1, slot, %{ref: ref, port: port, state: token, path: path, coord: coord, mon: mon})
    )

    :ok
  end

  def start_invalid(:bad_nodes) do
    {:error, :invalid} = OAuthCallback.start(port: 0, state: "st", nodes: ["bad"])
    :ok
  end

  def start_invalid(:huge_ttl) do
    {:error, :invalid} = OAuthCallback.start(port: 0, state: "st", ttl_ms: 4_294_967_296)
    :ok
  end

  def start_invalid(:bad_host) do
    {:error, :invalid} = OAuthCallback.start(port: 0, state: "st", host: %{a: 1}, nodes: [node()])
    :ok
  end

  def start_invalid(:relative_path) do
    {:error, :invalid} = OAuthCallback.start(port: 0, state: "st", path: "cb", nodes: [node()])
    :ok
  end

  def start_invalid(:portless_url) do
    {:error, :no_loopback_redirect} =
      OAuthCallback.start(
        url: "https://example.invalid/oauth?redirect_uri=http%3A%2F%2Flocalhost%2Fcallback",
        state: "st",
        nodes: [node()]
      )

    :ok
  end

  def bad_http(slot, kind) do
    %{ref: ref, port: port, state: token, path: path} = fetch_slot!(slot)

    case kind do
      :wrong_path ->
        resp = http_get(port, "/definitely-wrong")
        true = resp =~ "HTTP/1.1 404 Not Found"

      :wrong_state ->
        resp = http_get(port, "#{path}?code=abc&state=wrong-state")
        true = resp =~ "HTTP/1.1 400 Bad Request"

      :missing_code ->
        resp = http_get(port, "#{path}?state=#{token}")
        true = resp =~ "HTTP/1.1 400 Bad Request"

      :post_method ->
        resp =
          http_raw(
            port,
            "POST #{path}?code=abc&state=#{token} HTTP/1.1\r\nHost: localhost\r\n\r\n"
          )

        true = resp =~ "HTTP/1.1 405 Method Not Allowed"

      :aborted ->
        {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
        :gen_tcp.close(s)
    end

    true = OAuthCallback.alive?(ref)
    refute_callback_message(ref)
    :ok
  end

  def non_owner_ops(slot) do
    %{ref: ref} = fetch_slot!(slot)

    Task.async(fn ->
      OAuthCallback.stop(ref)
      OAuthCallback.reply(ref, :ok)
    end)
    |> Task.await(5_000)

    true = OAuthCallback.alive?(ref)
    :ok
  end

  def deliver_slot(slot, reply_kind) do
    %{ref: ref, port: port, state: token, path: path, mon: mon} = pop_slot!(slot)

    target =
      if reply_kind == :error_html do
        "#{path}?error=access_denied&state=#{token}"
      else
        "#{path}?code=code-123&state=#{token}"
      end

    task = Task.async(fn -> http_get(port, target) end)

    receive do
      {:hal_c2_oauth_callback, ^ref, url} ->
        true = url == "http://localhost:#{port}#{target}"
    after
      5_000 -> flunk("expected callback delivery for #{inspect(ref)}")
    end

    # A second matching callback while the first is in flight must be rejected.
    dup = http_get(port, "#{path}?code=dup&state=#{token}")
    true = dup =~ "HTTP/1.1 400 Bad Request"

    case reply_kind do
      :ok ->
        :ok = OAuthCallback.reply(ref, :ok)
        resp = Task.await(task, 5_000)
        true = resp =~ "HTTP/1.1 200 OK" and resp =~ "Signed in"

      :pending ->
        :ok = OAuthCallback.reply(ref, {:pending, "Confirming in HAL-C2."})
        resp = Task.await(task, 5_000)

        true =
          resp =~ "HTTP/1.1 200 OK" and resp =~ "Callback received" and not (resp =~ "Signed in")

      :error_html ->
        :ok = OAuthCallback.reply(ref, {:error, "denied <b>x</b>"})
        resp = Task.await(task, 5_000)
        true = resp =~ "HTTP/1.1 400 Bad Request" and resp =~ "&lt;b&gt;x&lt;/b&gt;"
    end

    await_down(mon)
    refute_callback_message(ref)
    assert_port_free(port)
    :ok
  end

  def stop_slot(slot) do
    %{ref: ref, port: port, mon: mon} = pop_slot!(slot)
    :ok = OAuthCallback.stop(ref)
    await_down(mon)
    refute_callback_message(ref)
    assert_port_free(port)
    :ok
  end

  def kill_listener_slot(slot) do
    %{ref: ref, port: port, coord: coord, mon: mon} = pop_slot!(slot)
    %{listeners: listeners} = :sys.get_state(coord)

    sockets =
      for {listener_pid, _} <- listeners,
          socket <- :sys.get_state(listener_pid).sockets,
          do: Port.monitor(socket)

    for {listener_pid, _} <- listeners, do: Process.exit(listener_pid, :kill)

    receive do
      {:hal_c2_oauth_callback_closed, ^ref, :listeners_closed} -> :ok
    after
      5_000 -> flunk("expected :listeners_closed notification")
    end

    # Closed by the coordinator (`:normal`), not left to the VM (`:killed`), which
    # closes a dead owner's socket at no set time.
    for socket <- sockets do
      receive do
        {:DOWN, ^socket, :port, _, reason} -> :normal = reason
      after
        5_000 -> flunk("the killed listener's socket stayed open")
      end
    end

    await_down(mon)
    assert_port_free(port)
    :ok
  end

  def expire_session(token) do
    {:ok, %{ref: ref, port: port}} =
      OAuthCallback.start(port: 0, path: "/callback", state: token, ttl_ms: 25, nodes: [node()])

    # The 25ms TTL can fire before this lookup on a slow runner, so the
    # coordinator may already be gone; the :expired notice and the free port
    # still prove it ended.
    mon =
      case Registry.lookup(HalC2.OAuthCallback.Registry, ref) do
        [{coord, _}] -> Process.monitor(coord)
        [] -> nil
      end

    receive do
      {:hal_c2_oauth_callback_closed, ^ref, :expired} -> :ok
    after
      5_000 -> flunk("expected :expired notification")
    end

    if mon, do: await_down(mon)
    assert_port_free(port)
    :ok
  end

  def kill_owner_session(token) do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, %{ref: ref, port: port}} =
          OAuthCallback.start(port: 0, path: "/callback", state: token, nodes: [node()])

        [{coord, _}] = Registry.lookup(HalC2.OAuthCallback.Registry, ref)
        send(parent, {:started, ref, port, coord})
        receive do: (:quit -> :ok)
      end)

    {ref, port, coord} =
      receive do
        {:started, ref, port, coord} -> {ref, port, coord}
      after
        5_000 -> flunk("owner did not start session")
      end

    mon = Process.monitor(coord)
    Process.exit(owner, :kill)
    await_down(mon)
    false = OAuthCallback.alive?(ref)
    assert_port_free(port)
    :ok
  end

  # -- Helpers -----------------------------------------------------------------

  defp fetch_slot!(slot), do: Agent.get(bag(), &Map.fetch!(&1, slot))

  defp pop_slot!(slot) do
    Agent.get_and_update(bag(), fn map ->
      {Map.fetch!(map, slot), Map.delete(map, slot)}
    end)
  end

  defp await_down(mon) do
    receive do
      {:DOWN, ^mon, :process, _, _} -> :ok
    after
      5_000 -> flunk("coordinator did not terminate")
    end
  end

  defp refute_callback_message(ref) do
    receive do
      {:hal_c2_oauth_callback, ^ref, _} -> flunk("unexpected callback delivery")
      {:hal_c2_oauth_callback_closed, ^ref, _} -> flunk("unexpected closed event")
    after
      0 -> :ok
    end
  end

  defp assert_port_free(port) do
    {:ok, sock} = :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
    :gen_tcp.close(sock)
  end

  defp http_get(port, target) do
    http_raw(
      port,
      "GET #{target} HTTP/1.1\r\nHost: localhost:#{port}\r\nConnection: close\r\n\r\n"
    )
  end

  defp http_raw(port, request) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(socket, request)
    response = recv_all(socket, <<>>)
    :gen_tcp.close(socket)
    response
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  defp drain_mailbox do
    receive do
      _ -> drain_mailbox()
    after
      0 -> :ok
    end
  end
end

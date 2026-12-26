defmodule HalC2.AuthWaitingTest do
  # #4055: what becomes of the sign-in writes asked for while a save elsewhere holds the
  # database. The save here is another connection's, held as long as a test likes, and
  # nobody waits for the clock: `too_late/0` is when those waiting have waited enough.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias HalC2.Auth
  alias HalC2.Auth.Unavailable
  alias HalC2.Test.Mc

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :port, 0)
    now = System.os_time(:millisecond)
    Application.put_env(:hal_c2, :auth_now, now)

    on_exit(fn ->
      for key <- [:auth_now, :dev_auth_token], do: Application.delete_env(:hal_c2, key)
    end)

    :persistent_term.erase({HalC2.Web, :token})
    store = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({HalC2.Store, path: store})
    start_supervised!(Auth)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    {:ok, _} = Application.ensure_all_started(:inets)
    %{mc: %{port: port, store: store}, store: store, now: now}
  end

  test "writes are made in the order they were asked for once the save is over", %{store: store} do
    {id, access} = pair(store)
    link = link()
    {:ok, _, _} = Auth.subscribe(self())
    save = hold(store)

    pairing = ask({:exchange, link["credential"], %{label: "second"}})
    again = ask({:exchange, link["credential"], %{label: "third"}})
    renewal = ask({:renew, id})
    making = ask({:create_link, %{"label" => "later"}})
    revoke = ask({:revoke_client, id})

    refute_received {:hal_c2_auth_access, _}
    release(save)

    assert {:ok, second, _, _} = answer(pairing)
    assert answer(again) == :error
    assert {:ok, _} = answer(renewal)
    assert {:ok, %{"credential" => code}} = answer(making)
    assert answer(revoke) == true

    assert {:ok, _} = Auth.session(second)
    assert Auth.session(access) == :error
    assert {:ok, _, _, _} = Auth.exchange(code)

    assert ~w(pairingLinkRemoved clientUpserted clientUpserted pairingLinkUpserted clientRemoved) ==
             for(_ <- 1..5, do: next_event())
  end

  test "a pairing refused for a long save is not made later, and its code still works once",
       %{store: store} do
    link = link()
    save = hold(store)
    pairing = ask({:exchange, link["credential"], %{}})
    leaving({:exchange, link["credential"], %{}})
    too_late()
    assert answer(pairing) == {:error, :busy}
    assert Auth.grant_known?(link["credential"])

    release(save)
    assert Auth.clients() == []
    assert {:ok, _, _, _} = Auth.exchange(link["credential"])
    assert Auth.exchange(link["credential"]) == :error
  end

  test "a renewal, a link or a cluster invite refused for a long save is not made later",
       %{store: store, now: now} do
    {id, access} = pair(store)
    {:ok, %{expires_at: expires}} = Auth.session(access)
    Application.put_env(:hal_c2, :auth_now, now + 1_000)
    save = hold(store)

    asked =
      for write <- [{:renew, id}, {:create_link, %{}}, :create_cluster_invite], do: ask(write)

    too_late()
    assert Enum.map(asked, &answer/1) == List.duplicate({:error, :busy}, 3)

    release(save)
    assert {:ok, %{expires_at: ^expires}} = Auth.session(access)
    assert Auth.pairing_links() == []
  end

  test "a session that ran out while its renewal waited was renewed in time",
       %{store: store, now: now} do
    {id, access} = pair(store)
    execute(store, "UPDATE auth_sessions SET expires_at = #{now + 1_000}")
    save = hold(store)
    renewal = ask({:renew, id})
    Application.put_env(:hal_c2, :auth_now, now + 2_000)
    assert Auth.session(access) == :error
    release(save)

    expires = now + :timer.hours(24 * 30)
    assert answer(renewal) == {:ok, expires}
    assert {:ok, %{expires_at: ^expires}} = Auth.session(access)
    assert [_only] = Auth.clients()
  end

  test "a session is refused from the moment its revoke is asked for", %{store: store} do
    {id, access} = pair(store)
    {_, other} = pair(store)
    {:ok, session} = Auth.session(access)
    {:ok, ticket, _} = Auth.issue_ticket(session, :rpc)
    {:ok, media, _} = Auth.issue_ticket(session, :media)
    socket = socket(id)
    save = hold(store)

    revoke = ask({:revoke_client, id})
    assert_receive {^socket, {:hal_c2_session_revoked, ^id}}
    assert Auth.session(access) == :error
    assert Auth.session_scopes(id) == :error
    assert Auth.take_ticket(ticket) == :error
    assert Auth.ticket_scopes(media) == :error
    # A request that read its session just before cannot buy a way in with it either.
    assert Auth.issue_ticket(session) == :error
    assert Auth.renew(session) == :error
    late = socket(id)
    assert_receive {^late, {:hal_c2_session_revoked, ^id}}
    assert Auth.refused?(id)
    assert {:ok, _} = Auth.session(other)

    # Not saved yet, so not answered as done; and saved once it can be, whoever waits.
    too_late()
    assert answer(revoke) == {:error, :revoke_waits}
    release(save)
    refute Auth.refused?(id)
    refute id in Enum.map(Auth.clients(), & &1["sessionId"])
    assert Auth.session(access) == :error
  end

  test "a revoke whose caller left is carried out", %{store: store} do
    {id, access} = pair(store)
    save = hold(store)
    leaving({:revoke_client, id})
    assert Auth.session(access) == :error
    # Asked again, it is one revoke, answered to who asks now.
    revoke = ask({:revoke_client, id})
    release(save)
    assert answer(revoke) == true
    assert Auth.clients() == []
  end

  test "a crash of the service forgets no revoke, and starting during a save lets nobody back",
       %{store: store} do
    {id, access} = pair(store)
    {_, other} = pair(store)
    link = link()
    save = hold(store)
    leaving({:revoke_client, id})
    leaving({:revoke_link, link["id"]})
    pairing = ask({:exchange, link["credential"], %{}})
    crash()

    assert {:error, _} = :gen_server.receive_response(pairing, 1_000)
    assert Auth.session(access) == :error
    refute Auth.grant_known?(link["credential"])
    assert {:ok, _} = Auth.session(other)

    release(save)
    assert [%{"sessionId" => left}] = Auth.clients()
    assert left != id
    assert Auth.pairing_links() == []
    refute Auth.refused?(id)
  end

  test "a crash halfway through refusing a session leaves none of its sockets open",
       %{store: store} do
    {id, _} = pair(store)
    socket = socket(id)
    save = hold(store)
    # As far as it got: the session is refused, and its socket not told.
    :ets.insert(HalC2.Auth.Live, {{:refused, id}, {:revoke_client, id}})
    crash()
    assert_receive {^socket, {:hal_c2_session_revoked, _}}
    release(save)
    assert Auth.clients() == []
  end

  test "a pairing that waits does not outrun a revoke of its link", %{store: store} do
    link = link()
    save = hold(store)
    pairing = ask({:exchange, link["credential"], %{}})
    revoke = ask({:revoke_link, link["id"]})
    assert answer(pairing) == {:error, :busy}
    refute Auth.grant_known?(link["credential"])
    release(save)
    assert answer(revoke) == true
    assert Auth.exchange(link["credential"]) == :error
    assert Auth.clients() == []
  end

  test "a cluster invite revoked during a save admits no machine meanwhile", %{store: store} do
    {:ok, %{"id" => id}} = Auth.create_cluster_invite()
    assert Auth.cluster_invite?(id)
    save = hold(store)
    revoke = ask({:revoke_link, id})
    refute Auth.cluster_invite?(id)
    release(save)
    assert answer(revoke) == true
  end

  test "revoking everyone else during a save refuses them at once and keeps the one who asked",
       %{store: store} do
    {mine, access} = pair(store)
    {_, second} = pair(store)
    {_, third} = pair(store)
    link = link()
    save = hold(store)
    pairing = ask({:exchange, link["credential"], %{}})
    revoke = ask({:revoke_others, mine})

    # Whoever was being let in is not in after it, and may try again.
    assert answer(pairing) == {:error, :busy}
    assert [{:ok, _}, :error, :error] = Enum.map([access, second, third], &Auth.session/1)
    release(save)
    assert answer(revoke) == 2
    assert [%{"sessionId" => ^mine}] = Auth.clients()
    assert {:ok, _, _, _} = Auth.exchange(link["credential"])
  end

  test "a revoke that fails for another reason refuses all the same, and is tried again",
       %{store: store} do
    {id, access} = pair(store)

    execute(store, """
    CREATE TRIGGER no_revokes BEFORE DELETE ON auth_sessions
    BEGIN SELECT RAISE(ABORT, 'the disk is full'); END
    """)

    log =
      capture_log(fn ->
        revoke = ask({:revoke_client, id})
        work_off()
        too_late()
        assert answer(revoke) == {:error, :revoke_waits}
      end)

    # Said once, however often it is tried.
    assert [_, _] = String.split(log, "the disk is full")
    assert Auth.session(access) == :error

    capture_log(fn ->
      crash()
      assert Auth.session(access) == :error
    end)

    execute(store, "DROP TRIGGER no_revokes")
    work_off()
    assert Auth.clients() == []
    refute Auth.refused?(id)
  end

  test "when a client connected during a save is noted after a crash of the service",
       %{store: store} do
    {id, _} = pair(store)
    save = hold(store)
    socket(id)
    crash()
    assert [%{"connected" => true} = client] = Auth.clients()
    refute client["lastConnectedAt"]
    release(save)
    assert [%{"lastConnectedAt" => "" <> _}] = Auth.clients()
  end

  test "the service starts during a save, and pairs once it is over", %{store: store} do
    {_, access} = pair(store)
    link = link()
    :ok = stop_supervised(Auth)
    save = hold(store)
    start_supervised!(Auth)

    assert {:ok, _} = Auth.session(access)
    assert [_] = Auth.clients()
    pairing = ask({:exchange, link["credential"], %{}})
    release(save)
    assert {:ok, _, _, _} = answer(pairing)
  end

  test "a development credential no longer set is refused though a save is on", %{store: store} do
    :ok = stop_supervised(Auth)
    Application.put_env(:hal_c2, :dev_auth_token, "dev-credential")
    start_supervised!(Auth)
    assert {:ok, _} = Auth.session("dev-credential")

    :ok = stop_supervised(Auth)
    Application.delete_env(:hal_c2, :dev_auth_token)
    save = hold(store)
    start_supervised!(Auth)
    assert Auth.session("dev-credential") == :error
    release(save)
    assert Auth.clients() == []
  end

  test "a store of an older format lets nobody in until it can be brought up to date",
       %{store: store, mc: mc} do
    {id, access} = pair(store)
    {:ok, session} = Auth.session(access)
    link = link()
    :ok = stop_supervised(Auth)
    execute(store, "ALTER TABLE auth_sessions DROP COLUMN proof_jkt")
    save = hold(store)
    start_supervised!(Auth)

    assert_raise Unavailable, fn -> Auth.session(access) end
    assert_raise Unavailable, fn -> Auth.session_scopes(id) end
    assert_raise Unavailable, fn -> Auth.issue_ticket(session) end
    assert_raise Unavailable, fn -> Auth.grant_known?(link["credential"]) end
    assert_raise Unavailable, fn -> Auth.clients() end
    assert_raise Unavailable, fn -> Auth.subscribe(self()) end

    # Nothing says the credential is bad, or a client would drop it.
    for {method, path} <- [
          get: "/api/auth/session",
          get: "/api/auth/clients",
          post: "/api/auth/websocket-ticket",
          post: "/api/auth/session/renew"
        ] do
      assert {503, _, %{"message" => "HAL-C2 is busy" <> _}} =
               Mc.request(mc, method, path, bearer: access)
    end

    socket = socket(id)
    release(save)
    assert {:ok, %{id: ^id}} = Auth.session(access)
    assert {200, _, _} = Mc.request(mc, :get, "/api/auth/session", bearer: access)
    # A socket opened meanwhile was neither let stay nor turned away: it is asked again.
    {:ok, _, %{"clientSessions" => [client]}} = Auth.subscribe(self())

    if not client["connected"],
      do: assert_receive({:hal_c2_auth_access, %{"payload" => %{"connected" => true}}}, 5_000)

    refute_received {^socket, _}
  end

  test "an MC upgraded while it ran keeps what the release before had not noted",
       %{store: store, now: now} do
    {id, access} = pair(store)
    # As it left its state, with the message it had timed.
    :sys.replace_state(Auth, fn state ->
      state
      |> Map.drop([:waiting, :retrying])
      |> Map.put(:unsaved, [{id, now, %{surface: "tui"}}])
    end)

    send(Auth, :save_connections)
    assert [%{"client" => %{"surface" => "tui"}, "lastConnectedAt" => "" <> _}] = Auth.clients()
    refute Map.has_key?(:sys.get_state(Auth), :unsaved)

    :sys.replace_state(Auth, &Map.drop(&1, [:waiting, :retrying]))
    save = hold(store)
    revoke = ask({:revoke_client, id})
    assert Auth.session(access) == :error
    release(save)
    assert answer(revoke) == true
  end

  # Here those who ask do wait as long as they would.
  test "a client is told what became of what it asked for during a long save",
       %{store: store, mc: mc} do
    Application.put_env(:hal_c2, :port, mc.port)
    {id, _} = pair(store)
    {typed, _} = pair(store)
    {_, renewing} = pair(store)
    admin = Auth.create_pairing_token(store, admin: true)
    {:ok, access, _, _} = Auth.exchange(admin)
    {:ok, %{id: asker}} = Auth.session(access)
    link = link()
    post = &Mc.request(mc, :post, &1, Keyword.put(&2, :bearer, access))
    save = hold(store)

    [paired, renewed, made, revoked, rpc_made, rpc_revoked, task] =
      [
        fn -> Mc.exchange(mc, link["credential"]) end,
        fn -> Mc.request(mc, :post, "/api/auth/session/renew", bearer: renewing) end,
        fn -> post.("/api/auth/pairing-token", json: %{}) end,
        fn -> post.("/api/auth/clients/revoke", json: %{"sessionId" => id}) end,
        fn -> HalC2.Rpc.handle("hal-c2.createPairingLink", %{}, Auth.standard_scopes()) end,
        fn -> HalC2.Rpc.handle("hal-c2.revokeClient", %{"sessionId" => id}, asker) end,
        fn -> Mc.run_task(Mix.Tasks.HalC2.Auth, ["session", "revoke", typed]) end
      ]
      |> Enum.map(&Task.async/1)
      |> Task.await_many(30_000)

    unchanged = Auth.describe(:busy)
    blocked = Auth.describe(:revoke_waits)

    assert {503, %{"error" => "temporarily_unavailable", "error_description" => ^unchanged}} =
             paired

    assert {503, _, %{"message" => ^unchanged}} = renewed
    assert {503, _, %{"message" => ^unchanged}} = made
    assert {503, _, %{"message" => ^blocked}} = revoked
    assert rpc_made == {:error, unchanged}
    assert rpc_revoked == {:error, blocked}
    assert task == {:error, blocked}
    assert HalC2.Cluster.describe("busy") == unchanged

    release(save)
    assert Enum.count(Auth.clients()) == 2
    assert {200, _} = Mc.exchange(mc, link["credential"])
  end

  # --- helpers -----------------------------------------------------------------

  defp hold(store) do
    {:ok, save} = Sqlite3.open(store)
    :ok = Sqlite3.execute(save, "BEGIN IMMEDIATE")
    save
  end

  defp release(save) do
    :ok = Sqlite3.execute(save, "ROLLBACK")
    :ok = Sqlite3.close(save)
    work_off()
  end

  # Auth's own next try at what waits, now.
  defp work_off do
    send(Auth, :work_off)
    _ = :sys.get_state(Auth)
    :ok
  end

  # Asks without waiting for the answer, so requests reach Auth in the order of a test. It
  # has the request once this returns.
  defp ask(request) do
    asked = :gen_server.send_request(Auth, request)
    _ = :sys.get_state(Auth)
    asked
  end

  defp answer(asked) do
    {:reply, answer} = :gen_server.receive_response(asked, 5_000)
    answer
  end

  # A caller that is gone once it has asked.
  defp leaving(request) do
    {pid, ref} = spawn_monitor(fn -> :gen_server.send_request(Auth, request) end)
    assert_receive {:DOWN, ^ref, _, ^pid, _}
    _ = :sys.get_state(Auth)
    :ok
  end

  defp too_late do
    now = System.monotonic_time(:millisecond)

    :sys.replace_state(Auth, fn state ->
      Map.update!(state, :waiting, &for(entry <- &1, do: %{entry | until: now}))
    end)

    work_off()
  end

  # The service alone goes and comes back; its heir keeps its tables.
  defp crash do
    :ok = Supervisor.terminate_child(Auth.Supervisor, Auth)
    {:ok, _} = Supervisor.restart_child(Auth.Supervisor, Auth)
  end

  defp pair(store) do
    {:ok, access, _, _} = Auth.exchange(Auth.create_pairing_token(store))
    {:ok, %{id: id}} = Auth.session(access)
    {id, access}
  end

  defp link do
    {:ok, link} = Auth.create_pairing_link(%{})
    link
  end

  # A process connected as a socket of `id`, which passes on what it is told.
  defp socket(id) do
    test = self()

    socket =
      spawn_link(fn ->
        Auth.connected(id)
        send(test, {:open, self()})
        pass_on(test)
      end)

    assert_receive {:open, ^socket}
    _ = :sys.get_state(Auth)
    socket
  end

  defp pass_on(test) do
    receive do: (message -> send(test, {self(), message}))
    pass_on(test)
  end

  defp next_event do
    assert_receive {:hal_c2_auth_access, %{"type" => type}}
    type
  end

  defp execute(store, sql) do
    {:ok, db} = Sqlite3.open(store)
    :ok = Sqlite3.execute(db, sql)
    :ok = Sqlite3.close(db)
  end
end

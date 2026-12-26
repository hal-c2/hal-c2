defmodule HalC2.SlowSaveTest do
  # Upstream #35728: a save that takes long holds the store's process and the database's
  # write lock. It may delay the clients that wait for it, and no one else.
  use ExUnit.Case, async: false

  alias HalC2.Test.{Mc, SlowSave, WsClient}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    mc = Mc.start(dir)
    access = Mc.pair()
    {:ok, mc: mc, access: access}
  end

  test "a connected client's check is answered while a save holds the store", %{
    mc: mc,
    access: access
  } do
    client = Mc.connect_as(mc, access)
    store = SlowSave.hold()
    assert %{"t" => "pong"} = pong(client)
    SlowSave.release(store)
  end

  test "clients that connect during a save are answered, and noted once it is done", %{
    mc: mc,
    access: access
  } do
    down = Process.monitor(HalC2.Auth)

    {:ok, _, %{"clientSessions" => [%{"sessionId" => id} = before]}} =
      HalC2.Auth.subscribe(self())

    refute before["lastConnectedAt"]
    store = SlowSave.hold()

    client = connect(mc, access, "mobile")

    assert %{"t" => "pong"} =
             client
             |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => %{"type" => "shell"}})
             |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => %{"type" => "config"}})
             |> pong()

    # Auth, which every device signs in through, still answers: a second client too.
    connect(mc, access, "desktop")
    assert [%{"connected" => true, "lastConnectedAt" => nil}] = clients()
    SlowSave.release(store)

    assert_receive {:hal_c2_auth_access,
                    %{
                      "type" => "clientUpserted",
                      "payload" => %{"sessionId" => ^id, "lastConnectedAt" => "" <> _} = noted
                    }},
                   5_000

    # The newest report wins, as it would have without the save.
    assert %{"connected" => true, "client" => %{"surface" => "desktop"}} = noted
    refute_received {:DOWN, ^down, :process, _, _}
  end

  # #4055: the save is held past the five seconds a write used to wait for the database.
  @tag timeout: 120_000
  test "pairing and revoking during a long save leave the sign-in service running", %{
    access: access
  } do
    down = Process.monitor(HalC2.Auth)
    {:ok, %{id: revoked}} = HalC2.Auth.session(access)
    asking = Mc.pair()
    {:ok, %{"credential" => code}} = HalC2.Auth.create_pairing_link(%{})
    store = SlowSave.hold()

    pairing = Task.async(fn -> answer(fn -> HalC2.Auth.exchange(code) end) end)
    revoking = Task.async(fn -> answer(fn -> HalC2.Auth.revoke_client(revoked) end) end)

    # A third client's question is answered at once, all the while.
    for _ <- 1..12 do
      {took, known} = :timer.tc(fn -> answer(fn -> HalC2.Auth.grant_known?(code) end) end)
      assert is_boolean(known)
      assert took < 2_000_000
      assert {:ok, _} = HalC2.Auth.session(asking)
      Process.sleep(500)
    end

    assert {:error, :busy} = Task.await(pairing)
    assert {:error, :revoke_waits} = Task.await(revoking)
    assert :error = HalC2.Auth.session(access)
    SlowSave.release(store)

    refute_received {:DOWN, ^down, :process, _, _}
  end

  defp answer(fun) do
    fun.()
  catch
    :exit, reason -> {:exit, reason}
  end

  defp clients,
    do: for(client <- HalC2.Auth.clients(), do: Map.put_new(client, "lastConnectedAt", nil))

  defp connect(mc, access, surface) do
    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)
    Mc.connect(mc, "wsTicket=#{ticket}&clientSurface=#{surface}")
  end

  defp pong(client) do
    {pong, _, _} =
      client
      |> WsClient.send_json(%{"t" => "ping"})
      |> WsClient.recv_until(&(&1["t"] == "pong"), 5_000)

    pong
  end
end

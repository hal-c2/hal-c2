defmodule HalC2.ClusterServerTest do
  # `HalC2.Cluster` against a transport that stands in for Erlang distribution.
  use ExUnit.Case, async: false

  alias HalC2.Cluster

  @moduletag :tmp_dir

  defmodule Transport do
    @moduledoc false
    # Members "connected" are a list in the app env; sends go to the test process.
    def start(_dir, _id), do: :ok
    def connected, do: Application.get_env(:hal_c2, :fake_connected, [])
    def allow(ids), do: Kernel.send(Application.get_env(:hal_c2, :fake_owner), {:allowed, ids})
    def disconnect(mc), do: Application.put_env(:hal_c2, :fake_connected, connected() -- [mc])

    def send(mc, message),
      do: Kernel.send(Application.get_env(:hal_c2, :fake_owner), {:sent, mc, message})

    def version_changed(_dir), do: :ok
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :cluster_transport, Transport)
    Application.put_env(:hal_c2, :cluster_listen, "127.0.0.1")
    Application.put_env(:hal_c2, :fake_owner, self())

    on_exit(fn ->
      for key <- [:cluster_transport, :cluster_listen, :fake_owner, :fake_connected],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(Cluster)
    :ok
  end

  test "a machine that connects but is no member is cut off and not told the members" do
    stranger = Cluster.mc_name("stranger")
    Application.put_env(:hal_c2, :fake_connected, [stranger])
    send(Cluster, {:nodeup, stranger})
    _ = :sys.get_state(Cluster)

    assert Transport.connected() == []
    refute_received {:sent, ^stranger, _}

    # A member that connects is told them.
    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, _} = Cluster.admit(entry)
    member = Cluster.mc_name("m1")
    Application.put_env(:hal_c2, :fake_connected, [member])
    send(Cluster, {:nodeup, member})
    _ = :sys.get_state(Cluster)

    assert_received {:sent, ^member, {:merge, %{"m1" => %{"fingerprint" => ^fp}}}}
  end

  test "connected members are sent the table now and then, so one that missed a change learns it" do
    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, _} = Cluster.admit(entry)
    member = Cluster.mc_name("m1")
    stranger = Cluster.mc_name("stranger")
    # Connected before this process started, so no nodeup comes for them.
    Application.put_env(:hal_c2, :fake_connected, [member, stranger])
    send(Cluster, :gossip)
    _ = :sys.get_state(Cluster)

    assert_received {:sent, ^member, {:merge, %{"m1" => %{"fingerprint" => ^fp}}}}
    refute_received {:sent, ^stranger, _}
  end

  test "shared settings go to members and are taken up from members, until one is removed" do
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :settings_check_ms) end)
    start_supervised!(HalC2.Settings)
    own = HalC2.Environment.id()

    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, _} = Cluster.admit(entry)
    member = Cluster.mc_name("m1")
    stranger = Cluster.mc_name("stranger")
    Application.put_env(:hal_c2, :fake_connected, [member, stranger])

    # A change here goes out at once, then with the rest of the gossip and on connect.
    {:ok, version} =
      HalC2.Settings.put(%{"defaultRuntimeMode" => "full-access"}, elem(HalC2.Settings.get(), 1))

    _ = :sys.get_state(Cluster)
    assert_received {:sent, ^member, {:settings, ^own, %{"defaultRuntimeMode" => %{"at" => at}}}}

    send(Cluster, :gossip)
    send(Cluster, {:nodeup, member})
    _ = :sys.get_state(Cluster)
    assert_received {:sent, ^member, {:settings, ^own, _}}
    assert_received {:sent, ^member, {:settings, ^own, _}}
    refute_received {:sent, ^stranger, {:settings, _, _}}

    newer = %{"defaultRuntimeMode" => %{"at" => at + 1, "by" => "m1", "value" => "auto"}}
    GenServer.cast(Cluster, {:settings, "stranger", newer})
    _ = :sys.get_state(Cluster)
    _ = :sys.get_state(HalC2.Settings)
    assert HalC2.Settings.get() == {%{"defaultRuntimeMode" => "full-access"}, version}

    GenServer.cast(Cluster, {:settings, "m1", newer})
    _ = :sys.get_state(Cluster)
    _ = :sys.get_state(HalC2.Settings)
    assert HalC2.Settings.settings() == %{"defaultRuntimeMode" => "auto"}

    # Removing it cuts it off, as it did the stranger.
    :ok = Cluster.remove("m1")
    assert Transport.connected() == []
    flush_sent()

    newest = %{"defaultRuntimeMode" => %{"at" => at + 2, "by" => "m1", "value" => "full-access"}}
    GenServer.cast(Cluster, {:settings, "m1", newest})

    {:ok, _} =
      HalC2.Settings.put(
        %{"defaultRuntimeMode" => "approval-required"},
        elem(HalC2.Settings.get(), 1)
      )

    send(Cluster, :gossip)
    _ = :sys.get_state(Cluster)
    _ = :sys.get_state(HalC2.Settings)

    assert HalC2.Settings.settings() == %{"defaultRuntimeMode" => "approval-required"}
    refute_received {:sent, _, {:settings, _, _}}
  end

  test "gossip cast before a removal and merged after it does not bring the member back" do
    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, %{"members" => members}} = Cluster.admit(entry)
    member = Cluster.mc_name("m1")
    Application.put_env(:hal_c2, :fake_connected, [member])
    flush_sent()

    # The member's table as it cast it before anyone removed it, stamped by a clock an
    # hour ahead: still admitted, carrying no removal. Its delivery is slower than the
    # removal asked for here (a remote cast and a local call keep no order between
    # them), so the mailbox holds the removal first and the cast behind it: the removal
    # is stamped before the cast's admission, and the cast is merged after it.
    ahead = System.os_time(:millisecond) + 3_600_000

    late =
      Map.update!(members, "m1", fn entry ->
        %{entry | "admittedAt" => ahead, "updatedAt" => ahead}
      end)

    :ok = :sys.suspend(Cluster)
    removal = :gen_server.send_request(Cluster, {:remove, "m1"})
    GenServer.cast(Cluster, {:merge, late})
    :ok = :sys.resume(Cluster)
    assert {:reply, :ok} = :gen_server.receive_response(removal, 5_000)
    _ = :sys.get_state(Cluster)

    assert Cluster.removed?("m1")
    assert Cluster.peers() == []
    assert Cluster.status()["members"] == []
    assert Transport.connected() == []
    refute :ets.member(Cluster, {:pin, fp, "m1"})
    flush_sent()

    # A fresh admission still brings it back: it carries the removal it answers.
    assert {:ok, %{"members" => readmitted}} = Cluster.admit(entry)
    assert [%{"id" => "m1"}] = Cluster.status()["members"]
    assert :ets.member(Cluster, {:pin, fp, "m1"})
    Application.put_env(:hal_c2, :fake_connected, [member])
    flush_sent()

    # Removed again, and a table the member cast before that removal arrives after it,
    # from a clock two hours ahead: its admission is stamped after the removal and
    # carries only the earlier removal, the one its readmission answered. That is not
    # a rejoin either.
    :ok = Cluster.remove("m1")
    assert Transport.connected() == []
    flush_sent()
    future = System.os_time(:millisecond) + 7_200_000

    behind =
      Map.update!(readmitted, "m1", fn entry ->
        %{entry | "admittedAt" => future, "updatedAt" => future}
      end)

    GenServer.cast(Cluster, {:merge, behind})
    _ = :sys.get_state(Cluster)

    assert Cluster.removed?("m1")
    assert Cluster.peers() == []
    assert Cluster.status()["members"] == []
    assert Transport.connected() == []
    refute :ets.member(Cluster, {:pin, fp, "m1"})
    refute_received {:sent, ^member, _}

    # And admitting it once more, after that removal, still works.
    assert {:ok, _} = Cluster.admit(entry)
    assert [%{"id" => "m1"}] = Cluster.status()["members"]
    assert :ets.member(Cluster, {:pin, fp, "m1"})
  end

  # `ssl` hands the certificate a machine presents to `verify_peer/3`; a key pinned for
  # one member must not get anyone in as another.
  test "a member's certificate is accepted for that member and no other" do
    a = certificate("m1")
    admit("m1", Cluster.fingerprint(a))
    admit("m2", Cluster.fingerprint(certificate("m2")))
    # Each may connect under its own name.
    assert {:allowed, ids} = Enum.at(flush_allowed(), -1)
    assert Enum.sort(ids) -- [HalC2.Environment.id()] == ["m1", "m2"]

    # Its own certificate passes, whichever end of the connection presents it.
    assert {:valid, :s} = Cluster.verify_peer(a, :valid_peer, :s)
    assert {:valid, :s} = Cluster.verify_peer(a, {:bad_cert, :selfsigned_peer}, :s)

    # Dialling m2 and answered with m1's certificate: `ssl` reports the name mismatch.
    assert ExUnit.CaptureLog.capture_log(fn ->
             assert {:fail, _} = Cluster.verify_peer(a, {:bad_cert, :hostname_check_failed}, :s)
           end) =~ ~s(pinned for ["m1"])

    # m3 is pinned to the key issued to m1, which has left: it gets no one in.
    :ok = Cluster.remove("m1")
    admit("m3", Cluster.fingerprint(a))

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert {:fail, :not_its_member} = Cluster.verify_peer(a, :valid_peer, :s)
           end) =~ ~s(pinned for ["m3"])
  end

  defp flush_allowed do
    receive do
      {:allowed, _} = allowed -> [allowed | flush_allowed()]
    after
      0 -> []
    end
  end

  defp certificate(id) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    host = Cluster.host(id)
    san = X509.Certificate.Extension.subject_alt_name([host])
    X509.Certificate.self_signed(key, "/CN=#{host}", extensions: [subject_alt_name: san])
  end

  defp admit(id, fp),
    do:
      {:ok, _} =
        Cluster.admit(%{"id" => id, "fingerprint" => fp, "version" => HalC2.Upgrade.version()})

  test "switching on a machine that is unknown or removed answers that it is no member" do
    assert {:error, :not_a_member} = Cluster.switch("stranger", true)
    assert {:error, :not_a_member} = Cluster.switch("stranger", false)

    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, _} = Cluster.admit(entry)
    assert {:error, :not_switched_off} = Cluster.switch("m1", true)
    :ok = Cluster.switch("m1", false)
    :ok = Cluster.switch("m1", true)

    :ok = Cluster.remove("m1")
    assert {:error, :not_a_member} = Cluster.switch("m1", true)
    assert {:error, :not_a_member} = Cluster.switch("m1", false)
  end

  test "a member removed for good, not one switched off, calls off the moves to it" do
    # This test stands in for HalC2.ThreadMove, to hear what it is told.
    Process.register(self(), HalC2.ThreadMove)
    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    {:ok, _} = Cluster.admit(entry)
    refute Cluster.removed?("m1")

    :ok = Cluster.switch("m1", false)
    refute Cluster.removed?("m1")
    refute_received {:"$gen_cast", {:removed, _}}

    :ok = Cluster.remove("m1")
    assert Cluster.removed?("m1")
    assert_received {:"$gen_cast", {:removed, "m1"}}
    refute Cluster.removed?("stranger")
  end

  defp flush_sent do
    receive do
      {:sent, _, _} -> flush_sent()
    after
      0 -> :ok
    end
  end

  test "a cluster process that restarts still reports the port distribution listens on" do
    on_exit(fn -> :persistent_term.erase({HalC2.Cluster.Epmd, :listen_port}) end)
    # What distribution does as it starts, once per VM: the cluster process does not.
    {:ok, _} = HalC2.Cluster.Epmd.register_node(:hal_c2, 4999)
    stop_supervised!(Cluster)
    start_supervised!(Cluster)

    assert Cluster.status()["addresses"] == ["127.0.0.1:4999"]
    fp = String.duplicate("a", 64)
    entry = %{"id" => "m1", "fingerprint" => fp, "version" => HalC2.Upgrade.version()}
    assert {:ok, %{"port" => 4999}} = Cluster.admit(entry)
  end

  test "a cluster process updated in place from before keeps its port and starts gossip once" do
    on_exit(fn -> :persistent_term.erase({HalC2.Cluster.Epmd, :listen_port}) end)

    # What the version before kept: the port in the table and no gossip.
    :ets.insert(HalC2.Cluster, {:listen_port, 4998})

    :sys.replace_state(Cluster, fn state ->
      Process.cancel_timer(state.gossip)
      Map.delete(state, :gossip)
    end)

    update_in_place()
    assert HalC2.Cluster.Epmd.listen_port() == 4998
    %{gossip: timer} = :sys.get_state(Cluster)
    assert is_integer(Process.read_timer(timer))

    update_in_place()
    assert %{gossip: ^timer} = :sys.get_state(Cluster)
  end

  # What a release upgrade (`{update, M, {advanced, []}}`) does for a process whose module changed.
  defp update_in_place do
    :ok = :sys.suspend(Cluster)
    :ok = :sys.change_code(Cluster, Cluster, nil, :hot)
    :ok = :sys.resume(Cluster)
  end
end

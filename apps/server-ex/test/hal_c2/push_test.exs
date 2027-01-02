defmodule HalC2.PushTest do
  # Push end to end on a real MC (store, auth, shell, streams): the core decides
  # the alerts, the web-push plugin — the real package in `plugins/web-push`,
  # installed and enabled as a user would — delivers them to a phone's endpoint
  # on loopback. What is the core's alone (registrations and their rules) and
  # what is the plugin's (delivery, retries, quiet hours) are both exercised
  # here, on the only path a phone's alert takes.
  use ExUnit.Case, async: false

  @package Path.expand("../../../../plugins/web-push", __DIR__)

  alias HalC2.Push
  alias HalC2.Test.{Mc, PushPhone}
  alias HalC2.Test.Mc.World

  setup do
    dir = Path.join(System.tmp_dir!(), "hal-c2-push-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    mc = Mc.start(dir)
    # The clock and the requests it saw outlast `Mc.restart/1`, as real time does.
    start_supervised!(PushPhone)
    # The plugin's outside, stood in for: this clock, deliveries to the phone's
    # loopback endpoint, and retries that say how long they would wait.
    test = self()
    previous = Application.get_env(:hal_c2, :web_push)
    on_exit(fn -> Application.put_env(:hal_c2, :web_push, previous || []) end)

    Application.put_env(:hal_c2, :web_push,
      clock: &PushPhone.clock/0,
      post: &PushPhone.post/3,
      sleep: &send(test, {:slept, &1})
    )

    Mc.ensure(PushPhone.service())

    {:ok, access, _, _} =
      HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(mc.store), %{"label" => "Phone"})

    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)
    [%{"sessionId" => session}] = Enum.filter(HalC2.Auth.clients(), & &1["sessionId"])

    context =
      %{mc: mc, clients: %{}, projects: %{}, threads: %{}}
      |> World.put_client("phone", Mc.connect(mc, "wsTicket=#{ticket}"))
      |> World.create_project("shop")
      |> World.create_thread("Fix checkout", "shop")

    {:ok,
     context: enable_web_push(context), phone: PushPhone.start("/ntfy/up1"), session: session}
  end

  # Installs the web-push package in the MC's plugins directory and enables it
  # with the permission it asks for, as Settings → Plugins would.
  defp enable_web_push(context) do
    dir = Path.join([context.mc.home, "plugins", "web-push"])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Plugins)
    :sys.get_state(HalC2.Plugins)
    HalC2.Plugins.rescan()

    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => "web-push",
        "acceptPermissions" => ["push:deliver"]
      })

    context
  end

  # After a restart, the plugins' first scan has the web-push plugin running
  # again; this waits for that scan, as the plugin steps' fixtures do.
  defp plugins_ready, do: :sys.get_state(HalC2.Plugins)

  # A finished turn is alerted once its thread has stayed done.
  defp drain, do: PushPhone.stay_done()

  defp register(context, phone, fields \\ %{}) do
    {result, context} =
      World.call(context, "hal-c2.registerPush", PushPhone.registration(phone, fields), "phone")

    assert result == {:ok, %{}}
    context
  end

  # Each run completes at least a millisecond after the last, as a thread's runs do:
  # alerts tell a thread's completions apart by the millisecond.
  defp finish(context, title \\ "Fix checkout") do
    at = max(System.os_time(:millisecond), Process.get(:last_finish, 0) + 1)
    Process.put(:last_finish, at)
    iso = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    context = World.add_run(context, title, "completed", iso)
    :ok = drain()
    context
  end

  test "an alert is POSTed encrypted to the endpoint, with TTL and urgency", %{
    context: context,
    phone: phone
  } do
    context |> register(phone) |> finish()

    assert [%{path: "/ntfy/up1", headers: headers, status: 201}] = PushPhone.requests(phone)
    assert {"content-encoding", "aes128gcm"} in headers
    assert {"ttl", "600"} in headers
    assert {"urgency", "high"} in headers

    assert [%{"v" => 1, "alert" => alert} = message] = PushPhone.messages(phone)
    refute Map.has_key?(message, "activity")

    assert %{"kind" => "completed", "title" => "Fix checkout", "body" => "Agent finished"} =
             alert

    assert alert["link"] == "hal-c2://thread/#{context.mc.environment}/#{alert["threadId"]}"
    assert Enum.all?(PushPhone.posted_urls(), &(&1 == phone.endpoint))
  end

  test "a registration that cannot be pushed to is refused", %{context: context, phone: phone} do
    for fields <- [
          %{"endpoint" => "ftp://example.com/up"},
          %{"endpoint" => "http://example.com/up"},
          %{"endpoint" => "https://localhost/up"},
          %{"endpoint" => "https://127.0.0.1/up"},
          %{"endpoint" => "https://10.0.0.1/up"},
          %{"endpoint" => "https://169.254.169.254/latest/meta-data"},
          %{"endpoint" => "https://[::1]/up"},
          %{"endpoint" => "https://metadata.google.internal/up"},
          %{"keys" => %{"p256dh" => "AAAA", "auth" => "AAAA"}},
          %{"quietHours" => %{"start" => 2000, "end" => 0}}
        ] do
      payload = PushPhone.registration(phone, fields)

      assert {{:error, _message, %{"_tag" => "InvalidPushRegistration"}}, _} =
               World.call(context, "hal-c2.registerPush", payload, "phone")
    end

    assert Push.registrations() == %{}
  end

  test "the MC's own token has no client to push to", %{context: context, phone: phone} do
    assert {{:error, _, _}, _} =
             World.call(context, "hal-c2.registerPush", PushPhone.registration(phone))
  end

  test "an endpoint that answers 410 is dropped", %{context: context, phone: phone} do
    context = register(context, phone)
    PushPhone.answer(phone, [410])
    context = finish(context)
    assert Push.registrations() == %{}
    assert HalC2.Store.metas(HalC2.Store.path(), "push:") == %{}

    finish(context)
    assert length(PushPhone.requests(phone)) == 1
  end

  test "a busy endpoint is retried with backoff, the same alert each time", %{
    context: context,
    phone: phone
  } do
    context = register(context, phone)
    PushPhone.answer(phone, [503, 429])
    finish(context)

    assert [503, 429, 201] = Enum.map(PushPhone.requests(phone), & &1.status)
    assert_received {:slept, 1_000}
    assert_received {:slept, 2_000}

    ids =
      for %{body: body} <- PushPhone.requests(phone) do
        {:ok, json} = PushPhone.decrypt(phone, body)
        JSON.decode!(json)["alert"]["id"]
      end

    assert [id, id, id] = ids
  end

  test "an endpoint that never takes it is given up after six tries", %{
    context: context,
    phone: phone
  } do
    context = register(context, phone)
    PushPhone.answer(phone, List.duplicate(500, 6))
    finish(context)
    assert length(PushPhone.requests(phone)) == 6
    assert map_size(Push.registrations()) == 1
  end

  test "revoking the client drops its registration", %{
    context: context,
    phone: phone,
    session: session
  } do
    context = register(context, phone)
    assert HalC2.Auth.revoke_client(session)
    assert Push.registrations() == %{}
    finish(context)
    assert PushPhone.requests(phone) == []
  end

  test "a client whose revoke waits for a long save gets no more alerts", %{
    context: context,
    phone: phone,
    session: session
  } do
    context = register(context, phone)
    {:ok, save} = Exqlite.Sqlite3.open(HalC2.Store.path())
    :ok = Exqlite.Sqlite3.execute(save, "BEGIN IMMEDIATE")
    revoke = :gen_server.send_request(HalC2.Auth, {:revoke_client, session})
    _ = :sys.get_state(HalC2.Auth)
    assert Push.registrations() == %{}

    :ok = Exqlite.Sqlite3.execute(save, "ROLLBACK")
    :ok = Exqlite.Sqlite3.close(save)
    assert {:reply, true} = :gen_server.receive_response(revoke, 5_000)
    finish(context)
    assert PushPhone.requests(phone) == []
  end

  # Upstream pingdotgg/t3code#24769.
  describe "a finished turn" do
    setup %{context: context, phone: phone} do
      # Only what the test lets pass passes.
      PushPhone.set_clock(PushPhone.clock())
      context = register(context, phone)
      :ok = PushPhone.drain()
      context = World.add_run(context, "Fix checkout", "completed")
      :ok = PushPhone.drain()
      PushPhone.pass(4_999)
      :ok = PushPhone.drain()
      assert PushPhone.alerts(phone) == []
      {:ok, context: context}
    end

    test "is alerted once its thread has stayed done for five seconds", %{phone: phone} do
      PushPhone.pass(1)
      :ok = PushPhone.drain()
      assert [%{"kind" => "completed", "title" => "Fix checkout"}] = PushPhone.alerts(phone)
      :ok = PushPhone.stay_done()
      assert [_] = PushPhone.alerts(phone)
    end

    test "that goes on is alerted when the work is really done", %{context: context, phone: phone} do
      context = World.add_run(context, "Fix checkout", "running")
      :ok = PushPhone.stay_done()
      assert PushPhone.alerts(phone) == []

      run = World.row(context, "Fix checkout")["latestRunId"]
      done = %{"status" => "completed", "completedAt" => World.iso_from_now(10_000)}
      World.put_entity(context, "Fix checkout", "run", run, %{"s" => done})
      :ok = PushPhone.stay_done()
      assert [%{"kind" => "completed"}] = PushPhone.alerts(phone)
    end

    test "is still alerted by an MC that restarts meanwhile", %{context: context, phone: phone} do
      Mc.restart(context.mc)
      plugins_ready()
      :ok = PushPhone.drain()
      assert PushPhone.alerts(phone) == []

      PushPhone.pass(1)
      :ok = PushPhone.drain()
      assert [%{"title" => "Fix checkout"}] = PushPhone.alerts(phone)
      assert HalC2.Store.metas(HalC2.Store.path(), "push-finished") == %{}

      Mc.restart(context.mc)
      plugins_ready()
      :ok = PushPhone.stay_done()
      assert [_] = PushPhone.alerts(phone)
    end

    test "is not alerted once its thread is archived or deleted", %{
      context: context,
      phone: phone
    } do
      id = World.thread_id(context, "Fix checkout")
      archive = %{"type" => "thread.archive", "threadId" => id}
      assert %{reply: {:ok, _}} = World.command(context, archive)
      :ok = PushPhone.stay_done()
      assert PushPhone.alerts(phone) == []

      context = World.create_thread(context, "Add search", "shop")
      :ok = PushPhone.drain()
      context = World.add_run(context, "Add search", "completed")
      :ok = PushPhone.drain()
      id = World.thread_id(context, "Add search")
      delete = %{"type" => "thread.delete", "threadId" => id}
      assert %{reply: {:ok, _}} = World.command(context, delete)
      :ok = PushPhone.stay_done()
      assert PushPhone.alerts(phone) == []
    end
  end

  test "an MC updated in place from one where finished turns did not wait has none waiting" do
    assert {:ok, %{finished: %{}, seen: %{}}} = Push.code_change("1.0.0", %{seen: %{}}, [])
    waiting = %{finished: %{"t" => %{}}, pending: [], seen: %{}, unplaced: %{}}
    assert {:ok, ^waiting} = Push.code_change("1.0.0", waiting, [])
  end

  test "an MC updated in place still tells of the threads it was about to look at" do
    view = %{thread_id: "t", attention: "request:a:approval", attention_at: 5}
    state = %{finished: %{}, seen: %{}, pending: [view]}
    assert {:ok, %{pending: [view]}} = Push.code_change("1.0.0", state, [])
    assert %{seen_as: "t", open: [{"request:a:approval", 5}]} = view
  end

  test "an MC updated in place remembers what each thread was last told of" do
    entry = %{completion: 7, state: :going}
    asked = Map.put(entry, :attention, "request:a:approval")

    state = %{
      finished: %{},
      pending: [],
      seen: %{"t" => asked, "u" => Map.put(entry, :attention, nil)}
    }

    assert {:ok, %{seen: seen} = state} = Push.code_change("1.0.0", state, [])
    assert seen["t"] == Map.put(entry, :told, ["request:a:approval"])
    assert seen["u"] == Map.put(entry, :told, [])
    assert {:ok, ^state} = Push.code_change("1.0.0", state, [])
  end

  describe "a subagent that asks before the thread that started it is here" do
    # The rows of a member as the shell takes them, `version` its count of them.
    defp member_rows(peer, version, rows, whole? \\ false) do
      if whole?, do: send(HalC2.Shell, {:nodeup, peer})
      rows = for %{"id" => id} = row <- rows, do: {id, {"thread", row}, version}

      GenServer.cast(
        HalC2.Shell,
        {:peer_rows, peer, {"#{peer}", version}, max(version - 1, 0), rows, whole?}
      )

      :ok = drain()
    end

    defp asking_child do
      %{
        "id" => "child",
        "title" => "Child",
        "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "starter"},
        "latestRunId" => "run-1",
        "status" => "running",
        "updatedAt" => World.iso_from_now(1000),
        "pendingRuntimeRequest" => %{
          "id" => "rq",
          "kind" => "command",
          "createdAt" => World.iso_from_now(1000)
        }
      }
    end

    @starter %{"id" => "starter", "title" => "Starter", "status" => "idle"}

    test "alerts once that thread comes, once", %{context: context, phone: phone} do
      register(context, phone)
      member_rows(:"child@127.0.0.1", 0, [], true)
      member_rows(:"child@127.0.0.1", 1, [asking_child()])
      assert PushPhone.alerts(phone) == []

      member_rows(:"starter@127.0.0.1", 0, [@starter], true)
      assert [%{"kind" => "approval", "title" => "Starter"}] = PushPhone.alerts(phone)
      member_rows(:"starter@127.0.0.1", 1, [@starter])
      assert [_] = PushPhone.alerts(phone)
    end

    test "says nothing once it was answered", %{context: context, phone: phone} do
      register(context, phone)
      member_rows(:"child@127.0.0.1", 0, [], true)
      member_rows(:"child@127.0.0.1", 1, [asking_child()])
      member_rows(:"child@127.0.0.1", 2, [%{asking_child() | "pendingRuntimeRequest" => nil}])
      member_rows(:"starter@127.0.0.1", 0, [@starter], true)
      assert PushPhone.alerts(phone) == []
    end

    test "says nothing of what its MC joined with", %{context: context, phone: phone} do
      register(context, phone)
      child = asking_child()
      member_rows(:"child@127.0.0.1", 0, [child], true)
      member_rows(:"starter@127.0.0.1", 0, [@starter], true)
      member_rows(:"child@127.0.0.1", 1, [Map.put(child, "title", "Renamed")])
      assert PushPhone.alerts(phone) == []

      again = put_in(child["pendingRuntimeRequest"]["id"], "rq2")
      member_rows(:"child@127.0.0.1", 2, [again])
      assert [%{"title" => "Starter"}] = PushPhone.alerts(phone)
    end
  end

  test "a registration survives a restart", %{context: context, phone: phone} do
    context = register(context, phone)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    plugins_ready()
    assert map_size(Push.registrations()) == 1
    finish(context)
    assert [%{"title" => "Fix checkout"}] = PushPhone.alerts(phone)
  end

  test "a restart deletes what is stored for revoked sessions", %{context: context, phone: phone} do
    context = register(context, phone)
    registration = JSON.encode!(%{"endpoint" => "https://push.example/gone"})
    :ok = HalC2.Store.put_meta("push:revoked-session", registration)
    :ok = HalC2.Store.put_meta("push-held:revoked-session", "[]")
    :ok = HalC2.Store.put_meta("push-held:unregistered-session", "[]")

    Mc.restart(context.mc)

    assert map_size(Push.registrations()) == 1
    stored = HalC2.Store.metas(HalC2.Store.path(), "push")
    assert [_] = Map.keys(stored)
  end

  test "a restart deletes a live session's registration saved before the endpoint rules",
       %{context: context, phone: phone} do
    context = register(context, phone)
    [{session, registration}] = Map.to_list(Push.registrations())
    stored = JSON.encode!(Map.put(registration, "endpoint", "http://push.example/up"))
    :ok = HalC2.Store.put_meta("push:" <> session, stored)

    Mc.restart(context.mc)

    assert Push.registrations() == %{}
    assert HalC2.Store.metas(HalC2.Store.path(), "push:") == %{}
  end

  test "unregistering stops alerts", %{context: context, phone: phone} do
    context = register(context, phone)
    {{:ok, %{}}, context} = World.call(context, "hal-c2.unregisterPush", %{}, "phone")
    {{:ok, %{}}, context} = World.call(context, "hal-c2.unregisterPush", %{}, "phone")
    finish(context)
    assert PushPhone.requests(phone) == []
  end

  test "a muted thread gets no alert until unmuted", %{context: context, phone: phone} do
    key = "#{context.mc.environment}:#{World.thread_id(context, "Fix checkout")}"
    context = context |> register(phone, %{"mutedThreads" => [key]}) |> finish()
    assert PushPhone.alerts(phone) == []

    context |> register(phone) |> finish()
    assert [%{"title" => "Fix checkout"}] = PushPhone.alerts(phone)
  end

  test "a thread keeps its mute when it moves to another MC", %{context: context, phone: phone} do
    id = World.thread_id(context, "Fix checkout")
    context |> register(phone, %{"mutedThreads" => ["env-elsewhere:#{id}"]}) |> finish()
    assert PushPhone.alerts(phone) == []
  end

  test "what another MC had when it joins is not news", %{context: context, phone: phone} do
    register(context, phone)

    row = fn run ->
      at = World.iso_from_now(String.to_integer(run) * 1000)

      %{
        "id" => "far",
        "title" => "Far away",
        "latestRunId" => run,
        "status" => "completed",
        "latestRunCompletedAt" => at,
        "updatedAt" => at
      }
    end

    send(Push, {:hal_c2_shell, {:rows, :"peer@push.invalid", [{"far", {"thread", row.("1")}}]}})
    :ok = drain()
    assert PushPhone.alerts(phone) == []

    send(Push, {:hal_c2_shell, {:rows, :"peer@push.invalid", [{"far", {"thread", row.("2")}}]}})
    :ok = drain()
    assert [%{"title" => "Far away"}] = PushPhone.alerts(phone)

    # Removed from the cluster and back: its rows are a baseline again.
    send(Push, {:hal_c2_shell, {:mc, :"peer@push.invalid", :removed}})
    send(Push, {:hal_c2_shell, {:rows, :"peer@push.invalid", [{"far", {"thread", row.("3")}}]}})
    :ok = drain()
    assert length(PushPhone.alerts(phone)) == 1
  end

  test "the first thread of an MC that joined with none is news", %{
    context: context,
    phone: phone
  } do
    register(context, phone)
    at = World.iso_from_now(1000)

    row = %{
      "id" => "first",
      "title" => "First there",
      "latestRunId" => "1",
      "status" => "completed",
      "latestRunCompletedAt" => at,
      "updatedAt" => at
    }

    # The shell sends a joining member's rows whole, here none.
    send(Push, {:hal_c2_shell, {:rows, :"empty@push.invalid", []}})
    :ok = drain()
    send(Push, {:hal_c2_shell, {:rows, :"empty@push.invalid", [{"first", {"thread", row}}]}})
    :ok = drain()
    assert [%{"title" => "First there"}] = PushPhone.alerts(phone)
  end

  test "a member the shell holds with no threads is known to Push when it starts", %{
    context: context,
    phone: phone
  } do
    register(context, phone)
    peer = :"empty@127.0.0.1"

    # The member joins with no threads, as the shell takes a real one's answer.
    send(HalC2.Shell, {:nodeup, peer})
    GenServer.cast(HalC2.Shell, {:peer_rows, peer, {"empty-run", 0}, 0, [], true})
    :ok = HalC2.Shell.sync()

    # Push starts again: what the shell holds of the member is its baseline, though
    # there were no rows to see.
    :ok = stop_supervised(Push)
    Mc.ensure(PushPhone.service())
    at = World.iso_from_now(1000)

    row = %{
      "id" => "first",
      "title" => "First there",
      "latestRunId" => "1",
      "status" => "completed",
      "latestRunCompletedAt" => at,
      "updatedAt" => at
    }

    GenServer.cast(
      HalC2.Shell,
      {:peer_rows, peer, {"empty-run", 1}, 0, [{"first", {"thread", row}, 1}], false}
    )

    :ok = drain()
    assert [%{"title" => "First there"}] = PushPhone.alerts(phone)
  end

  test "a member known only by its descriptor is baselined when its rows arrive", %{
    context: context,
    phone: phone
  } do
    register(context, phone)
    peer = :"desc@127.0.0.1"

    # The member's descriptor reaches the shell before any of its rows.
    send(HalC2.Shell, {:nodeup, peer})

    GenServer.cast(
      HalC2.Shell,
      {:peer_environment, peer, %{"environmentId" => "env-desc", "label" => "Desc"}}
    )

    :ok = HalC2.Shell.sync()
    assert {^peer, _descriptor} = List.keyfind(HalC2.Shell.environments(), peer, 0)
    refute peer in HalC2.Shell.held_mcs()

    # Push starts again, still with no rows of the member held: the descriptor
    # alone must not mark it known, or its first rows would skip the baseline.
    :ok = stop_supervised(Push)
    Mc.ensure(PushPhone.service())

    row = fn run, at ->
      %{
        "id" => "far",
        "title" => "Far away",
        "latestRunId" => run,
        "status" => "completed",
        "latestRunCompletedAt" => at,
        "updatedAt" => at
      }
    end

    # Finished after Push restarted, so only the baseline keeps it quiet.
    GenServer.cast(
      HalC2.Shell,
      {:peer_rows, peer, {"desc-run", 1}, 0,
       [{"far", {"thread", row.("1", World.iso_from_now(1000))}, 1}], true}
    )

    :ok = drain()
    assert PushPhone.alerts(phone) == []

    GenServer.cast(
      HalC2.Shell,
      {:peer_rows, peer, {"desc-run", 2}, 1,
       [{"far", {"thread", row.("2", World.iso_from_now(2000))}, 2}], false}
    )

    :ok = drain()
    assert [%{"title" => "Far away"}] = PushPhone.alerts(phone)
  end

  test "a card for work still running is sent again before it expires", %{
    context: context,
    phone: phone
  } do
    context = register(context, phone, %{"liveActivity" => true})
    World.add_run(context, "Fix checkout", "running")
    :ok = drain()
    assert [%{"activity" => %{"active" => true}}] = PushPhone.messages(phone)

    PushPhone.set_clock(System.os_time(:millisecond) + :timer.minutes(59))
    :ok = drain()
    assert length(PushPhone.messages(phone)) == 1

    PushPhone.set_clock(System.os_time(:millisecond) + :timer.minutes(61))
    :ok = drain()
    assert [_, %{"activity" => %{"active" => true} = card}] = PushPhone.messages(phone)
    assert card["expiresAt"] > System.os_time(:millisecond) + :timer.minutes(61)
  end

  describe "quiet hours" do
    # 22:00 to 07:00 UTC.
    @quiet %{"start" => 1320, "end" => 420, "allowApprovals" => false, "utcOffsetMinutes" => 0}

    defp today(hour, minute) do
      now = System.os_time(:millisecond)
      now - rem(now, :timer.hours(24)) + :timer.hours(hour) + :timer.minutes(minute)
    end

    test "alerts are held and sent together when they end", %{context: context, phone: phone} do
      PushPhone.set_clock(today(23, 0))
      context = World.create_thread(context, "Add search", "shop")
      context = context |> register(phone, %{"quietHours" => @quiet}) |> finish()
      finish(context, "Add search")
      assert PushPhone.requests(phone) == []

      PushPhone.set_clock(today(6, 59) + :timer.hours(24))
      :ok = drain()
      assert PushPhone.requests(phone) == []

      PushPhone.set_clock(today(7, 0) + :timer.hours(24))
      :ok = drain()

      assert [%{"kind" => "grouped", "title" => "2 agents finished", "body" => body}] =
               PushPhone.alerts(phone)

      assert String.split(body, "\n") == ["Fix checkout", "Add search"]
    end

    test "a thread muted while its alert is held is left out", %{context: context, phone: phone} do
      PushPhone.set_clock(today(23, 0))
      context = World.create_thread(context, "Add search", "shop")
      context = context |> register(phone, %{"quietHours" => @quiet}) |> finish()
      finish(context, "Add search")

      key = "#{context.mc.environment}:#{World.thread_id(context, "Fix checkout")}"
      register(context, phone, %{"quietHours" => @quiet, "mutedThreads" => [key]})
      PushPhone.set_clock(today(7, 0) + :timer.hours(24))
      :ok = drain()

      assert [%{"kind" => "completed", "title" => "Add search"}] = PushPhone.alerts(phone)
    end

    test "alerts held survive a restart", %{context: context, phone: phone} do
      PushPhone.set_clock(today(23, 0))
      context = context |> register(phone, %{"quietHours" => @quiet}) |> finish()
      assert PushPhone.requests(phone) == []

      PushPhone.set_clock(today(7, 0) + :timer.hours(24))
      Mc.restart(context.mc)
      plugins_ready()
      :ok = drain()
      assert [%{"title" => "Fix checkout"}] = PushPhone.alerts(phone)
    end

    test "approvals go through when allowed", %{context: context, phone: phone} do
      PushPhone.set_clock(today(23, 0))
      context = register(context, phone, %{"quietHours" => %{@quiet | "allowApprovals" => true}})
      context = finish(context)
      id = "rq-#{System.unique_integer([:positive])}"
      at = World.iso_from_now(0)

      World.put_entity(context, "Fix checkout", "runtime-request", id, %{
        "s" => %{
          "id" => id,
          "threadId" => World.thread_id(context, "Fix checkout"),
          "kind" => "command",
          "status" => "pending",
          "createdAt" => at,
          "updatedAt" => at
        }
      })

      :ok = drain()
      assert [%{"kind" => "approval", "body" => "Approval needed"}] = PushPhone.alerts(phone)
    end
  end

  test "a batch bigger than the remembered window heard both ways is pushed once", %{
    context: context,
    phone: phone
  } do
    register(context, phone)

    # One evaluation with more due alerts than the plugin's per-phone dedup
    # window (256), handed to the plugin as a channel notification and again
    # through its `web-push.notify` flow node, as the shipped alerts flow does.
    due =
      for i <- 1..300 do
        %{
          "id" => "batch-#{i}",
          "kind" => "completed",
          "key" => "batch:#{i}",
          "title" => "Batch #{i}",
          "environmentId" => context.mc.environment,
          "threadId" => "batch-thread-#{i}"
        }
      end

    event = %{"type" => "alert", "due" => due, "activity" => nil, "sentAt" => 0}
    apply(HalC2Plugins.WebPush, :deliver_event, [event])
    :ok = drain()

    assert {:ok, %{}} =
             apply(HalC2Plugins.WebPush.NotifyNode, :run, [%{"event" => event}, %{}, %{}])

    :ok = drain()

    assert [%{"kind" => "grouped", "title" => "300 agents finished"}] = PushPhone.alerts(phone)
    assert length(PushPhone.requests(phone)) == 1
  end

  test "the activity card follows the work and clears once", %{context: context, phone: phone} do
    context = register(context, phone, %{"liveActivity" => true})
    context = World.add_run(context, "Fix checkout", "running")
    :ok = drain()

    assert [%{"activity" => card} = message] = PushPhone.messages(phone)
    refute Map.has_key?(message, "alert")
    assert %{"active" => true, "phase" => "running", "activeCount" => 1} = card

    assert [%{"status" => "Working", "title" => "Fix checkout", "project" => "shop"}] =
             card["rows"]

    assert {"urgency", "normal"} in hd(PushPhone.requests(phone)).headers

    # Nothing changed: nothing sent.
    :ok = drain()
    assert length(PushPhone.requests(phone)) == 1

    # The same run completes.
    run = World.row(context, "Fix checkout")["latestRunId"]
    completed = %{"status" => "completed", "completedAt" => World.iso_from_now(0)}
    World.put_entity(context, "Fix checkout", "run", run, %{"s" => completed})
    :ok = drain()
    # The card changes at once, the alert once the thread has stayed done.
    assert [_, %{"activity" => done} = changed, %{"alert" => %{"kind" => "completed"}}] =
             PushPhone.messages(phone)

    refute Map.has_key?(changed, "alert")
    assert %{"active" => false, "rows" => [%{"status" => "Done"}]} = done

    PushPhone.set_clock(System.os_time(:millisecond) + :timer.minutes(16))
    :ok = drain()
    :ok = drain()

    assert [_, _, _, %{"activity" => %{"active" => false, "rows" => []}}] =
             PushPhone.messages(phone)
  end

  # A hot load purges the old beam a stored anonymous fun points into, and the next
  # evaluation crashed this server with BadFunctionError (seen on a live `mc:reload`).
  test "an upgrade replaces clock and emit funs of the old code with the defaults" do
    old = %{clock: fn -> 1 end, emit: fn _ -> :ok end, seen: %{}, pending: []}
    assert {:ok, %{clock: nil, emit: nil}} = Push.code_change(nil, old, [])

    external = &PushPhone.clock/0
    kept = %{old | clock: external, emit: external}
    assert {:ok, %{clock: ^external, emit: ^external}} = Push.code_change(nil, kept, [])
  end
end

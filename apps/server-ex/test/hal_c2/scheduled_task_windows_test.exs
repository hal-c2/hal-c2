defmodule HalC2.ScheduledTaskWindowsTest do
  @moduledoc """
  A webhook task's grouping windows (`HalC2.ScheduledTasks.Windows`), the schedule an
  edit was made on, and the name of the time zone a daily task's time is in.
  """

  use ExUnit.Case, async: false

  alias HalC2.{ScheduledTasks, Secrets}
  alias HalC2.ScheduledTasks.{Webhook, Windows, Zone}
  alias HalC2.Test.Policy

  @moduletag :tmp_dir
  @moduletag :capture_log
  @clock {__MODULE__, :clock}
  # Bounds how long a failing test takes to say so; every wait is for a message.
  @wait 5_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    :persistent_term.put(@clock, ~U[2026-06-01 08:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(@clock) end)
    auto = Application.get_env(:hal_c2, :auto_actions)
    fired()

    on_exit(fn ->
      :persistent_term.erase(@clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)

      if auto == nil,
        do: Application.delete_env(:hal_c2, :auto_actions),
        else: Application.put_env(:hal_c2, :auto_actions, auto)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    {:ok, _} = ScheduledTasks.subscribe(self())
    %{path: Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")}
  end

  # Runs tell the test their key and the prompt their request filled in.
  defp fired do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn record, key ->
      send(test, {:fired, key, record["webhookPrompt"]})
      {:ok, %{}}
    end)
  end

  # Runs tell the test they began, and go on when it says so.
  defp held do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, key ->
      send(test, {:began, self(), key})

      receive do
        :go_on -> {:ok, %{}}
      end
    end)
  end

  defp grouping(seconds \\ 60, dedupe \\ %{}) do
    group = %{"coalesceKey" => "{{body.item}}", "coalesceWindowSeconds" => seconds}
    %{"type" => "webhook", "dedupe" => Map.merge(group, dedupe)}
  end

  defp save(fields) do
    %{
      "id" => "hook",
      "title" => "hook",
      "prompt" => "Look at {{body.text}}",
      "enabled" => true,
      "projectId" => "p1"
    }
    |> Map.merge(fields)
    |> ScheduledTasks.upsert()
  end

  defp hook(schedule \\ grouping()) do
    {:ok, %{"task" => task}} = save(%{"schedule" => schedule})
    task
  end

  defp deliver(item, text \\ "hello", headers \\ []) do
    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => "hook"})
    token = path |> String.split("/") |> List.last()
    body = JSON.encode!(%{"item" => item, "text" => text})
    ScheduledTasks.deliver("hook", token, Webhook.request(headers, "", body))
  end

  defp advance(seconds) do
    :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), seconds, :second))
    tick()
  end

  defp tick do
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
  end

  defp task do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    Enum.find(tasks, &(&1["id"] == "hook"))
  end

  defp log do
    {:ok, %{"deliveries" => deliveries}} = ScheduledTasks.webhook_deliveries(%{"id" => "hook"})
    deliveries
  end

  defp ran(times) do
    unless match?(
             %{"runCount" => ^times, "lastRunStatus" => status} when status != "running",
             task()
           ) do
      assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
      ran(times)
    end
  end

  defp record do
    :sys.get_state(ScheduledTasks).tasks
    |> Map.values()
    |> Enum.find(&match?(%{"flow" => %{"flowId" => "hook"}}, &1))
  end

  defp stored, do: Secrets.names("scheduled-task-window-")

  # Stops the scheduler, runs `change`, and starts it again with the flow's timer armed.
  defp restart(change \\ fn -> :ok end) do
    :ok = stop_supervised(ScheduledTasks)
    change.()
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    HalC2.Flows.Live.rearm("hook")
    tick()
  end

  describe "a grouping window" do
    test "runs once for its key, at the first request's deadline, with the newest" do
      hook()
      assert {:accepted, a} = deliver("a", "one")
      assert {:accepted, b} = deliver("b", "other")
      advance(30)
      assert {:ignored, "coalesced", joined} = deliver("a", "two")

      assert [%{"id" => ^joined, "outcome" => "duplicate", "coalescedInto" => ^a} | open] = log()
      assert Enum.sort([a, b]) == open |> Enum.map(& &1["id"]) |> Enum.sort()

      assert Enum.all?(
               open,
               &(&1["outcome"] == "accepted" and &1["detail"] =~ "2026-06-01T08:01")
             )

      advance(29)
      refute_received {:fired, _, _}
      advance(1)
      ran(2)

      assert_received {:fired, first, one}
      assert_received {:fired, second, other}
      prompts = Map.new([{first, one}, {second, other}])
      opened = DateTime.to_unix(~U[2026-06-01 08:00:00.000Z], :millisecond)
      id = record()["id"]
      assert prompts["#{id}:#{opened}:webhook:#{a}"] =~ ">two</request-data-"
      assert prompts["#{id}:#{opened}:webhook:#{b}"] =~ ">other</request-data-"
      refute_received {:fired, _, _}

      # The next one of the key opens a window of its own.
      assert {:accepted, again} = deliver("a", "three")
      assert again not in [a, b]
    end

    test "keeps only its newest request, in a private file that goes as it closes", ctx do
      hook()
      {:accepted, id} = deliver("a", "private-one", [{"x-token", "private-header"}])
      {:ignored, "coalesced", _} = deliver("a", "private-two", [{"x-token", "private-header"}])

      assert ["scheduled-task-window-" <> ^id = name] = stored()
      assert Secrets.get(name) =~ "private-two"
      refute Secrets.get(name) =~ "private-one"

      file = Path.join([HalC2.Paths.data_dir(), "secrets", name <> ".bin"])
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

      elsewhere = fn ->
        for path <- Path.wildcard(ctx.tmp_dir <> "/**", match_dot: true),
            File.regular?(path) and path != file and File.read!(path) =~ "private-",
            do: path
      end

      assert elsewhere.() == []
      refute inspect([log(), task()], limit: :infinity, printable_limit: :infinity) =~ "private-"

      advance(60)
      ran(1)
      assert stored() == []
      assert elsewhere.() == []
      refute inspect(log(), printable_limit: :infinity) =~ "private-"
      assert [%{"prompt" => "Look at {{body.text}}"}, %{"coalescedInto" => ^id}] = log()
    end

    test "is not opened or joined by a duplicate, a filtered request, or one with no key" do
      filter = %{"path" => "body.text", "op" => "notEquals", "value" => "skip"}
      dedupe = %{"replayKey" => "{{headers.x-id}}"}
      hook(Map.put(grouping(60, dedupe), "filters", [filter]))

      assert {:ignored, "filtered", _} = deliver("a", "skip", [{"x-id", "0"}])
      assert stored() == []
      assert {:accepted, _} = deliver("a", "one", [{"x-id", "1"}])
      assert {:ignored, "duplicate", _} = deliver("a", "late", [{"x-id", "1"}])
      assert {:ignored, "filtered", _} = deliver("a", "skip", [{"x-id", "2"}])

      # Nothing to group it by: it runs at once, beside the window.
      assert {:accepted, _} = deliver("", "alone", [{"x-id", "3"}])
      ran(1)
      assert_received {:fired, _, alone}
      assert alone =~ ">alone</request-data-"

      advance(60)
      ran(2)
      assert_received {:fired, _, prompt}
      assert prompt =~ ">one</request-data-"
    end

    test "uses the prompt saved last, and keeps its deadline when its settings change" do
      hook()
      {:accepted, _} = deliver("a", "one")
      advance(30)
      changed = grouping(600, %{"coalesceKey" => "{{body.text}}"})
      {:ok, _} = save(%{"prompt" => "Now {{body.text}}", "schedule" => changed})
      advance(30)
      ran(1)
      assert_received {:fired, _, "Now <request-data-" <> _}
      assert [%{"prompt" => "Now {{body.text}}"}] = log()
    end

    test "whose deadline passed while the MC was down runs once it is back" do
      hook()
      {:accepted, id} = deliver("a", "one")
      restart(fn -> advance_clock(600) end)
      ran(1)
      assert_received {:fired, key, _}
      assert String.ends_with?(key, id)
      restart()
      assert %{"runCount" => 1} = task()
      refute_received {:fired, _, _}
    end

    test "whose run its flow had not taken when the MC stopped starts that run again" do
      hook()
      {:accepted, _} = deliver("a", "one")
      held()
      advance(60)
      assert_receive {:began, _, key}, @wait
      fired()
      restart()
      ran(1)
      assert_received {:fired, ^key, prompt}
      assert prompt =~ ">one</request-data-"
      assert [%{"status" => "succeeded"}] = log()
      assert stored() == []
    end

    # The record on disk is as the stop left it: the run being started, no word of the
    # flow having taken it.
    test "whose run its flow had taken when the MC stopped starts no other", ctx do
      hook()
      {:accepted, id} = deliver("a", "one")
      open = record()
      request = Secrets.get("scheduled-task-window-" <> id)
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
      advance(60)
      ran(1)
      assert [run] = flow_runs()

      restart(fn ->
        left =
          open
          |> Windows.starting(hd(open["webhookWindows"]))
          |> Map.put("lastRunStatus", "running")

        File.write!(ctx.path, JSON.encode!([left]))
        Secrets.put("scheduled-task-window-" <> id, request)
      end)

      ran(1)
      assert flow_runs() == [run]
      assert %{"lastRunError" => "The server stopped during this run."} = task()
      assert stored() == []
    end

    test "starts nothing once its task is paused or timed, and says why" do
      timed = %{"schedule" => %{"type" => "interval", "everyMs" => 86_400_000}}
      dedupe = %{"replayKey" => "{{headers.x-id}}"}

      for {change, back, why} <- [
            {fn -> ScheduledTasks.set_enabled(%{"id" => "hook", "enabled" => false}) end,
             fn -> ScheduledTasks.set_enabled(%{"id" => "hook", "enabled" => true}) end,
             "The task was paused before this group of requests ran."},
            {fn -> save(Map.put(timed, "replaceWebhook", true)) end,
             fn -> save(%{"schedule" => grouping(60, dedupe)}) end,
             "The task stopped running on a webhook."}
          ] do
        hook(grouping(60, dedupe))
        {:accepted, id} = deliver("a", "one", [{"x-id", "1"}])
        {:ok, _} = change.()
        assert stored() == []
        advance(120)
        assert [%{"id" => ^id, "outcome" => "paused", "detail" => ^why} | _] = log()
        {:ok, _} = back.()
        refute_received {:fired, _, _}
        # That request ran nothing, so its retry is no duplicate.
        assert {:accepted, _} = deliver("a", "one", [{"x-id", "1"}])
        {:ok, _} = ScheduledTasks.delete(%{"id" => "hook"})
        assert stored() == []
        advance(120)
        refute_received {:fired, _, _}
      end
    end

    test "from before a policy that turns webhook tasks off runs nothing, and says why", ctx do
      dedupe = %{"replayKey" => "{{headers.x-id}}"}
      hook(grouping(60, dedupe))
      {:accepted, id} = deliver("a", "one", [{"x-id", "1"}])
      why = "Acme's policy does not allow webhook tasks."

      restart(fn ->
        Policy.deploy(
          ctx.tmp_dir,
          Policy.document(%{}, %{"limits" => %{"webhookTasks" => false}})
        )

        :ok = HalC2.ManagedPolicy.load()
      end)

      assert deliver("a", "two") == {:refused, 403, why}
      advance(60)
      assert [%{"id" => ^id, "outcome" => "paused", "detail" => ^why}] = log()
      assert stored() == []

      # The task is there to edit while it is off, and only then.
      assert {:error, %{"message" => ^why}} = save(%{"title" => "Renamed"})
      assert {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "hook", "enabled" => false})
      assert {:ok, _} = save(%{"title" => "Renamed", "enabled" => false})
      assert {:error, %{"message" => ^why}} = save(%{"enabled" => true})

      assert %{"title" => "Renamed", "enabled" => false, "schedule" => %{"type" => "webhook"}} =
               task()

      # A task with no webhook is not in its way.
      timed = %{"schedule" => %{"type" => "interval", "everyMs" => 86_400_000}}
      assert {:ok, _} = save(Map.put(timed, "id", "timed"))
      refute_received {:fired, _, _}

      restart(fn ->
        Policy.remove()
        :ok = HalC2.ManagedPolicy.load()
      end)

      assert {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "hook", "enabled" => true})
      # The dropped request ran nothing, so its retry is no duplicate.
      assert {:accepted, _} = deliver("a", "one", [{"x-id", "1"}])
      advance(60)
      ran(1)
      assert_received {:fired, _, _}
    end

    test "waits for the task's last run to end" do
      hook()
      {:accepted, _} = deliver("a", "one")
      advance(1)
      {:accepted, _} = deliver("b", "two")
      held()
      advance(59)
      assert_receive {:began, first, _}, @wait
      advance(60)
      # While it runs, one more of the second key still joins.
      assert {:ignored, "coalesced", _} = deliver("b", "three")
      refute_received {:began, _, _}
      fired()
      send(first, :go_on)
      ran(1)
      tick()
      ran(2)
      assert_received {:fired, _, prompt}
      assert prompt =~ "ee</request-data-"
    end

    test "is refused when it cannot be kept, or there are too many", ctx do
      hook(grouping(3600))
      File.chmod!(Path.dirname(ctx.path), 0o555)
      on_exit(fn -> File.chmod!(Path.dirname(ctx.path), 0o755) end)
      assert {:refused, 500, _} = deliver("a", "one")
      File.chmod!(Path.dirname(ctx.path), 0o755)
      assert record()["webhookWindows"] == nil
      tick()
      assert stored() == []

      for n <- 1..100 do
        if rem(n, 50) == 0, do: advance(60)
        assert {:accepted, _} = deliver(n)
      end

      advance(60)
      assert {:refused, 429, "This task has 100 groups" <> _} = deliver("one more")
      assert {:ignored, "coalesced", _} = deliver(7)
    end

    test "starts nothing on an MC that runs no tasks on its own" do
      hook()
      {:accepted, id} = deliver("a")
      Application.put_env(:hal_c2, :auto_actions, false)
      advance(60)
      refute_received {:fired, _, _}
      assert [%{"id" => ^id, "detail" => "This MC does not run tasks on its own."}] = log()
      assert stored() == []
    end
  end

  test "a request of no task's window is deleted as the MC starts, other secrets kept" do
    hook()
    {:accepted, id} = deliver("a")
    unfinished = Path.join([HalC2.Paths.data_dir(), "secrets", ".scheduled-task-window-x.1.tmp"])

    restart(fn ->
      :ok = Windows.keep("gone", Windows.pack(Webhook.request([], "", "{}")))
      Secrets.put("scheduled-other", "kept")
      File.write!(unfinished, "cut off")
    end)

    assert stored() == ["scheduled-task-window-" <> id]
    assert Secrets.get("scheduled-other") == "kept"
    refute File.exists?(unfinished)
  end

  test "a crash report of the scheduler does not show a delivery's request" do
    status = %{message: {:deliver, "hook", %{prompt: "private"}}, state: %{}, reason: :boom}

    assert %{message: {:deliver, "hook"}, state: %{}, reason: :boom} ==
             ScheduledTasks.format_status(status)
  end

  describe "an edit that names the schedule it was made on" do
    test "is refused once another edit changed it, and saved otherwise" do
      base = hook()["scheduleRevision"]
      filter = &[%{"path" => "body.item", "op" => "equals", "value" => &1}]

      edit =
        &save(%{"schedule" => Map.put(grouping(), "filters", &1), "baseScheduleRevision" => &2})

      assert {:ok, %{"task" => %{"scheduleRevision" => next} = first}} = edit.(filter.("a"), base)
      assert next != base
      assert {:error, %{"message" => message}} = edit.(filter.("b"), base)
      assert message =~ "changed"
      assert task()["schedule"] == first["schedule"]

      # A run, or an edit of something else, is no change of the schedule.
      {:ok, _} = save(%{"title" => "Renamed"})
      deliver("a")
      advance(60)
      ran(1)
      assert {:ok, _} = edit.(filter.("b"), next)

      # One that names none is saved over what is there, as before.
      assert {:ok, _} = save(%{"schedule" => Map.put(grouping(), "filters", filter.("c"))})
    end

    test "does not land on a task that stopped being a webhook, nor make a deleted one anew" do
      base = hook()["scheduleRevision"]

      {:ok, _} =
        save(%{
          "schedule" => %{"type" => "interval", "everyMs" => 60_000},
          "replaceWebhook" => true
        })

      edit = %{"schedule" => grouping(), "baseScheduleRevision" => base}
      assert {:error, _} = save(edit)
      assert %{"schedule" => %{"type" => "interval"}} = task()

      {:ok, _} = ScheduledTasks.delete(%{"id" => "hook"})
      assert {:error, %{"message" => "Schedule task not found."}} = save(edit)
      assert task() == nil
    end
  end

  test "an edit from a client that knows no grouping keeps it; one that clears it does" do
    hook()
    old = %{"type" => "webhook", "dedupe" => %{"replayKey" => "{{headers.x-id}}"}}
    {:ok, %{"task" => task}} = save(%{"schedule" => old})

    assert %{"coalesceKey" => "{{body.item}}", "coalesceWindowSeconds" => 60, "replayKey" => _} =
             task["schedule"]["dedupe"]

    none = %{"coalesceKey" => nil, "coalesceWindowSeconds" => nil}
    {:ok, _} = save(%{"schedule" => %{"type" => "webhook", "dedupe" => none}})
    assert {:accepted, _} = deliver("a")
    ran(1)
  end

  test "a daily task says what the MC's time zone is called at its next run" do
    daily = %{"type" => "fixed_time", "timeOfDay" => "16:31"}
    {:ok, %{"task" => task}} = save(%{"schedule" => daily})
    {:ok, next, _} = DateTime.from_iso8601(task["nextRunAt"])
    assert task["timeZone"] == Zone.short_name(next)

    {:ok, %{"task" => other}} =
      save(%{"id" => "other", "schedule" => %{"type" => "interval", "everyMs" => 60_000}})

    refute Map.has_key?(other, "timeZone")

    # The time zone is the machine's, fixed as its VM starts.
    {:ok, peer, _} =
      :peer.start_link(%{
        connection: :standard_io,
        env: [{~c"TZ", ~c"America/Los_Angeles"}],
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:tz])
    name = &:peer.call(peer, Zone, :short_name, &1)
    assert name.([~U[2026-07-01 23:31:00Z]]) == "PDT"
    assert name.([~U[2026-12-01 23:31:00Z]]) == "PST"
    # A name whose clock is not the VM's is not given.
    assert name.([~U[2026-07-01 23:31:00Z], "America/New_York"]) == nil
    assert name.([~U[2026-07-01 23:31:00Z], "Nowhere/None"]) == nil
    :peer.stop(peer)
  end

  defp advance_clock(seconds),
    do: :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), seconds, :second))

  defp flow_runs do
    HalC2.Flows.stream_id("hook")
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("flowRun")
    |> Enum.map(& &1["id"])
  end
end

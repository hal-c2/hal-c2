for file <- ~w(triage issue_tracker),
    do: Code.require_file("../../../../plugins/issue-tracker/mc/#{file}.ex", __DIR__)

defmodule HalC2.IssueTrackerClaimsTest do
  @moduledoc """
  The apply claim's lifecycle in the issue tracker's server: a claimed run is
  released when the caller holding the claim dies, a claim gone stale can be
  taken over — so no apply can strand a run in `applying` — and what an apply
  recorded outlives the server. The raise path
  is covered end to end by `features/source-control/issue-tracker.feature`
  ("An apply that raises leaves the run proposed, not applying").
  """
  use ExUnit.Case, async: false

  alias HalC2.Plugins
  alias HalC2Plugins.IssueTracker

  @moduletag :tmp_dir
  @manifest Path.expand("../../../../plugins/issue-tracker/plugin.json", __DIR__)
            |> File.read!()
            |> JSON.decode!()
  @settings Map.new(@manifest["settings"], &{&1["key"], &1["default"]})

  setup %{tmp_dir: dir} do
    previous =
      Map.new(
        [:home, :bundled_plugins, :bundled_packages],
        &{&1, Application.fetch_env(:hal_c2, &1)}
      )

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, [])
    start_supervised!(HalC2.Settings)
    start_supervised!(Plugins)
    start_supervised!(%{id: IssueTracker, start: {IssueTracker, :start_link, [@settings]}})

    run = %{
      "id" => "run-1",
      "action" => "followUp",
      "repository" => "acme/api",
      "number" => 7,
      "threadId" => "thread-1",
      "status" => "proposed",
      "createdAt" => 1,
      "summary" => "Asked.",
      "report" => %{
        "summary" => "Asked.",
        "items" => [%{"repository" => "acme/api", "number" => 7, "comment" => "More?"}]
      },
      "done" => [],
      "error" => nil
    }

    assert {:ok, _} = GenServer.call(IssueTracker, {:started, run})
    :ok
  end

  test "a dead claiming caller releases its run back to proposed" do
    test = self()

    caller =
      spawn(fn ->
        assert {:ok, %{"status" => "applying"}} =
                 GenServer.call(IssueTracker, {:claim_apply, "run-1"})

        send(test, :claimed)
        Process.sleep(:infinity)
      end)

    assert_receive :claimed
    assert status() == "applying"

    # The tracker runs outside the plugin host here, so what it publishes is not passed
    # on: the receipt is the tracker receiving the caller's DOWN, and a call after it is
    # answered once that DOWN is handled.
    tracker = Process.whereis(IssueTracker)
    :erlang.trace(tracker, true, [:receive])
    Process.exit(caller, :kill)
    assert_receive {:trace, ^tracker, :receive, {:DOWN, _, :process, ^caller, _}}
    :erlang.trace(tracker, false, [:receive])

    assert status() == "proposed"
  end

  test "a settle from a caller that no longer holds the claim is ignored" do
    test = self()

    first =
      spawn(fn ->
        assert {:ok, _} = GenServer.call(IssueTracker, {:claim_apply, "run-1"})
        send(test, :claimed)

        receive do
          :settle ->
            GenServer.call(IssueTracker, {:applied, "run-1"})
            send(test, :settled)
        end

        Process.sleep(:infinity)
      end)

    assert_receive :claimed

    :sys.replace_state(IssueTracker, fn state ->
      put_in(state, [Access.key!(:claims), "run-1", Access.key!(:at)], 0)
    end)

    assert {:ok, %{"status" => "applying"}} =
             GenServer.call(IssueTracker, {:claim_apply, "run-1"})

    send(first, :settle)
    assert_receive :settled
    assert status() == "applying"

    assert :ok = GenServer.call(IssueTracker, {:apply_failed, "run-1", "settled by the holder"})
    assert status() == "proposed"
    Process.exit(first, :kill)
  end

  test "a stale claim can be taken over while its caller still lives" do
    test = self()

    caller =
      spawn(fn ->
        assert {:ok, _} = GenServer.call(IssueTracker, {:claim_apply, "run-1"})
        send(test, :claimed)
        Process.sleep(:infinity)
      end)

    assert_receive :claimed
    assert {:error, _} = GenServer.call(IssueTracker, {:claim_apply, "run-1"})

    :sys.replace_state(IssueTracker, fn state ->
      put_in(state, [Access.key!(:claims), "run-1", Access.key!(:at)], 0)
    end)

    assert {:ok, %{"status" => "applying"}} =
             GenServer.call(IssueTracker, {:claim_apply, "run-1"})

    assert :ok = GenServer.call(IssueTracker, {:apply_failed, "run-1", "settled by the test"})
    assert status() == "proposed"

    Process.exit(caller, :kill)
  end

  # #2859: an operation that reached GitHub is written out before the apply goes
  # on, so the tracker dying before the apply settles cannot make a retry repeat it.
  test "an operation recorded mid-apply survives the tracker restarting, and the retry knows it is one" do
    test = self()

    caller =
      spawn(fn ->
        assert {:ok, %{"attempts" => 1}} = GenServer.call(IssueTracker, {:claim_apply, "run-1"})
        send(test, :claimed)
        Process.sleep(:infinity)
      end)

    assert_receive :claimed
    assert :ok = GenServer.call(IssueTracker, {:op_done, "run-1", "comment:acme/api#7"})

    stop_supervised!(IssueTracker)
    Process.exit(caller, :kill)
    start_supervised!(%{id: IssueTracker, start: {IssueTracker, :start_link, [@settings]}})

    assert %{"status" => "proposed", "done" => ["comment:acme/api#7"]} = run()

    assert {:ok, %{"status" => "applying", "attempts" => 2}} =
             GenServer.call(IssueTracker, {:claim_apply, "run-1"})
  end

  defp run do
    IssueTracker
    |> GenServer.call(:snapshot)
    |> Map.fetch!("runs")
    |> Enum.find(&(&1["id"] == "run-1"))
  end

  defp status do
    IssueTracker
    |> GenServer.call(:snapshot)
    |> Map.fetch!("runs")
    |> Enum.find(&(&1["id"] == "run-1"))
    |> Map.fetch!("status")
  end
end

defmodule HalC2.PullRequests.WakesSettingsRestartTest do
  @moduledoc """
  The wakes' settings watch across a restart of `HalC2.Settings`: the MC's
  supervisor is `one_for_one`, so the wakes process survives while the
  restarted settings process holds no watchers. The wakes watch again on
  their own — and sweep for an enable they missed meanwhile — so turning
  `pullRequestWakesEnabled` back on still tells what changed while off,
  without any check or sweep being asked for.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Wakes
  alias HalC2.StreamState

  @moduletag :tmp_dir
  # The wake starts a turn no provider here takes.
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :home) end)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    # Settings and the wakes under one supervisor, as the MC keeps them, so
    # Settings can be taken down and restarted under the surviving wakes.
    supervisor =
      start_supervised!(%{
        id: :settings_and_wakes,
        start:
          {Supervisor, :start_link,
           [[HalC2.Settings, HalC2.PullRequests.Wakes], [strategy: :one_for_one]]}
      })

    start_supervised!(HalC2.Orchestration.TurnWatch)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "t1",
        "projectId" => "project-1",
        "title" => "Owner",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    dispatch(%{
      "type" => "thread.pull-request.link",
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12",
      "source" => "manual"
    })

    sync("passing")
    # The first snapshot is the baseline either way.
    assert Wakes.check("t1") == :quiet

    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", false))
    sync("failing")
    assert Wakes.check("t1") == :quiet
    assert wakes() == []
    # The sweep on re-enabling reads sidebar rows, which a stream puts after
    # a debounce: put this thread's now, as time would have before a toggle.
    :ok = HalC2.Streams.flush_shell("t1")
    :ok = GenServer.call(HalC2.Shell, :sync)

    %{supervisor: supervisor}
  end

  test "watching again after Settings restarts, re-enabling wakes on its own",
       %{supervisor: supervisor} do
    # Held while Settings goes down and comes back, so the drain after
    # resuming is the wakes having watched again, not a race with it.
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)
    restart_settings(supervisor)
    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    # No check or sweep from here: the settings change itself is what sweeps.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    drain_wakes()

    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()
  end

  test "an enable missed while re-watching is swept for anyway", %{supervisor: supervisor} do
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)

    restart_settings(supervisor)
    # Told to a settings process whose watchers are still empty, while the
    # wakes have yet to hear theirs went down.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    assert wakes() == []

    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
  end

  test "turning the wakes back on sweeps on its own" do
    # The setup's turning off is taken as last known before this turn.
    drain_wakes()
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    drain_wakes()

    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
  end

  test "a settings change that leaves the wakes on does not sweep" do
    # Suspended, so only the direct call below acts: the mailbox holds the
    # setup's turning off and this test's turning on, unheard until resumed.
    # The live document says the wakes are on, so a sweep here would wake.
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))

    on = %{settings: nil, wakes_enabled: true}
    unrelated = %{"pullRequestWakesEnabled" => true, "someOtherSetting" => "changed"}

    assert {:noreply, %{wakes_enabled: true}, :hibernate} =
             Wakes.handle_info({:hal_c2_settings, node(), unrelated}, on)

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    # The same change heard as an off-to-on turn does sweep.
    off = %{settings: nil, wakes_enabled: false}

    assert {:noreply, %{wakes_enabled: true}, :hibernate} =
             Wakes.handle_info({:hal_c2_settings, node(), unrelated}, off)

    assert [%{"text" => text}] = wakes()
    assert text =~ "Checks are failing."
    :ok = :sys.resume(wakes_pid)
  end

  test "while Settings is down, rows wake nothing and hear nothing",
       %{supervisor: supervisor} do
    # The turns off in the setup is the last word the wakes heard.
    drain_wakes()

    # Rows for the wakes to handle once resumed, as the shell would send.
    rows =
      for {{_mc, id}, entry} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "pullRequests"),
          do: {id, entry}

    assert [{"t1", {"thread", _row}}] = rows

    # Held across the takedown, so the rows are handled only in the gap:
    # Settings' table gone with it and `Settings.get/0` fallen back to its
    # defaults, which read as the wakes being on.
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)
    send(wakes_pid, {:hal_c2_shell, {:rows, node(), rows}})
    :ok = Supervisor.terminate_child(supervisor, HalC2.Settings)
    assert :ets.whereis(HalC2.Settings) == :undefined

    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  test "while Settings is down, a sweep wakes nothing and hears nothing",
       %{supervisor: supervisor} do
    drain_wakes()
    :ok = Supervisor.terminate_child(supervisor, HalC2.Settings)
    assert :ets.whereis(HalC2.Settings) == :undefined

    :ok = Wakes.sweep()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  test "while wakes stay off, the restart sweep wakes nothing", %{supervisor: supervisor} do
    restart_settings(supervisor)
    drain_wakes()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  # Settings taken down and brought back under the surviving wakes, as the
  # supervisor does after a crash; both calls return once it is done.
  defp restart_settings(supervisor) do
    :ok = Supervisor.terminate_child(supervisor, HalC2.Settings)
    {:ok, _} = Supervisor.restart_child(supervisor, HalC2.Settings)
    :ok
  end

  # Everything already sent to the wakes has been handled once this returns:
  # a drain, not a sweep, so a wake below came from the settings change.
  defp drain_wakes, do: :sys.get_state(Wakes)

  defp sync(checks) do
    dispatch(%{
      "type" => "thread.pull-request-link.sync",
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "snapshot" => %{
        "state" => "open",
        "title" => "PR 12",
        "isDraft" => false,
        "updatedAt" => "2030-01-01T00:00:00Z",
        "mergedAt" => nil,
        "closedAt" => nil,
        "checksState" => checks,
        "mergeability" => "mergeable",
        "activity" => nil,
        "ownActivity" => nil,
        "activities" => [],
        "ownActivities" => [],
        "mergeQueue" => nil,
        "mergeQueueRemoval" => nil
      },
      "stack" => nil
    })
  end

  defp dispatch(command) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{"commandId" => "cmd-#{System.unique_integer([:positive])}", "threadId" => "t1"},
          command
        )
      )

    :ok
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))

  defp pull_requests,
    do: HalC2.Projection.PullRequests.of(StreamState.get(current(), "thread")["t1"])

  defp wakes do
    for message <- StreamState.list(current(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end
end

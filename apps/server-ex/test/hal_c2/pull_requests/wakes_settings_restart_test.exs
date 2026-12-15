defmodule HalC2.PullRequests.WakesSettingsRestartTest do
  @moduledoc """
  The wakes' settings watch across a crash and restart of `HalC2.Settings`:
  `HalC2.Settings` keeps its watchers in an heir-held table and pushes the
  document it reads when it starts again, so the wakes keep hearing settings
  changes — and sweep for an enable or rows held while Settings was down —
  without carrying a monitor of their own.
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
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.PullRequests.Wakes)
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

    %{path: Path.join(dir, "settings.json")}
  end

  test "after Settings restarts, re-enabling wakes on its own" do
    # Held while Settings goes down and comes back, so Settings' heir kept the
    # watch across the restart without Wakes needing to re-register.
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)
    restart_settings()
    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    # No check or sweep from here: the settings change itself is what sweeps.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    drain_wakes()

    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()
  end

  test "an enable right after Settings restarts is swept for once Wakes handles it" do
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)

    restart_settings()
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    assert wakes() == []

    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
  end

  test "an enable written on disk while Settings is down is swept once Settings is back", %{
    path: path
  } do
    drain_wakes()
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    File.write!(path, JSON.encode!(%{"pullRequestWakesEnabled" => true}))
    :ok = start_settings()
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

    on = %{wakes_enabled: true}
    unrelated = %{"pullRequestWakesEnabled" => true, "someOtherSetting" => "changed"}

    assert {:noreply, %{wakes_enabled: true}, :hibernate} =
             Wakes.handle_info({:hal_c2_settings, node(), unrelated}, on)

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    # The same change heard as an off-to-on turn does sweep.
    off = %{wakes_enabled: false}

    assert {:noreply, %{wakes_enabled: true}, :hibernate} =
             Wakes.handle_info({:hal_c2_settings, node(), unrelated}, off)

    assert [%{"text" => text}] = wakes()
    assert text =~ "Checks are failing."
    :ok = :sys.resume(wakes_pid)
  end

  test "while Settings is down, rows wake nothing and hear nothing" do
    # The turn off in the setup is the last word the wakes heard.
    drain_wakes()

    # Rows for the wakes to handle once resumed, as the shell would send.
    rows =
      for {{_mc, id}, entry} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "pullRequests"),
          do: {id, entry}

    assert [{"t1", {"thread", _row}}] = rows

    # Held across the takedown, so the rows are handled only in the gap: the
    # heir keeps the settings last published, which say the wakes are off, not
    # the defaults, which read as on.
    wakes_pid = Process.whereis(Wakes)
    :ok = :sys.suspend(wakes_pid)
    send(wakes_pid, {:hal_c2_shell, {:rows, node(), rows}})
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    assert HalC2.Settings.settings()["pullRequestWakesEnabled"] == false

    :ok = :sys.resume(wakes_pid)
    drain_wakes()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  test "a row arriving while Settings is down with wakes on wakes by the settings last published, once" do
    # Re-enable wakes and settle back to a clean baseline with wakes on.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    drain_wakes()
    assert [_first_wake] = wakes()

    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)

    # New news arrives while Settings is down: its heir keeps the settings last
    # published, which say the wakes are on, so the news wakes now.
    sync("passing")
    :ok = HalC2.Streams.flush_shell("t1")
    :ok = GenServer.call(HalC2.Shell, :sync)
    drain_wakes()

    assert [_, second_wake] = wakes()
    assert second_wake["text"] =~ "Checks pass again."
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    # The settings Settings pushes when it is back wake nothing more.
    :ok = start_settings()
    drain_wakes()

    assert [_, _] = wakes()
  end

  test "while Settings is down, a sweep wakes nothing and hears nothing" do
    drain_wakes()
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    assert HalC2.Settings.settings()["pullRequestWakesEnabled"] == false

    :ok = Wakes.sweep()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  test "while wakes stay off, the restart push wakes nothing" do
    restart_settings()
    drain_wakes()

    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()
  end

  # Settings taken down and brought back under its heir's supervisor, as happens
  # after a crash; both calls return once it is done.
  defp restart_settings do
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    start_settings()
  end

  # Settings brought back, returning once it has pushed what it read to its
  # watchers: `restart_child/2` returns after `init/1`, before the push in its
  # `handle_continue/2`, so a drain right after it could beat the push.
  defp start_settings do
    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, HalC2.Settings)
    _ = :sys.get_state(HalC2.Settings)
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

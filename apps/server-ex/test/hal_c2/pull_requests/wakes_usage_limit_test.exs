defmodule HalC2.PullRequests.WakesUsageLimitTest do
  @moduledoc """
  News of a thread whose latest run ended on its provider's usage limit, at
  `HalC2.PullRequests.Wakes.check/1` and in the running wakes: a turn would only end on the
  limit again, so the news waits unheard for the reset, for another provider, or behind the
  resume the user has armed (upstream #21314).
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Wakes
  alias HalC2.StreamState

  @moduletag :tmp_dir
  # The wake starts a turn no provider here takes.
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.World.put_app_env(:home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Orchestration.TurnWatch)

    dispatch(%{
      "type" => "thread.create",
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
    :ok
  end

  test "news waits unheard for the reset and is told once it has passed" do
    limited(from_now(3_600_000))
    sync("failing")

    assert Wakes.check("t1") == :quiet
    assert wakes() == []
    assert heard() == "passing"

    limited(from_now(-1_000))
    assert Wakes.check("t1") == :woken
    assert [%{"text" => text}] = wakes()
    assert text =~ "Checks are failing."
    assert heard() == "failing"
  end

  test "news waits behind a limit that named no reset" do
    limited(nil)
    sync("failing")

    assert Wakes.check("t1") == :quiet
    assert heard() == "passing"
  end

  test "news is told at once on a thread switched to another provider" do
    limited(from_now(3_600_000))
    commit([{"thread", "t1", %{"modelSelection" => %{"instanceId" => "claudeAgent"}}}])
    sync("failing")

    assert Wakes.check("t1") == :woken
    assert heard() == "failing"
  end

  test "news waits behind the resume armed for a reset that has passed" do
    reset = from_now(-1_000)
    limited(reset)
    commit([{"thread", "t1", %{"limitRecovery" => recovery(reset)}}])
    sync("failing")

    assert Wakes.check("t1") == :quiet
    assert heard() == "passing"
  end

  test "the running wakes check again at the reset, with no row changing" do
    start_supervised!(Wakes)
    :ok = HalC2.Streams.subscribe("t1", self(), nil)
    limited(from_now(700))
    sync("failing")
    :ok = HalC2.Streams.flush_shell("t1")
    :ok = GenServer.call(HalC2.Shell, :sync)

    # Nothing happens to the thread from here: the wake is the wakes' own timer's.
    await_wake()
    assert [%{"text" => text}] = wakes()
    assert text =~ "Checks are failing."
    assert heard() == "failing"
  end

  defp await_wake do
    if wakes() == [] do
      assert_receive {:hal_c2_stream, "t1", _message}, 30_000
      await_wake()
    end
  end

  # The thread's one run ended on codex's usage limit, whose reset is `reset`. It ended just
  # now: a thread long idle settles instead of being woken.
  defp limited(reset) do
    commit([
      {"run", "run-1",
       %{
         "id" => "run-1",
         "ordinal" => 1,
         "status" => "failed",
         "providerInstanceId" => "codex",
         "requestedAt" => from_now(-60_000),
         "startedAt" => from_now(-60_000),
         "completedAt" => from_now(-2_000)
       }},
      {"turn-item", "limit-1",
       %{
         "id" => "limit-1",
         "runId" => "run-1",
         "type" => "error",
         "status" => "failed",
         "ordinal" => 1,
         "failure" => %{
           "class" => "usage_limit",
           "message" => "You've hit your usage limit.",
           "resetAt" => reset
         }
       }}
    ])
  end

  # The user's choice to go on at `reset`, still to be carried out.
  defp recovery(reset),
    do: %{"runId" => "run-1", "resetAt" => reset, "autoResume" => true, "snooze" => false}

  defp from_now(ms),
    do: DateTime.utc_now() |> DateTime.add(ms, :millisecond) |> DateTime.to_iso8601()

  defp commit(changes) do
    {:ok, _} =
      HalC2.Streams.commit(
        "t1",
        :thread,
        for({type, id, set} <- changes, do: {type, id, %{"s" => set}})
      )

    :ok
  end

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

  defp heard do
    [link] = HalC2.Projection.PullRequests.of(StreamState.get(current(), "thread")["t1"])
    link["heard"]["checksState"]
  end

  defp wakes do
    for message <- StreamState.list(current(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end
end

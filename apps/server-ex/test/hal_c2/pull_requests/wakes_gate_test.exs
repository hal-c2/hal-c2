defmodule HalC2.PullRequests.WakesGateTest do
  @moduledoc """
  The user's switch for the wakes (`pullRequestWakesEnabled`) at
  `HalC2.PullRequests.Wakes.check/1`: while off, news wakes nothing and is
  not marked heard, so turning the wakes back on tells it once.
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
    :ok
  end

  test "off holds the news unheard, on again tells it once" do
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", false))
    sync("failing")

    assert Wakes.check("t1") == :quiet
    assert wakes() == []
    # Not marked heard: what the thread last heard is still the baseline.
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))

    assert Wakes.check("t1") == :woken
    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()

    assert Wakes.check("t1") == :quiet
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

  defp pull_requests,
    do: HalC2.Projection.PullRequests.of(StreamState.get(current(), "thread")["t1"])

  defp wakes do
    for message <- StreamState.list(current(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end
end

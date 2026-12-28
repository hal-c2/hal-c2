defmodule HalC2.PullRequests.WakesSettlingTest do
  @moduledoc """
  A check at `HalC2.PullRequests.Wakes.check/1` whose news settles the thread instead of
  waking it: no wake was sent, so what each link keeps of the wakes before it stays.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Wakes
  alias HalC2.StreamState

  @moduletag :tmp_dir

  @asked %{"notify" => ["reviews", "comments"], "notifyPassing" => true}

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

    for number <- [12, 13] do
      dispatch(%{
        "type" => "thread.pull-request.link",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => number,
        "url" => "https://github.com/acme/app/pull/#{number}",
        "source" => "manual"
      })

      sync(number, "open")
    end

    # The first snapshots are the baseline.
    assert Wakes.check("t1") == :quiet
    :ok
  end

  # CodeRabbit on #4256: the merge of one link erased that another's watch had ended for
  # bringing only comments, so the thread's caller was handed neither end as it was.
  test "a watch that ended before is still handed over as it was" do
    mark(12, @asked, %{"onlyComments" => true})
    mark(13, %{}, %{"commentWakes" => 4})
    sync(12, "merged")
    sync(13, "merged")

    assert Wakes.check("t1") == :quiet
    assert wakes() == []

    # The check heard the merge, so it settled the thread rather than let it wait.
    assert %{"heard" => %{"state" => "merged", "commentWakes" => 4} = heard} = link(13)
    # It was not told of the merge, so its watch goes on.
    refute Map.has_key?(heard, "endTold")

    assert %{"heard" => %{"onlyComments" => true}} = link(12)
    assert Wakes.subscribed(link(12)) == []
    given = Wakes.handed_over(link(12))
    assert Map.take(given, Map.keys(@asked)) == @asked
    assert Wakes.subscribed(given) == @asked["notify"]
  end

  # Link `number` as the wakes before left it.
  defp mark(number, fields, heard) do
    links =
      for link <- links() do
        if link["number"] == number,
          do: link |> Map.merge(fields) |> Map.update!("heard", &Map.merge(&1, heard)),
          else: link
      end

    {:ok, _} =
      HalC2.Streams.commit("t1", :thread, [
        {"thread", "t1", %{"s" => %{"pullRequests" => links}}}
      ])
  end

  defp sync(number, state) do
    dispatch(%{
      "type" => "thread.pull-request-link.sync",
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => number,
      "snapshot" => %{
        "state" => state,
        "title" => "PR #{number}",
        "isDraft" => false,
        "updatedAt" => "2030-01-01T00:00:00Z",
        "mergedAt" => if(state == "merged", do: DateTime.to_iso8601(DateTime.utc_now())),
        "closedAt" => nil,
        "checksState" => "passing",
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

  defp links, do: HalC2.Projection.PullRequests.of(StreamState.get(current(), "thread")["t1"])
  defp link(number), do: Enum.find(links(), &(&1["number"] == number))

  defp wakes do
    for message <- StreamState.list(current(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end
end

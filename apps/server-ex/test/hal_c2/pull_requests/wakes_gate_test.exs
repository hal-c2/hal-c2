defmodule HalC2.PullRequests.WakesGateTest do
  @moduledoc """
  The user's switch for the wakes (`pullRequestWakesEnabled`) at
  `HalC2.PullRequests.Wakes.check/1` and in a sweep: while off — or while the
  settings cannot say — news wakes nothing and is not marked heard, so
  turning the wakes back on tells it once; a switch turned off mid-sweep
  applies from the next thread on.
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

  test "while the settings cannot say, a check wakes nothing and hears nothing" do
    sync("failing")
    :ok = stop_supervised(HalC2.Settings)
    assert HalC2.Settings.try_get() == :unavailable

    assert Wakes.check("t1") == :quiet
    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    start_supervised!(HalC2.Settings)
    assert Wakes.check("t1") == :woken
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()
  end

  test "turning the wakes off mid-sweep stops it at the next thread" do
    create_thread("t2")

    dispatch(
      %{
        "type" => "thread.pull-request.link",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => 13,
        "url" => "https://github.com/acme/app/pull/13",
        "source" => "manual"
      },
      "t2"
    )

    sync("passing", "t2", 13)
    assert Wakes.check("t2") == :quiet

    sync("failing")
    sync("failing", "t2", 13)
    # The sweep on starting reads sidebar rows, which a stream puts after a
    # debounce: put these threads' now, as time would have.
    :ok = HalC2.Streams.flush_shell("t1")
    :ok = HalC2.Streams.flush_shell("t2")
    :ok = GenServer.call(HalC2.Shell, :sync)

    # The first wake the sweep commits turns the wakes off, from inside that
    # commit (`:store_hook`): whichever thread the sweep reaches second must
    # not be woken, and its news must stay unheard.
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :turn_wakes_off, []})
    on_exit(fn -> Application.delete_env(:hal_c2, :store_hook) end)
    start_supervised!(Wakes)
    :sys.get_state(Wakes)
    Application.delete_env(:hal_c2, :store_hook)

    assert length(wakes("t1")) + length(wakes("t2")) == 1

    heard =
      Map.new(["t1", "t2"], fn id ->
        [%{"heard" => %{"checksState" => checks}}] = pull_requests(id)
        {id, checks}
      end)

    assert Enum.sort(Map.values(heard)) == ["failing", "passing"]

    # Turning them back on sweeps on its own and tells the other thread.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    :sys.get_state(Wakes)

    assert length(wakes("t1")) == 1
    assert length(wakes("t2")) == 1
  end

  # The store hook above: the user's switch, turned off as a wake commits.
  @doc false
  def turn_wakes_off(:append_change, _stream_id) do
    if HalC2.Settings.pull_request_wakes?() do
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", false))
    end

    :ok
  end

  def turn_wakes_off(_stage, _stream_id), do: :ok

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

  defp create_thread(id) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "Owner",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    :ok
  end

  defp sync(checks, thread_id \\ "t1", number \\ 12) do
    dispatch(
      %{
        "type" => "thread.pull-request-link.sync",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => number,
        "snapshot" => %{
          "state" => "open",
          "title" => "PR #{number}",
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
      },
      thread_id
    )
  end

  defp dispatch(command, thread_id \\ "t1") do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{"commandId" => "cmd-#{System.unique_integer([:positive])}", "threadId" => thread_id},
          command
        )
      )

    :ok
  end

  defp current(thread_id),
    do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp pull_requests(thread_id \\ "t1"),
    do: HalC2.Projection.PullRequests.of(StreamState.get(current(thread_id), "thread")[thread_id])

  defp wakes(thread_id \\ "t1") do
    for message <- StreamState.list(current(thread_id), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end
end

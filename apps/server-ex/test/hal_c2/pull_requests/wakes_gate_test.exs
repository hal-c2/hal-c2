defmodule HalC2.PullRequests.WakesGateTest do
  @moduledoc """
  The user's switch for the wakes (`pullRequestWakesEnabled`) at
  `HalC2.PullRequests.Wakes.check/1` and in a sweep: while off — or while the
  settings cannot say, or the MC has no automatic actions — news wakes nothing and is not marked heard, so
  turning the wakes back on tells it once; a switch turned off mid-sweep
  applies from the next thread on. A link's host plugin
  (`HalC2.PullRequests.host_plugin_on?/1`) gates it the same way, link by
  link, news recorded before the plugin went off included.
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

  # hal-c2#2768: marking news heard stored the readable links alone, deleting the
  # records it could not read.
  test "marking news heard keeps the stored links it cannot read" do
    sync("failing")
    unreadable = %{"host" => "github.com", "repository" => "acme/app", "number" => nil}
    thread = StreamState.get(current("t1"), "thread")["t1"]

    {:ok, _} =
      HalC2.Streams.commit("t1", :thread, [
        {"thread", "t1", %{"s" => %{"pullRequests" => thread["pullRequests"] ++ [unreadable]}}}
      ])

    assert Wakes.check("t1") == :woken
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()
    assert unreadable in StreamState.get(current("t1"), "thread")["t1"]["pullRequests"]
  end

  test "an MC without automatic actions wakes nothing and hears nothing" do
    sync("failing")
    Application.put_env(:hal_c2, :auto_actions, false)
    on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)

    assert Wakes.check("t1") == :quiet
    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    Application.delete_env(:hal_c2, :auto_actions)
    assert Wakes.check("t1") == :woken
    assert [%{"heard" => %{"checksState" => "failing"}}] = pull_requests()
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

  test "a host plugin off holds its link's recorded news unheard, on again tells it once" do
    start_host_plugins!()

    dispatch(%{
      "type" => "thread.pull-request-link.notify",
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "notify" => ["checks"]
    })

    dispatch(%{
      "type" => "thread.pull-request.link",
      "host" => "codeberg.org",
      "repository" => "acme/shop",
      "number" => 7,
      "url" => "https://codeberg.org/acme/shop/pulls/7",
      "source" => "manual"
    })

    sync_forgejo("passing")
    # The Forgejo link's first snapshot is its baseline.
    assert Wakes.check("t1") == :quiet

    # News of both links, recorded while both plugins are on; the GitHub
    # plugin goes off before the thread is checked, as when its run ends.
    sync("failing")
    sync_forgejo("failing")
    assert {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "github"})

    # Only the Forgejo link wakes the thread; the GitHub link and its
    # subscription stay, its news still unheard.
    assert Wakes.check("t1") == :woken
    assert [wake] = wakes()
    assert wake["text"] =~ "acme/shop#7"
    refute wake["text"] =~ "acme/app#12"

    links = pull_requests()
    github = Enum.find(links, &(&1["repository"] == "acme/app"))
    forgejo = Enum.find(links, &(&1["repository"] == "acme/shop"))
    assert github["notify"] == ["checks"]
    assert github["heard"]["checksState"] == "passing"
    assert forgejo["heard"]["checksState"] == "failing"

    assert {:ok, _} =
             HalC2.Plugins.handle("enable", %{"id" => "github", "acceptPermissions" => []})

    assert Wakes.check("t1") == :woken
    assert [_, wake] = wakes()
    assert wake["text"] =~ "acme/app#12"
    assert Wakes.check("t1") == :quiet
  end

  test "a host plugin turned on again sweeps on its own, any other plugin does not" do
    start_host_plugins!()
    assert {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "github"})
    sync("failing")
    # The sweeps read sidebar rows, which a stream puts after a debounce.
    :ok = HalC2.Streams.flush_shell("t1")
    :ok = GenServer.call(HalC2.Shell, :sync)

    # The one at its start follows the plugin host first.
    start_supervised!(Wakes)
    drain = fn -> :sys.get_state(Wakes) end
    assert %{hosts: hosts} = drain.()
    assert MapSet.to_list(hosts) == ["forgejo"]
    assert wakes() == []

    assert {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "forgejo"})
    assert {:ok, _} = enable("forgejo")
    drain.()
    assert wakes() == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = pull_requests()

    assert {:ok, _} = enable("github")
    drain.()
    assert [wake] = wakes()
    assert wake["text"] =~ "Checks are failing."

    # A release that did not follow the plugin host does so once it is upgraded.
    :ok = :sys.suspend(Wakes)
    :sys.replace_state(Wakes, &Map.delete(&1, :hosts))
    :ok = :sys.change_code(Wakes, Wakes, nil, nil)
    :ok = :sys.resume(Wakes)
    drain.()
    assert %{hosts: hosts} = drain.()
    assert Enum.sort(hosts) == ["forgejo", "github"]
  end

  defp enable(id),
    do: HalC2.Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})

  # The real bundled host packages, as `host_plugin_gate_test.exs` starts them.
  defp start_host_plugins! do
    keys = [:bundled_plugins, :bundled_packages, :bundled_packages_dir]
    saved = Map.new(keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :settings_check_ms, nil)
    # The thread's provider too: with a plugin host running and no provider
    # plugin, a wake's dispatch would be refused for that, not for a gate.
    Application.put_env(:hal_c2, :bundled_plugins, [HalC2.Plugins.Bundled.Codex])
    Application.put_env(:hal_c2, :bundled_packages, ["github", "forgejo"])

    Application.put_env(
      :hal_c2,
      :bundled_packages_dir,
      Path.expand("../../../../../plugins", __DIR__)
    )

    start_supervised!(HalC2.Plugins)
    # A call behind the host's first scan: the bundled plugins are running.
    _ = :sys.get_state(HalC2.Plugins)
    :ok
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
        "snapshot" => snapshot(checks, number),
        "stack" => nil
      },
      thread_id
    )
  end

  defp sync_forgejo(checks) do
    dispatch(%{
      "type" => "thread.pull-request-link.sync",
      "host" => "codeberg.org",
      "repository" => "acme/shop",
      "number" => 7,
      "snapshot" => snapshot(checks, 7),
      "stack" => nil
    })
  end

  defp snapshot(checks, number) do
    %{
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
    }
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

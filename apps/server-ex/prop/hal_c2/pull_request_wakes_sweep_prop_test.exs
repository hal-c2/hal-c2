defmodule HalC2.PullRequestWakesSweepPropTest do
  @moduledoc """
  A state machine over the wakes process itself (`HalC2.PullRequests.Wakes`) and one
  thread with a GitHub and a Forgejo link, each gated by its real host package: checks
  that fail or pass on either pull request, either host plugin and the user's switch
  turned off and on, and the wakes, the plugin host and the settings restarting.
  Nothing asks for a check. What a link has to tell is told

  - once, in one wake with the other link's when both are due;
  - as soon as its host plugin runs and the switch is on, whichever of the two came
    last, with nothing else about the thread changing;
  - never while either is off, a restart included, and it is not marked heard then.

  What counts as news, and every other reason a thread is left alone, is
  `HalC2.PullRequestWakesPropTest`'s, which checks the thread by hand.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.Wakes
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  # The wake starts a run no provider here takes.
  @moduletag :capture_log

  @thread "t"
  # The link each host plugin gates.
  @links %{
    "github" => %{"host" => "github.com", "repository" => "acme/app", "number" => 12},
    "forgejo" => %{"host" => "codeberg.org", "repository" => "acme/shop", "number" => 7}
  }
  @plugins Map.keys(@links)

  property "news held for a host plugin or the switch is told once both are on",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-wakes-sweep")
            HalC2.Prop.put_env(:settings_check_ms, nil)
            HalC2.Prop.put_env(:auto_actions, true)
            HalC2.Prop.put_env(:bundled_plugins, [HalC2.Plugins.Bundled.Codex])
            HalC2.Prop.put_env(:bundled_packages, @plugins)
            HalC2.Prop.put_env(:bundled_packages_dir, Path.expand("../../../../plugins", __DIR__))

            HalC2.Prop.start_services([
              HalC2.Heir,
              HalC2.Settings,
              HalC2.Plugins,
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              Wakes
            ])

            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # `checks` is what the host said last of each link and `told` what the thread heard.
  def initial_state do
    all = Map.new(@plugins, &{&1, "passing"})
    %{checks: all, told: all, on: MapSet.new(@plugins), wakes: true}
  end

  def command(state) do
    frequency([
      {5, {:call, __MODULE__, :sync, [oneof(@plugins), oneof(["failing", "passing"])]}},
      {4, plugin_call(state)},
      {2, {:call, __MODULE__, :switch, [not state.wakes]}},
      {1, {:call, __MODULE__, :restart, [oneof([Wakes, HalC2.Plugins, HalC2.Settings])]}}
    ])
  end

  defp plugin_call(state) do
    let id <- oneof(@plugins) do
      {:call, __MODULE__, :plugin, [id, id not in state.on]}
    end
  end

  def precondition(state, {:call, _, :plugin, [id, on?]}), do: on? != id in state.on
  def precondition(state, {:call, _, :switch, [on?]}), do: on? != state.wakes
  def precondition(_state, _call), do: true

  def next_state(state, _result, call) do
    state = change(state, call)
    %{state | told: Map.merge(state.told, Map.take(state.checks, due(state)))}
  end

  defp change(state, {:call, _, :sync, [id, checks]}), do: put_in(state.checks[id], checks)
  defp change(state, {:call, _, :switch, [on?]}), do: %{state | wakes: on?}
  defp change(state, {:call, _, :restart, _}), do: state

  defp change(state, {:call, _, :plugin, [id, true]}),
    do: %{state | on: MapSet.put(state.on, id)}

  defp change(state, {:call, _, :plugin, [id, false]}),
    do: %{state | on: MapSet.delete(state.on, id)}

  # The links with something to tell now, which one wake tells.
  defp due(%{wakes: false}), do: []

  defp due(state),
    do: for(id <- @plugins, id in state.on, state.checks[id] != state.told[id], do: id)

  def postcondition(state, call, {wakes, heard}) do
    # One wake for all of them, or none.
    expected = [due(change(state, call))] -- [[]]
    wakes == expected and heard == next_state(state, nil, call).told
  end

  # --- commands -------------------------------------------------------------------

  def sync(id, checks) do
    observe(fn ->
      dispatch(
        Map.merge(@links[id], %{
          "type" => "thread.pull-request-link.sync",
          "snapshot" => %{
            "state" => "open",
            "title" => "PR",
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
      )
    end)
  end

  def plugin(id, true) do
    observe(fn ->
      {:ok, _} = HalC2.Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})
    end)
  end

  def plugin(id, false),
    do: observe(fn -> {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => id}) end)

  def switch(on?) do
    observe(fn ->
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", on?))
    end)
  end

  # As its supervisor starts it again after a crash, those that follow it kept
  # (`HalC2.Heir`).
  def restart(HalC2.Plugins) do
    observe(fn ->
      :ok = Supervisor.terminate_child(HalC2.Plugins.Supervisor, HalC2.Plugins)
      {:ok, _} = Supervisor.restart_child(HalC2.Plugins.Supervisor, HalC2.Plugins)
      # Behind its first scan.
      :sys.get_state(HalC2.Plugins)
    end)
  end

  def restart(service), do: observe(fn -> HalC2.Prop.restart_service(service) end)

  # The links each wake `fun` brought names, and what the thread has heard of each.
  defp observe(fun) do
    before = wakes()
    fun.()
    drain()

    named =
      for %{"text" => text} <- wakes() -- before,
          do:
            for(
              id <- @plugins,
              text =~ "#{@links[id]["repository"]}##{@links[id]["number"]}",
              do: id
            )

    heard =
      for link <- Links.of(StreamState.get(stream(), "thread")[@thread]),
          {id, %{"host" => host}} <- @links,
          host == link["host"],
          into: %{},
          do: {id, link["heard"]["checksState"]}

    {named, heard}
  end

  # The wakes hear of a row a stream puts after a debounce, and of what a wake they sent
  # did to it: both now, as time would have.
  defp drain do
    for _ <- 1..2 do
      :ok = HalC2.Streams.flush_shell(@thread)
      :ok = GenServer.call(HalC2.Shell, :sync)
      :sys.get_state(Wakes)
    end
  end

  defp setup do
    dispatch(%{
      "type" => "thread.create",
      "projectId" => "project-1",
      "title" => "Owner",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default"
    })

    for {id, link} <- @links do
      url = "https://#{link["host"]}/#{link["repository"]}/pull/#{link["number"]}"

      dispatch(
        Map.merge(link, %{
          "type" => "thread.pull-request.link",
          "url" => url,
          "source" => "manual"
        })
      )

      # A link's first snapshot is its baseline.
      {[], %{^id => "passing"}} = sync(id, "passing")
    end
  end

  defp wakes do
    for message <- StreamState.list(stream(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end

  defp dispatch(command) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{"commandId" => "cmd-#{System.unique_integer([:positive])}", "threadId" => @thread},
          command
        )
      )

    :ok
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))
end

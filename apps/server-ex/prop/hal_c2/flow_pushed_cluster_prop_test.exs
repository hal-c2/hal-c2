defmodule HalC2.FlowPushedClusterPropTest do
  @moduledoc """
  `pushed` across two machines (`HalC2.Flows.GitHubPoll`): this machine (`a`) and a
  peer (`b`) each have a flow listening for pushes to one repository, turned on and
  off while its pull requests open, move their heads and get comments, with looks
  between. `a` always has a flow listening for openings there too, and the
  repository is one `a` is elected to read, so `b` hears pushes only through what
  `a` sends it, and `a` reads heads only because `b` hears them while its own flow
  is off. A look on `b` reads nothing.

  The model keeps the heads the poller knows: those of every open pull request,
  read when some machine starts listening for pushes (the baseline), then those of
  the pull requests a look reads changed, and none while nothing listens. A head a
  look reads that is not the one known is a push, at when its pull request last
  changed, owed to each pushed flow on then that was turned on by then. A comment
  on a pull request open before a flow listened moves nothing.

  After every command, on each machine, the pushed flow's runs are the pushes owed
  to it, each once, and `b` has never asked GitHub.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Flows.Coordinator
  alias HalC2.Prop.PushedWorld
  alias HalC2.Test.{FlowClusterHelper, PeerEnv}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @start 1_767_225_600
  # Every command moves the clock this far first, so nothing two commands do
  # shares a second.
  @tick 11
  # Two rows a page, so the baseline reads more than one page of open pull requests.
  @per_page 2
  # Few enough that a look reads every page it needs (`GitHubPoll`'s `@max_pages`).
  @max_prs 4
  @machines [:a, :b]

  setup_all do
    {owner, b} = start_peer()
    :persistent_term.put({__MODULE__, :peer}, b)

    on_exit(fn ->
      :persistent_term.erase({__MODULE__, :peer})
      stop_peer(owner)
    end)

    :ok
  end

  property "a push reaches every flow on either machine that listened by then, once",
    numtests: HalC2.Prop.numtests(30),
    max_size: 40 do
    b = :persistent_term.get({__MODULE__, :peer})

    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start(b)
            {history, state, result} = run_commands(__MODULE__, cmds)
            finish(b)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # A peer stops with the process that started it, and `setup_all`'s ends before the
  # property runs, so the peer belongs to a process of its own until `stop_peer/1`.
  defp start_peer do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_prop_push#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    end

    home = Path.expand("../../tmp/prop/flow-pushed-b-#{System.pid()}", __DIR__)
    File.rm_rf!(home)
    File.mkdir_p!(home)
    driver = self()

    owner =
      spawn(fn ->
        {:ok, peer, b} =
          :peer.start(%{
            name: :"hal_c2_push_b#{System.unique_integer([:positive])}",
            host: ~c"127.0.0.1",
            longnames: true,
            args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
          })

        send(driver, {:peer, self(), b})

        receive do
          :stop -> :peer.stop(peer)
        end
      end)

    b =
      receive do
        {:peer, ^owner, b} -> b
      after
        60_000 -> raise "the peer never started"
      end

    # Without PropCheck, which starts only under Mix.
    :ok = :erpc.call(b, HalC2.Prop.ThreadMoveCluster, :load_mc, [])

    PeerEnv.start_mc(&:erpc.call(b, &1, &2, &3),
      start_mc: true,
      home: home,
      port: 0,
      flow_github_poll_ms: 3_600_000,
      auto_actions: true
    )

    :ok = :erpc.call(b, PushedWorld, :install, [node(), @per_page])
    {owner, b}
  end

  defp stop_peer(owner) do
    ref = Process.monitor(owner)
    send(owner, :stop)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end
  end

  # A repository of its own each case, one `a` is elected to read whoever listens.
  defp start(b) do
    home = HalC2.Prop.scratch_home("flow-pushed")
    HalC2.Prop.put_env(:flow_github_poll_ms, 3_600_000)
    HalC2.Prop.put_env(:flow_github_per_page, @per_page)
    HalC2.Prop.put_env(:flow_github_clock, PushedWorld.clock(node()))
    HalC2.Prop.put_env(:flow_github_api, PushedWorld.api(node()))
    HalC2.Prop.put_env(:auto_actions, true)

    HalC2.Prop.start_services([
      PushedWorld.child_spec(@start),
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.ScheduledTasks,
      HalC2.Flows.Supervisor
    ])

    repo =
      Enum.find_value(Stream.repeatedly(&System.unique_integer/0), fn n ->
        repo = "acme/pushed#{abs(n)}"
        if Coordinator.leader("github.com/" <> repo, [node(), b]) == node(), do: repo
      end)

    FlowClusterHelper.arm_github_flow("Opened", repo, ["opened"])
    a_flow = FlowClusterHelper.arm_github_flow("Pushed on a", repo, ["pushed"])
    false = PushedWorld.turn(a_flow, false)
    b_flow = :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Pushed on b", repo, ["pushed"]])
    false = :erpc.call(b, PushedWorld, :turn, [b_flow, false])
    Process.put(:flows, %{a: a_flow, b: b_flow})
    Process.put(:peer_node, b)
  end

  defp finish(b) do
    with %{b: flow} <- Process.delete(:flows), do: :erpc.call(b, PushedWorld, :delete, [flow])
    HalC2.Prop.stop_services()
  end

  # --- model ----------------------------------------------------------------------------

  def initial_state do
    %{
      clock: @start,
      prs: %{},
      dirty: MapSet.new(),
      known: nil,
      on: Map.new(@machines, &{&1, nil}),
      owed: Map.new(@machines, &{&1, []})
    }
  end

  def command(s) do
    numbers = Map.keys(s.prs)

    Enum.concat([
      if(map_size(s.prs) < @max_prs,
        do: [{2, {:call, __MODULE__, :open, [map_size(s.prs) + 1]}}],
        else: []
      ),
      if(numbers != [], do: [{4, {:call, __MODULE__, :push, [oneof(numbers)]}}], else: []),
      if(numbers != [], do: [{2, {:call, __MODULE__, :comment, [oneof(numbers)]}}], else: []),
      [
        {2, {:call, __MODULE__, :turn, [oneof(@machines), boolean()]}},
        {4, {:call, __MODULE__, :look, []}},
        {1, {:call, __MODULE__, :look_b, []}}
      ]
    ])
    |> frequency()
  end

  def precondition(s, {:call, _, :open, [number]}),
    do: number == map_size(s.prs) + 1 and number <= @max_prs

  def precondition(s, {:call, _, kind, [number]}) when kind in [:push, :comment],
    do: Map.has_key?(s.prs, number)

  def precondition(_s, _call), do: true

  def next_state(s, _result, call), do: step(%{s | clock: s.clock + @tick}, call)

  defp step(s, {:call, _, :open, [number]}) do
    pr = %{sha: sha(number, 0), pushes: 0, updated: s.clock}
    %{s | prs: Map.put(s.prs, number, pr), dirty: MapSet.put(s.dirty, number)}
  end

  defp step(s, {:call, _, :push, [number]}) do
    prs =
      Map.update!(s.prs, number, fn pr ->
        %{pr | sha: sha(number, pr.pushes + 1), pushes: pr.pushes + 1, updated: s.clock}
      end)

    %{s | prs: prs, dirty: MapSet.put(s.dirty, number)}
  end

  defp step(s, {:call, _, :comment, [number]}) do
    prs = Map.update!(s.prs, number, &%{&1 | updated: s.clock})
    %{s | prs: prs, dirty: MapSet.put(s.dirty, number)}
  end

  defp step(s, {:call, _, :turn, [machine, on?]}) do
    since =
      cond do
        not on? -> nil
        s.on[machine] -> s.on[machine]
        true -> s.clock
      end

    %{s | on: Map.put(s.on, machine, since)}
  end

  defp step(s, {:call, _, :look, []}) do
    if Enum.any?(s.on, fn {_, since} -> since end) do
      # The baseline: every open pull request's head, read before the changed ones,
      # so a change before it is not a push.
      known = s.known || Map.new(s.prs, fn {n, pr} -> {n, pr.sha} end)

      {known, pushes} =
        s.dirty
        |> Enum.sort()
        |> Enum.reduce({known, []}, fn n, {known, pushes} ->
          pr = s.prs[n]

          pushes =
            if known[n] && known[n] != pr.sha,
              do: [{"#{n}:#{pr.sha}", pr.updated} | pushes],
              else: pushes

          {Map.put(known, n, pr.sha), pushes}
        end)

      owed =
        Map.new(s.owed, fn {machine, owed} ->
          since = s.on[machine]
          {machine, owed ++ for({key, at} <- pushes, since && since <= at, do: key)}
        end)

      %{s | known: known, owed: owed, dirty: MapSet.new()}
    else
      %{s | known: nil, dirty: MapSet.new()}
    end
  end

  defp step(s, {:call, _, :look_b, []}), do: s

  def postcondition(s, call, observed) do
    s = next_state(s, observed, call)

    observed == %{
      a: Enum.sort(s.owed.a),
      b: Enum.sort(s.owed.b),
      b_asked: 0,
      armed: s.on |> Map.new(fn {m, since} -> {m, since != nil} end)
    }
  end

  defp sha(number, pushes), do: PushedWorld.sha(number, pushes)

  # --- commands -------------------------------------------------------------------------

  def open(number) do
    PushedWorld.tick(@tick)
    PushedWorld.open(number)
    observe()
  end

  def push(number) do
    PushedWorld.tick(@tick)
    PushedWorld.change(number, :push)
    observe()
  end

  def comment(number) do
    PushedWorld.tick(@tick)
    PushedWorld.change(number, :comment)
    observe()
  end

  def turn(machine, on?) do
    PushedWorld.tick(@tick)
    flow = Process.get(:flows)[machine]

    case machine do
      :a -> PushedWorld.turn(flow, on?)
      :b -> :erpc.call(Process.get(:peer_node), PushedWorld, :turn, [flow, on?])
    end

    observe()
  end

  def look do
    PushedWorld.tick(@tick)
    :ok = HalC2.Flows.GitHubPoll.poll_now()
    observe()
  end

  def look_b do
    PushedWorld.tick(@tick)
    :ok = :erpc.call(Process.get(:peer_node), HalC2.Flows.GitHubPoll, :poll_now, [])
    observe()
  end

  defp observe do
    b = Process.get(:peer_node)
    %{a: a_flow, b: b_flow} = Process.get(:flows)
    armed_on = &Enum.any?(&1, fn entry -> elem(entry, 0) == &2 end)

    %{
      a: Enum.sort(PushedWorld.runs(a_flow)),
      b: Enum.sort(:erpc.call(b, PushedWorld, :runs, [b_flow])),
      b_asked: Map.get(PushedWorld.asks(), b, 0),
      armed: %{
        a: armed_on.(HalC2.Flows.Live.armed(:github), a_flow),
        b: armed_on.(:erpc.call(b, HalC2.Flows.Live, :armed, [:github]), b_flow)
      }
    }
  end
end

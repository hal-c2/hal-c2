defmodule HalC2.ProviderUpdatesPropTest do
  @moduledoc """
  Provider updates (`HalC2.ProviderUpdates`) and what waits for them, over three
  instances: `codex` and `claudeAgent` share one npm, `work` is a second Codex with its
  own. Installers run until the case lets them end; updates are asked for again meanwhile,
  their clients go away, their processes are killed, and the CLIs change outside HAL-C2.

  The promise: one update of an instance at a time and one per installer, the next queued
  and started when the one before it ends, however it ends. An update always ends, and its
  state says how: `succeeded` at the latest version, `unchanged` behind it or when the new
  Codex does not answer its check, `failed` when
  the installer fails or the update's process dies. A client that goes away changes
  nothing, not even how an update that dies later ends. A refresh drops a `failed` or
  `unchanged` that a provider now at its latest version contradicts, and no other state:
  not that of an update that ran while it read the providers. A provider start (`await/1`) waits exactly for
  the running updates of its driver, one instance after the other, never for a queued one
  or another driver's, and is let go as each ends. An installer whose update dies ends
  with it, and so do the programs it started. An MC that restarts shows each update that was
  queued or running as `failed`, knows of no other, and lets a new one of any instance start.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderUpdates

  @moduletag timeout: :infinity

  @instances ["codex", "claudeAgent", "work"]
  @drivers %{"codex" => "codex", "work" => "codex", "claudeAgent" => "claudeAgent"}
  @latest "9.9.9"

  # A queued update tries again for its installer after up to eight seconds (`:global`);
  # a receipt later than this fails the case instead of hanging it.
  @receipt_ms 30_000

  # An installer still running this long after its update was killed is left running.
  @left_s 10

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "an update always ends and says how, and provider starts wait exactly for it",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            handler = start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            left = end_case(handler)

            (result == :ok and left == [])
            |> when_fail(
              IO.puts([
                HalC2.Prop.report(cmds, history, state, result),
                "Installers left running after the case: #{inspect(left)}"
              ])
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start_case do
    HalC2.Prop.scratch_home("provider-updates")
    for instance <- @instances, do: install(instance)
    HalC2.Prop.put_env(:codex_command, [exe("codex")])
    HalC2.Prop.put_env(:claude_command, [exe("claudeAgent")])
    HalC2.Prop.put_env(:provider_compatibility, [])
    # The latest releases are known; nothing asks a registry.
    HalC2.Prop.put_env(:provider_update_checks, false)
    now = System.monotonic_time(:millisecond)

    for driver <- ["codex", "claudeAgent"],
        do: :persistent_term.put({ProviderUpdates, driver}, {@latest, now})

    HalC2.Prop.start_services([HalC2.Settings])

    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "work" => %{"driver" => "codex", "config" => %{"binaryPath" => exe("work")}}
        })
      )

    Process.put(:requesters, %{})
    Process.put(:waiters, %{})
    handler = {__MODULE__, make_ref()}
    events = for event <- [:state, :wait], do: [:hal_c2, :provider_updates, event]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.relay/4, self())
    handler
  end

  # Answers the installers the killed updates left running.
  defp end_case(handler) do
    # Their ends are recorded before the next case begins; a queued one's first, or it runs.
    for status <- ["queued", "running"], {instance, ^status} <- shown() do
      pid = owner(instance)
      Process.exit(pid, :kill)
      ended(instance, pid)
    end

    for {_, pid} <- Process.get(:waiters), do: Process.exit(pid, :kill)
    for {_, pid} <- Process.get(:requesters), do: Process.exit(pid, :kill)
    :telemetry.detach(handler)
    left = for prefix <- [prefix("codex"), prefix("work")], pid <- left(prefix), do: pid
    HalC2.Prop.stop_services()

    for instance <- @instances,
        key <- [:state, :offered],
        do: :persistent_term.erase({ProviderUpdates, instance, key})

    for driver <- ["codex", "claudeAgent"],
        do: :persistent_term.erase({ProviderUpdates, driver})

    left
  end

  # Waits for the installers of `prefix` and what they started to end, as the MC ends them
  # with their updates, and answers those it left running. The VM may end right after the
  # case, and with it whatever would still have ended them: one left running is let go by
  # its gates, so none waits on them for ever.
  defp left(prefix) do
    pids = prefix |> Path.join("pids") |> File.read!() |> String.split()

    if gone?(pids) do
      []
    else
      left = Enum.filter(pids, &File.exists?("/proc/#{&1}"))
      script = "exec 3<>up 4<>gate-claude 5<>gate-codex; echo >&4; echo >&5; exec sleep 1"
      System.cmd("sh", ["-c", script], cd: prefix)
      left
    end
  end

  defp gone?([]), do: true

  defp gone?(pids) do
    args = [@left_s, "tail", "-s", "0.05", "-f", "/dev/null" | Enum.map(pids, &"--pid=#{&1}")]
    match?({_, 0}, System.cmd("timeout", Enum.map(args, &to_string/1)))
  end

  @doc false
  def relay([_, _, :state], _, %{instance: instance, status: status}, test),
    do: send(test, {:state, instance, status})

  def relay([_, _, :wait], _, %{instance: instance}, test),
    do: send(test, {:wait, self(), instance})

  # --- fakes --------------------------------------------------------------------------

  defp prefix("work"), do: Path.join(Application.get_env(:hal_c2, :home), "own")
  defp prefix(_shared), do: Path.join(Application.get_env(:hal_c2, :home), "shared")

  defp cli("claudeAgent"), do: {"claude", "@anthropic-ai/claude-code", "%s (Claude Code)"}
  defp cli(_codex), do: {"codex", "@openai/codex", "codex-cli %s"}

  defp exe(instance), do: Path.join([prefix(instance), "bin", elem(cli(instance), 0)])
  defp version_file(instance), do: exe(instance) <> ".version"
  defp held(instance), do: exe(instance) <> ".held"
  defp mute(instance), do: exe(instance) <> ".mute"
  defp current?(instance), do: File.read!(version_file(instance)) == @latest

  # A global npm install of the instance's CLI, and the npm beside it: it starts a program
  # of its own, says it is `up`, waits to be told how to end (its CLI's `gate`, as a killed
  # one may still be ending while the next runs) and ends so. `pids` lists both. The one
  # read of the CLI's version that finds `held` says it `asked` and answers what it is told.
  # Codex's app-server lists a model, unless the CLI is `mute`.
  defp install(instance) do
    {name, package, format} = cli(instance)
    prefix = prefix(instance)
    real = Path.join([prefix, "lib/node_modules", package, "bin", name])
    File.mkdir_p!(Path.dirname(real))
    File.mkdir_p!(Path.join(prefix, "bin"))
    File.write!(version_file(instance), "0.1.0")

    File.write!(real, """
    #!/bin/sh
    if [ #{name} = codex ] && [ "$1" != --version ] && [ ! -e '#{mute(instance)}' ]; then
      while read -r line; do
        id=${line#*'"id":'}; id=${id%%[!0-9]*}
        case "$line" in
          *'"initialize"'*) echo '{"id":'"$id"',"result":{"userAgent":"fake"}}' ;;
          *'"model/list"'*) echo '{"id":'"$id"',"result":{"data":[{"id":"m","model":"m"}]}}' ;;
          *'"id":'*) echo '{"id":'"$id"',"error":{"code":-32601,"message":"not here"}}' ;;
        esac
      done
      exit 0
    fi
    [ "$1" = --version ] || exit 1
    if rm '#{held(instance)}' 2>/dev/null
    then echo asked > '#{prefix}/asked'; read v < '#{prefix}/answer'
    else v=$(cat '#{version_file(instance)}'); fi
    echo "#{String.replace(format, "%s", "$v")}"
    """)

    File.chmod!(real, 0o755)
    File.ln_s!(real, exe(instance))
    npm = Path.join(prefix, "bin/npm")

    unless File.exists?(npm) do
      {_, 0} =
        System.cmd(
          "mkfifo",
          for(pipe <- ~w(up gate-claude gate-codex asked answer), do: Path.join(prefix, pipe))
        )

      File.write!(Path.join(prefix, "pids"), "")

      File.write!(npm, """
      #!/bin/sh
      sleep 60 &
      echo $$ $! >> '#{prefix}/pids'
      case "$*" in *claude-code*) cli=claude ;; *) cli=codex ;; esac
      echo $$ $! > '#{prefix}/up'
      read how < '#{prefix}/gate-'"$cli"
      kill $!
      case "$how" in
        installs) printf %s '#{@latest}' > '#{prefix}/bin/'"$cli.version" ;;
        fails) echo "npm error" >&2; exit 1 ;;
      esac
      """)

      File.chmod!(npm, 0o755)
    end
  end

  # --- the model ----------------------------------------------------------------------

  # running: the instances whose installer runs. queued: the one waiting for the shared
  # installer. left: those whose client went away. ended: how each one's last update ended.
  # current: whether each is at the latest version. mute: the Codex CLIs that do not
  # answer their check. waiters: a start's driver and the
  # instance whose update it waits for.
  def initial_state do
    %{
      next: 0,
      running: [],
      queued: nil,
      left: [],
      ended: %{},
      current: Map.new(@instances, &{&1, false}),
      mute: [],
      waiters: %{}
    }
  end

  def command(state) do
    asked = asked(state)
    overtakable = Enum.filter(@instances, &overtakable?(state, &1))

    frequency(
      [
        {5, {:call, __MODULE__, :update, [state.next, elements(@instances)]}},
        {4, {:call, __MODULE__, :await, [state.next, elements(["codex", "claudeAgent"])]}},
        {2, {:call, __MODULE__, :outside, [elements(@instances), boolean()]}},
        {1, {:call, __MODULE__, :mute, [elements(["codex", "work"]), boolean()]}},
        {2, {:call, __MODULE__, :refresh, []}},
        {if(asked == [], do: 1, else: 2), {:call, __MODULE__, :restart, []}}
      ] ++
        if(state.running == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :finish, [elements(state.running), how()]}}
          ]
        ) ++
        if(asked == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :crash, [elements(asked)]}}
          ]
        ) ++
        if(asked -- state.left == [],
          do: [],
          else: [{2, {:call, __MODULE__, :leave, [elements(asked -- state.left)]}}]
        ) ++
        if(overtakable == [],
          do: [],
          else: [{3, {:call, __MODULE__, :overtaken, [elements(overtakable), how()]}}]
        ) ++
        if(state.waiters == %{},
          do: [],
          else: [{1, {:call, __MODULE__, :abandon, [elements(Map.keys(state.waiters))]}}]
        )
    )
  end

  defp how, do: elements([:installs, :changes_nothing, :fails])

  # Whether a refresh would look at how the instance's update ended, and another could run
  # to its end before the refresh has read the providers.
  defp overtakable?(state, instance) do
    state.ended[instance] in ["failed", "unchanged"] and not state.current[instance] and
      not Enum.any?(asked(state), &(prefix_of(&1) == prefix_of(instance)))
  end

  defp asked(state), do: state.running ++ List.wrap(state.queued)

  def precondition(state, {:call, _, op, [n, _]}) when op in [:update, :await],
    do: n == state.next

  def precondition(state, {:call, _, :finish, [instance, _]}), do: instance in state.running

  def precondition(state, {:call, _, :crash, [instance]}), do: instance in asked(state)

  def precondition(state, {:call, _, :leave, [instance]}),
    do: instance in asked(state) and instance not in state.left

  def precondition(state, {:call, _, :overtaken, [instance, _]}),
    do: overtakable?(state, instance)

  def precondition(state, {:call, _, :abandon, [w]}), do: Map.has_key?(state.waiters, w)
  def precondition(_state, _call), do: true

  def next_state(state, _, {:call, _, :update, [n, instance]}) do
    state = %{state | next: n + 1}

    cond do
      instance in asked(state) -> state
      Enum.any?(state.running, &(prefix_of(&1) == prefix_of(instance))) -> queue(state, instance)
      true -> run(state, instance)
    end
  end

  def next_state(state, _, {:call, _, :finish, [instance, how]}) do
    state = if how == :installs, do: put_in(state.current[instance], true), else: state

    status =
      cond do
        how == :fails -> "failed"
        instance in state.mute -> "unchanged"
        state.current[instance] -> "succeeded"
        true -> "unchanged"
      end

    ends(state, instance, status)
  end

  def next_state(state, _, {:call, _, :crash, [instance]}), do: ends(state, instance, "failed")

  def next_state(state, _, {:call, _, :leave, [instance]}),
    do: %{state | left: [instance | state.left]}

  def next_state(state, _, {:call, _, :outside, [instance, current]}),
    do: put_in(state.current[instance], current)

  def next_state(state, _, {:call, _, :mute, [instance, mute?]}) do
    muted = List.delete(state.mute, instance)
    %{state | mute: if(mute?, do: [instance | muted], else: muted)}
  end

  def next_state(state, _, {:call, _, :refresh, []}) do
    stale? = fn {instance, status} -> status != "succeeded" and state.current[instance] end
    %{state | ended: Map.reject(state.ended, stale?)}
  end

  # What waited for an update was a process of the MC that stopped.
  def next_state(state, _, {:call, _, :restart, []}) do
    ended = Map.new(asked(state), &{&1, "failed"})
    %{state | running: [], queued: nil, left: [], waiters: %{}, ended: ended}
  end

  # The refresh drops what it would have, except how the update that overtook it ended.
  def next_state(state, _, {:call, _, :overtaken, [instance, how]}) do
    refreshed = next_state(state, nil, {:call, __MODULE__, :refresh, []})
    next_state(run(refreshed, instance), nil, {:call, __MODULE__, :finish, [instance, how]})
  end

  def next_state(state, _, {:call, _, :await, [w, driver]}) do
    state = %{state | next: w + 1}
    wait(state, w, for(i <- @instances, @drivers[i] == driver, do: i))
  end

  def next_state(state, _, {:call, _, :abandon, [w]}),
    do: %{state | waiters: Map.delete(state.waiters, w)}

  defp prefix_of("work"), do: :own
  defp prefix_of(_), do: :shared

  defp queue(state, instance),
    do: %{state | queued: instance, ended: Map.delete(state.ended, instance)}

  # One already at the latest version needs no installer.
  defp run(state, instance) do
    if state.current[instance],
      do: put_in(state.ended[instance], "succeeded"),
      else: %{
        state
        | running: [instance | state.running],
          ended: Map.delete(state.ended, instance)
      }
  end

  defp ends(state, instance, status) do
    ran? = instance in state.running
    state = %{state | left: List.delete(state.left, instance)}
    state = %{state | running: List.delete(state.running, instance)}
    state = put_in(state.ended[instance], status)

    # `work` is the only instance a start still looks at after another's.
    state =
      Enum.reduce(state.waiters, state, fn
        {w, ^instance}, state ->
          state = %{state | waiters: Map.delete(state.waiters, w)}
          if instance == "codex", do: wait(state, w, ["work"]), else: state

        _, state ->
          state
      end)

    cond do
      not ran? -> %{state | queued: nil}
      state.queued != nil and prefix_of(instance) == :shared -> promote(state)
      true -> state
    end
  end

  defp promote(%{queued: next} = state) do
    state = run(%{state | queued: nil}, next)
    # Its client may have left while it was queued; one that ended at once has none.
    if next in state.running, do: state, else: %{state | left: List.delete(state.left, next)}
  end

  defp wait(state, w, instances) do
    case Enum.find(instances, &(&1 in state.running)) do
      nil -> state
      instance -> put_in(state.waiters[w], instance)
    end
  end

  # Every command answers what it saw itself and the status each instance shows.
  def postcondition(state, call, {seen, shown}) do
    next = next_state(state, nil, call)
    seen == expected(state, next, call) and shown == Map.new(@instances, &{&1, status(next, &1)})
  end

  def postcondition(_state, _call, _stuck), do: false

  defp status(state, instance) do
    cond do
      instance in state.running -> "running"
      instance == state.queued -> "queued"
      true -> state.ended[instance]
    end
  end

  defp expected(state, _next, {:call, _, :update, [_n, instance]}),
    do: if(instance in asked(state), do: :refused, else: :taken)

  defp expected(_state, next, {:call, _, :await, [w, _driver]}),
    do: Map.get(next.waiters, w, :returned)

  # What each start waiting for the ended update did: returned, or waits for another.
  defp expected(state, next, {:call, _, op, [instance | _]}) when op in [:finish, :crash],
    do: for({w, ^instance} <- state.waiters, into: %{}, do: {w, next.waiters[w] || :returned})

  defp expected(_state, _next, _call), do: :ok

  # --- the commands -------------------------------------------------------------------

  def update(n, instance) do
    test = self()

    pid =
      spawn(fn ->
        input = %{"provider" => @drivers[instance], "instanceId" => instance}
        send(test, {:answered, n, ProviderUpdates.update(input)})
      end)

    seen =
      receive do
        {:answered, ^n, {:error, %{"reason" => "An update is already" <> _}}} -> :refused
        {:state, ^instance, "queued"} -> :taken
        {:state, ^instance, "running"} -> started(instance)
      after
        @receipt_ms -> :no_receipt
      end

    if seen == :taken,
      do: Process.put(:requesters, Map.put(Process.get(:requesters), instance, pid))

    {seen, shown()}
  end

  # Until its installer runs, or it ended without one.
  defp started(instance) do
    if current?(instance),
      do: ended(instance, owner(instance)),
      else: installing(instance, pipe(instance, "cat \"$0/up\""))
  end

  defp installing(instance, {pids, 0}) do
    Process.put({:npm, instance}, String.split(pids))
    :taken
  end

  defp installing(_instance, stuck), do: stuck

  def finish(instance, how) do
    pid = owner(instance)
    next = behind(instance)
    Process.delete({:npm, instance})
    {_, 0} = pipe(instance, "echo #{how} > \"$0/gate-#{elem(cli(instance), 0)}\"")
    ended(instance, pid)
    {woken(instance), shown_after(next)}
  end

  def crash(instance) do
    pid = owner(instance)
    next = behind(instance)
    Process.exit(pid, :kill)
    ended(instance, pid)
    # Its installer, if it had one, ends with it, and what that started.
    ended? = gone?(Process.delete({:npm, instance}) || [])
    {if(ended?, do: woken(instance), else: :left_running), shown_after(next)}
  end

  # The client that asked goes away.
  def leave(instance) do
    stop(Process.get(:requesters)[instance])
    {:ok, shown()}
  end

  def outside(instance, current) do
    File.write!(version_file(instance), if(current, do: @latest, else: "0.1.0"))
    {:ok, shown()}
  end

  # Its CLI stops answering its app-server's calls, or answers again.
  def mute(instance, mute?) do
    if mute?, do: File.write!(mute(instance), ""), else: File.rm(mute(instance))
    {:ok, shown()}
  end

  # What a refresh by hand asks of the updates.
  def refresh do
    ProviderUpdates.reread_versions(@instances)
    ProviderUpdates.retire_ended(@instances)
    {:ok, shown()}
  end

  # The MC stops where it is, so nothing of it records an end, and starts again.
  def restart do
    under_way =
      for status <- ["queued", "running"], {instance, ^status} <- shown() do
        pid = owner(instance)
        {:parent, observer} = Process.info(pid, :parent)
        for stopped <- [observer, pid], do: stop(stopped)
        true = gone?(Process.delete({:npm, instance}) || [])
        instance
      end

    for {_, pid} <- Process.get(:waiters), do: stop(pid)
    Process.put(:waiters, %{})
    for i <- @instances, do: :persistent_term.erase({ProviderUpdates, i, :state})
    :ignore = ProviderUpdates.start_cut_off()
    for instance <- under_way, do: assert_received({:state, ^instance, "failed"})
    {:ok, shown()}
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    down(ref)
  end

  # A refresh that has looked at how `instance`'s last update ended still reads the
  # providers while another update runs and ends; the version it reads is the latest.
  def overtaken(instance, how) do
    ProviderUpdates.reread_versions(@instances)
    File.write!(held(instance), "")
    {_, ref} = spawn_monitor(fn -> ProviderUpdates.retire_ended(@instances) end)
    {"asked\n", 0} = pipe(instance, "cat \"$0/asked\"")
    {taken, _} = update(make_ref(), instance)
    {woken, _} = finish(instance, how)
    {_, 0} = pipe(instance, "echo #{@latest} > \"$0/answer\"")
    down(ref)
    {if(taken == :taken and woken == %{}, do: :ok, else: {taken, woken}), shown()}
  end

  def await(w, driver) do
    test = self()

    pid =
      spawn(fn ->
        :ok = ProviderUpdates.await(driver)
        send(test, {:awaited, w})
      end)

    seen = waits(w, pid)
    if is_binary(seen), do: Process.put(:waiters, Map.put(Process.get(:waiters), w, pid))
    {seen, shown()}
  end

  def abandon(w) do
    {pid, waiters} = Map.pop(Process.get(:waiters), w)
    Process.put(:waiters, waiters)
    Process.exit(pid, :kill)
    {:ok, shown()}
  end

  # What start `w` does next: it returns, or says whose update it waits for.
  defp waits(w, pid) do
    receive do
      {:awaited, ^w} -> :returned
      {:wait, ^pid, instance} -> tap(instance, &Process.put({:on, w}, &1))
    after
      @receipt_ms -> :no_receipt
    end
  end

  # What each start that waited for `instance` did once its update ended. One that
  # waited for another says nothing, and is caught as it is asked next if it returned.
  defp woken(instance) do
    for {w, pid} <- Process.get(:waiters), Process.get({:on, w}) == instance, into: %{} do
      seen = waits(w, pid)
      if seen == :returned, do: Process.put(:waiters, Map.delete(Process.get(:waiters), w))
      {w, seen}
    end
  end

  # Waits until an update said how it ended, its process is gone and its instance free.
  defp ended(instance, pid) do
    ref = Process.monitor(pid)

    receive do
      {:state, ^instance, status} when status in ["succeeded", "unchanged", "failed"] -> :ok
    after
      @receipt_ms -> raise "#{instance}'s update never ended"
    end

    down(ref)
    lock = {{ProviderUpdates, :instance, instance}, self()}
    true = :global.set_lock(lock, [node()], 10)
    :global.del_lock(lock, [node()])
    :taken
  end

  defp down(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @receipt_ms -> raise "a process never ended"
    end
  end

  # The instance whose update is queued behind `instance`'s. Asked before that one is let
  # end: from then on the queued one may have its turn at any moment.
  defp behind(instance) do
    other = %{"codex" => "claudeAgent", "claudeAgent" => "codex"}[instance]
    if other && shown()[other] == "queued", do: other
  end

  # The statuses once `next`, the update that was queued if any, has its turn.
  defp shown_after(nil), do: shown()

  defp shown_after(next) do
    receive do
      {:state, ^next, "running"} -> :taken = started(next)
    after
      @receipt_ms -> raise "#{next}'s queued update never had its turn"
    end

    shown()
  end

  # What clients are shown.
  defp shown do
    Map.new(@instances, fn instance ->
      entry = %{"driver" => @drivers[instance], "instanceId" => instance}
      {instance, ProviderUpdates.put_state(entry)["updateState"]["status"]}
    end)
  end

  defp owner(instance), do: :persistent_term.get({ProviderUpdates, instance, :state}, %{})[:owner]

  # A pipe nobody opens at the other end stops the case, not the run.
  defp pipe(instance, script),
    do: System.cmd("timeout", ["30", "sh", "-c", script, prefix(instance)])
end

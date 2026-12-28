defmodule HalC2.RunUsePropTest do
  @moduledoc """
  What `HalC2.RunUse` marks on two threads, over any run of agent programs starting and
  ending (told of or not), samples of what each uses, and the sampler starting anew.

  A resource of a program is heavy when, of the last two samples in a row that agree, both
  are over its line. A thread shows what is heavy in any of its running programs, with what
  was used as it became so. It is written only when that changes, a mark goes with its
  program (at once when its end was told, else at the next sample) and with the sampler that
  measured it, and samples are scheduled only while an agent runs.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{RunUse, Store, Streams, Subprocess}
  alias HalC2.Test.AgentUse

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @threads ["t1", "t2"]
  @interval 15_000
  # Of 8 cores and 32 GiB: `HalC2.RunUse.Level`'s lines.
  @lines %{"cpu" => 4, "memory" => 8}

  property "a thread shows what its agents keep using a lot of, and only a change is written",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("run-use")

            HalC2.Prop.start_services([
              {Store, path: Store.home_path()},
              Streams,
              HalC2.Shell,
              {Registry, keys: :duplicate, name: Subprocess.Threads},
              RunUse
            ])

            for id <- @threads, do: commit(id)
            Process.put(:machine, %{at: 0, cpu: %{}})
            put(%{})
            {history, state, result} = run_commands(__MODULE__, cmds)
            AgentUse.clear()
            # What this process listed links it to the registry that stops here.
            for thread <- @threads, do: Registry.unregister(Subprocess.Threads, thread)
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

  # `programs`: pid => its thread, whether the sampler has read it, and its samples since the
  # sampler began, newest first. `ended` are those whose end the sampler has not seen, `shown`
  # what each thread says, and `armed` whether a sample is scheduled.
  def initial_state,
    do: %{
      next: 5_000_001,
      programs: %{},
      ended: %{},
      shown: Map.new(@threads, &{&1, nil}),
      armed: true
    }

  def command(state) do
    running = Map.keys(state.programs)

    frequency(
      [
        {2, {:call, __MODULE__, :start, [state.next, oneof(@threads)]}},
        {1, {:call, __MODULE__, :restart, []}},
        {12, {:call, __MODULE__, :sample, [uses(running)]}}
      ] ++
        for(
          pid <- running,
          do: {1, {:call, __MODULE__, :stop, [pid, state.programs[pid].thread, boolean()]}}
        )
    )
  end

  defp uses(running) do
    let used <- for(pid <- running, do: {pid, use()}), do: Map.new(used)
  end

  # Mostly well over or under, as streaks are what matters, and now and then on the line.
  defp use do
    let {cores, gib} <- {level(4, 8), level(8, 32)} do
      %{"cpu" => cores, "memory" => gib}
    end
  end

  defp level(line, all), do: oneof([1, line, line + 1, integer(line + 1, all)])

  def precondition(state, {:call, _, :sample, [use]}),
    do: Enum.sort(Map.keys(use)) == Enum.sort(Map.keys(state.programs))

  def precondition(state, {:call, _, :stop, [pid, thread, _]}),
    do: match?(%{^pid => %{thread: ^thread}}, state.programs)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :start, [pid, thread]}) do
    program = %{thread: thread, read?: false, samples: []}
    %{state | next: pid + 1, programs: Map.put(state.programs, pid, program), armed: true}
  end

  def next_state(state, _result, {:call, _, :stop, [pid, _thread, told?]}) do
    {program, programs} = Map.pop!(state.programs, pid)
    state = %{state | programs: programs, ended: Map.put(state.ended, pid, program)}
    if told? and Enum.any?(state.shown, &elem(&1, 1)), do: seen(state), else: state
  end

  def next_state(state, _result, {:call, _, :sample, [use]}) do
    programs =
      Map.new(state.programs, fn {pid, program} ->
        # What was used since the last read is known from the second read on.
        used = if program.read?, do: use[pid], else: Map.delete(use[pid], "cpu")
        {pid, %{program | read?: true, samples: [used | program.samples]}}
      end)

    seen(%{state | programs: programs, armed: programs != %{}})
  end

  def next_state(state, _result, {:call, _, :restart, []}) do
    programs = Map.new(state.programs, fn {pid, p} -> {pid, %{p | read?: false, samples: []}} end)
    seen(%{state | programs: programs, armed: true})
  end

  defp seen(state) do
    shown =
      Map.new(@threads, fn thread ->
        marks =
          for {_, %{thread: ^thread} = program} <- state.programs,
              {resource, line} <- @lines,
              used = heavy(Enum.map(program.samples, & &1[resource]), line),
              do: {resource, used}

        marks = marks |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.new(&most/1)
        {thread, if(marks != %{}, do: marks)}
      end)

    %{state | shown: shown, ended: %{}}
  end

  defp most({resource, used}), do: {resource, Enum.max(used)}

  # What was used as the resource became heavy, nil when it is not: the later of the first two
  # samples in a row over the line since the last two in a row that were not.
  defp heavy(newest_first, line) do
    pairs = Enum.zip(newest_first, Enum.drop(newest_first, 1))

    pairs
    |> Enum.take_while(fn {later, earlier} ->
      not (calm?(later, line) and calm?(earlier, line))
    end)
    |> Enum.filter(fn {later, earlier} -> over?(later, line) and over?(earlier, line) end)
    |> List.last({nil, nil})
    |> elem(0)
  end

  defp over?(used, line), do: used != nil and used > line
  defp calm?(used, line), do: used != nil and used <= line

  def postcondition(state, call, {before, now, armed?}) do
    model = next_state(state, nil, call)

    changed = Enum.filter(@threads, &(state.shown[&1] != model.shown[&1]))
    written = Enum.filter(@threads, &(elem(now[&1], 0) != elem(before[&1], 0)))

    # `ended` programs are shown until the sampler hears of them, as they were. The
    # sequence is all streams' together: one write for each thread that changed.
    armed? == model.armed and
      Enum.all?(@threads, &(used(elem(now[&1], 1)) == model.shown[&1])) and
      written == changed and last(now) - last(before) == length(changed)
  end

  defp last(marks), do: marks |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.max()

  defp used(nil), do: nil

  defp used(mark) do
    Map.new(mark, fn
      {"cpu", %{"used" => used, "total" => 8}} -> {"cpu", round(used)}
      {"memory", %{"used" => used}} -> {"memory", div(used, AgentUse.gib())}
    end)
  end

  def start(pid, thread) do
    around(fn ->
      put(Map.put(machine().cpu, pid, {0, 1}))
      Subprocess.list(thread, pid)
    end)
  end

  def stop(pid, thread, told?) do
    around(fn ->
      put(Map.delete(machine().cpu, pid))
      Subprocess.unlist(thread, pid)
      if told?, do: RunUse.ended()
    end)
  end

  def sample(use) do
    around(fn ->
      cpu =
        Map.new(machine().cpu, fn {pid, {ms, _gib}} ->
          {pid, {ms + use[pid]["cpu"] * @interval, use[pid]["memory"]}}
        end)

      Process.put(:machine, %{machine() | at: machine().at + @interval})
      put(cpu)
      send(RunUse, :sample)
    end)
  end

  def restart do
    around(fn ->
      # The rows the marks are read from at boot.
      for id <- @threads, do: :ok = Streams.flush_shell(id)
      HalC2.Shell.query(mc: :local, kind: "thread")
      :ok = HalC2.Prop.restart_service(RunUse)
    end)
  end

  defp around(act) do
    before = marks()
    act.()
    # Answered after what was sent before it is done with, writes too.
    %{timer: timer} = :sys.get_state(RunUse)
    {before, marks(), timer != nil}
  end

  defp marks do
    Map.new(@threads, fn id ->
      server = Streams.ensure(id)
      thread = HalC2.StreamState.get(Streams.Server.state(server), "thread")[id]
      {id, {Streams.Server.sequence(server), thread["heavyUse"]}}
    end)
  end

  defp machine, do: Process.get(:machine)

  defp put(cpu) do
    machine = %{machine() | cpu: cpu}
    Process.put(:machine, machine)
    dir = Path.join(HalC2.Paths.data_dir(), "agent-use")

    programs =
      for {pid, {ms, gib}} <- cpu,
          do: %{pid: pid, scope: nil, cpu: ms, memory: gib * AgentUse.gib(), processes: 1}

    AgentUse.put(dir, machine.at, programs)
  end

  defp commit(id) do
    at = "2026-12-01T10:00:00.000Z"

    thread = %{
      "id" => id,
      "projectId" => "p1",
      "title" => id,
      "createdAt" => at,
      "updatedAt" => at,
      "deletedAt" => nil,
      "archivedAt" => nil,
      "lineage" => %{"rootThreadId" => id}
    }

    {:ok, _} = Streams.commit(id, :thread, [{"thread", id, HalC2.Patch.diff(%{}, thread)}])
    :ok = Streams.flush_shell(id)
  end
end

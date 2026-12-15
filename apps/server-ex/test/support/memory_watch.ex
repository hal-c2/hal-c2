defmodule HalC2.Test.MemoryWatch do
  @moduledoc """
  Names what holds a test run's memory once it grows.

  CI runs the suite in a memory-capped cgroup, so a run that grows without bound
  is killed by the kernel instead of starving the runner, which took the job's log
  with it (hal-c2#2675). Every few seconds this reads the VM's memory; each time it
  passes the next mark (`marks` from `start/1`, by default 2 GiB and every GiB past
  it) it prints the VM's memory by kind and the processes holding the most memory or
  the longest mailboxes, with what they run, so the log names what grew before the
  kernel ends the run.
  """

  @interval 5_000
  @gib 1024 * 1024 * 1024
  @top 8

  @doc "Called once from test_helper.exs. `marks` is `{first, step}` in bytes."
  def start(marks \\ {2 * @gib, @gib}), do: HalC2.Pump.spawn(__MODULE__, marks)

  @doc false
  def step(marks, :start), do: wait(marks)

  def step({_, every} = marks, :timeout) do
    total = :erlang.memory(:total)

    case passed(marks, total) do
      nil ->
        wait(marks)

      next ->
        IO.puts(:stderr, report(total))
        wait({next, every})
    end
  end

  @doc "The mark after `total` once `total` has reached `mark`, else nil."
  def passed({mark, every}, total) when total >= mark,
    do: mark + every * (div(total - mark, every) + 1)

  def passed(_, _), do: nil

  defp wait(marks), do: {:receive, %{}, @interval, marks}

  @doc "What the VM holds: its memory by kind and the biggest processes."
  def report(total) do
    kinds =
      for {kind, bytes} <- :erlang.memory(),
          kind in [:processes, :binary, :ets, :code, :atom],
          do: "#{kind}=#{mib(bytes)}"

    infos =
      for pid <- Process.list(),
          info =
            Process.info(pid, [
              :memory,
              :message_queue_len,
              :registered_name,
              :initial_call,
              :current_function,
              :dictionary
            ]),
          info != nil,
          do: {pid, info}

    by_memory = Enum.take(Enum.sort_by(infos, fn {_, i} -> -i[:memory] end), @top)

    by_queue =
      infos
      |> Enum.filter(fn {_, i} -> i[:message_queue_len] > 0 end)
      |> Enum.sort_by(fn {_, i} -> -i[:message_queue_len] end)
      |> Enum.take(@top)

    Enum.join(
      [
        "\nMemoryWatch: the VM holds #{mib(total)} (#{Enum.join(kinds, " ")}), " <>
          "#{length(infos)} processes, #{length(Port.list())} ports. Biggest processes:"
        | Enum.map(by_memory, &line/1)
      ] ++
        if(by_queue == [], do: [], else: ["Longest mailboxes:" | Enum.map(by_queue, &line/1)]),
      "\n"
    )
  end

  defp line({pid, i}) do
    name = if i[:registered_name] == [], do: "", else: " #{inspect(i[:registered_name])}"
    started = Keyword.get(i[:dictionary], :"$initial_call", i[:initial_call])

    "  #{inspect(pid)}#{name} memory=#{mib(i[:memory])} queue=#{i[:message_queue_len]} " <>
      "started=#{mfa(started)} in=#{mfa(i[:current_function])}"
  end

  defp mfa({m, f, a}), do: "#{inspect(m)}.#{f}/#{a}"
  defp mfa(other), do: inspect(other)

  defp mib(bytes), do: "#{div(bytes, 1024 * 1024)}M"
end

defmodule HalC2.Test.TraceFormatter do
  @moduledoc """
  An ExUnit formatter that notes each test as it starts and ends in the file
  `HAL_C2_TEST_TRACE` names, one tab-separated line each:

      seed <seed>
      start <unix seconds> <file>:<line> <module> <test>
      done <unix seconds> <ms> <passed|failed|invalid> <file>:<line> <module> <test>

  The seed comes first, so a lost run's order can be replayed with `--seed`. Excluded
  and skipped tests, which never run, are left out.

  `test_helper.exs` adds it when the variable is set, as CI's scenario shards do. A run
  that never ends prints nothing of its own, so `.github/scripts/mc-capped.sh` reads the
  file when it stops one: the tests started and not done are what the run was stuck in.
  It only listens, so the suite runs as it would without it.
  """

  use GenServer

  @doc "The file `HAL_C2_TEST_TRACE` names, or nil."
  def path do
    case System.get_env("HAL_C2_TEST_TRACE", "") do
      "" -> nil
      path -> path
    end
  end

  def init(config) do
    File.mkdir_p!(Path.dirname(path()))
    file = File.open!(path(), [:append, :utf8])
    note(file, ["seed", Integer.to_string(config[:seed])])
    {:ok, file}
  end

  def handle_cast({:test_started, %ExUnit.Test{state: nil} = test}, file) do
    note(file, ["start", now(), where(test), inspect(test.module), name(test)])
    {:noreply, file}
  end

  def handle_cast({:test_finished, %ExUnit.Test{state: state} = test}, file)
      when state == nil or elem(state, 0) in [:failed, :invalid] do
    ms = Integer.to_string(div(test.time, 1000))
    note(file, ["done", now(), ms, state(state), where(test), inspect(test.module), name(test)])
    {:noreply, file}
  end

  def handle_cast(_event, file), do: {:noreply, file}

  defp note(file, fields), do: IO.write(file, [Enum.intersperse(fields, "\t"), "\n"])

  defp now, do: Integer.to_string(System.os_time(:second))
  defp where(test), do: "#{Path.relative_to_cwd(test.tags.file)}:#{test.tags.line}"
  defp name(test), do: test.name |> Atom.to_string() |> String.replace(~r/[\t\n]/, " ")

  defp state(nil), do: "passed"
  defp state({state, _}), do: Atom.to_string(state)
end

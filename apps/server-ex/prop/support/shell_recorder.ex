defmodule HalC2.Prop.ShellRecorder do
  @moduledoc """
  A stand-in for `HalC2.Shell` in the property tests in `prop/`: registered under its
  name, it keeps every row a stream puts (`HalC2.Shell.put_row/2`) and answers
  `HalC2.Shell.sync/0`, so a test sees each row a stream pushed, without the shell's
  provider probes and peers. `take/2` hands over and forgets one stream's rows.
  """

  @doc "Starts the recorder under `HalC2.Shell`'s name."
  def start do
    pid = spawn(fn -> loop(%{}) end)
    Process.register(pid, HalC2.Shell)
    pid
  end

  @doc "The rows `stream` put since the last take, oldest first, as `{kind, row}`."
  def take(pid, stream) do
    ref = Process.monitor(pid)
    send(pid, {:take, stream, self(), ref})

    receive do
      {^ref, rows} ->
        Process.demonitor(ref, [:flush])
        rows

      {:DOWN, ^ref, _, _, reason} ->
        exit({:shell_recorder_down, reason})
    end
  end

  defp loop(rows) do
    receive do
      {:"$gen_cast", {:put_row, stream, kind_row}} ->
        loop(Map.update(rows, stream, [kind_row], &[kind_row | &1]))

      {:"$gen_call", from, :sync} ->
        GenServer.reply(from, :ok)
        loop(rows)

      {:take, stream, caller, ref} ->
        send(caller, {ref, rows |> Map.get(stream, []) |> Enum.reverse()})
        loop(Map.delete(rows, stream))
    end
  end
end

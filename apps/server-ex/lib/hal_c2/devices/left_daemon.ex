defmodule HalC2.Devices.LeftDaemon do
  @moduledoc """
  The agent-device daemon an earlier MC of this home left running, by the record it keeps in
  its state directory (`daemon.json`). It is told apart from every other process before it is
  stopped: the record is of this very directory (a copied home brings the record of the home
  it came from), and the process it names is still the one that wrote it, by its start time
  and by running from an agent-device package. No live MC owns such a daemon, since one MC
  runs per home (`HalC2.HomeLock`).
  """

  alias HalC2.Devices

  @file_name "daemon.json"
  @package "/node_modules/agent-device/"

  @doc "The file a daemon with `state_dir` records itself in."
  def file(state_dir), do: Path.join(state_dir, @file_name)

  @doc """
  What `state_dir` records: `:none` when it names no process that still runs,
  `{:running, version}` for a daemon of its own, or `{:unsure, why}`, whose process is not
  to be touched.
  """
  # A file of the MC's own data folder.
  # sobelow_skip ["Traversal.FileModule"]
  def find(state_dir) do
    with {:ok, text} <- File.read(file(state_dir)),
         {:ok, %{"pid" => pid} = record} when is_integer(pid) and pid > 1 <- JSON.decode(text),
         {:ours, true} <- {:ours, ours?(record["stateDir"], state_dir)} do
      process(record, Devices.run("ps", ps_args(pid), timeout: 5_000))
    else
      {:error, :enoent} -> :none
      {:ours, false} -> {:unsure, "its record is not of this folder"}
      _ -> {:unsure, "its record cannot be read"}
    end
  end

  defp ps_args(pid), do: ["-ww", "-o", "lstart=", "-o", "args=", "-p", "#{pid}"]

  defp ours?(recorded, state_dir),
    do: is_binary(recorded) and Path.expand(recorded) == Path.expand(state_dir)

  defp process(%{"pid" => pid} = record, %{code: 0, stdout: line}) do
    with start when is_binary(start) and byte_size(start) >= 20 <- record["processStartTime"],
         true <- String.starts_with?(String.trim(line), String.trim(start) <> " "),
         true <- String.contains?(line, @package) do
      {:running, record["version"]}
    else
      _ -> {:unsure, "process #{pid} is not known to be the daemon that was recorded"}
    end
  end

  # What `ps` answers for a process that is gone.
  defp process(_record, %{code: 1, stdout: "", stderr: ""}), do: :none
  defp process(%{"pid" => pid}, _failed), do: {:unsure, "process #{pid} cannot be looked up"}
end

defmodule HalC2.Diagnostics.Cgroup do
  @moduledoc """
  What a Linux container, or any other cgroup v2, leaves the MC of its machine
  (upstream #28261). In a container `/proc` still tells of the whole machine.

  The MC's own cgroup need not hold the limit: every cgroup above it counts too, and the
  tightest limit is what the MC gets. Without a limit, on cgroup v1 and off Linux, there
  is nothing here and the machine's own numbers stand.
  """

  @type t :: %{
          cpu: %{cpus: float, dir: Path.t()} | nil,
          memory: %{total: pos_integer, available: non_neg_integer} | nil
        }

  @doc "The limits on this process, read from the `proc` and `sys/fs/cgroup` under `root`."
  @spec limits(Path.t()) :: t
  def limits(root) do
    dirs = dirs(root)

    %{
      cpu: dirs |> Enum.flat_map(&cpu/1) |> Enum.min_by(& &1.cpus, fn -> nil end),
      memory: dirs |> Enum.flat_map(&memory/1) |> tightest()
    }
  end

  @doc "The CPU time the cgroup in `dir` has used, in microseconds, nil if it cannot be read."
  @spec cpu_used(Path.t()) :: non_neg_integer | nil
  def cpu_used(dir), do: field(dir, "cpu.stat", "usage_usec")

  # The process's cgroup and those above it. A container with a cgroup namespace sees its
  # own as the root; one without may be told a path it cannot see, and has the root then.
  defp dirs(root) do
    top = Path.join(root, "sys/fs/cgroup")

    with text when is_binary(text) <- contents(Path.join(root, "proc/self"), "cgroup"),
         [_, path] <- Regex.run(~r/^0::(.*)$/m, text) do
      path
      |> String.split("/", trim: true)
      |> Enum.reject(&(&1 == ".."))
      |> Enum.scan(top, &Path.join(&2, &1))
      |> then(&[top | &1])
    else
      _ -> []
    end
  end

  defp cpu(dir) do
    with text when is_binary(text) <- contents(dir, "cpu.max"),
         [quota, period] <- String.split(text),
         {quota, ""} <- Integer.parse(quota),
         {period, ""} when period > 0 <- Integer.parse(period),
         do: [%{cpus: quota / period, dir: dir}],
         else: (_ -> [])
  end

  # Files the kernel cached are dropped when the memory is needed, so they are free.
  defp memory(dir) do
    with total when is_integer(total) <- number(dir, "memory.max"),
         used when is_integer(used) <- number(dir, "memory.current") do
      cached = field(dir, "memory.stat", "inactive_file") || 0
      [%{total: total, available: max(total - max(used - cached, 0), 0)}]
    else
      _ -> []
    end
  end

  defp tightest([]), do: nil

  defp tightest(limits),
    do: %{
      total: limits |> Enum.map(& &1.total) |> Enum.min(),
      available: limits |> Enum.map(& &1.available) |> Enum.min()
    }

  defp field(dir, file, name) do
    with text when is_binary(text) <- contents(dir, file),
         [_, value] <- Regex.run(~r/^#{name} (\d+)$/m, text),
         do: String.to_integer(value),
         else: (_ -> nil)
  end

  # Nil for `max`, no limit, too.
  defp number(dir, file) do
    with text when is_binary(text) <- contents(dir, file),
         {number, _} <- Integer.parse(text),
         do: number,
         else: (_ -> nil)
  end

  # Reviewed: the kernel names the folder, and the file names are constants.
  # sobelow_skip ["Traversal.FileModule"]
  defp contents(dir, file) do
    case File.read(Path.join(dir, file)) do
      {:ok, text} -> text
      {:error, _} -> nil
    end
  end
end

defmodule HalC2.ReviewSandbox.Storage do
  @moduledoc """
  How much of this machine's disk a review in the built-in sandbox has filled. Nothing
  else bounds it: its agent writes to real folders, and all its programs print is kept in
  a file (`HalC2.Subprocess.Durable`).

  `HalC2.ReviewSandbox` measures a review as it opens (`measure/1`) and now and then after
  (`exceeded/2`), and closes one past what `limits/0` lets it add, or one it cannot
  measure. `du` misses what the agent hides from it, such as a file it deleted and still
  writes, so a disk about to be full ends a review as well.

  This finds a review that has filled too much; it does not keep one from doing so. What
  is written between two measurements, up to a minute apart, is only seen by the next.
  """

  @gib 1024 * 1024 * 1024
  @limits %{bytes: 5 * @gib, files: 500_000, free: 2 * @gib, measure_ms: 120_000}
  # Measuring may use a twentieth of one processor.
  @rest 20
  @pause_ms {2_000, 60_000}

  @type used :: %{bytes: non_neg_integer, files: non_neg_integer}

  @doc """
  The `:bytes` and `:files` a review may add, the `:free` bytes its disk keeps, and the
  `:measure_ms` one measurement may take. Tests set others as `:review_sandbox_storage`.
  """
  def limits, do: Map.merge(@limits, Application.get_env(:hal_c2, :review_sandbox_storage, %{}))

  @doc """
  What the review in `spec` (an `HalC2.AgentSandbox` spec) fills now. Raises, as
  `exceeded/2` does, when this machine cannot tell: no measurement is not an empty disk.
  """
  @spec measure(map) :: used
  def measure(spec) do
    folders = folders(spec)
    %{bytes: total(["--block-size=1" | folders]), files: total(["--inodes" | folders])}
  end

  @doc """
  Which limit the review in `spec` is past, having filled `before` as it opened:
  `"storage"`, `"disk"`, or nil.
  """
  @spec exceeded(map, used) :: String.t() | nil
  def exceeded(spec, before) do
    limits = limits()
    now = measure(spec)

    cond do
      now.bytes - before.bytes > limits.bytes -> "storage"
      now.files - before.files > limits.files -> "storage"
      free(folders(spec)) < limits.free -> "disk"
      true -> nil
    end
  end

  @doc "How long to wait after a measurement that took `ms`."
  @spec pause(non_neg_integer) :: pos_integer
  def pause(ms) do
    {least, most} = @pause_ms
    (ms * @rest) |> max(least) |> min(most)
  end

  # What the sandbox may write, and what its programs print. A folder not there yet
  # counts nothing.
  defp folders(spec),
    do: [spec.workspace | spec.writable] ++ HalC2.Subprocess.Durable.folders(spec.thread_id)

  # Ends with 1 when `du` complained of nothing but what is not there: a folder never made,
  # or a file that went as it read. Any other complaint leaves out something that is there,
  # such as a folder the agent made unreadable. An agent could cause any number of
  # complaints, so they are only looked at, up to the first that counts.
  @du ~S"""
  { du --summarize --total "$@" 2>&1 >&3 | grep -qv ': No such file or directory$'; } 3>&1
  """

  # `du` ends with the total, also of folders it could not read in full.
  defp total(args) do
    {out, status} = HalC2.Executable.cmd("sh", ["-c", @du, "sh" | args], env: [{"LC_ALL", "C"}])
    if status != 1, do: raise("du could not read all of a review's folders")

    with [line | _] <- out |> String.split("\n", trim: true) |> Enum.reverse(),
         {total, _} <- Integer.parse(line) do
      total
    else
      _ -> raise "du gave no total for a review's folders"
    end
  end

  # The least free of the folders' disks.
  defp free(folders) do
    {out, _status} = quietly(["df", "-Pk" | folders])

    available =
      for line <- out |> String.split("\n", trim: true) |> Enum.drop(1),
          [_, _, _, available | _] <- [String.split(line)],
          {kib, ""} <- [Integer.parse(available)],
          do: kib * 1024

    if available == [], do: raise("df told no free space for a review's folders")
    Enum.min(available)
  end

  defp quietly(argv),
    do:
      HalC2.Executable.cmd("sh", ["-c", ~S(exec "$@" 2>/dev/null), "sh" | argv],
        env: [{"LC_ALL", "C"}]
      )
end

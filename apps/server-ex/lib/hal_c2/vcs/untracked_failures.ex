defmodule HalC2.Vcs.UntrackedFailures do
  @moduledoc """
  Checkouts whose untracked files failed to list one by one (`git status
  --untracked-files=all` printed past its limit or ran past its time), so status reads
  do not walk the whole untracked tree again on every refresh (upstream #34460).

  `HalC2.Vcs` remembers such a failure with the untracked roots git showed when it
  listed them collapsed (`--untracked-files=normal`). Until the retry time it reads
  status collapsed; other roots list again at once, and a listing that works forgets the
  failure. The retry waits a minute, doubling up to 30 minutes. At most `@max_entries`
  checkouts are remembered, the soonest to retry dropped first.

  Without this server running (a test that starts only part of an MC) nothing is
  remembered and every read lists.
  """

  use GenServer

  @first_delay 60_000
  @max_delay 30 * 60_000
  @max_entries 256

  @doc "The untracked roots remembered for `cwd` while its listing waits to be retried at `now`, or nil."
  def held(cwd, now), do: call({:held, cwd, now}, nil)

  @doc "Listing `cwd`'s untracked files failed at `now`; git showed these collapsed `roots`."
  def failed(cwd, roots, now), do: call({:failed, cwd, roots, now}, :ok)

  @doc "Listing `cwd`'s untracked files worked: its failure is forgotten."
  def listed(cwd), do: call({:listed, cwd}, :ok)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  defp call(message, default) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.call(server, message),
      else: default
  end

  # --- the memory, a map of cwd => %{roots, retry_at, delay} ---------------------------

  defp remembered(failures, cwd, now) do
    case failures do
      %{^cwd => %{retry_at: at, roots: roots}} when now < at -> roots
      _ -> nil
    end
  end

  defp remember(failures, cwd, roots, now) do
    delay =
      case failures do
        %{^cwd => %{delay: delay}} -> min(delay * 2, @max_delay)
        _ -> @first_delay
      end

    failures
    |> Map.put(cwd, %{roots: Enum.sort(roots), retry_at: now + delay, delay: delay})
    |> bound()
  end

  defp bound(failures) when map_size(failures) <= @max_entries, do: failures

  defp bound(failures) do
    {cwd, _} = Enum.min_by(failures, fn {_, entry} -> entry.retry_at end)
    Map.delete(failures, cwd)
  end

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:held, cwd, now}, _from, failures),
    do: {:reply, remembered(failures, cwd, now), failures}

  def handle_call({:failed, cwd, roots, now}, _from, failures),
    do: {:reply, :ok, remember(failures, cwd, roots, now)}

  def handle_call({:listed, cwd}, _from, failures),
    do: {:reply, :ok, Map.delete(failures, cwd)}
end

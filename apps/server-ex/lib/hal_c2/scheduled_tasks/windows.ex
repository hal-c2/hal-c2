defmodule HalC2.ScheduledTasks.Windows do
  @moduledoc """
  A webhook task's grouping windows (`HalC2.ScheduledTasks`): deliveries whose grouping
  key comes out the same join one window, whose one run starts at its deadline with the
  newest one's request. The first delivery opens a window and sets the deadline; nothing
  moves it after.

  A window is `%{"id", "key", "openedAt", "closesAt", "replayKeys"}` in its task's timer
  record (`webhookWindows`), keys hashed. `"before"`, what the record showed before the
  window's run, marks one whose run is being started: nothing joins it, and an MC that
  stops before the flow takes that run goes back to it (`wait_again/2`) and starts the same
  run again, by the same key.

  Its request is private and in no record: only the newest one, in a secret file of the
  window's own (`HalC2.Secrets`) that goes as the window does (`swept/2`). A prompt saved
  while the window is open is filled in from it, so all the prompt could name is kept.
  """

  alias HalC2.ScheduledTasks.Webhook
  alias HalC2.Secrets

  @prefix "scheduled-task-window-"

  @doc "A task's windows whose run has not started, the first to close first."
  def waiting(task) do
    task |> all() |> Enum.reject(& &1["before"]) |> Enum.sort_by(&{&1["closesAt"], &1["id"]})
  end

  @doc "The window a delivery with the grouping key `key` joins, or nil."
  def joinable(task, key), do: Enum.find(waiting(task), &(&1["key"] == key))

  @doc "A window opened at `at` by a delivery with the grouping key `key`."
  def new(key, seconds, at) do
    %{
      "id" => HalC2.Environment.uuid4(),
      "key" => key,
      "openedAt" => iso(at),
      "closesAt" => at |> DateTime.add(seconds, :second) |> iso(),
      "replayKeys" => []
    }
  end

  @doc "The task with `window`, in place of the one it was."
  def put(task, window) do
    others = Enum.reject(all(task), &(&1["id"] == window["id"]))
    Map.put(task, "webhookWindows", [window | others])
  end

  @doc "The task without the window `id`; as it is without one of that id."
  def drop(task, id) do
    case Enum.reject(all(task), &(&1["id"] == id)) do
      [] -> Map.delete(task, "webhookWindows")
      left -> Map.put(task, "webhookWindows", left)
    end
  end

  @doc "The task with the run of `window` being started."
  def starting(task, window),
    do: put(task, Map.put(window, "before", Map.take(task, ~w(lastRunStatus updatedAt))))

  @doc "The window whose run is being started, or nil."
  def started(task), do: Enum.find(all(task), & &1["before"])

  @doc """
  The task as it was before the run of its window `id` was started, which waits again.
  """
  def wait_again(task, id) do
    case Enum.find(all(task), &(&1["id"] == id and &1["before"] != nil)) do
      nil -> task
      window -> task |> Map.merge(window["before"]) |> put(Map.delete(window, "before"))
    end
  end

  @doc "The delivery log's entry for a window still open."
  def entry(window) do
    %{
      "id" => window["id"],
      "receivedAt" => window["openedAt"],
      "outcome" => "accepted",
      "trigger" => "webhook",
      "detail" => "Grouping deliveries into one run until #{window["closesAt"]}.",
      "status" => nil,
      "error" => nil
    }
  end

  @doc "Whether a record's `webhookWindows`, or that it has none, can be worked with."
  def readable?(nil), do: true

  def readable?(windows) when is_list(windows) do
    Enum.all?(windows, fn window ->
      is_map(window) and is_binary(window["id"]) and is_list(window["replayKeys"]) and
        (window["before"] == nil or is_map(window["before"])) and
        Enum.all?(~w(openedAt closesAt), fn at ->
          is_binary(window[at]) and match?({:ok, _, _}, DateTime.from_iso8601(window[at]))
        end)
    end)
  end

  def readable?(_windows), do: false

  # --- the request -------------------------------------------------------------

  @doc "The request as `keep/2` stores it. It may not be text, so it is not JSON."
  def pack(request), do: request |> Map.delete("body") |> :erlang.term_to_binary()

  @doc "Stores the newest request of the window `id` (`pack/1`): `:ok`, or `:error`."
  def keep(id, packed) do
    Secrets.put(@prefix <> id, packed)
    :ok
  rescue
    _ in File.Error -> :error
    _ in File.RenameError -> :error
  end

  @doc "The newest request of the window `id`, or nil when it is gone."
  # The bytes are `pack/1`'s, from a file only this user can write, and `:safe` makes no atoms.
  # sobelow_skip ["Misc.BinToTerm"]
  def request(id) do
    with bytes when is_binary(bytes) <- Secrets.get(@prefix <> id) do
      Webhook.with_body(:erlang.binary_to_term(bytes, [:safe]))
    end
  rescue
    ArgumentError -> nil
  end

  @doc "The windows a request is stored of, once writes a stop cut off are cleared."
  def stored do
    Secrets.delete_unfinished(@prefix)
    MapSet.new(Secrets.names(@prefix), &String.replace_prefix(&1, @prefix, ""))
  end

  @doc "Deletes the requests of `stored` windows none of `tasks` has: those still there."
  def swept(stored, tasks) do
    kept = MapSet.new(for task <- tasks, window <- all(task), do: window["id"])
    MapSet.filter(stored, &(&1 in kept or Secrets.remove(@prefix <> &1) != :ok))
  end

  defp all(task), do: task["webhookWindows"] || []

  defp iso(at), do: at |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end

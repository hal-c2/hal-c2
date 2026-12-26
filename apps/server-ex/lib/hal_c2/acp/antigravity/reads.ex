defmodule HalC2.Acp.Antigravity.Reads do
  @moduledoc """
  How the files Antigravity reads through HAL-C2 (`HalC2.Acp.Antigravity.ClientFiles`)
  show in a turn. Antigravity announces a read as a tool call, asks HAL-C2 for the file,
  and later reports the call: but it reports every read still open failed when another
  step fails, and never ends a subagent's read at all. HAL-C2 knows better for a read it
  answered, so that read completes as the file is served and nothing reported of it
  afterwards counts. A read HAL-C2 refused, or was never asked for, goes as Antigravity
  reports it.
  """

  import HalC2.Orchestration.TurnWriter, only: [finish_item: 4]

  @doc "Notes the file that call `id`, whose item is open, reads. Other calls are left."
  def announced(state, id, call) do
    with %{} = item <- state.items[id],
         true <- call["kind"] == "read" or is_map_key(item, :read) do
      path = get_in(call, ["locations", Access.at(0), "path"])
      path = if is_binary(path), do: real(state, path), else: item[:read]

      # A read reported ended does not open again.
      ended = if call["status"] in ~w(completed failed), do: call["status"], else: item[:ended]

      item =
        item
        |> Map.merge(%{read: path, ended: ended})
        |> Map.put_new(:read_order, map_size(state.items))

      put_in(state.items[id], item)
    else
      _ -> state
    end
  end

  @doc "Completes the read of `path` that waits for it, once HAL-C2 has served the file."
  def served(state, path) do
    path = real(state, path)

    waiting =
      for {id, %{read: ^path, ended: ended} = item} <- state.items,
          not is_map_key(item, :served) and ended != "completed",
          do: {ended == "failed", item.read_order, id}

    # Two reads of one file are served in the order they were asked for. One reported
    # failed is the one served only when no other waits: Antigravity may have read again.
    case Enum.sort(waiting) do
      [{_, _, id} | _] ->
        state = finish_item(state, id, "completed", & &1)
        put_in(state.items[id][:served], true)

      [] ->
        state
    end
  end

  @doc "Whether HAL-C2 served call `id` its file, so what Antigravity says of it is stale."
  def served?(state, id), do: match?(%{served: true}, state.items[id])

  # Read as `ClientFiles` reads it, so two spellings of one file agree.
  defp real(state, path) do
    path = if Path.type(path) == :absolute, do: path, else: Path.join(state.turn.cwd, path)
    HalC2.Paths.canonical(path) || path
  end
end

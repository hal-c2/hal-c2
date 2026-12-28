defmodule HalC2.PullRequests.Reply do
  @moduledoc """
  What a host's reply to an action (`HalC2.PullRequests.GitHub.act/6`) makes of what was
  read of the pull request before: its state, draft, times and auto-merge, on a kept
  answer (`HalC2.PullRequests.Reads`) or on a link's snapshot (`HalC2.PullRequests.Sync`).
  """

  @fields ~w(state isDraft updatedAt mergedAt closedAt)
  # What only an open pull request can be asked for.
  @while_open ~w(update-branch allow-maintainer-edits stop-maintainer-edits)

  @doc """
  `kept`, read at `read_at`, after a `reply` to what was asked at `asked_at`:

  - `:stands` when it is newer than the reply: updated since, or merged when the reply is
    not, as nothing undoes a merge;
  - `{:follows, kept}` with the reply's fields when it is older;
  - `:unsure` when only the host can say: it was read while the action was under way and
    says otherwise, or it is of another head commit.
  """
  def follow(kept, read_at, reply, asked_at) do
    {was, now} = {rank(kept), rank(reply)}
    # The same time may be written with or without its milliseconds.
    reply = if was == now, do: Map.merge(reply, Map.take(kept, ["updatedAt"])), else: reply
    followed = onto(kept, reply)

    cond do
      was > now or followed == kept -> :stands
      was == now and read_at >= asked_at -> :unsure
      kept["headSha"] not in [nil, reply["headSha"]] -> :unsure
      true -> {:follows, followed}
    end
  end

  @doc """
  As `follow/4` for what is kept as `what` of pull request `number` or of its repository:
  `{:ok, value, read_at}`, or nil for what has to be read again. A listing keeps the time
  it was read, as its other rows are no newer; one that cannot tell whether the pull
  request is now among its rows is read again.
  """
  def kept(what, value, read_at, _number, reply, asked_at) when what in [:detail, :summary] do
    case follow(value, read_at, reply, asked_at) do
      {:follows, value} -> {:ok, value, max(read_at, asked_at)}
      :stands -> {:ok, value, read_at}
      :unsure -> nil
    end
  end

  def kept({:list, %{cursor: nil, query: nil} = opts}, page, read_at, number, reply, asked_at) do
    with index when index != nil <- Enum.find_index(page.items, &(&1["number"] == number)) do
      case follow(Enum.at(page.items, index), read_at, reply, asked_at) do
        {:follows, %{"state" => state} = row} ->
          items =
            if opts.state in ["all", state],
              do: List.replace_at(page.items, index, row),
              else: List.delete_at(page.items, index)

          {:ok, %{page | items: items}, read_at}

        :stands ->
          {:ok, page, read_at}

        :unsure ->
          nil
      end
    end
  end

  def kept(_what, _value, _read_at, _number, _reply, _asked_at), do: nil

  defp rank(pull) do
    updated = HalC2.Projection.JS.epoch_ms(pull["updatedAt"]) || 0
    {if(pull["state"] == "merged", do: 1, else: 0), updated}
  end

  defp onto(kept, reply),
    do: kept |> Map.merge(Map.take(reply, @fields)) |> auto_merge(reply) |> finished()

  # A detail says that it is off; a row, a summary and a snapshot say nothing then.
  defp auto_merge(kept, reply) do
    kept = Map.drop(kept, ~w(autoMergeEnabled autoMergeMethod))

    case {kept, reply["autoMergeEnabled"] == true} do
      {%{"viewerPermissions" => _}, true} ->
        Map.merge(kept, Map.take(reply, ~w(autoMergeEnabled autoMergeMethod)))

      {%{"viewerPermissions" => _}, false} ->
        Map.put(kept, "autoMergeEnabled", false)

      {_, true} ->
        Map.put(kept, "autoMergeEnabled", true)

      {_, false} ->
        kept
    end
  end

  # As the host answers a pull request that is no longer open.
  defp finished(%{"state" => "open"} = pull), do: pull

  defp finished(%{"viewerPermissions" => may} = detail) do
    may = may |> Map.delete("updateMethods") |> Map.update!("actions", &(&1 -- @while_open))

    detail
    |> Map.drop(~w(behindBy maintainerEdits))
    |> Map.merge(%{
      "viewerPermissions" => may,
      "baseComparison" => "unknown",
      "mergeability" => "unknown"
    })
  end

  defp finished(pull), do: Map.put(pull, "mergeability", "unknown")
end

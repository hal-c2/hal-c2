defmodule HalC2.ShellSettledPropTest do
  @moduledoc """
  `HalC2.Shell.Settled`: a client sent the shelf with a limit, which then pages from where
  it stands on each shelf, ends up with every settled thread, each of them once and newest
  first, and is told the right count all the way.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Projection.JS
  alias HalC2.Shell.Settled

  @now 1_800_000_000_000

  defp row do
    let {project, plugin?, minute, state} <-
          {oneof(["shop", "docs"]), boolean(), oneof([nil, integer(0, 6)]),
           frequency([
             {6, "settled"},
             {1, "pinned"},
             {1, "snoozed"},
             {1, "woke"},
             {1, "active"},
             {1, "moved"},
             {1, "subagent"}
           ])} do
      Map.merge(
        %{
          "projectId" => project,
          "plugin" => if(plugin?, do: %{"id" => "code-review"}),
          "settledOverride" => if(state != "active", do: "settled"),
          "settledAt" => minute && JS.iso(@now - minute * 60_000)
        },
        case state do
          "pinned" -> %{"pinnedAt" => JS.iso(@now)}
          "snoozed" -> %{"snoozedUntil" => JS.iso(@now + 60_000)}
          "woke" -> %{"snoozedUntil" => JS.iso(@now - 60_000)}
          "moved" -> %{"movedTo" => %{"mc" => "hal_c2@other"}}
          "subagent" -> %{"lineage" => %{"relationshipToParent" => "subagent"}}
          _ -> %{}
        end
      )
    end
  end

  property "paging reads just what the limit left out", numtests: HalC2.Prop.numtests(300) do
    forall {rows, limit, page} <- {list(row()), integer(1, 4), integer(1, 5)} do
      entries = for {row, n} <- Enum.with_index(rows), do: {"th-#{n}", {"thread", row}}
      {kept, left_out} = Settled.trim(entries, limit, @now)
      pages = pages(entries, stands(kept, left_out), page)
      read = Enum.flat_map(pages, &elem(&1, 0))
      missing = MapSet.difference(ids(entries), ids(kept))

      # A thread that woke from a snooze may be read again; none is read twice, or missed.
      (length(read) == MapSet.size(ids(read)) and MapSet.subset?(missing, ids(read)) and
         Enum.all?(read, fn {id, {_, row}} -> id in missing or row["snoozedUntil"] != nil end) and
         read == Enum.sort_by(read, &age/1, :desc) and
         counted?(pages) and Enum.all?(left_out, fn {_shelf, n} -> n > 0 end))
      |> when_fail(IO.inspect({left_out, pages}, label: "left out, pages"))
    end
  end

  # Every page to the end, each with the counts told beside it.
  defp pages(entries, shelves, limit) do
    case Settled.page(entries, shelves, limit, @now) do
      {[], left_out} ->
        [{[], left_out}]

      {page, left_out} ->
        stands =
          Map.new(page, fn {id, {_, row}} = entry -> {shelf(entry), {row["settledAt"], id}} end)

        [{page, left_out} | pages(entries, Map.merge(shelves, stands), limit)]
    end
  end

  # What each page says is left is what the pages after it bring.
  defp counted?([]), do: true

  defp counted?([{_page, left_out} | later]) do
    later_rows = Enum.flat_map(later, &elem(&1, 0))
    left_out == Enum.frequencies_by(later_rows, &shelf/1) and counted?(later)
  end

  # Where a client sent `kept` stands on each shelf it was left out of: its oldest thread
  # there that is neither pinned nor was ever snoozed. Its clock is not the MC's, so it
  # does not judge whether a snooze is over.
  defp stands(kept, left_out) do
    held =
      Enum.filter(kept, fn {_id, {_kind, row}} ->
        row["settledOverride"] == "settled" and row["pinnedAt"] == nil and
          row["snoozedUntil"] == nil and row["lineage"] == nil and row["movedTo"] == nil
      end)

    for {shelf, _count} <- left_out, into: %{} do
      case Enum.filter(held, &(shelf(&1) == shelf)) do
        [] ->
          {shelf, nil}

        threads ->
          {id, {_kind, row}} = Enum.min_by(threads, &age/1)
          {shelf, {row["settledAt"], id}}
      end
    end
  end

  defp age({id, {_kind, row}}), do: {JS.epoch_ms(row["settledAt"]) || 0, id}
  defp ids(entries), do: MapSet.new(entries, &elem(&1, 0))

  defp shelf({_id, {_kind, row}}),
    do: if(row["plugin"], do: {:plugin, row["projectId"]}, else: row["projectId"])
end

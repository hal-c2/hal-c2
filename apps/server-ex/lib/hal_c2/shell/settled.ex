defmodule HalC2.Shell.Settled do
  @moduledoc """
  The settled shelf a client asks to be sent only the newest of, with `settledLimit`
  on its shell subscribe (`HalC2.Shell.subscribe/3`). Settled threads are most of a
  long-lived sidebar's rows, yet sit in a collapsed shelf.

  `trim/3` keeps, per project, the `limit` newest settled threads by `settledAt`
  (ties by id) and every older one that is pinned or snoozed, and counts the rest.
  Threads a plugin started (code reviews) are a shelf of their own, trimmed and counted
  apart: there are far more of them, and clients keep them out of the user's list.
  Only shelved rows are trimmed: a settled thread that is not a subagent, archived,
  deleted or moved to another machine, and that names its project. Every other row is kept.

  The rows are one MC's: an MC's rows are sent whole on their own (`reset`), so a
  project here is `{mc, projectId}`. Project ids belong to the environment that owns
  them, and a thread that moves to another machine joins a project of that MC
  (`HalC2.ThreadMove`), so each MC's rows hold its projects' threads whole. A client
  that lists one repository's projects of several MCs together adds their counts.

  A client reads what it was left out of with `hal-c2.settledThreads`: the next `page/4`
  of the shelf, the threads whose title is `matching/3` a search, or named ones.
  """

  alias HalC2.Orchestration.SideChat
  alias HalC2.Projection.JS

  @typedoc "A project's settled threads: the user's, or the ones plugins started."
  @type shelf :: String.t() | {:plugin, String.t()}
  @typedoc "Settled threads left out, by shelf."
  @type left_out :: %{shelf => pos_integer}
  @typep entry :: {String.t(), {String.t(), map}}

  @doc """
  `rows` (`{id, {kind, row}}`, all of one MC's) without the settled threads past
  `limit` in each project, and how many were left out of each. `now_ms` decides
  whether a thread is still snoozed.
  """
  @spec trim([entry], pos_integer, integer) :: {[entry], left_out}
  def trim(rows, limit, now_ms \\ System.os_time(:millisecond)) do
    left_out =
      rows
      |> Enum.filter(&shelved?/1)
      |> Enum.group_by(&shelf/1)
      |> Enum.flat_map(fn {_shelf, shelved} ->
        shelved
        |> Enum.sort_by(&newest_first/1, :desc)
        |> Enum.drop(limit)
        |> Enum.reject(&held?(&1, now_ms))
      end)

    ids = MapSet.new(left_out, &elem(&1, 0))

    {Enum.reject(rows, &MapSet.member?(ids, elem(&1, 0))),
     Enum.frequencies_by(left_out, &shelf/1)}
  end

  @doc """
  The `limit` newest of the settled threads left on `shelves`, newest first, and how many
  each shelf still holds after them. `shelves` says where the client stands on each: past
  the thread `{settledAt, id}`, or at its start (nil). Pinned and snoozed threads are not
  on it: every client has those.
  """
  @spec page([entry], %{shelf => {String.t() | nil, String.t()} | nil}, pos_integer, integer) ::
          {[entry], left_out}
  def page(rows, shelves, limit, now_ms \\ System.os_time(:millisecond)) do
    past =
      Map.new(shelves, fn
        {shelf, nil} -> {shelf, nil}
        {shelf, {at, id}} -> {shelf, {JS.epoch_ms(at) || 0, id}}
      end)

    {page, rest} =
      rows
      |> Enum.filter(fn entry ->
        shelved?(entry) and is_map_key(past, shelf(entry)) and not held?(entry, now_ms) and
          (past[shelf(entry)] == nil or newest_first(entry) < past[shelf(entry)])
      end)
      |> Enum.sort_by(&newest_first/1, :desc)
      |> Enum.split(limit)

    {page, Enum.frequencies_by(rest, &shelf/1)}
  end

  @doc "The ids of the `limit` newest settled threads whose title has `query` in it."
  @spec matching([entry], String.t(), pos_integer) :: [String.t()]
  def matching(rows, query, limit) do
    query = query |> String.trim() |> String.downcase()

    rows
    |> Enum.filter(fn {_id, {_kind, row}} = entry ->
      shelved?(entry) and String.contains?(String.downcase(row["title"] || ""), query)
    end)
    |> Enum.sort_by(&newest_first/1, :desc)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "Left-out counts by project id: of the user's threads, and of the plugins'."
  @spec by_starter(left_out) :: {%{String.t() => pos_integer}, %{String.t() => pos_integer}}
  def by_starter(left_out) do
    {for({project, n} when is_binary(project) <- left_out, into: %{}, do: {project, n}),
     for({{:plugin, project}, n} <- left_out, into: %{}, do: {project, n})}
  end

  defp shelf({_id, {_kind, %{"plugin" => plugin} = row}}) when plugin != nil,
    do: {:plugin, row["projectId"]}

  defp shelf({_id, {_kind, row}}), do: row["projectId"]

  defp shelved?({_id, {"thread", row}}) do
    row["settledOverride"] == "settled" and is_binary(row["projectId"]) and
      row["archivedAt"] == nil and row["deletedAt"] == nil and row["movedTo"] == nil and
      get_in(row, ["lineage", "relationshipToParent"]) != "subagent" and
      not SideChat.side_chat?(row)
  end

  defp shelved?(_row), do: false

  # Undated settled threads (older data) count as the oldest.
  defp newest_first({id, {_kind, row}}), do: {JS.epoch_ms(row["settledAt"]) || 0, id}

  # Pinned and snoozed threads are listed outside the shelf; an unreadable wake time
  # keeps the thread too.
  defp held?({_id, {_kind, row}}, now_ms) do
    row["pinnedAt"] != nil or
      (row["snoozedUntil"] != nil and (JS.epoch_ms(row["snoozedUntil"]) || now_ms + 1) > now_ms)
  end
end

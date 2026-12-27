defmodule HalC2.Projection do
  @moduledoc """
  Sidebar rows for streams: a thread's `OrchestrationV2ThreadShell` or a project's
  `OrchestrationProjectShell`, as JSON-shaped maps.
  """

  alias HalC2.{Store, StreamState}
  alias HalC2.Projection.JS

  require Logger

  @doc """
  The sidebar row for a stream, as `{"thread" | "project", row}`, or `nil` while the
  stream has no thread or project entity yet. Fork sources are read from the store
  at `path`.
  """
  @spec row(String.t(), String.t(), StreamState.t()) :: {String.t(), map} | nil
  def row(path, stream_id, %StreamState{} = state) do
    cond do
      Map.has_key?(StreamState.get(state, "thread"), stream_id) ->
        {"thread", HalC2.Projection.Shell.thread_shell(state, &StreamState.load(path, &1))}

      project = StreamState.get(state, "project")[stream_id] ->
        {"project", project_shell(project)}

      true ->
        nil
    end
  end

  defp streams?(path), do: Process.whereis(HalC2.Streams) != nil and path == Store.path()

  @doc """
  Computes and stores the row for a stream from its log. Through its stream when the
  streams run on `store`; otherwise nothing else writes it, and it is loaded the way
  its stream would load it, folding a long log a page at a time with the older runs
  written to disk.
  """
  @spec rebuild(GenServer.server(), String.t()) :: {String.t(), map} | nil
  def rebuild(store \\ Store, stream_id) do
    path = Store.path(store)

    {seq, kind_row} =
      if streams?(path),
        do: HalC2.Streams.read(stream_id, &{&1.seq, row(path, stream_id, &1)}),
        else:
          path
          |> StreamState.load(stream_id, store: store, max_legacy: :infinity)
          |> then(&{&1.seq, row(path, stream_id, &1)})

    with {_kind, _row} <- kind_row do
      # A lock that outlasts the Store's retry costs the stored copy only: the row is
      # still the log's, and the next rebuild stores it.
      case Store.put_shell(store, stream_id, seq, kind_row) do
        :ok ->
          :ok

        {:error, reason} when is_binary(reason) ->
          Logger.warning("sidebar row of #{stream_id} not stored: #{reason}")
      end

      kind_row
    end
  end

  # Projects imported from an earlier install's log carry `projectId`; newer ones carry `id`.
  defp project_shell(project) do
    base = %{
      "id" => JS.get(project, "id") || JS.get(project, "projectId"),
      "title" => JS.get(project, "title"),
      "workspaceRoot" => JS.get(project, "workspaceRoot"),
      "defaultModelSelection" => JS.json(JS.get(project, "defaultModelSelection")),
      "trusted" => JS.get(project, "trusted") != false,
      "scripts" => JS.json(JS.get(project, "scripts") || []),
      "createdAt" => JS.get(project, "createdAt"),
      "updatedAt" => JS.get(project, "updatedAt")
    }

    optional =
      for field <-
            ~w(repositoryIdentity defaultThreadEnvMode autoPull faviconPath projectIcon
               pinnedAt archivedAt deletedAt),
          (value = JS.get(project, field)) != nil,
          into: %{},
          do: {field, JS.json(value)}

    Map.merge(base, optional)
  end
end

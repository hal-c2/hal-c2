defmodule HalC2.Flows.State do
  @moduledoc """
  A flow's files in the MC's data dir, `flows/<flowId>/`: `state.json`, the values its
  `state.write` nodes keep between runs, and `runs/<runId>.json`, each kept run's node
  outputs whole (`flow.run.value`), every one cut to `FLOW_LIMITS.valueBytes`. A run
  waiting on a proposal also keeps `runs/<runId>.wait.json`, what it takes up again
  after a restart (`put_checkpoint/3`). A run's files are its own; `state.json` is
  shared by a flow's runs, and a run decided on a proposal walks on beside the flow's
  next one (`HalC2.Flows.Live`), so its writes go one at a time (`write/3`).

  Only ids reach a path: a flow's and a run's, both the MC's own uuids, and each must
  still be one plain file name (`path/1`), so no id from a client or a plugin climbs
  out of `flows/`. A `state.write` node's key, which the flow's editor sets, is a key
  inside `state.json` and never names a file.
  """

  @value_bytes 256 * 1024

  @doc "The values the flow keeps, by key."
  def read(flow_id), do: read_json(path([flow_id, "state.json"]))

  @doc """
  Keeps `value` under `key`. `{:error, message}` when `flow_id` is not a plain file
  name, or when the values kept already cannot be read, which it leaves as they are.
  """
  def write(flow_id, key, value) when is_binary(key) do
    path = path([flow_id, "state.json"])

    # One write of the flow's values at a time on this MC, so two runs' writes keep
    # both keys and never share the file beside it.
    :global.trans(
      {{__MODULE__, flow_id}, self()},
      fn ->
        case read_kept(path) do
          {:ok, kept} -> write_json(path, Map.put(kept, key, value))
          {:error, _} = error -> error
        end
      end,
      [node()]
    )
  end

  @doc """
  Keeps one node's outputs, by port, each with its port type: `%{"type", "value"}`, or
  `%{"type", "kept" => false}` for a trigger's value its flow does not keep.
  """
  def put_outputs(flow_id, run_id, node_id, outputs) do
    path = run_path(flow_id, run_id)
    write_json(path, Map.put(read_json(path), node_id, Map.new(outputs, &cap/1)))
  end

  defp cap({port, %{"value" => value} = typed}) do
    if byte_size(JSON.encode!(value)) <= @value_bytes,
      do: {port, typed},
      else: {port, %{typed | "value" => fit(HalC2.Flows.NodeType.to_text(value), @value_bytes)}}
  end

  # An output the run does not keep (`"kept" => false`) has no value to cut.
  defp cap(entry), do: entry

  # The longest start of `text` whose JSON is at most `bytes` bytes, escapes and quotes
  # counted: found by halving, as an escape can take up to six bytes for one.
  defp fit(text, bytes), do: fit(text, bytes, 0, min(byte_size(text), bytes))

  defp fit(text, _bytes, lo, hi) when lo >= hi, do: cut(text, lo)

  defp fit(text, bytes, lo, hi) do
    mid = div(lo + hi + 1, 2)

    if byte_size(JSON.encode!(cut(text, mid))) <= bytes,
      do: fit(text, bytes, mid, hi),
      else: fit(text, bytes, lo, mid - 1)
  end

  @doc "One node output of a kept run: `%{\"type\", \"value\"}`, or nil."
  def output(flow_id, run_id, node_id, port),
    do: get_in(read_json(run_path(flow_id, run_id)), [node_id, port])

  @doc "Every node output a kept run holds: node id to port to `%{\"type\", \"value\"}`."
  def outputs(flow_id, run_id), do: read_json(run_path(flow_id, run_id))

  @doc """
  Keeps what a run waiting on a proposal walks on with after a restart: the graph it
  started with and its nodes' outputs, whole, as the run holds them. Only a waiting
  run has one, and it goes as the run ends
  (`drop_checkpoint/2`) or is pruned.
  """
  def put_checkpoint(flow_id, run_id, checkpoint),
    do: write_json(checkpoint_path(flow_id, run_id), checkpoint)

  @doc "What `put_checkpoint/3` kept for the run, or nil."
  def checkpoint(flow_id, run_id) do
    case read_json(checkpoint_path(flow_id, run_id)) do
      empty when empty == %{} -> nil
      checkpoint -> checkpoint
    end
  end

  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  def drop_checkpoint(flow_id, run_id) do
    with path when is_binary(path) <- checkpoint_path(flow_id, run_id), do: File.rm(path)
  end

  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  def drop_run(flow_id, run_id) do
    drop_checkpoint(flow_id, run_id)
    with path when is_binary(path) <- run_path(flow_id, run_id), do: File.rm(path)
  end

  @doc "Removes everything the flow kept."
  # The path is one `path/1` built from a checked id, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  def remove(flow_id) do
    with dir when is_binary(dir) <- path([flow_id]), do: File.rm_rf(dir)
  end

  @doc "`text` cut to at most `bytes` bytes, never inside a character."
  def cut(text, bytes) when byte_size(text) <= bytes, do: text

  def cut(text, bytes) do
    text
    |> binary_part(0, bytes)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  # The run's id is checked as it is, before it gains its extension: `.` would
  # otherwise name the file `..json`.
  defp run_path(flow_id, run_id) when is_binary(run_id) do
    if name?(run_id), do: path([flow_id, "runs", run_id <> ".json"])
  end

  defp run_path(_flow_id, _run_id), do: nil

  defp checkpoint_path(flow_id, run_id) when is_binary(run_id) do
    if name?(run_id), do: path([flow_id, "runs", run_id <> ".wait.json"])
  end

  defp checkpoint_path(_flow_id, _run_id), do: nil

  # A path under the MC's `flows/` dir, or nil when a part is not one plain file name:
  # empty, `.` or `..`, or holding a separator or a NUL.
  defp path(parts) do
    if Enum.all?(parts, &name?/1),
      do: Path.join([HalC2.Paths.data_dir(), "flows" | parts])
  end

  defp name?(part) do
    is_binary(part) and part not in ["", ".", ".."] and
      not String.contains?(part, ["/", "\\", <<0>>]) and Path.safe_relative(part) == {:ok, part}
  end

  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_json(path) do
    with path when is_binary(path) <- path,
         {:ok, text} <- File.read(path),
         {:ok, %{} = map} <- JSON.decode(text) do
      map
    else
      _ -> %{}
    end
  end

  # What `path` keeps: none when it has no file yet, an error when its file cannot be
  # read or is not a JSON object.
  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_kept(path) when is_binary(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = map} <- JSON.decode(text) do
      {:ok, map}
    else
      {:error, :enoent} -> {:ok, %{}}
      _ -> {:error, "The flow's kept values could not be read."}
    end
  end

  defp read_kept(_path), do: {:error, "The flow's id is not a plain file name."}

  # Writes a whole file or none of it: into a file beside it first, then over it, so a
  # stop mid-write never leaves half a file a later read takes for none.
  # The paths are one `path/1` built from checked ids, or nil, and a file beside it.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_json(path, map) when is_binary(path) do
    part = path <> ".part"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(part, JSON.encode!(map)),
         :ok <- File.rename(part, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(part)
        {:error, "The flow's values could not be kept: #{:file.format_error(reason)}"}
    end
  end

  defp write_json(_path, _map), do: {:error, "The flow's id is not a plain file name."}
end

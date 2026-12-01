defmodule HalC2.Flows.State do
  @moduledoc """
  A flow's files in the MC's data dir, `flows/<flowId>/`: `state.json`, the values its
  `state.write` nodes keep between runs, and `runs/<runId>.json`, each kept run's node
  outputs whole (`flow.run.value`), every one cut to `FLOW_LIMITS.valueBytes`. A flow
  runs one run at a time (`HalC2.Flows.Live`), so nothing writes them at once.

  Only ids reach a path: a flow's and a run's, both the MC's own uuids, and each must
  still be one plain file name (`path/1`), so no id from a client or a plugin climbs
  out of `flows/`. A `state.write` node's key, which the flow's editor sets, is a key
  inside `state.json` and never names a file.
  """

  @value_bytes 256 * 1024

  @doc "The values the flow keeps, by key."
  def read(flow_id), do: read_json(path([flow_id, "state.json"]))

  @doc "Keeps `value` under `key`; `:error` when `flow_id` is not a plain file name."
  def write(flow_id, key, value) when is_binary(key) do
    write_json(path([flow_id, "state.json"]), Map.put(read(flow_id), key, value))
  end

  @doc "Keeps one node's outputs, by port, each with its port type."
  def put_outputs(flow_id, run_id, node_id, outputs) do
    path = run_path(flow_id, run_id)
    write_json(path, Map.put(read_json(path), node_id, Map.new(outputs, &cap/1)))
  end

  defp cap({port, %{"value" => value} = typed}) do
    if byte_size(JSON.encode!(value)) <= @value_bytes,
      do: {port, typed},
      else: {port, %{typed | "value" => cut(HalC2.Flows.NodeType.to_text(value), @value_bytes)}}
  end

  @doc "One node output of a kept run: `%{\"type\", \"value\"}`, or nil."
  def output(flow_id, run_id, node_id, port),
    do: get_in(read_json(run_path(flow_id, run_id)), [node_id, port])

  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  def drop_run(flow_id, run_id) do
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

  defp run_path(flow_id, run_id) when is_binary(run_id),
    do: path([flow_id, "runs", run_id <> ".json"])

  defp run_path(_flow_id, _run_id), do: nil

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

  # The path is one `path/1` built from checked ids, or nil.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_json(path, map) do
    if is_binary(path) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(map))
    else
      :error
    end
  end
end

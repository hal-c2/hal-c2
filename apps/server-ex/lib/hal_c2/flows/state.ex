defmodule HalC2.Flows.State do
  @moduledoc """
  A flow's files in the MC's data dir, `flows/<flowId>/`: `state.json`, the values its
  `state.write` nodes keep between runs, and `runs/<runId>.json`, each kept run's node
  outputs whole (`flow.run.value`), every one cut to `FLOW_LIMITS.valueBytes`. A flow
  runs one run at a time (`HalC2.Flows.Live`), so nothing writes them at once.
  """

  @value_bytes 256 * 1024

  def dir(flow_id), do: Path.join([HalC2.Paths.data_dir(), "flows", flow_id])

  @doc "The values the flow keeps, by key."
  def read(flow_id), do: read_json(Path.join(dir(flow_id), "state.json"))

  def write(flow_id, key, value) do
    write_json(Path.join(dir(flow_id), "state.json"), Map.put(read(flow_id), key, value))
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

  def drop_run(flow_id, run_id), do: File.rm(run_path(flow_id, run_id))

  @doc "Removes everything the flow kept."
  def remove(flow_id), do: File.rm_rf(dir(flow_id))

  @doc "`text` cut to at most `bytes` bytes, never inside a character."
  def cut(text, bytes) when byte_size(text) <= bytes, do: text

  def cut(text, bytes) do
    text
    |> binary_part(0, bytes)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  defp run_path(flow_id, run_id), do: Path.join([dir(flow_id), "runs", run_id <> ".json"])

  defp read_json(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = map} <- JSON.decode(text) do
      map
    else
      _ -> %{}
    end
  end

  defp write_json(path, map) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(map))
  end
end

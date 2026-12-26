defmodule HalC2.Acp.Download do
  @moduledoc """
  The archive of a registry agent, written to disk as it arrives and given up when it is
  larger than allowed, is not answered in time, or is not read to its end in time.
  """

  @doc """
  Saves `url` to `path`. `limits` holds `:max_bytes`, `:answer_ms` and `:read_ms`;
  `progress` is called for every part that arrives. Raises `File.Error` when the file
  cannot be written.
  """
  @spec save(String.t(), Path.t(), keyword, keyword, map, (-> term)) ::
          :ok | {:error, :too_large | :no_answer | :stalled | {:status, integer} | term}
  def save(url, path, headers, http_options, limits, progress) do
    # The two limits below bound the request; httpc's own would answer the same for both.
    options = Keyword.put(http_options, :timeout, :infinity)

    with {:ok, ref} <-
           :httpc.request(:get, {to_charlist(url), headers}, options,
             sync: false,
             stream: {:self, :once}
           ) do
      try do
        answer(ref, path, limits, progress)
      after
        :httpc.cancel_request(ref)
        flush(ref)
      end
    end
  end

  # `path` is a name the caller made up in its own install folder; nothing of the
  # registry's or the server's goes into it.
  # sobelow_skip ["Traversal.FileModule"]
  defp answer(ref, path, limits, progress) do
    receive do
      {:http, {^ref, :stream_start, headers, pid}} ->
        if announced(headers) > limits.max_bytes do
          {:error, :too_large}
        else
          deadline = System.monotonic_time(:millisecond) + limits.read_ms

          File.open!(path, [:write, :raw, :binary], fn file ->
            :httpc.stream_next(pid)
            read(ref, pid, {file, path}, deadline, limits.max_bytes, progress)
          end)
        end

      {:http, {^ref, {{_, status, _}, _, _}}} ->
        {:error, {:status, status}}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      limits.answer_ms -> {:error, :no_answer}
    end
  end

  # `left` is how much more may arrive.
  defp read(ref, pid, {file, path} = to, deadline, left, progress) do
    receive do
      {:http, {^ref, :stream, chunk}} when byte_size(chunk) > left ->
        {:error, :too_large}

      {:http, {^ref, :stream, chunk}} ->
        with {:error, reason} <- :file.write(file, chunk),
             do: raise(File.Error, reason: reason, action: "write to file", path: path)

        progress.()
        :httpc.stream_next(pid)
        read(ref, pid, to, deadline, left - byte_size(chunk), progress)

      {:http, {^ref, :stream_end, _headers}} ->
        :ok

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :stalled}
    end
  end

  defp announced(headers) do
    with {_, value} <- List.keyfind(headers, ~c"content-length", 0),
         {bytes, ""} <- value |> to_string() |> Integer.parse() do
      bytes
    else
      _ -> 0
    end
  end

  # What httpc sent before it heard of the cancel.
  defp flush(ref) do
    receive do
      {:http, message} when elem(message, 0) == ref -> flush(ref)
    after
      0 -> :ok
    end
  end
end

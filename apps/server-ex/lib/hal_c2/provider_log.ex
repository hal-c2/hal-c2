defmodule HalC2.ProviderLog do
  @moduledoc """
  Native provider event logs, for debugging a provider's protocol.

  While on (`config :hal_c2, provider_event_log: true`, `HAL_C2_PROVIDER_EVENT_LOG=1`),
  every line a provider process sends is appended to
  `<home>/logs/provider/events.<thread>.log` as `[<iso time>] NTIVE: <json>`.
  Streaming deltas are left out; lifecycle events, responses and failures stay.
  A record larger than 64 KiB, with more than 1,024 fields or nested deeper than
  16 levels is written as a structural summary that keeps the routing ids,
  method, status and error fields. Logging never changes what the provider's
  runtime receives. Credentials never reach the file: a value that starts with `Bearer `, or
  is under a key ending in authorization, apikey, token, password or secret (JSON carried as
  text included), is logged as `[REDACTED]`, and so is a credential in an address
  (`HalC2.Redact`).

  Events outside any thread go to `events._global.log`. A log rotates at 10 MiB and a thread
  keeps ten files (`HalC2.Traces.rotate/3`); `HalC2.ProviderLog.Retention` removes files older
  than 14 days, then the oldest until all of them fit in 512 MiB, sparing the files written
  since its last check or within the last hour. Claude's thinking-token counters are left out.
  """

  require Logger

  @max_chars 64 * 1024
  @max_fields 1_024
  @max_depth 16

  @transient_methods ~w(
    item/agentMessage/delta item/commandExecution/outputDelta item/fileChange/outputDelta
    item/plan/delta item/reasoning/summaryTextDelta item/reasoning/textDelta
    thread/realtime/outputAudio/delta thread/realtime/transcript/delta turn/diff/updated
  )
  @transient_acp_updates ~w(agent_message_chunk agent_thought_chunk)
  @summary_fields ~w(
    provider protocol kind providerSessionId direction stage type subtype method id threadId
    turnId requestId session_id status is_error api_error_status terminal_reason stop_reason
    operation code willRetry message event payload params result thread turn error turns items
    content
  )

  def enabled?, do: Application.get_env(:hal_c2, :provider_event_log, false) == true

  @max_bytes 10 * 1024 * 1024
  @backups 9
  # The longest segment kept as it is. A segment cut short keeps this much of the ID and
  # the whole hash of it, 225 bytes: longer than any kept as it is, so the two never meet,
  # and with `events.`, `.log` and a backup's `.10` still within a 255-byte file name.
  @max_segment 200
  @kept_prefix 160

  @doc "The folder the provider event logs are in."
  def dir, do: Path.join([HalC2.Paths.state_dir(), "logs", "provider"])

  @doc """
  The log file for a thread's provider events, `events._global.log` for events outside any
  thread. An ID too long for a file name keeps its start and a hash of the whole ID, so
  delegated threads whose IDs share a long prefix still get a log each.
  """
  def path(thread_id) do
    segment =
      case thread_id && String.replace(thread_id, ~r/[^A-Za-z0-9_.-]+/, "-") do
        segment when segment in [nil, ""] ->
          "_global"

        segment when byte_size(segment) > @max_segment ->
          hash = :crypto.hash(:sha256, thread_id) |> Base.encode16(case: :lower)
          binary_part(segment, 0, @kept_prefix) <> "-" <> hash

        segment ->
          segment
      end

    Path.join(dir(), "events.#{segment}.log")
  end

  @doc "Logs one raw line a provider sent for `thread_id` (nil: no thread), when logging is on."
  def native(thread_id, line) do
    if enabled?() do
      with {:ok, event} <- JSON.decode(line),
           true <- persist?(event) do
        write(thread_id, event)
      else
        _ -> :ok
      end
    end

    :ok
  rescue
    error -> Logger.warning("Failed to log a provider event: #{Exception.message(error)}")
  end

  defp write(thread_id, event) do
    event = redact(event)
    payload = JSON.encode!(bound(event))

    payload =
      if byte_size(payload) > @max_chars, do: JSON.encode!(summarize(event)), else: payload

    at = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
    path = path(thread_id)
    line = ["[", at, "] NTIVE: ", payload, ?\n]

    # Counted in as a writer of the log and its backups, which the rotation may move, so no
    # retention check removes any of them under the write.
    HalC2.ProviderLog.Retention.writing(path, fn ->
      File.mkdir_p!(Path.dirname(path))
      HalC2.Traces.rotate(path, @max_bytes, @backups)

      # Provider logs hold terminal content: a log this MC creates is its owner's alone.
      HalC2.Paths.create_private!(path)

      HalC2.Diagnostics.Attribution.write(
        "provider-event-log",
        "native.append",
        IO.iodata_length(line),
        fn -> File.write!(path, line, [:append]) end
      )
    end)
  end

  @doc """
  Logs how a provider session starts: the model, mode and working folder, and the names of the
  MCP servers attached. Nothing else of its options is kept, so an environment or a server's
  credentials cannot reach the log.
  """
  def options(thread_id, opts) do
    # The names of the MCP servers attached, when the caller named them; a
    # Claude session names HAL-C2's own server and the user's connectors
    # (`HalC2.Claude.Session`) — names only, never their env or headers.
    servers =
      case opts[:mcp_servers] do
        names when is_list(names) ->
          names

        _ ->
          connectors =
            Enum.flat_map(List.wrap(opts[:mcp_connectors]), fn
              %{name: name} when is_binary(name) -> [name]
              _ -> []
            end)

          if(opts[:mcp], do: ["hal-c2"], else: []) ++ connectors
      end

    event =
      %{
        "kind" => "session-options",
        "model" => opts[:model],
        "permissionMode" => opts[:permission_mode],
        "cwd" => opts[:cd],
        "mcpServers" => servers
      }

    if enabled?() and thread_id, do: write(thread_id, event)
    :ok
  rescue
    error -> Logger.warning("Failed to log a provider event: #{Exception.message(error)}")
  end

  @bearer ~r/\bBearer\s+[^\s"'\\,}]+/i
  @credential_key ~r/(authorization|apikey|token|password|secret)$/i

  @doc "The event with every credential replaced by `[REDACTED]`."
  def redact(event), do: redact(event, nil)

  # Whatever sits under a credential key is one, whatever its shape.
  defp redact(value, key) do
    if credential_key?(key), do: "[REDACTED]", else: redact_value(value)
  end

  defp redact_value(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, redact(value, key)} end)

  defp redact_value(list) when is_list(list), do: Enum.map(list, &redact(&1, nil))

  defp redact_value("Bearer " <> _), do: "[REDACTED]"

  # A bearer token anywhere else in a string, such as a command line or tool output.
  defp redact_value(value) when is_binary(value) do
    value = value |> redact_text() |> HalC2.Redact.text()
    Regex.replace(@bearer, value, "Bearer [REDACTED]")
  end

  defp redact_value(value), do: value

  defp credential_key?(key) when is_binary(key),
    do: Regex.match?(@credential_key, String.replace(key, ["_", "-"], ""))

  defp credential_key?(_key), do: false

  # JSON carried as text: redacted inside, and left alone when nothing in it was.
  defp redact_text("{" <> _ = text), do: redact_json(text)
  defp redact_text("[" <> _ = text), do: redact_json(text)
  defp redact_text(text), do: text

  defp redact_json(text) do
    with {:ok, decoded} <- JSON.decode(text),
         redacted when redacted != decoded <- redact(decoded) do
      JSON.encode!(redacted)
    else
      _ -> text
    end
  end

  @doc "Whether a native event belongs in the log: streaming deltas do not."
  def persist?(%{"method" => method}) when method in @transient_methods, do: false

  def persist?(%{
        "method" => "session/update",
        "params" => %{"update" => %{"sessionUpdate" => u}}
      })
      when u in @transient_acp_updates,
      do: false

  def persist?(%{"type" => "stream_event", "event" => %{"type" => "content_block_delta"}}),
    do: false

  def persist?(%{"type" => "message.part.delta"}), do: false

  # Claude estimates its thinking tokens as it goes; its usage and result records keep the count.
  def persist?(%{"type" => "system", "subtype" => "thinking_tokens"}), do: false
  def persist?(_event), do: true

  @doc "The event itself when it fits the record budget, else its summary."
  def bound(event) do
    case fits(event, 0, {@max_chars, @max_fields}) do
      {:ok, _budget} -> event
      :error -> summarize(event)
    end
  end

  defp fits(value, _depth, {chars, fields}) when is_binary(value) do
    left = chars - String.length(value)
    if left >= 0, do: {:ok, {left, fields}}, else: :error
  end

  defp fits(_value, depth, _budget) when depth > @max_depth, do: :error

  defp fits(value, depth, {chars, fields}) when is_map(value) do
    Enum.reduce_while(value, {:ok, {chars, fields}}, fn {key, nested}, {:ok, {chars, fields}} ->
      budget = {chars - String.length(to_string(key)), fields - 1}

      with {left, fields} when left >= 0 and fields >= 0 <- budget,
           {:ok, budget} <- fits(nested, depth + 1, budget) do
        {:cont, {:ok, budget}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp fits(value, depth, {chars, fields}) when is_list(value) do
    if length(value) > fields do
      :error
    else
      Enum.reduce_while(value, {:ok, {chars, fields}}, fn nested, {:ok, {chars, fields}} ->
        case fits(nested, depth + 1, {chars, fields - 1}) do
          {:ok, budget} when elem(budget, 1) >= 0 -> {:cont, {:ok, budget}}
          _ -> {:halt, :error}
        end
      end)
    end
  end

  defp fits(_value, _depth, budget), do: {:ok, budget}

  @doc "A structural summary: routing, method, status and error fields, strings capped."
  def summarize(event) do
    {summary, _budget} = summarize(event, 0, {8 * 1024, 128})
    summary
  end

  defp summarize(value, _depth, {chars, fields}) when is_binary(value) do
    length = String.length(value)

    if length > min(1_024, chars),
      do: {%{"omittedCharacters" => length}, {chars, fields}},
      else: {value, {chars - length, fields}}
  end

  defp summarize(value, _depth, budget) when is_list(value),
    do: {%{"itemCount" => length(value)}, budget}

  defp summarize(value, depth, budget) when is_map(value) do
    if depth >= 6 do
      {%{"truncated" => true}, budget}
    else
      Enum.reduce(@summary_fields, {%{"truncated" => true}, budget}, fn key,
                                                                        {summary, {chars, fields}} ->
        case Map.fetch(value, key) do
          {:ok, nested} when fields > 0 ->
            {nested, budget} = summarize(nested, depth + 1, {chars, fields - 1})
            {Map.put(summary, key, nested), budget}

          _ ->
            {summary, {chars, fields}}
        end
      end)
    end
  end

  defp summarize(value, _depth, budget), do: {value, budget}
end

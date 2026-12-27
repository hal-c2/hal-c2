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

  A line that is not JSON is logged as a `decode_failed` record with its first KiB, never as
  raw text. A tool reported as it runs (ACP `tool_call_update`, Pi `tool_execution_update`)
  is logged at its first event and when it settles (`completed`, `failed`, its end), not at
  each snapshot of its growing output in between (`settle/2`).

  Beside them, as `[<iso time>] CANON: <json>`, are the changes HAL-C2 commits to the
  thread's stream (`made/2`), its own events made of the provider's: one record per change,
  `{"kind", "entity", "patch"}`, streamed text and running output sizes left out.

  A log named `{:shape, thread_id}` (an OpenCode thread's, `for_agent/2`) keeps the shape of
  what passed and none of its content: a line's direction, kind, method and kind of update
  with the size of what it carried, and a change's entity and fields without their values.

  When the folder cannot be created as the MC starts (`prepare/0`), the MC runs without
  provider event logging and warns why. A write that fails while it runs warns once per
  streak of failures: the writes after it are dropped quietly until one succeeds, and the
  next failure warns again.

  Events outside any thread go to `events._global.log`. A log rotates at 10 MiB and a thread
  keeps ten files (`HalC2.Traces.rotate/3`); `HalC2.ProviderLog.Retention` removes files older
  than 14 days, then the oldest until all of them fit in 512 MiB, sparing the files written
  since its last check or within the last hour. Claude's thinking-token counters are left out.
  """

  require Logger

  @typedoc "Whose log: a thread's, one that only keeps the shape of what passed, or no thread's."
  @type log :: String.t() | {:shape, String.t()} | nil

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
    update sessionUpdate toolCallId entity patch byteLength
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

  @doc """
  Turns provider event logging off for this run when its folder cannot be created, with a
  warning saying why; the MC goes on without it. Run as the MC starts
  (`HalC2.ProviderLog.Retention`).
  """
  # The folder is the MC's own, under its state directory; nothing a client sends names it.
  # sobelow_skip ["Traversal.FileModule"]
  def prepare do
    Application.delete_env(:hal_c2, :provider_log_failing)

    if enabled?() do
      case File.mkdir_p(dir()) do
        :ok ->
          :ok

        {:error, reason} ->
          Application.put_env(:hal_c2, :provider_event_log, false)

          Logger.warning(
            "Provider event logging is off: its folder #{dir()} cannot be created " <>
              "(#{:file.format_error(reason)})"
          )

          {:error, reason}
      end
    else
      :ok
    end
  end

  @doc "The log of `thread_id` on provider instance `agent`: shapes only for OpenCode."
  @spec for_agent(String.t() | nil, String.t() | nil) :: log
  def for_agent(thread_id, agent) do
    if thread_id != nil and agent != nil and HalC2.Acp.driver(agent) == "opencode",
      do: {:shape, thread_id},
      else: thread_id
  end

  @doc "Logs one raw line a provider sent to `log` (nil: no thread), when logging is on."
  def native(log, line) do
    _ = native(log, line, %{})
    :ok
  end

  @doc """
  `native/2` for a connection that keeps `tools`, the running tools `settle/2` has seen, and
  gets them back for its next line.
  """
  def native(log, line, tools) do
    if enabled?() do
      case JSON.decode(line) do
        {:ok, event} ->
          {log?, tools} = settle(tools, event)
          if log? and persist?(event), do: write(log, shaped(log, event))
          tools

        {:error, reason} ->
          if String.trim(line) != "", do: write(log, undecoded(log, line, reason))
          tools
      end
    else
      tools
    end
  rescue
    error ->
      warn_once(log, "Failed to log a provider event", error)
      tools
  end

  @frame_chars 1_024
  @credential_field ~r/("[\w-]*(?:authorization|api[_-]?key|token|password|secret)"\s*:\s*)"(?:[^"\\]|\\.)*"?/i

  # A line that is not JSON: how it failed and how it starts, a credential field in it
  # blanked as in a decoded one.
  defp undecoded({:shape, _thread_id}, line, _reason),
    do: %{"direction" => "incoming", "stage" => "decode_failed", "byteLength" => byte_size(line)}

  defp undecoded(_log, line, reason) do
    frame =
      line
      |> String.replace_invalid()
      |> String.slice(0, @frame_chars)
      |> then(&Regex.replace(@credential_field, &1, ~S(\1"[REDACTED]")))

    %{
      "stage" => "decode_failed",
      "error" => inspect(reason),
      "byteLength" => byte_size(line),
      "frame" => frame
    }
  end

  defp shaped({:shape, _thread_id}, event), do: shape(event)
  defp shaped(_log, event), do: event

  @doc """
  A JSON-RPC message a provider sent, without a value of its content: an agent's text, and
  a tool's input and output, may hold secrets.
  """
  def shape(event) when is_map(event) do
    {kind, payload} =
      case event do
        %{"method" => _, "id" => _} -> {"request", event["params"]}
        %{"method" => _} -> {"notification", event["params"]}
        %{"error" => error} -> {"error", error}
        _ -> {"response", event["result"]}
      end

    update = with %{"update" => %{} = update} <- payload, do: update, else: (_ -> %{})

    names =
      for {key, value} <- [
            {"method", event["method"]},
            {"update", update["sessionUpdate"]},
            {"status", update["status"]}
          ],
          is_binary(value),
          into: %{},
          do: {key, name(value)}

    Map.merge(names, %{
      "direction" => "incoming",
      "messageKind" => kind,
      "payload" => if(update == %{}, do: size(payload), else: size(update))
    })
  end

  def shape(event), do: %{"direction" => "incoming", "payload" => size(event)}

  # A name of the protocol's own, never text that arrived where one belongs.
  defp name(value),
    do:
      if(byte_size(value) <= 128 and value =~ ~r/\A[A-Za-z][A-Za-z0-9._:\/-]*\z/,
        do: value,
        else: "unknown"
      )

  defp size(value) when is_map(value),
    do: %{"valueType" => "object", "fieldCount" => map_size(value)}

  defp size(value) when is_list(value),
    do: %{"valueType" => "array", "itemCount" => length(value)}

  defp size(value) when is_binary(value),
    do: %{"valueType" => "string", "byteLength" => byte_size(value)}

  defp size(value) when is_boolean(value), do: %{"valueType" => "boolean"}
  defp size(nil), do: %{"valueType" => "null"}
  defp size(_number), do: %{"valueType" => "number"}

  @max_tools 256
  @settled ~w(completed failed)

  @doc """
  Whether a native event goes to the log, given `tools`, the tools seen running so far, and
  the tools after it. A tool's first event and the one that settles it are logged; the
  updates in between (its output growing while it runs) are not. Anything not about a
  tool is logged.
  """
  def settle(tools, event) do
    case tool(event) do
      nil -> {true, tools}
      {id, :settled} -> {true, Map.delete(tools, id)}
      {id, _running} when is_map_key(tools, id) -> {false, tools}
      # A tool that never settles (a cancelled turn) is forgotten with the rest at the cap.
      {id, _start} when map_size(tools) >= @max_tools -> {true, %{id => true}}
      {id, _start} -> {true, Map.put(tools, id, true)}
    end
  end

  defp tool(%{
         "method" => "session/update",
         "params" => %{"update" => %{"sessionUpdate" => kind, "toolCallId" => id} = update}
       })
       when kind in ["tool_call", "tool_call_update"] do
    if update["status"] in @settled, do: {id, :settled}, else: {id, :running}
  end

  defp tool(%{"type" => "tool_execution_start", "toolCallId" => id}), do: {id, :running}
  defp tool(%{"type" => "tool_execution_update", "toolCallId" => id}), do: {id, :running}
  defp tool(%{"type" => "tool_execution_end", "toolCallId" => id}), do: {id, :settled}
  defp tool(_event), do: nil

  @doc """
  Logs the changes HAL-C2 committed to a thread's stream to `log` as its `CANON` records,
  when logging is on. Streamed text (a patch that only appends) and a running command's
  output size are left out, as the provider's deltas are.
  """
  @spec made(log, [tuple]) :: :ok
  def made(log, changes) do
    if enabled?() do
      for change <- changes,
          record = made_record(change),
          do: write(log, made_shape(log, record), "CANON")
    end

    :ok
  rescue
    error -> warn_once(log, "Failed to log a thread's change", error)
  end

  defp made_record({kind, entity, patch, _at}), do: made_record({kind, entity, patch})
  defp made_record({_kind, _entity, %{"a" => _} = patch}) when map_size(patch) == 1, do: nil

  defp made_record({_kind, _entity, %{"s" => set} = patch})
       when map_size(patch) == 1 and map_size(set) == 1 and is_map_key(set, "outputSize"),
       do: nil

  defp made_record({kind, entity, patch}),
    do: %{"kind" => kind, "entity" => entity, "patch" => patch}

  # Which fields changed and to what sort of value. A record's `type` and `status` are
  # HAL-C2's own words, and stay.
  defp made_shape({:shape, _thread_id}, %{"patch" => patch} = record) do
    fields = fn
      {field, value} when field in ["type", "status"] and is_binary(value) -> {field, name(value)}
      {field, value} -> {field, size(value)}
    end

    patch =
      Map.new(patch, fn
        {op, %{} = changed} -> {op, Map.new(changed, fields)}
        {op, unset_or_flag} -> {op, unset_or_flag}
      end)

    %{record | "patch" => patch}
  end

  defp made_shape(_log, record), do: record

  defp write(log, event, stream \\ "NTIVE")
  defp write({:shape, thread_id}, event, stream), do: write(thread_id, event, stream)

  defp write(thread_id, event, stream) do
    event = redact(event)
    payload = JSON.encode!(bound(event))

    payload =
      if byte_size(payload) > @max_chars, do: JSON.encode!(summarize(event)), else: payload

    at = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
    path = path(thread_id)
    line = ["[", at, "] ", stream, ": ", payload, ?\n]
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

    written()
  end

  @doc """
  Logs how a provider session starts: the model, mode and working folder, and the names of the
  MCP servers attached. Nothing else of its options is kept, so an environment or a server's
  credentials cannot reach the log.
  """
  def options(log, opts) do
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

    if enabled?() and log, do: write(log, event)
    :ok
  rescue
    error -> warn_once(log, "Failed to log a provider event", error)
  end

  # One warning per streak of failed writes, whichever log they were for: a full disk fails
  # every event. A write that succeeds ends the streak. Reads one flag per write.
  defp warn_once(log, what, error) do
    what =
      if match?({:shape, _}, log),
        do: "Failed to write native OpenCode event log.",
        else: what <> ":"

    unless Application.get_env(:hal_c2, :provider_log_failing, false) do
      Application.put_env(:hal_c2, :provider_log_failing, true)

      Logger.warning(
        "#{what} #{Exception.message(error)} (later failures are not logged until a write succeeds)"
      )
    end

    :ok
  end

  defp written do
    if Application.get_env(:hal_c2, :provider_log_failing, false),
      do: Application.delete_env(:hal_c2, :provider_log_failing)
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

defmodule HalC2.Acp.Antigravity.TurnRecord do
  @moduledoc """
  How an Antigravity turn ended by Antigravity's own record of the session.

  Antigravity answers a prompt that a spent quota or a refused request stopped as it
  answers any other: with a reply and `end_turn`. Only the session's database in the
  instance's profile tells them apart: the turn's last step is then an error. What the
  reply says is never looked at, since a reply may talk about anything.

  `mark/2` notes where the record stood before the prompt and `failure/2` reads what the
  prompt added to it. The database is only read, and a record that is missing, is not the
  session's own file or cannot be read leaves the turn as Antigravity answered it.
  """

  require Logger

  alias Exqlite.Sqlite3
  alias HalC2.Acp.Antigravity

  # Google's `CORTEX_STEP_TYPE_ERROR_MESSAGE`. The error leads the step; a stack follows.
  @error_step 17
  @last_step """
  SELECT idx, step_type, substr(step_payload, 1, 16384) FROM steps
  WHERE idx > ?1 ORDER BY idx DESC LIMIT 1
  """

  # The ways the runtimes write a refused request, the last without the status's name.
  @api_error ~r/Error (\d{3}), Message: ((?:(?!, Status: |Error \d{3}, Message: ).)+), Status: ([A-Z_]+|\d{3}[^,\n]*)/s
  @coded_error ~r/(?:(?<![A-Z_])([A-Z_]+)|request failed) \(code (\d{3})\): (\P{Cc}+)/u

  # An executor Antigravity could not construct (its MCP load failed, #4457): the one
  # line up to the stack that follows it, told in its own words rather than ours.
  @executor_error ~r/(?:failed to construct executor: \P{Cc}+|MCP load failed\P{Cc}+)/u
  # Its checkpoint validation found no channel for a checkpoint this conversation
  # holds, so the invocation never started.
  @checkpoint_lost "could not find doneCh for checkpoint"

  # Details come as a Go map (`reason:QUOTA_EXHAUSTED`) or as JSON (`"reason": "QUOTA_…"`).
  @quota ~r/\breason"?\s*:\s*"?QUOTA_EXHAUSTED\b/
  @reset_at ~r/\bquotaResetTimeStamp"?\s*:\s*"?([^\s\]",}]+)/
  @go_duration "((?:\\d+(?:\\.\\d+)?(?:ns|us|µs|μs|ms|h|m|s))+)"
  # The quota's own reset, else a rate limit's retry, else the message's words for it.
  @reset_in [
    Regex.source(~r/\bquotaResetDelay"?\s*:\s*"?/) <> @go_duration,
    Regex.source(~r/\bretryDelay"?\s*:\s*"?/) <> @go_duration,
    "\\bResets in " <> @go_duration
  ]
  @unit_ms %{
    "ns" => 1.0e-6,
    "us" => 1.0e-3,
    "µs" => 1.0e-3,
    "μs" => 1.0e-3,
    "ms" => 1,
    "s" => 1000,
    "m" => 60_000,
    "h" => 3_600_000
  }

  @doc """
  Where the record of `session_id` stands: what `failure/2` takes once the prompt sent
  next has ended. Nil when nothing can be told from it.
  """
  def mark(instance, session_id) do
    if is_binary(session_id) and session_id =~ ~r/\A[\w-]+\z/ do
      path =
        Path.join([
          Antigravity.profile(instance),
          "antigravity-acp",
          "conversations",
          session_id <> ".db"
        ])

      case file(path) do
        # The prompt creates it.
        :none -> %{path: path, file: nil, step: -1}
        nil -> nil
        file -> with step when is_integer(step) <- last(path), do: mark(path, file, step)
      end
    end
  end

  defp mark(path, file, step), do: %{path: path, file: file, step: step}

  defp last(path) do
    case step_after(path, -1) do
      {:ok, nil} -> -1
      {:ok, {step, _, _}} -> step
      :error -> nil
    end
  end

  @doc """
  The failure the prompt sent at `mark` ended on, nil when it ended on none. A reset the
  error counts from itself counts from `now_ms`, or is left out when that is nil: the
  caller cannot tell when the error came.
  """
  def failure(nil, _now_ms), do: nil

  def failure(%{path: path, file: before, step: step}, now_ms) do
    with %{} = file <- file(path),
         true <- before in [nil, file],
         {:ok, {_, @error_step, payload}} <- step_after(path, step),
         do: read(payload || "", now_ms),
         else: (_ -> nil)
  end

  @doc "The failure an error step's `payload` describes; `failure/2` finds the step."
  def read(payload, now_ms) do
    text = String.replace_invalid(payload)

    case {api_error(text), text =~ @quota} do
      {error, true} ->
        limit("You have reached your Antigravity quota for this period.", error, text, now_ms)

      {%{code: code, status: status} = error, _}
      when code == 429 or status == "RESOURCE_EXHAUSTED" ->
        limit(error.message, error, text, now_ms)

      {%{} = error, _} ->
        %{
          "class" => "provider_error",
          "message" => error.message,
          "code" => error.status,
          "retryable" => error.code >= 500
        }

      {nil, _} ->
        own_error(text)
    end
  end

  # An error of Antigravity's own making, told as far as it can be: a checkpoint it
  # lost track of by name, an executor it could not construct in its words, and
  # anything else only in the log.
  defp own_error(text) do
    cond do
      text =~ @checkpoint_lost ->
        %{
          "class" => "provider_error",
          "message" =>
            "Antigravity lost track of this conversation's checkpoint and stopped " <>
              "the turn. That conversation can no longer run, so the next message " <>
              "starts a new conversation handed this thread's history.",
          "code" => "checkpoint_lost",
          "retryable" => nil
        }

      detail = executor_error(text) ->
        %{
          "class" => "provider_error",
          "message" => "Antigravity stopped this turn because of an error: #{detail}",
          "code" => nil,
          "retryable" => nil
        }

      true ->
        Logger.warning(
          "Antigravity stopped a turn with an error HAL-C2 does not recognise: " <>
            excerpt(text)
        )

        %{
          "class" => "provider_error",
          "message" => "Antigravity stopped this turn because of an error.",
          "code" => nil,
          "retryable" => nil
        }
    end
  end

  defp executor_error(text) do
    with [detail] <- Regex.run(@executor_error, text),
         detail =
           detail
           |> String.trim()
           |> String.trim_trailing("�")
           |> HalC2.Acp.Stderr.redact()
           |> HalC2.Redact.text(),
         true <- detail != "",
         do: String.slice(detail, 0, 500),
         else: (_ -> nil)
  end

  # A short printable lead of `text`, for the log line a generic message cannot carry:
  # redacted before it is cut, as redaction can change its length.
  defp excerpt(text) do
    text
    |> String.replace(~r/\p{Cc}+/u, " ")
    |> HalC2.Acp.Stderr.redact()
    |> HalC2.Redact.text()
    |> String.trim()
    |> String.slice(0, 500)
  end

  defp limit(message, error, text, now_ms) do
    %{
      "class" => "usage_limit",
      "message" => message,
      "code" => if(error, do: error.status, else: "QUOTA_EXHAUSTED"),
      "retryable" => true,
      "resetAt" => reset_at(text, now_ms)
    }
  end

  defp api_error(text) do
    with nil <- Regex.run(@api_error, text),
         nil <- Regex.run(@coded_error, text) do
      nil
    else
      [all, code, message, status] ->
        if String.starts_with?(all, "Error "),
          do: error(code, message, status),
          else: error(message, status, code)
    end
  end

  defp error(code, message, status) do
    %{
      code: String.to_integer(code),
      message: String.trim(message),
      status: if(status == "", do: code, else: status)
    }
  end

  defp reset_at(text, now_ms) do
    with [_, at] <- Regex.run(@reset_at, text),
         {:ok, at, _} <- DateTime.from_iso8601(at) do
      DateTime.to_iso8601(at)
    else
      _ ->
        with true <- is_integer(now_ms),
             [_, delay] <- Enum.find_value(@reset_in, &Regex.run(Regex.compile!(&1, "u"), text)),
             ms when ms > 0 <- duration_ms(delay),
             do: HalC2.Projection.JS.iso(now_ms + ms),
             else: (_ -> nil)
    end
  end

  defp duration_ms(delay) do
    for [_, n, unit] <- Regex.scan(~r/(\d+(?:\.\d+)?)(ns|us|µs|μs|ms|h|m|s)/u, delay),
        reduce: 0 do
      ms -> ms + elem(Float.parse(n), 0) * @unit_ms[unit]
    end
    |> round()
  end

  # The session's own file, by what tells it from another put in its place; `:none` when
  # there is none yet, nil for a link or anything else.
  defp file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, links: 1} = stat} -> Map.take(stat, [:major_device, :inode])
      {:error, :enoent} -> :none
      _ -> nil
    end
  end

  # The last step after `step`: `{:ok, {idx, type, payload} | nil}`. A file Antigravity
  # has written no steps to yet has none.
  defp step_after(path, step) do
    with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 100"),
             {:ok, stmt} <- Sqlite3.prepare(db, @last_step),
             :ok <- Sqlite3.bind(stmt, [step]),
             {:ok, rows} <- Sqlite3.fetch_all(db, stmt) do
          {:ok, rows |> List.first() |> then(&(&1 && List.to_tuple(&1)))}
        else
          {:error, "no such table" <> _} -> {:ok, nil}
          _ -> :error
        end
      after
        Sqlite3.close(db)
      end
    else
      _ -> :error
    end
  end
end

defmodule HalC2.Claude.ConversationLoad do
  @moduledoc """
  What a Claude conversation holds of the thread's messages, and which PDFs it still has
  room for as documents (Upstream #21358).

  Claude sends the whole conversation with every request, so a document counts for as
  long as the conversation holds it. A request takes at most 100 pages of PDF on a model
  whose context window is under 1M tokens (600 above), and 32 MB on most platforms (128
  on Anthropic's own API, 20 on Bedrock), in which a file is base64, a third larger:

    * https://platform.claude.com/docs/en/build-with-claude/pdf-support
    * https://platform.claude.com/docs/en/api/overview#request-size-limits

  A PDF past `@max_pages` or `@max_bytes` goes by its saved path, which the message
  always says (`HalC2.Attachments.prompt_text/2`). Images are counted and never held
  back. Claude's answers and what its tools read are not counted: the bytes between
  `@max_bytes` and 32 MB are theirs.

  A load is `%{"pages" => pages, "bytes" => bytes}`. Each provider turn records the
  conversation's at that point (`conversationLoad`), so what a conversation holds now is
  what its latest turn still in it says, also after a restart, a resumed session or a
  rewind (`before/2`). Within a turn it is a `t:turn_load/0`, as a compaction leaves out
  what Claude had read by then and keeps what it had not.
  """

  alias HalC2.Attachments
  alias HalC2.Orchestration.TurnWriter
  alias HalC2.StreamState

  @max_pages 100
  @max_bytes 28 * 1024 * 1024
  # The JSON around a file's base64.
  @envelope 128

  @typedoc "What the conversation held before the turn, and what each message sent in it adds."
  @type turn_load :: %{base: map, sent: [{:prompt | String.t(), map}]}

  def none, do: %{"pages" => 0, "bytes" => 0}

  @doc "A turn's load, all told."
  def total(%{base: base, sent: sent}),
    do: Enum.reduce(sent, base, fn {_message, added}, load -> plus(load, added) end)

  @doc """
  The content blocks of a message's files, for a conversation that holds `load`: every
  image, then each PDF there is room for. With them, what the message adds to the load.
  """
  def media(text, attachments, load) do
    images = Attachments.native_images(attachments)

    said = byte_size(Attachments.prompt_text(text, attachments))

    pictures =
      images |> Enum.map(fn {_mime, data} -> byte_size(data) + @envelope end) |> Enum.sum()

    added = %{"pages" => 0, "bytes" => said + pictures}

    {documents, added} =
      Enum.flat_map_reduce(attachments, added, fn attachment, added ->
        case document(attachment, plus(load, added)) do
          {data, pages} ->
            held = %{"pages" => pages, "bytes" => byte_size(data) + @envelope}
            {[block("document", "application/pdf", data)], plus(added, held)}

          nil ->
            {[], added}
        end
      end)

    {for({mime, data} <- images, do: block("image", mime, data)) ++ documents, added}
  end

  defp block(type, mime, data),
    do: %{
      "type" => type,
      "source" => %{"type" => "base64", "media_type" => mime, "data" => data}
    }

  # Its size is looked at first, so a file there is no room for is never read.
  defp document(%{path: path} = attachment, load) when is_binary(path) do
    with true <- pdf?(attachment),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path),
         true <- load["bytes"] + encoded(size) + @envelope <= @max_bytes,
         {:ok, bytes} <- File.read(path),
         {:ok, pages} <- Attachments.PdfPages.count(bytes),
         true <- load["pages"] + pages <= @max_pages do
      {Base.encode64(bytes), pages}
    else
      _ -> nil
    end
  end

  defp document(_attachment, _load), do: nil

  # A browser that knows no type for the file sends it as plain bytes, under its name.
  defp pdf?(%{type: "file"} = attachment) do
    mime = attachment[:mime_type] || ""

    mime |> String.split(";") |> hd() |> String.trim() |> String.downcase() == "application/pdf" or
      String.downcase(Path.extname(attachment[:name] || "")) == ".pdf"
  end

  defp pdf?(_attachment), do: false

  defp encoded(size), do: 4 * div(size + 2, 3)

  defp plus(a, b),
    do: %{"pages" => a["pages"] + b["pages"], "bytes" => a["bytes"] + b["bytes"]}

  @doc """
  What `turn`'s conversation holds before it: nothing for a new one, the source's at the
  fork point for a fork, else what its latest turn left.
  """
  def before(thread_id, turn) do
    own = HalC2.Streams.state(thread_id)

    cond do
      TurnWriter.new_conversation?(turn) -> none()
      fork = forked(own, turn) -> held(fork.source, fork.thread, fork.provider_thread, fork.at)
      true -> held(own, thread_id, turn.ids.provider_thread, turn.run_ordinal)
    end
  end

  # Where the run forks its conversation from. A session moved here from another machine
  # is forked too, from this thread's own.
  defp forked(own, %{fork: %{} = fork, ids: %{run: run_id}})
       when not is_map_key(fork, :carried) do
    with %{"sourceThreadId" => thread, "sourcePoint" => %{"runId" => point}} <-
           own
           |> StreamState.list("context-transfer")
           |> Enum.find(&(&1["targetRunId"] == run_id)),
         source = HalC2.Streams.state(thread),
         %{"ordinal" => at, "providerThreadId" => provider_thread} <-
           StreamState.get(source, "run")[point] do
      %{source: source, thread: thread, provider_thread: provider_thread, at: at + 1}
    else
      _ -> nil
    end
  end

  defp forked(_own, _turn), do: nil

  # The load after the conversation's last recorded turn of a run before ordinal `before`.
  # Claude instances on one home share a conversation, each with a provider thread of its
  # own.
  defp held(stream, thread_id, provider_thread, before) do
    threads = StreamState.get(stream, "provider-thread")
    native = get_in(threads, [provider_thread, "nativeThreadRef", "nativeId"])

    shared? = fn id ->
      id == provider_thread or
        (native != nil and get_in(threads, [id, "nativeThreadRef", "nativeId"]) == native)
    end

    attempts = StreamState.get(stream, "run-attempt")
    runs = StreamState.get(stream, "run")

    in_conversation? = fn run ->
      run["status"] != "rolled_back" and (run["ordinal"] || 0) < before
    end

    stream
    |> StreamState.list("provider-turn")
    |> Enum.filter(
      &(is_map(&1["conversationLoad"]) and shared?.(&1["providerThreadId"]) and
          in_conversation?.(runs[attempts[&1["runAttemptId"]]["runId"]] || %{}))
    )
    |> Enum.max_by(&{&1["ordinal"], &1["startedAt"]}, fn -> nil end)
    |> case do
      %{"conversationLoad" => load} -> load
      nil -> unrecorded(thread_id, &in_conversation?.(runs[&1] || %{}))
    end
  end

  # A conversation from before its turns recorded a load holds the images it was sent, as
  # far as the thread knows: no document, and too much where Claude compacted it.
  defp unrecorded(thread_id, in_conversation?) do
    HalC2.Streams.read(thread_id, fn stream ->
      for message <- StreamState.all(stream, "message"),
          in_conversation?.(message["runId"]),
          %{"type" => "image", "sizeBytes" => size} when is_integer(size) <-
            message["attachments"] || [],
          reduce: none(),
          do: (load -> plus(load, %{"pages" => 0, "bytes" => encoded(size) + @envelope}))
    end)
  end
end

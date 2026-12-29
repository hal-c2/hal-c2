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
  rewind (`before/2`). A turn without one is an older MC's, which sent images and no
  document, or a wake's, which has no message. Within a turn it is a `t:turn_load/0`, as
  a compaction leaves out what Claude had read by then and keeps what it had not.
  """

  alias HalC2.Attachments
  alias HalC2.Orchestration.TurnWriter
  alias HalC2.StreamState

  @max_pages 100
  @max_bytes 28 * 1024 * 1024
  # The JSON around a file's base64.
  @envelope 128
  # The bytes of PDFs read for one message, twice what a conversation has room for. The
  # runtime takes no Stop while it reads them, and one that turns out not to fit leaves
  # the room for the next as it was.
  @max_read 2 * div(@max_bytes * 3, 4)

  @typedoc "What the conversation held before the turn, and what each message sent in it adds."
  @type turn_load :: %{base: map, sent: [{:prompt | String.t(), map}]}

  def none, do: %{"pages" => 0, "bytes" => 0}

  @doc "A turn's load, all told."
  def total(%{base: base, sent: sent}),
    do: Enum.reduce(sent, base, fn {_message, added}, load -> plus(load, added) end)

  @doc """
  The content blocks of a message's files, for a conversation that holds `load`: every
  image, then each PDF there is room for. With them, what the message adds to the load.
  No PDF is read once the pages are used up, nor past `@max_read` bytes of them.
  """
  def media(text, attachments, load) do
    images = Attachments.native_images(attachments)

    said =
      text
      |> Attachments.prompt_text(attachments)
      |> JSON.encode_to_iodata!()
      |> IO.iodata_length()

    pictures =
      images |> Enum.map(fn {_mime, data} -> byte_size(data) + @envelope end) |> Enum.sum()

    added = %{"pages" => 0, "bytes" => said + pictures}

    {documents, {added, _room}} =
      Enum.flat_map_reduce(attachments, {added, @max_read}, fn attachment, {added, room} ->
        case document(attachment, plus(load, added), room) do
          {{data, pages}, read} ->
            held = %{"pages" => pages, "bytes" => byte_size(data) + @envelope}
            {[block("document", "application/pdf", data)], {plus(added, held), room - read}}

          {nil, read} ->
            {[], {added, room - read}}
        end
      end)

    {for({mime, data} <- images, do: block("image", mime, data)) ++ documents, added}
  end

  defp block(type, mime, data),
    do: %{
      "type" => type,
      "source" => %{"type" => "base64", "media_type" => mime, "data" => data}
    }

  # The document a file goes as, if any, and how many bytes were read to tell. Its size is
  # looked at first, so a file there is no room for is never read.
  # The path is `HalC2.Attachments.path/1`'s, which the orchestration gives each attachment
  # of a message: a checked id inside the attachments folder, never a path a client names.
  # sobelow_skip ["Traversal.FileModule"]
  defp document(%{path: path} = attachment, load, room) when is_binary(path) do
    with true <- load["pages"] < @max_pages and pdf?(attachment),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= room <- File.stat(path),
         true <- load["bytes"] + encoded(size) + @envelope <= @max_bytes,
         {:ok, bytes} <- File.read(path) do
      left = @max_pages - load["pages"]

      case Attachments.PdfPages.count(bytes) do
        {:ok, pages} when pages <= left -> {{Base.encode64(bytes), pages}, byte_size(bytes)}
        _ -> {nil, byte_size(bytes)}
      end
    else
      _ -> {nil, 0}
    end
  end

  defp document(_attachment, _load, _room), do: {nil, 0}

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

    in_conversation? = fn run_id ->
      run = runs[run_id] || %{}
      run["status"] != "rolled_back" and (run["ordinal"] || 0) < before
    end

    {recorded, unrecorded} =
      for(
        turn <- StreamState.list(stream, "provider-turn"),
        shared?.(turn["providerThreadId"]),
        run_id <- [attempts[turn["runAttemptId"]]["runId"]],
        in_conversation?.(run_id),
        do: {run_id, turn}
      )
      |> Enum.split_with(fn {_run_id, turn} -> is_map(turn["conversationLoad"]) end)

    case Enum.max_by(recorded, fn {_, t} -> {t["ordinal"], t["startedAt"]} end, fn -> nil end) do
      {_run_id, %{"conversationLoad" => load, "ordinal" => last}} ->
        # Turns an older MC ran since, between a downgrade and the upgrade after it.
        since = for {run_id, %{"ordinal" => at}} <- unrecorded, at > last, do: run_id
        if since == [], do: load, else: plus(load, images(thread_id, &(&1["runId"] in since)))

      nil ->
        images(thread_id, &in_conversation?.(&1["runId"]))
    end
  end

  @doc """
  What the messages of `turn` sent before `joining` add to its conversation, for a turn an
  older MC began: a steer is in the thread before it reaches the runtime.
  """
  def sent_unrecorded(thread_id, turn, joining),
    do: images(thread_id, &(&1["runId"] == turn.ids.run and &1["id"] != joining))

  # The images of the messages `sent?` picks, which is all an older MC's turns added that
  # counts: no document, and too much where Claude compacted them away.
  defp images(thread_id, sent?) do
    HalC2.Streams.read(thread_id, fn stream ->
      for message <- StreamState.all(stream, "message"),
          sent?.(message),
          %{"type" => "image", "sizeBytes" => size} when is_integer(size) <-
            message["attachments"] || [],
          reduce: none(),
          do: (load -> plus(load, %{"pages" => 0, "bytes" => encoded(size) + @envelope}))
    end)
  end
end

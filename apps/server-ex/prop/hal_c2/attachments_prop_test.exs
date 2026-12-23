defmodule HalC2.AttachmentsPropTest do
  @moduledoc """
  A state machine over a thread's attachment claims (`HalC2.Attachments`): clients
  upload and discard files, messages claim the uploads they name into the thread
  (`claim/3`), and the MC then accepts each message or refuses it and gives its uploads
  back (`release/2`), in any order, with claims of other messages in between.

  Some claims go under a message's id and some under none, as a question's answer does.
  A client may send either again (`resend/1`), after an answer it never got (the MC
  could not say whether it took the message) or one it did: a claim by id names the
  copies it made before, whatever became of the uploads, and one without an id makes
  copies of its own, which go. A claim over what a provider takes in one message
  (`claim_too_much/2`) is refused.

  Another thread may name a message's copy (`claim_elsewhere/1`), and an upload may
  stop arriving and lie unfinished past an hour (`abandon/0`).

  The promise: a claim takes every upload a message names or none of them, and a
  message naming one attachment twice or more than a provider takes takes none; a message
  sent again stores its files once; a message holds copies of its own, so
  two messages naming one upload never share a file; another thread cannot claim a
  thread's copy; a refused message's copies are gone and its uploads can be sent again;
  unfinished bytes are swept; and the copies an accepted or undecided message names are
  never lost, overwritten or left over. One upload is a document: its text is read as it
  is stored, and every copy of it keeps that text beside it, gone with the copy.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Attachments

  @moduletag timeout: :infinity

  @thread "t"
  @uploads 1..3
  # An id no client was ever given an upload for.
  @never "pending-00000000-0000-0000-0000-000000000000"
  @document 3

  property "claims take all or nothing, and a release gives back only its own copies",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      HalC2.Prop.scratch_home("attachments")
      :persistent_term.erase({Attachments, :secret})
      Process.put(:attachments, %{})
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # Which uploads are pending, and each message by number: what it named and where it is.
  def initial_state, do: %{pending: MapSet.new(), messages: %{}, next: 1}

  def command(state) do
    sent = for {m, %{phase: :sent}} <- state.messages, do: m
    undecided = for {m, %{phase: :claimed}} <- state.messages, do: m

    name =
      if sent == [],
        do: {:upload, oneof(Enum.to_list(@uploads))},
        else: oneof([{:upload, oneof(Enum.to_list(@uploads))}, {:copy, oneof(sent)}])

    frequency(
      [
        {3, {:call, __MODULE__, :upload, [oneof(Enum.to_list(@uploads))]}},
        {1, {:call, __MODULE__, :discard, [oneof(Enum.to_list(@uploads))]}},
        {5,
         {:call, __MODULE__, :claim, [state.next, boolean(), resize(3, non_empty(list(name)))]}},
        {1,
         {:call, __MODULE__, :claim_too_much,
          [oneof([:files, :bytes]), resize(3, non_empty(list(name)))]}},
        {1, {:call, __MODULE__, :abandon, []}}
      ] ++
        if(undecided == [],
          do: [],
          else: [{5, {:call, __MODULE__, :decide, [oneof(undecided), oneof([:accept, :refuse])]}}]
        ) ++
        if(sent == [],
          do: [],
          else: [{1, {:call, __MODULE__, :claim_elsewhere, [oneof(sent)]}}]
        ) ++
        if(sent ++ undecided == [],
          do: [],
          else: [{3, {:call, __MODULE__, :resend, [oneof(sent ++ undecided)]}}]
        )
    )
  end

  def precondition(state, {:call, _, :claim, [m, _by_id, names]}),
    do: m == state.next and nameable?(state, names)

  def precondition(state, {:call, _, :claim_too_much, [_, names]}), do: nameable?(state, names)

  def precondition(state, {:call, _, :upload, [u]}), do: not MapSet.member?(state.pending, u)

  def precondition(state, {:call, _, :decide, [m, _]}),
    do: match?(%{phase: :claimed}, state.messages[m])

  def precondition(state, {:call, _, :claim_elsewhere, [m]}),
    do: match?(%{phase: :sent}, state.messages[m])

  def precondition(state, {:call, _, :resend, [m]}),
    do: match?(%{phase: phase} when phase in [:claimed, :sent], state.messages[m])

  def precondition(_state, _call), do: true

  defp nameable?(state, names) do
    Enum.all?(names, fn
      {:upload, _} -> true
      {:copy, from} -> match?(%{phase: :sent}, state.messages[from])
    end)
  end

  def next_state(state, _result, {:call, _, :upload, [u]}),
    do: %{state | pending: MapSet.put(state.pending, u)}

  def next_state(state, _result, {:call, _, :discard, [u]}),
    do: %{state | pending: MapSet.delete(state.pending, u)}

  def next_state(state, _result, {:call, _, :claim, [m, _by_id, names]}) do
    phase = if claimable?(state, names), do: :claimed, else: :failed
    message = %{phase: phase, first: file(state, hd(names), m)}
    %{state | messages: Map.put(state.messages, m, message), next: m + 1}
  end

  def next_state(state, _result, {:call, _, :decide, [m, outcome]}) do
    phase = if outcome == :accept, do: :sent, else: :refused
    %{state | messages: Map.update!(state.messages, m, &%{&1 | phase: phase})}
  end

  def next_state(state, _result, {:call, _, call, _})
      when call in [:resend, :claim_too_much, :claim_elsewhere, :abandon],
      do: state

  def postcondition(state, {:call, _, :claim, [_, _, names]} = call, result) do
    result == if(claimable?(state, names), do: :ok, else: :error) and
      holds(next_state(state, result, call))
  end

  def postcondition(state, call, result),
    do: result == :ok and holds(next_state(state, result, call))

  # One attachment named twice is refused: a name is an upload, or a sent message's copy,
  # and two names are one attachment when they stand for the same file.
  defp claimable?(state, names) do
    files = Enum.map(names, &file(state, &1, nil))

    Enum.uniq(files) == files and
      Enum.all?(names, fn
        {:upload, u} -> MapSet.member?(state.pending, u)
        {:copy, _} -> true
      end)
  end

  # The file a name stands for: an upload's own, or the file a sent message's first
  # attachment is. A message names a thread's own copy as it is, so a copy of a copy is
  # still the first copy's file.
  defp file(_state, {:upload, u}, nil), do: {:upload, u}
  defp file(_state, {:upload, _}, m), do: {:copy, m}
  defp file(state, {:copy, from}, _), do: state.messages[from].first

  # --- the real calls ---------------------------------------------------------------

  # The last upload is a document, read into text as it is stored
  # (`HalC2.Attachments.DocumentText`); the others are images.
  def upload(u) do
    {type, name, bytes, text} =
      if u == @document do
        phrase = Base.encode16(:crypto.strong_rand_bytes(8))
        bytes = HalC2.Test.Documents.docx(HalC2.Test.Documents.docx_paragraph(phrase))
        {"file", "#{u}.docx", bytes, phrase <> "\n"}
      else
        {"image", "#{u}.png", :crypto.strong_rand_bytes(16 + u), nil}
      end

    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      Attachments.create_upload_url(%{
        "type" => type,
        "name" => name,
        "mimeType" => if(type == "image", do: "image/png", else: "application/octet-stream"),
        "sizeBytes" => byte_size(bytes)
      })

    :ok = Attachments.store(token, bytes)
    attachment = %{"type" => type, "id" => id, "name" => name, "sizeBytes" => byte_size(bytes)}

    update(
      &(&1
        |> Map.put({:upload, u}, attachment)
        |> Map.put({:bytes, id}, bytes)
        |> Map.put({:text, bytes}, text))
    )
  end

  def discard(u) do
    case get({:upload, u}) do
      nil -> :ok
      %{"id" => id} -> {:ok, nil} = Attachments.delete(%{"attachmentId" => id})
    end

    update(&Map.delete(&1, {:upload, u}))
  end

  def claim(m, by_id, names) do
    attachments = Enum.map(names, &attachment/1)
    message_id = if by_id, do: "message-#{m}"

    case Attachments.claim(@thread, attachments, message_id) do
      {:ok, claimed} ->
        update(
          &(&1
            |> Map.put({:message, m}, {attachments, claimed})
            |> Map.put({:message_id, m}, message_id))
        )

      {:error, _} ->
        :error
    end
  end

  def decide(m, :accept) when is_integer(m), do: :ok

  def decide(m, :refuse) do
    {attachments, claimed} = get({:message, m})
    Attachments.release(attachments, claimed)
  end

  # Another thread names a message's copy as if it were its own upload: refused, and
  # nothing is copied.
  def claim_elsewhere(m) do
    before = Path.wildcard(Path.join(Attachments.dir(), "*"))

    case Attachments.claim("elsewhere", [attachment({:copy, m})]) do
      {:error, _} -> if Path.wildcard(Path.join(Attachments.dir(), "*")) == before, do: :ok
      {:ok, _} -> :claimed
    end
  end

  # Bytes of an upload that stopped arriving two hours ago; the next upload URL sweeps
  # them (the sweep runs at most every 15 minutes, so this starts a fresh window).
  def abandon do
    part = Path.join(Attachments.dir(), "pending-#{System.unique_integer([:positive])}.png.part")
    File.mkdir_p!(Attachments.dir())
    File.write!(part, "half")
    File.touch!(part, System.os_time(:second) - 2 * 60 * 60)
    :persistent_term.erase({Attachments, :swept})

    {:ok, _} =
      Attachments.create_upload_url(%{
        "name" => "x.png",
        "mimeType" => "image/png",
        "sizeBytes" => 1
      })

    if File.exists?(part), do: :kept, else: :ok
  end

  # What the message named, once more. Under its id it names the copies it has; without
  # one it makes others, which the MC gives back when it finds the first claim's.
  def resend(m) do
    {attachments, claimed} = get({:message, m})
    message_id = get({:message_id, m})

    case Attachments.claim(@thread, attachments, message_id) do
      {:ok, ^claimed} when is_binary(message_id) -> :ok
      again when is_binary(message_id) -> {:other_copies, again}
      {:ok, again} -> Attachments.release(attachments, again)
      {:error, _} -> :ok
    end
  end

  # Names the uploads beside more than a provider takes: files past the count, or an image
  # past the bytes.
  def claim_too_much(past, names) do
    beside =
      case past do
        :files -> for n <- 1..100, do: %{"type" => "file", "id" => "own-#{n}", "sizeBytes" => 1}
        :bytes -> [%{"type" => "image", "id" => "own", "sizeBytes" => 80 * 1024 * 1024}]
      end

    # The bytes are past the limit only beside an image, so one more is named.
    image = %{"type" => "image", "id" => "own-image", "sizeBytes" => 1}
    attachments = names |> Enum.map(&attachment/1) |> Enum.uniq_by(& &1["id"])

    case Attachments.claim(@thread, attachments ++ [image | beside], "too-much") do
      {:error, _} -> :ok
      {:ok, _} -> :claimed
    end
  end

  defp attachment({:upload, u}),
    do: get({:upload, u}) || %{"type" => "image", "id" => @never, "name" => "#{u}.png"}

  defp attachment({:copy, m}) do
    {_, [first | _]} = get({:message, m})
    first
  end

  defp get(key), do: Map.get(Process.get(:attachments), key)

  defp update(fun) do
    Process.put(:attachments, fun.(Process.get(:attachments)))
    :ok
  end

  # --- what must hold after every step ------------------------------------------------

  defp holds(state) do
    held =
      for {m, %{phase: phase}} <- state.messages, phase in [:claimed, :sent, :refused] do
        {attachments, claimed} = get({:message, m})

        # What this claim made: copies under a new id, of the bytes their upload had.
        copies =
          for {%{"id" => from}, %{"id" => id}} <- Enum.zip(attachments, claimed),
              from != id,
              do: {id, get({:bytes, from})}

        {phase, copies, claimed}
      end

    kept = for {phase, copies, _} <- held, phase != :refused, copy <- copies, do: copy
    given_back = for {:refused, copies, _} <- held, {id, _} <- copies, do: id
    named = for {phase, _, claimed} <- held, phase != :refused, a <- claimed, do: a

    pending =
      for u <- state.pending,
          do: {get({:upload, u})["id"], get({:bytes, get({:upload, u})["id"]})}

    files = Path.wildcard(Path.join(Attachments.dir(), "*"))
    ids = Enum.map(kept, &elem(&1, 0))

    # Every copy an accepted or undecided message made, and every pending upload, is on
    # disk as it was stored, a document's with its text beside it; every file a message
    # names exists; a refused message's copies are gone, text and all; no two messages
    # share a copy; and nothing else is left.
    Enum.all?(kept ++ pending, fn {id, bytes} ->
      path = Attachments.path(%{"id" => id}) || ""

      File.read(path) == {:ok, bytes} and
        case get({:text, bytes}) do
          nil -> not File.exists?(path <> ".txt")
          text -> File.read(path <> ".txt") == {:ok, text}
        end
    end) and
      Enum.all?(named, &Attachments.path/1) and
      Enum.all?(given_back, &(Attachments.path(%{"id" => &1}) == nil)) and
      length(Enum.uniq(ids)) == length(ids) and
      length(files) ==
        Enum.sum(for {_, bytes} <- kept ++ pending, do: if(get({:text, bytes}), do: 2, else: 1))
  end
end

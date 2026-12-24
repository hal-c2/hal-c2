defmodule HalC2.ThreadFilesPropTest do
  @moduledoc """
  A state machine over the files a thread's messages and question answers carry, through
  the real `thread.fork`, `thread.delete`, `queued-run.edit`, and `launch_thread`:
  - messages too long to send whole (`HalC2.Attachments.fold_long_text/3`), short
    messages, and messages with uploaded files;
  - question answers with files attached under `questionAnswer.attachmentsByQuestionId`;
  - a queued long message whose folded file another message shares, edited short;
  - a queued message whose uploaded attachment is replaced or removed by `queued-run.edit`;
  - a refused worktree launch (`reuseExistingThread: true`) with an upload and long text;
  - messages a thread was imported with (`thread.history.import`), which are in no run;
  - forks, forks of forks, forks on a read-only attachments folder, and deletes in any
    order across thread ids whose old lossy prefixes would have collided (`t`, `t-2`,
    `T.2`, `t-2-4`, ...).

  After each command:
  1. Every live thread's messages and question answers match the model, and each file they
     name is on disk, holds the expected content, and belongs to that thread's own
     injective `thread_segment/1` (so deleting any other thread leaves it untouched).
     The messages it was imported with come first, as its own, and so do a fork's (#3752).
  2. Every file in the attachments directory is either a `pending-` upload or named by an
     entity of some live thread (no orphan files).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Attachments, StreamState, ThreadArchive}

  @moduletag timeout: :infinity

  # Short of the limit by one, and past it: the second is folded into a file.
  @long 120_001

  property "a thread's files stay with it through forks, edits, refused launches, and deletes without orphans",
    numtests: HalC2.Prop.numtests(50),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("thread-files")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Orchestration.Effects,
              HalC2.Shell
            ])

            # A folder of its own: the MC's home is never a workspace root.
            work = Path.join(home, "work")
            File.mkdir_p!(work)

            {:ok, _} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "demo",
                "title" => "demo",
                "workspaceRoot" => work
              })

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # live: each live thread's %{messages: [{text, [contents]}], answers: [[contents]],
  # imported: [text]}.
  # gone: the ids no thread may be created under again.
  def initial_state, do: %{live: %{}, gone: MapSet.new(), next: 1}

  # Produces distinct thread ids whose old lossy prefixes would collide (`t`, `t-2`, `T.2`,
  # `t-2-4`, ...), exercising injective naming and exact deletion on every run.
  defp next_thread_id(1), do: "t"
  defp next_thread_id(2), do: "t-2"
  defp next_thread_id(3), do: "T.2"
  defp next_thread_id(4), do: "t-2-4"
  defp next_thread_id(n) when rem(n, 2) == 0, do: "t-#{div(n, 2)}-#{n}"
  defp next_thread_id(n), do: "T.#{div(n, 2)}.#{n}"

  def command(%{live: live} = state) do
    fresh_id = next_thread_id(state.next)
    fresh = {:call, __MODULE__, :create, [fresh_id]}

    if live == %{} do
      fresh
    else
      ids = Map.keys(live)

      frequency([
        {1, fresh},
        {3, {:call, __MODULE__, :send, [oneof(ids), oneof([:long, :file, :short]), state.next]}},
        {2, {:call, __MODULE__, :answer, [oneof(ids), state.next]}},
        {2, {:call, __MODULE__, :import_history, [oneof(ids), state.next]}},
        {1, {:call, __MODULE__, :edit_shared, [oneof(ids), state.next]}},
        {2,
         {:call, __MODULE__, :edit_replace, [oneof(ids), oneof([:replace, :clear]), state.next]}},
        {2,
         {:call, __MODULE__, :refused_worktree_launch,
          [oneof(ids), oneof([:missing, :non_empty]), state.next]}},
        {2, {:call, __MODULE__, :fork, [oneof(ids), fresh_id]}},
        {1, {:call, __MODULE__, :fork_full, [oneof(ids), fresh_id]}},
        {2, {:call, __MODULE__, :delete, [oneof(ids)]}}
      ])
    end
  end

  def precondition(%{live: live, gone: gone}, {:call, _, :create, [id]}),
    do: not Map.has_key?(live, id) and id not in gone

  def precondition(%{live: live, gone: gone}, {:call, _, fork, [source, target]})
      when fork in [:fork, :fork_full],
      do:
        has_history?(live[source]) and not Map.has_key?(live, target) and
          target not in gone

  def precondition(%{live: live}, {:call, _, :refused_worktree_launch, [id, :non_empty, _]}),
    do: has_history?(live[id])

  # Only an empty thread takes a history.
  def precondition(%{live: live}, {:call, _, :import_history, [id, _]}),
    do: match?(%{messages: [], answers: [], imported: []}, live[id])

  def precondition(%{live: live}, {:call, _, _, [id | _]}), do: Map.has_key?(live, id)

  def next_state(state, _result, {:call, _, :create, [id]}),
    do: %{
      state
      | live: Map.put(state.live, id, %{messages: [], answers: [], imported: []}),
        next: state.next + 1
    }

  def next_state(state, _result, {:call, _, :send, [id, kind, n]}) do
    %{
      state
      | live:
          Map.update!(
            state.live,
            id,
            &Map.update!(&1, :messages, fn ms -> ms ++ [said(kind, n)] end)
          ),
        next: state.next + 1
    }
  end

  def next_state(state, _result, {:call, _, :answer, [id, n]}) do
    %{
      state
      | live:
          Map.update!(
            state.live,
            id,
            &Map.update!(&1, :answers, fn ans -> ans ++ [["answer #{n}"]] end)
          ),
        next: state.next + 1
    }
  end

  def next_state(state, _result, {:call, _, :import_history, [id, n]}),
    do: %{state | live: put_in(state.live, [id, :imported], imported(n)), next: state.next + 1}

  # The edited message keeps no file; the one naming its old file keeps that.
  def next_state(state, _result, {:call, _, :edit_shared, [id, n]}) do
    {_folded, [whole]} = said(:long, n)
    said = [{"edited #{n}", []}, {"message #{n + 1}", [whole]}]

    %{
      state
      | live: Map.update!(state.live, id, &Map.update!(&1, :messages, fn ms -> ms ++ said end)),
        next: state.next + 2
    }
  end

  # The edited queued message either replaces its attachment with a new upload or drops it.
  def next_state(state, _result, {:call, _, :edit_replace, [id, mode, n]}) do
    expected_files = if mode == :replace, do: ["replacement #{n}"], else: []
    entry = {"replaced #{n}", expected_files}

    %{
      state
      | live:
          Map.update!(state.live, id, &Map.update!(&1, :messages, fn ms -> ms ++ [entry] end)),
        next: state.next + 1
    }
  end

  def next_state(state, _result, {:call, _, :refused_worktree_launch, [_id, _mode, _n]}),
    do: %{state | next: state.next + 1}

  def next_state(state, _result, {:call, _, :fork, [source, target]}),
    do: %{state | live: Map.put(state.live, target, state.live[source]), next: state.next + 1}

  # Refused when there is any message or answer file to copy; else it copies nothing and is written.
  def next_state(state, result, {:call, m, :fork_full, [source, target]}) do
    if files?(state.live[source]),
      do: %{state | next: state.next + 1},
      else: next_state(state, result, {:call, m, :fork, [source, target]})
  end

  def next_state(state, _result, {:call, _, :delete, [id]}),
    do: %{state | live: Map.delete(state.live, id), gone: MapSet.put(state.gone, id)}

  def postcondition(state, call, result) do
    live = next_state(state, result, call).live

    failed =
      for {id, expected_thread} <- live,
          problem = problem(id, expected_thread),
          do: {id, problem}

    orphans = orphan_files(Map.keys(live))

    unless failed == [], do: IO.puts("after #{inspect(call)}: #{inspect(failed)}")
    unless orphans == [], do: IO.puts("after #{inspect(call)}: orphan files #{inspect(orphans)}")
    failed == [] and orphans == [] and result == expected(state, call)
  end

  defp expected(state, {:call, _, :fork_full, [source, target]}),
    do: if(files?(state.live[source]), do: {:refused, target}, else: :ok)

  defp expected(_state, _call), do: :ok

  # A run to fork at: imported messages are in none.
  defp has_history?(nil), do: false
  defp has_history?(%{messages: [], answers: []}), do: false
  defp has_history?(_), do: true

  defp files?(%{messages: messages, answers: answers}),
    do: Enum.any?(messages, &(elem(&1, 1) != [])) or Enum.any?(answers, &(&1 != []))

  # What a send of `kind` leaves in the thread: the text the thread shows and what its
  # files hold.
  defp said(:short, n), do: {text(:short, n), []}
  defp said(:file, n), do: {text(:file, n), ["notes #{n}"]}

  defp said(:long, n) do
    whole = text(:long, n)
    {fold(whole), [whole]}
  end

  defp imported(n), do: ["imported prompt #{n}", "imported reply #{n}"]

  defp text(:long, n), do: String.pad_trailing("message #{n} ", @long, "x")
  defp text(_kind, n), do: "message #{n}"

  # What the thread shows of a long message: its ends around what was cut.
  defp fold(text) do
    chars = String.length(text)

    String.slice(text, 0, 8_000) <>
      "\n\n[... #{chars - 10_000} characters cut here; the whole message is in the attached message.txt ...]\n\n" <>
      String.slice(text, chars - 2_000, 2_000)
  end

  defp problem(id, %{messages: expected_messages, answers: expected_answers} = expected) do
    state = HalC2.Streams.state(id)

    {imported, messages} =
      state
      |> StreamState.list("message")
      |> Enum.sort_by(& &1["createdAt"])
      |> Enum.split(length(expected.imported))

    shown_imported =
      state
      |> StreamState.list("turn-item")
      |> Enum.filter(&(&1["runId"] == nil))
      |> Enum.sort_by(& &1["ordinal"])

    own_imported = for text <- expected.imported, do: {id, nil, text}
    row = &{&1["threadId"], &1["runId"], &1["text"]}

    items = StreamState.get(state, "turn-item")
    files = for message <- messages, do: Enum.map(message["attachments"] || [], &contents(id, &1))

    shown =
      for message <- messages,
          do:
            Enum.map(
              get_in(items, ["turn-item:user:#{message["id"]}", "attachments"]) || [],
              &contents(id, &1)
            )

    answers =
      items
      |> Map.values()
      |> Enum.filter(&(&1["type"] == "user_input_request"))
      |> Enum.sort_by(& &1["createdAt"])
      |> Enum.map(fn item ->
        item
        |> get_in(["questionAnswer", "attachmentsByQuestionId", "q1"])
        |> List.wrap()
        |> Enum.map(&contents(id, &1))
      end)

    cond do
      Enum.map(imported, row) != own_imported ->
        {:imported, Enum.map(imported, row)}

      Enum.map(shown_imported, row) != own_imported ->
        {:shown_imported, Enum.map(shown_imported, row)}

      Enum.map(messages, & &1["text"]) != Enum.map(expected_messages, &elem(&1, 0)) ->
        :messages

      files != Enum.map(expected_messages, &elem(&1, 1)) ->
        {:files, files}

      shown != files ->
        {:shown, shown}

      answers != expected_answers ->
        {:answers, answers, expected_answers}

      true ->
        nil
    end
  end

  # Every file in the attachments directory must be either a pending upload or named by
  # an entity of some live thread.
  defp orphan_files(live_ids) do
    case File.ls(Attachments.dir()) do
      {:ok, names} ->
        named =
          for id <- live_ids,
              state = HalC2.Streams.state(id),
              att_id <- entity_attachment_ids(state),
              into: MapSet.new(),
              do: att_id

        for name <- names,
            not String.starts_with?(name, "pending-"),
            not MapSet.member?(named, Path.rootname(name)),
            do: name

      {:error, _} ->
        []
    end
  end

  defp entity_attachment_ids(state) do
    messages =
      for message <- StreamState.all(state, "message"),
          %{"id" => id} <- List.wrap(message["attachments"]),
          is_binary(id),
          do: id

    items =
      for item <- StreamState.all(state, "turn-item"),
          %{"id" => id} <- ThreadArchive.item_attachment_refs(item),
          is_binary(id),
          do: id

    messages ++ items
  end

  # A file's contents, or why it is not the thread's own.
  defp contents(id, attachment) do
    path = Attachments.path(attachment)

    cond do
      path == nil ->
        :missing

      not String.starts_with?(attachment["id"], Attachments.thread_segment(id) <> "-") ->
        :borrowed

      true ->
        File.read!(path)
    end
  end

  # --- the real thing -------------------------------------------------------------

  def create(id) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "demo",
        "title" => id,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    :ok
  end

  # A prompt and its reply from before the thread was made, as an agent's session has them.
  def import_history(id, n) do
    messages =
      for {{role, text}, index} <- Enum.with_index(Enum.zip(~w(user assistant), imported(n))) do
        %{
          "messageId" => "imported-#{n}-#{index}",
          "role" => role,
          "text" => text,
          "createdAt" => "2026-01-01T10:0#{index}:00.000Z"
        }
      end

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.history.import",
        "threadId" => id,
        "messages" => messages
      })

    :ok
  end

  # A message and the finished run it opened, its files saved before it is written, as
  # `message.dispatch` saves them before its stream writes the message.
  def send(id, kind, n) do
    {:ok, text, attachments} = saved(id, kind, n)
    write(id, n, "completed", text, attachments)
  end

  # A user_input_request turn item answered with a claimed attachment under
  # `questionAnswer.attachmentsByQuestionId`.
  def answer(id, n) do
    upload = pending_upload("answer #{n}", "answer-#{n}.txt")
    {:ok, [claimed]} = Attachments.claim(id, [upload])
    at = DateTime.utc_now() |> DateTime.add(n, :millisecond) |> DateTime.to_iso8601()
    run = "run-ans-#{n}"

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run,
         %{
           "s" => %{
             "id" => run,
             "threadId" => id,
             "ordinal" => n,
             "status" => "completed",
             "requestedAt" => at,
             "startedAt" => at,
             "completedAt" => at
           }
         }},
        {"turn-item", "turn-item:question:#{n}",
         %{
           "s" => %{
             "id" => "turn-item:question:#{n}",
             "threadId" => id,
             "runId" => run,
             "type" => "user_input_request",
             "requestId" => "req-#{n}",
             "questionAnswer" => %{
               "answers" => %{"q1" => "yes"},
               "attachmentsByQuestionId" => %{"q1" => [claimed]}
             },
             "createdAt" => at,
             "updatedAt" => at
           }
         }}
      ])

    :ok
  end

  # A long message queued, a message naming the file it was saved as, then the queued
  # one edited short through `queued-run.edit`, and run.
  def edit_shared(id, n) do
    {:ok, text, [file] = attachments} = saved(id, :long, n)
    write(id, n, "queued", text, attachments, false)
    write(id, n + 1, "completed", "message #{n + 1}", [file])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-run.edit",
        "threadId" => id,
        "runId" => "run-#{n}",
        "text" => "edited #{n}"
      })

    # It runs as it now reads.
    message = StreamState.fetch(HalC2.Streams.state(id), "message", "msg-#{n}")
    at = message["createdAt"]
    run = "run-#{n}"

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run,
         %{
           "s" => %{
             "status" => "completed",
             "queuePosition" => nil,
             "startedAt" => at,
             "completedAt" => at
           }
         }},
        item(id, n, run, message["text"], message["attachments"], at)
      ])

    :ok
  end

  # A queued message with a claimed file edited through `queued-run.edit` to replace or
  # clear its attachments, then run.
  def edit_replace(id, mode, n) do
    first_upload = pending_upload("first #{n}", "first-#{n}.txt")
    {:ok, [first_claimed]} = Attachments.claim(id, [first_upload])
    write(id, n, "queued", "queued #{n}", [first_claimed], false)

    next_attachments =
      if mode == :replace,
        do: [pending_upload("replacement #{n}", "replacement-#{n}.txt")],
        else: []

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-run.edit",
        "threadId" => id,
        "runId" => "run-#{n}",
        "text" => "replaced #{n}",
        "attachments" => next_attachments
      })

    message = StreamState.fetch(HalC2.Streams.state(id), "message", "msg-#{n}")
    at = message["createdAt"]
    run = "run-#{n}"

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run,
         %{
           "s" => %{
             "status" => "completed",
             "queuePosition" => nil,
             "startedAt" => at,
             "completedAt" => at
           }
         }},
        item(id, n, run, message["text"], message["attachments"], at)
      ])

    :ok
  end

  # A worktree launch refused by `reuseExistingThread: true` (either missing thread or a
  # thread that already has history), carrying both a pending upload and a long message.
  def refused_worktree_launch(id, mode, n) do
    upload = pending_upload("launch #{n}", "launch-#{n}.txt")
    target_id = if mode == :missing, do: "missing-#{n}", else: id

    {:error, _} =
      HalC2.Orchestration.launch_thread(%{
        "commandId" => "launch-#{n}",
        "threadId" => target_id,
        "projectId" => "demo",
        "reuseExistingThread" => true,
        "workspaceStrategy" => %{"type" => "worktree"},
        "initialMessage" => %{
          "text" => text(:long, n),
          "attachments" => [upload]
        }
      })

    :ok
  end

  defp pending_upload(body, name) do
    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      Attachments.create_upload_url(%{
        "type" => "file",
        "mimeType" => "text/plain",
        "name" => name,
        "sizeBytes" => byte_size(body)
      })

    :ok = Attachments.store(token, body)

    %{
      "type" => "file",
      "id" => id,
      "name" => name,
      "mimeType" => "text/plain",
      "sizeBytes" => byte_size(body)
    }
  end

  defp saved(id, kind, n) do
    case kind do
      :long ->
        Attachments.fold_long_text(id, text(:long, n), [])

      :file ->
        file = "#{Attachments.thread_segment(id)}-#{HalC2.Environment.uuid4()}"
        File.mkdir_p!(Attachments.dir())
        File.write!(Path.join(Attachments.dir(), file <> ".txt"), "notes #{n}")
        {:ok, text(:file, n), [%{"type" => "file", "id" => file, "name" => "notes.txt"}]}

      :short ->
        {:ok, text(:short, n), []}
    end
  end

  # Message `n` and its run in `status`, with its turn item once it ran.
  defp write(id, n, status, text, attachments, item? \\ true) do
    at = DateTime.utc_now() |> DateTime.add(n, :millisecond) |> DateTime.to_iso8601()
    run = "run-#{n}"

    ran =
      if status == "queued",
        do: %{"queuePosition" => 0},
        else: %{"startedAt" => at, "completedAt" => at}

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run,
         %{
           "s" =>
             Map.merge(
               %{
                 "id" => run,
                 "threadId" => id,
                 "ordinal" => n,
                 "status" => status,
                 "userMessageId" => "msg-#{n}",
                 "requestedAt" => at
               },
               ran
             )
         }},
        {"message", "msg-#{n}",
         %{
           "s" => %{
             "id" => "msg-#{n}",
             "threadId" => id,
             "runId" => run,
             "role" => "user",
             "text" => text,
             "attachments" => attachments,
             "createdAt" => at,
             "updatedAt" => at
           }
         }}
        | if(item?, do: [item(id, n, run, text, attachments, at)], else: [])
      ])

    :ok
  end

  defp item(id, n, run, text, attachments, at),
    do:
      {"turn-item", "turn-item:user:msg-#{n}",
       %{
         "s" => %{
           "id" => "turn-item:user:msg-#{n}",
           "threadId" => id,
           "runId" => run,
           "type" => "user_message",
           "messageId" => "msg-#{n}",
           "text" => text,
           "attachments" => attachments,
           "createdAt" => at,
           "updatedAt" => at
         }
       }}

  def fork(source, target) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "fork-#{target}",
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => source,
        "targetThreadId" => target,
        "title" => target
      })

    :ok
  end

  # A fork while the attachments folder takes no new file, as on a full disk: refused
  # when it has a file to copy, with no thread written and no copy left.
  def fork_full(source, target) do
    dir = Attachments.dir()
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o555)

    reply =
      try do
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.fork",
          "commandId" => "fork-#{target}",
          "createdBy" => "user",
          "creationSource" => "web",
          "sourceThreadId" => source,
          "targetThreadId" => target,
          "title" => target
        })
      after
        File.chmod!(dir, 0o755)
      end

    prefix = Attachments.thread_segment(target) <> "-"
    left = Enum.filter(File.ls!(dir), &String.starts_with?(&1, prefix))
    written = StreamState.list(HalC2.Streams.state(target), "thread") != []

    case reply do
      {:ok, _} ->
        :ok

      {:error, "The fork could not copy " <> _} when left == [] and not written ->
        {:refused, target}

      other ->
        {:unexpected, other, left}
    end
  end

  def delete(id) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "delete-#{id}",
        "threadId" => id
      })

    :ok = HalC2.Orchestration.Effects.drain(id)
    :ok
  end
end

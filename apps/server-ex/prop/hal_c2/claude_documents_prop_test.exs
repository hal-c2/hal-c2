defmodule HalC2.ClaudeDocumentsPropTest do
  @moduledoc """
  A state machine over the PDFs of one Claude thread (`HalC2.Claude.ThreadRuntime`,
  `HalC2.Claude.ConversationLoad`), on the fake CLI in `test/support/fake_claude.py`,
  which logs the blocks of each message it gets: messages with PDFs of some pages, one a
  user steers with more of them, before or after Claude compacts, a steer Claude still
  holds when it compacts, turns Claude cannot be started for, `/compact`, `/clear`,
  rewinds to an earlier turn, to the thread's start or to a message Claude cannot resume
  at, and the idle sweep letting go of the thread's Claude process.

  The promise: a PDF goes as a document exactly when the conversation Claude has then
  holds at most 100 pages with it, and the thread's latest turn says how many it holds. A
  document counts from the message it came with until Claude compacts it away or the
  conversation is left: a rewind goes back to what the conversation held at that turn, in
  the session it was in, and a new conversation holds nothing. One Claude never got, or
  that was held back, never counts.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Claude.ThreadRuntime
  alias HalC2.Test.Pdf

  @moduletag timeout: :infinity

  @tid "claude-documents-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @ended ["completed", "failed", "interrupted"]
  @budget 100

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a PDF is a document while Claude's conversation has room for its pages",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            for name <- ~w(USAGE BLOCK_LOG), do: System.delete_env("FAKE_CLAUDE_" <> name)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("claude-documents")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])
    # As in the resume property: without it a handoff's room runs out (`Handoff.room/3`).
    System.put_env("FAKE_CLAUDE_USAGE", "1")
    System.put_env("FAKE_CLAUDE_BLOCK_LOG", Path.join(home, "blocks.jsonl"))

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # A message the fake cannot resume at, as Claude Code cannot at a subagent's.
  @broken "sub-uuid-1"

  # held: the pages the conversation holds; session: whether the thread's Claude process
  #   is up; fresh: whether the thread has no conversation; broken: whether a new process
  #   would resume at @broken, and so go on in a new conversation; heads: the messages
  #   Claude answered, which a rewind can go back to, each `{n, held}`; n: a counter.
  def initial_state,
    do: %{held: 0, session: false, fresh: true, broken: false, heads: [], n: 1}

  def command(%{n: n} = state) do
    frequency(
      [
        {6, {:call, __MODULE__, :message, [n, files()]}},
        {2, {:call, __MODULE__, :steered, [n, files(), boolean(), files()]}},
        {2, {:call, __MODULE__, :steer_held, [n, files(), files()]}},
        {2, {:call, __MODULE__, :release, []}}
      ] ++
        if(state.session, do: [], else: [{2, {:call, __MODULE__, :unstarted, [n, files()]}}]) ++
        if(state.fresh or state.broken,
          do: [],
          else: [
            {2, {:call, __MODULE__, :slash, [n, "/compact"]}},
            {2, {:call, __MODULE__, :slash, [n, "/clear"]}}
          ]
        ) ++
        if(state.heads == [],
          do: [],
          else: [
            # Mostly when it matters: to a turn the conversation held something else at.
            {if(Enum.any?(state.heads, fn {_, held} -> held != state.held end), do: 9, else: 2),
             {:call, __MODULE__, :rewind, [oneof(for {n, _} <- state.heads, do: n)]}},
            {1, {:call, __MODULE__, :rewind, [oneof([nil, @broken])]}}
          ]
        )
    )
  end

  # The pages of each PDF of a message; 0 is a file that only says it is one.
  defp files,
    do: frequency([{1, []}, {5, [pages()]}, {2, [pages(), pages()]}])

  defp pages, do: oneof([0, 1, 10, 40, 60, 100, 101])

  def precondition(state, {:call, _, :rewind, [to]}) when to in [nil, @broken],
    do: state.heads != []

  def precondition(state, {:call, _, :rewind, [n]}), do: List.keymember?(state.heads, n, 0)
  def precondition(state, {:call, _, :unstarted, _}), do: not state.session
  def precondition(state, {:call, _, :slash, _}), do: not (state.fresh or state.broken)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :message, [n, files]}) do
    state = taken(state)
    {_, held} = goes(files, state.held)
    %{state | held: held, heads: [{n, held} | state.heads]}
  end

  def next_state(state, _result, {:call, _, :steered, [_n, files, compacts?, more]}) do
    state = taken(state)
    {_, held} = goes(files, state.held)
    {_, held} = goes(more, if(compacts?, do: 0, else: held))
    %{state | held: held}
  end

  # The compaction leaves only the steer Claude has yet to read.
  def next_state(state, _result, {:call, _, :steer_held, [_n, files, more]}) do
    state = taken(state)
    {_, held} = goes(files, state.held)
    {_, after_steer} = goes(more, held)
    %{state | held: after_steer - held}
  end

  def next_state(state, _result, {:call, _, :unstarted, _}), do: %{state | n: state.n + 1}
  def next_state(state, _result, {:call, _, :slash, _}), do: %{taken(state) | held: 0}
  def next_state(state, _result, {:call, _, :release, []}), do: %{state | session: false}

  def next_state(state, _result, {:call, _, :rewind, [nil]}),
    do: %{state | held: 0, session: false, fresh: true, broken: false, heads: []}

  def next_state(state, _result, {:call, _, :rewind, [@broken]}),
    do: %{state | session: false, broken: true}

  def next_state(state, _result, {:call, _, :rewind, [n]}) do
    [{^n, held} | _] = heads = Enum.drop_while(state.heads, fn {head, _} -> head != n end)
    %{state | held: held, session: false, broken: false, heads: heads}
  end

  # A turn that starts, in the conversation the thread has or in a new one.
  defp taken(state) do
    held = if state.fresh or state.broken, do: 0, else: state.held
    %{state | held: held, session: true, fresh: false, broken: false, n: state.n + 1}
  end

  # The PDFs that go as documents, by their pages, to a conversation holding `held`, and
  # what it holds then.
  defp goes(files, held) do
    Enum.flat_map_reduce(files, held, fn pages, held ->
      if pages > 0 and held + pages <= @budget, do: {[pages], held + pages}, else: {[], held}
    end)
  end

  def postcondition(state, {:call, _, :message, [_n, files]} = call, seen) do
    {sent, _} = goes(files, taken(state).held)
    seen == %{status: "completed", sent: [sent], held: next_state(state, seen, call).held}
  end

  def postcondition(state, {:call, _, :steered, [_n, files, compacts?, more]} = call, seen) do
    {sent, held} = goes(files, taken(state).held)
    {steered, _} = goes(more, if(compacts?, do: 0, else: held))

    seen == %{
      status: "completed",
      sent: [sent, steered],
      held: next_state(state, seen, call).held
    }
  end

  def postcondition(state, {:call, _, :steer_held, [_n, files, more]} = call, seen) do
    {sent, held} = goes(files, taken(state).held)
    {steered, _} = goes(more, held)

    seen == %{
      status: "interrupted",
      sent: [sent, steered],
      held: next_state(state, seen, call).held
    }
  end

  # What a turn that never started says of the conversation is what the next one finds.
  def postcondition(_state, {:call, _, :unstarted, _}, seen),
    do: seen.status == "failed" and seen.sent == []

  def postcondition(_state, {:call, _, :slash, _}, seen),
    do: seen == %{status: "completed", sent: [[]], held: 0}

  def postcondition(_state, {:call, _, name, _}, seen) when name in [:rewind, :release],
    do: seen == :ok

  # --- commands -------------------------------------------------------------------

  def message(n, files), do: watched(fn -> n |> send_message("read this", files) |> ended() end)

  def slash(n, command), do: watched(fn -> n |> send_message(command, []) |> ended() end)

  # A turn the user steers once Claude wrote in it, which Claude answers.
  def steered(n, files, compacts?, more) do
    watched(fn ->
      run = send_message(n, "answer halfway", files)
      await_item(run, "assistant_message")
      if compacts?, do: compacts()

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => @tid,
          "messageId" => "m#{n}s",
          "text" => "and this",
          "attachments" => Enum.map(files_of(more), &upload/1),
          "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run}
        })

      ended(run)
    end)
  end

  # Another agent's steer waits for a tool boundary, which the turn never comes to: Claude
  # compacts first, and the user then stops the turn.
  def steer_held(n, files, more) do
    watched(fn ->
      run = send_message(n, "compact, then wait", files)
      await_item(run, "compaction")

      attachments =
        for bytes <- files_of(more) do
          File.mkdir_p!(HalC2.Attachments.dir())
          path = Path.join(HalC2.Attachments.dir(), "#{System.unique_integer([:positive])}.pdf")
          File.write!(path, bytes)
          %{type: "file", name: "spec.pdf", mime_type: "application/pdf", path: path}
        end

      :ok =
        ThreadRuntime.steer(@tid, run, %{
          text: "and this",
          attachments: attachments,
          priority: :next
        })

      compacts()
      # The fake reads the steer before the stop.
      :ok = ThreadRuntime.interrupt(@tid, run)
      ended(run)
    end)
  end

  # A turn whose Claude cannot be started, so it fails before Claude gets the message.
  def unstarted(n, files) do
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["/nonexistent/claude"])

    try do
      watched(fn -> n |> send_message("read this", files) |> ended() end)
    after
      Application.put_env(:hal_c2, :claude_command, command)
    end
  end

  # The idle sweep lets go of the thread's Claude process.
  def release do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        :ok = GenServer.call(pid, :release)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          @wait_ms -> raise "the runtime never stopped"
        end

      [] ->
        :ok
    end
  end

  # Rewinds to the end of message `n`'s turn (nil: the thread's start) as the
  # orchestration does (`HalC2.Orchestration.Rollback`): Claude at the message the turn
  # ended at, in its session, and the runs after it rolled back.
  def rewind(to) do
    {plan, last} = rollback_plan(to)

    with {:ok, patch} <- ThreadRuntime.rollback(@tid, plan) do
      HalC2.Streams.transact(@tid, :thread, fn stream ->
        [id] = Map.keys(stream.entities["provider-thread"])

        undone =
          for {run, %{"ordinal" => ordinal}} <- stream.entities["run"] || %{},
              ordinal > last,
              do: Orchestration.upsert(stream, "run", run, &Map.put(&1, "status", "rolled_back"))

        change = Orchestration.upsert(stream, "provider-thread", id, &Map.merge(&1, patch))
        # A patch that changes nothing is no change.
        {Enum.filter([change | undone], &is_tuple/1), :ok}
      end)
    end
  end

  defp rollback_plan(nil), do: {%{head: nil}, 0}
  # The runs stay: only the message to resume at is one Claude cannot find.
  defp rollback_plan(@broken), do: {%{head: @broken}, :infinity}

  defp rollback_plan(n) do
    run = Enum.find(StreamState.list(current(), "run"), &(&1["userMessageId"] == "m#{n}"))
    turn = Enum.find(provider_turns(), &(&1["ordinal"] == run["ordinal"]))
    head = get_in(turn, ["nativeTurnRef", "nativeId"])
    true = is_binary(head)
    {%{head: head, head_thread: get_in(turn, ["nativeThreadRef", "nativeId"])}, run["ordinal"]}
  end

  # --- what Claude got --------------------------------------------------------------

  # The status `turn` ends with, the documents of each message Claude got in it, by their
  # pages, and the pages the thread's latest turn says the conversation holds.
  defp watched(turn) do
    Process.put(:messages_before, 0)
    Process.put(:messages_before, length(messages()))
    status = turn.()

    sent =
      for message <- messages() do
        for %{"type" => "document", "sha256" => digest} <- message["blocks"],
            do: Process.get({:pages, digest})
      end

    held = provider_turns() |> Enum.max_by(& &1["ordinal"], fn -> nil end)
    %{status: status, sent: sent, held: held["conversationLoad"]["pages"]}
  end

  defp messages do
    case File.read(System.fetch_env!("FAKE_CLAUDE_BLOCK_LOG")) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.drop(Process.get(:messages_before))
        |> Enum.map(&JSON.decode!/1)

      {:error, :enoent} ->
        []
    end
  end

  defp files_of(files) do
    for pages <- files do
      bytes = if pages == 0, do: "no PDF at all", else: Pdf.bytes(pages, packed: pages > 10)
      digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      Process.put({:pages, digest}, pages)
      bytes
    end
  end

  # --- the runtime ------------------------------------------------------------------

  defp send_message(n, text, files) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "attachments" => Enum.map(files_of(files), &upload/1),
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn ->
      Enum.find_value(
        StreamState.list(current(), "run"),
        &(&1["userMessageId"] == "m#{n}" && &1["id"])
      )
    end)
  end

  defp upload(bytes), do: HalC2.Test.Mc.World.upload("spec.pdf", "application/pdf", bytes)

  defp ended(run) do
    await(fn ->
      status = StreamState.get(current(), "run")[run]["status"]
      status in @ended && status
    end)
  end

  defp await_item(run, type) do
    await(fn ->
      current()
      |> StreamState.list("turn-item")
      |> Enum.any?(&(&1["type"] == type and &1["runId"] == run))
    end)
  end

  # Claude compacted, which the runtime has handled once it answers.
  defp compacts do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)

    message = %{
      "type" => "system",
      "subtype" => "compact_boundary",
      "uuid" => "c-#{System.unique_integer([:positive])}",
      "compact_metadata" => %{"trigger" => "auto", "pre_tokens" => 150_000, "post_tokens" => 5000}
    }

    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
    :sys.get_state(pid)
  end

  # Until `found` returns something for the thread.
  defp await(found, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    found.() ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(found, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "the thread never got there"
      end
  end

  defp provider_turns, do: StreamState.list(current(), "provider-turn")

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end

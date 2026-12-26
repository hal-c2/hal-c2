defmodule HalC2.AgentSessionsImportPropTest do
  @moduledoc """
  A state machine model of `agentSessions.import` (`HalC2.AgentSessions`) and the
  budgets each transcript is read under.

  Codex transcripts of one project folder are written one at a time, each of a
  kind: `:ok`, `:empty` (a session never used: no prompt or reply), or past one of
  its own budgets (`:records`, `:history`, `:deep`, test-sized through config). An
  `:ok` one may be the newest rollout of a Codex session rewound twice, building on
  older rollouts outside the import's window: whole (`:chain`), with the rollout it
  names missing (`:missing`), looping back on itself (`:cycle`), holding more
  history than the budget leaves (`:over`), or naming a rollout that ran in another
  folder (`:foreign`) or is of another session (`:stranger`). Others are Pi's, of the
  same kinds, an `:ok` one with a branch the user left (`:branch`). The commands write a
  transcript; continue one in the
  agent's own CLI (a new prompt); compress a Codex one, as Codex does to an old one,
  which continuing unpacks beside it; drop the record that certifies an import thread
  (an import cut short, or one from before the record); import the project; import
  it while one transcript changes as it is read; import it while one transcript's
  header read crashes or hangs; run two imports at once, as two clients would; and
  import with only as many slots as there are sessions without a thread. After every
  import:

  - every `:ok` transcript not changed during this read is imported, never as a
    second thread; a whole rewind chain's thread holds the history the newest rollout
    builds on ahead of its own, and a broken one (missing, looping, past the history
    budget, or another folder's or session's) holds the newest rollout's alone, as a
    branched one's holds the branch its last entry is on; each import its thread is
    certified after counts it imported, and the import that made the thread counts it
    created too, never again;
  - an `:empty` transcript is no thread and counts neither way, and takes no slot;
  - an import thread is certified for its transcript as it is on disk only while it
    holds every message the transcript has, each once: one continued since it was
    imported counts as skipped and is left as it is, and one whose record went
    missing, or that was compressed, is certified again by the next import that reads
    the same messages;
  - every transcript past a budget, and the one that changed, counts as skipped and
    is no thread;
  - a transcript whose header read crashed or hung is dropped from that import,
    neither imported nor counted (which folder it ran in is unknown), and its header
    is forgotten, while the rest import as usual; one an import took whole,
    unchanged since, is not read again, so nothing drops it;
  - two imports at once report what two imports one after the other would, since
    they read one after the other;
  - sessions without a thread take the run's slots before import threads waiting to
    be certified again: with no slot to spare, every one of them is read, and those
    threads count skipped and stay as they are.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @kinds [:ok, :ok, :empty, :records, :history, :deep]
  @max_records 20
  @max_history 200
  @bases [:chain, :missing, :cycle, :over, :foreign, :stranger]

  property "each transcript is imported once, or skipped whole past its budget",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("agent-sessions-import")

            agents =
              Path.join(
                System.tmp_dir!(),
                "hal-c2-prop-agents-#{System.pid()}-#{System.unique_integer([:positive])}"
              )

            app = Path.join(agents, "code/app")
            File.mkdir_p!(app)
            File.mkdir_p!(Path.join(agents, ".claude/projects"))
            File.mkdir_p!(Path.join(agents, ".codex/sessions"))
            HalC2.Prop.put_system_env("CLAUDE_CONFIG_DIR", Path.join(agents, ".claude"))
            HalC2.Prop.put_system_env("CODEX_HOME", Path.join(agents, ".codex"))
            HalC2.Prop.put_system_env("PI_CODING_AGENT_DIR", Path.join(agents, ".pi/agent"))
            HalC2.Prop.put_system_env("PI_CODING_AGENT_SESSION_DIR", Path.join(agents, ".pi/s"))
            HalC2.Prop.put_env(:agent_sessions_home, agents)
            HalC2.Prop.put_env(:agent_sessions_max_records, @max_records)
            HalC2.Prop.put_env(:agent_sessions_max_history_bytes, @max_history)
            HalC2.Prop.put_env(:agent_sessions_header_timeout, 200)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Settings
            ])

            HalC2.Settings.update(&Map.put(&1, "providers", %{"pi" => %{"enabled" => true}}))

            {:ok, _} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "p1",
                "workspaceRoot" => app
              })

            Process.put(:case, %{agents: agents, app: app})

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                File.rm_rf(agents)
                File.rm_rf(home)
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The model: each transcript written, by number, with its agent, whether it is
  # compressed with no plain file beside it (`packed`), its kind, its prompts
  # (`messages`), whether an import took it (`imported`), how many prompts its thread
  # holds (`held`), whether the thread is certified for the file as it is now, and
  # whether an import remembers its header for the file as it is now (`remembered`).
  def initial_state, do: %{transcripts: %{}}

  def command(m) do
    numbers = Map.keys(m.transcripts)

    frequency(
      [
        {3,
         let(
           {agent, kind, base} <-
             oneof([
               {:codex, elements(@kinds), :none},
               {:codex, :ok, elements(@bases)},
               {:pi, elements(@kinds), :none},
               {:pi, :ok, :branch}
             ]),
           do: {:call, __MODULE__, :write, [map_size(m.transcripts), agent, kind, base]}
         )},
        {2, {:call, __MODULE__, :import, []}},
        {1, {:call, __MODULE__, :import_twice, []}},
        {2, {:call, __MODULE__, :import_capped, [new_count(m)]}}
      ] ++
        if(numbers == [],
          do: [],
          else: [
            {1,
             let(
               n <- elements(numbers),
               do: {:call, __MODULE__, :continue, [n, m.transcripts[n].messages]}
             )},
            {1, {:call, __MODULE__, :compress, [elements(numbers)]}},
            {1, {:call, __MODULE__, :uncertify, [elements(numbers)]}},
            {1, {:call, __MODULE__, :import_changing, [elements(numbers)]}},
            {1,
             {:call, __MODULE__, :import_unreadable,
              [elements(numbers), elements([:crash, :hang])]}}
          ]
        )
    )
  end

  def precondition(m, {:call, _, :write, [n, agent, kind, base]}),
    do:
      n == map_size(m.transcripts) and (base == :none or kind == :ok) and
        (base == :none or agent == :pi == (base == :branch))

  def precondition(m, {:call, _, :compress, [n]}),
    do: match?(%{agent: :codex, packed: false}, m.transcripts[n])

  def precondition(m, {:call, _, :continue, [n, k]}), do: m.transcripts[n][:messages] == k
  def precondition(m, {:call, _, :uncertify, [n]}), do: m.transcripts[n][:imported] == true

  # Nothing writes to a compressed transcript.
  def precondition(m, {:call, _, :import_changing, [n]}),
    do: match?(%{packed: false}, m.transcripts[n])

  def precondition(m, {:call, _, :import_unreadable, [n, _]}), do: Map.has_key?(m.transcripts, n)
  def precondition(m, {:call, _, :import_capped, [cap]}), do: cap == new_count(m)
  def precondition(_m, _call), do: true

  # Whether a run with only as many slots as new sessions still has one when it
  # reaches transcript `n`: newest first, it does while a new one older than `n` waits.
  defp slot_left?(m, n),
    do: Enum.any?(m.transcripts, fn {k, t} -> k < n and not t.imported and t.kind != :empty end)

  # How many transcripts have no import thread: the slots a run needs to read them all.
  # An empty one needs none.
  defp new_count(m),
    do: Enum.count(m.transcripts, fn {_n, t} -> not t.imported and t.kind != :empty end)

  # A whole rewind chain adds the two prompts its older rollouts keep, and a branch the
  # one it goes on with.
  def next_state(m, _result, {:call, _, :write, [n, agent, kind, base]}),
    do:
      put_in(m, [:transcripts, n], %{
        agent: agent,
        packed: false,
        kind: kind,
        messages:
          cond do
            kind == :empty -> 0
            base == :chain -> 3
            base == :branch -> 2
            true -> 1
          end,
        imported: false,
        held: 0,
        certified: false,
        remembered: false
      })

  def next_state(m, _result, {:call, _, :continue, [n, _]}),
    do:
      update_in(
        m,
        [:transcripts, n],
        &%{
          &1
          | kind: if(&1.kind == :empty, do: :ok, else: &1.kind),
            messages: &1.messages + 1,
            packed: false,
            certified: false,
            remembered: false
        }
      )

  def next_state(m, _result, {:call, _, :compress, [n]}),
    do:
      update_in(
        m,
        [:transcripts, n],
        &%{&1 | packed: true, certified: false, remembered: false}
      )

  def next_state(m, _result, {:call, _, :uncertify, [n]}),
    do: put_in(m, [:transcripts, n, :certified], false)

  def next_state(m, _result, {:call, _, :import_changing, [n]}), do: take(m, n)

  def next_state(m, _result, {:call, _, :import_unreadable, [n, _]}),
    do: take(m, nil, unread(m, n))

  def next_state(m, _result, {:call, _, :import_capped, [_]}), do: take(m, nil, nil, false)
  def next_state(m, _result, {:call, _, _import, []}), do: take(m, nil)

  def postcondition(_m, {:call, _, :write, _}, _result), do: true
  def postcondition(_m, {:call, _, :continue, _}, _result), do: true
  def postcondition(_m, {:call, _, :compress, _}, _result), do: true
  def postcondition(_m, {:call, _, :uncertify, _}, _result), do: true

  def postcondition(m, {:call, _, :import, []}, result), do: result == expected(m, nil)

  def postcondition(m, {:call, _, :import_twice, []}, results),
    do: Enum.sort(results) == Enum.sort([expected(m, nil), expected(take(m, nil), nil)])

  def postcondition(m, {:call, _, :import_changing, [n]}, result),
    do: result == expected(m, n)

  def postcondition(m, {:call, _, :import_unreadable, [n, _]}, result),
    do: result == expected(m, nil, unread(m, n))

  def postcondition(m, {:call, _, :import_capped, [_]}, result),
    do: result == expected(m, nil, nil, false)

  # The transcript an import whose header read of `n` fails drops: `n`, unless the
  # import remembers its header and so never reads it.
  defp unread(m, n), do: if(m.transcripts[n].remembered, do: nil, else: n)

  # An import leaves a certified thread be, and reads every other transcript but
  # `dropped`, and but the threads to certify again when it has no slot for them
  # (`checks` false). One that changes as it is read (`changed`) is left as it is. Of
  # the rest, an `:ok` one becomes a certified thread if it has none, and certifies
  # the thread it has when that holds all its messages. The import remembers the
  # header of every transcript it leaves certified, and forgets it for one it read
  # again and lost: `changed` unless certified (and so not read), and `dropped`.
  defp take(m, changed, dropped \\ nil, checks \\ true) do
    transcripts =
      Map.new(m.transcripts, fn {n, t} ->
        t =
          cond do
            t.kind != :ok or t.certified or n in [changed, dropped] -> t
            not t.imported -> %{t | imported: true, held: t.messages, certified: true}
            not checks -> t
            t.held == t.messages -> %{t | certified: true}
            true -> t
          end

        remembered =
          cond do
            n == dropped -> false
            n == changed -> t.certified
            true -> t.remembered or t.certified
          end

        {n, %{t | remembered: remembered}}
      end)

    %{m | transcripts: transcripts}
  end

  # `dropped` is a transcript whose header the import could not read: it counts
  # neither way, though a thread an earlier import made of it stays, and so does an
  # empty one the import read whole. A run with only as many slots as new sessions
  # (`checks` false) has none left for an empty one older than all of them: unread,
  # it counts skipped. A transcript counts imported when its thread is certified after
  # the import, created when the import made that thread, and skipped when it has no
  # certified thread after the import.
  defp expected(m, changed, dropped \\ nil, checks \\ true) do
    after_import = take(m, changed, dropped, checks).transcripts
    threads = after_import |> Map.values() |> Enum.filter(& &1.imported)

    seen =
      after_import
      |> Map.delete(dropped)
      |> Map.reject(fn {n, t} ->
        t.kind == :empty and n != changed and (checks or slot_left?(m, n))
      end)

    %{
      "importedCount" => Enum.count(seen, fn {_n, t} -> t.imported and t.certified end),
      "createdCount" =>
        Enum.count(seen, fn {n, t} -> t.imported and not m.transcripts[n].imported end),
      "skippedCount" => Enum.count(seen, fn {_n, t} -> not t.certified end),
      "threads" => length(threads),
      "certified" => Enum.count(threads, & &1.certified),
      "messages" => threads |> Enum.map(& &1.held) |> Enum.sum()
    }
  end

  # Commands.

  @doc false
  def write(n, agent, kind, base) do
    %{agents: agents, app: app} = Process.get(:case)
    prompt = prompt(agent, 0, "Task #{n}")

    records =
      case kind do
        :ok when base == :branch ->
          [prompt, %{prompt(:pi, 1, "Left #{n}") | "id" => "l"}, prompt(:pi, 1, "Kept #{n}")]

        :ok ->
          [prompt]

        :empty ->
          []

        :records ->
          [prompt | List.duplicate(reasoning(), @max_records)]

        :history ->
          [prompt, prompt(agent, 1, String.duplicate("h", @max_history))]

        :deep ->
          [
            prompt,
            ~s({"type":"x","v":) <>
              String.duplicate("[", 200) <> String.duplicate("]", 200) <> "}"
          ]
      end

    path = new_path(agents, agent, n)
    File.mkdir_p!(Path.dirname(path))

    lines =
      for record <- [header(agent, agents, app, n, base) | records],
          do: if(is_binary(record), do: record, else: JSON.encode!(record)) <> "\n"

    File.write!(path, lines)
    # Newest first is the order transcripts are read in; keep it the order written.
    File.touch!(path, System.os_time(:second) - 1_000 + n)
    :ok
  end

  # The first record of session `n`'s transcript.
  defp header(:pi, _agents, app, n, _base),
    do: %{"type" => "session", "version" => 3, "id" => "s#{n}", "cwd" => app}

  defp header(:codex, agents, app, n, base) do
    payload = %{"id" => "s#{n}", "cwd" => app}
    history_base = history_base(agents, app, n, base)

    payload =
      if history_base, do: Map.put(payload, "history_base", history_base), else: payload

    %{"type" => "session_meta", "payload" => payload}
  end

  # The `history_base` of session `n`'s newest rollout, with the older rollouts it
  # builds on written: two in a chain, two looping back, two holding more history than
  # the budget leaves, two of which the one it names ran elsewhere or is of another
  # session, or none at all.
  defp history_base(_agents, _app, _n, :none), do: nil

  defp history_base(_agents, _app, n, :missing),
    do: %{"thread_id" => link_id(n, 9), "end_byte_offset" => 10}

  defp history_base(agents, app, n, base) do
    old = if base == :over, do: String.duplicate("o", @max_history), else: "Old #{n}.0"
    first = if base == :cycle, do: %{"thread_id" => link_id(n, 1), "end_byte_offset" => 1}
    second = link(agents, app, n, 0, first, old)
    named = %{"id" => "s#{n}", "cwd" => app}

    named =
      case base do
        :foreign -> %{named | "cwd" => Path.join(Path.dirname(app), "elsewhere")}
        :stranger -> %{named | "id" => "other-s#{n}"}
        _ -> named
      end

    link(agents, named, n, 1, second, "Old #{n}.1")
  end

  # Rollout `k` of session `n` (or of the session and folder in `payload`), building
  # on `base`, keeping prompt `text` and then a turn a rewind undid: the
  # `history_base` of the rollout that replaces it. Older than the import's window, it
  # is read only as the history a newer one builds on.
  defp link(agents, app, n, k, base, text) when is_binary(app),
    do: link(agents, %{"id" => "s#{n}", "cwd" => app}, n, k, base, text)

  defp link(agents, payload, n, k, base, text) do
    payload = if base, do: Map.put(payload, "history_base", base), else: payload
    records = [%{"type" => "session_meta", "payload" => payload}, event(text)]
    kept = Enum.map_join(records, &(JSON.encode!(&1) <> "\n"))
    name = "rollout-2026-08-01T00-00-0#{k}-#{link_id(n, k)}.jsonl"
    path = Path.join(agents, ".codex/sessions/2026/08/01/#{name}")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, [kept, JSON.encode!(event("Gone #{n}.#{k}")), "\n"])
    File.touch!(path, System.os_time(:second) - 40 * 86_400)
    %{"thread_id" => link_id(n, k), "end_byte_offset" => byte_size(kept)}
  end

  defp link_id(n, k),
    do: "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 11, "0")}#{k}"

  # The user goes on with session `n` in its agent: its prompt `k` (short, to stay well
  # inside the history budget). Codex unpacks a compressed one first.
  @doc false
  def continue(n, k) do
    {agent, path} = file(n)
    plain = String.trim_trailing(path, ".zst")

    if plain != path do
      File.write!(plain, :zstd.decompress(File.read!(path)))
      File.touch!(plain, File.stat!(path, time: :posix).mtime)
    end

    append(plain, JSON.encode!(prompt(agent, k, "M#{n}.#{k}")) <> "\n")
    :ok
  end

  # Codex compresses rollout `n`, keeping its modified time.
  @doc false
  def compress(n) do
    {:codex, path} = file(n)
    File.write!(path <> ".zst", :zstd.compress(File.read!(path)))
    File.touch!(path <> ".zst", File.stat!(path, time: :posix).mtime)
    File.rm!(path)
  end

  # Thread `n` loses the record that certifies it, as an import cut short after
  # writing the messages would leave it.
  @doc false
  def uncertify(n) do
    {agent, _path} = file(n)
    {id, provider_thread_id} = ids(agent, n)
    current = HalC2.Streams.get(id, "provider-thread", provider_thread_id)

    if is_map(current) and Map.has_key?(current, "importedTranscript") do
      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"provider-thread", provider_thread_id,
           HalC2.Patch.diff(current, Map.delete(current, "importedTranscript"))}
        ])
    end

    :ok
  end

  @doc false
  def import, do: run_import()

  @doc false
  def import_twice do
    # The tasks don't see this process's dictionary, so they take the case along.
    ctx = Process.get(:case)

    run = fn ->
      Process.put(:case, ctx)
      run_import()
    end

    [Task.async(run), Task.async(run)]
    |> Enum.map(&Task.await(&1, :infinity))
  end

  # An import with `cap` slots, as many as there are sessions without a thread. Rows
  # go in first: a thread whose row trails its write would take a new session's slot.
  @doc false
  def import_capped(cap) do
    for id <- thread_ids(), do: :ok = HalC2.Streams.flush_shell(id)
    Application.put_env(:hal_c2, :agent_sessions_max_imports, cap)

    try do
      run_import()
    after
      Application.delete_env(:hal_c2, :agent_sessions_max_imports)
    end
  end

  # Transcript `n` gains a line as the import opens it.
  @doc false
  def import_changing(n) do
    {_agent, path} = file(n)
    id = "agent-sessions-prop-#{System.unique_integer([:positive])}"
    line = JSON.encode!(reasoning()) <> "\n"

    # A thread whose sidebar row trails its write is read again; with its row in, a
    # certified transcript is not read, so the change never reaches it.
    for id <- thread_ids(), do: :ok = HalC2.Streams.flush_shell(id)

    :ok =
      :telemetry.attach(
        id,
        [:hal_c2, :agent_sessions, :read],
        &__MODULE__.changed/4,
        {path, line}
      )

    try do
      run_import()
    after
      :telemetry.detach(id)
    end
  end

  # Transcript `n`'s header read crashes or never returns during this import.
  @doc false
  def import_unreadable(n, how) do
    {_agent, path} = file(n)

    Application.put_env(:hal_c2, :agent_sessions_before_header, fn
      ^path when how == :crash -> raise "header read crashed"
      # Bounded well past the header timeout, which kills the read first.
      ^path -> receive do: (:never -> :ok), after: (60_000 -> :ok)
      _other -> :ok
    end)

    try do
      ExUnit.CaptureLog.with_log(&run_import/0) |> elem(0)
    after
      Application.delete_env(:hal_c2, :agent_sessions_before_header)
    end
  end

  @doc false
  def changed(_event, _measurements, %{path: path}, {path, line}),
    do: append(path, line)

  def changed(_event, _measurements, _metadata, _config), do: :ok

  # Appends to a transcript, keeping its modified time: newest first stays the order
  # written, while its size still tells it changed.
  defp append(path, data) do
    %{mtime: mtime} = File.stat!(path, time: :posix)
    File.write!(path, data, [:append])
    File.touch!(path, mtime)
  end

  defp run_import do
    {:ok, result} = HalC2.AgentSessions.import_project(%{"projectId" => "p1"})
    Map.merge(result, threads())
  end

  # The project's imported threads, read from their streams rather than the sidebar,
  # whose rows trail the writes: how many there are, how many are certified for their
  # transcript as it is on disk, and how many messages they hold, each once.
  defp threads do
    for {agent, n, path} <- files(),
        {id, provider_thread_id} = ids(agent, n),
        state = HalC2.Streams.state(id),
        state |> HalC2.StreamState.get("thread") |> Map.has_key?(id),
        reduce: %{"threads" => 0, "certified" => 0, "messages" => 0} do
      acc ->
        messages = HalC2.StreamState.list(state, "message")
        record = HalC2.StreamState.fetch(state, "provider-thread", provider_thread_id)
        info = File.stat!(path, time: :posix)
        on_disk = "#{info.size}:#{info.mtime}:#{info.inode}:#{info.major_device}"
        unique = length(Enum.uniq_by(messages, & &1["text"])) == length(messages)

        %{
          "threads" => acc["threads"] + 1,
          "certified" =>
            acc["certified"] + if(record["importedTranscript"] == on_disk, do: 1, else: 0),
          "messages" => acc["messages"] + if(unique, do: length(messages), else: -1_000)
        }
    end
  end

  # The import threads there are.
  defp thread_ids do
    for {agent, n, _path} <- files(),
        {id, _} = ids(agent, n),
        HalC2.Streams.state(id) |> HalC2.StreamState.get("thread") |> Map.has_key?(id),
        do: id
  end

  defp ids(agent, n) do
    id = "import:#{agent}:s#{n}"
    {id, HalC2.Orchestration.Entities.provider_thread_id(to_string(agent), id)}
  end

  # Every transcript written, `{agent, number, path}`: its plain file, or the compressed
  # one where there is no other.
  defp files do
    %{agents: agents} = Process.get(:case)

    for agent <- [:codex, :pi],
        path <- Path.wildcard(new_path(agents, agent, "*") <> "{,.zst}") do
      ["rollout-" <> n | _] = path |> Path.basename() |> String.split(".")
      {agent, String.to_integer(n), path}
    end
    |> Enum.sort()
    |> Enum.uniq_by(fn {_agent, n, _path} -> n end)
  end

  # Transcript `n`'s agent and file.
  defp file(n) do
    {agent, ^n, path} = List.keyfind(files(), n, 1)
    {agent, path}
  end

  defp new_path(agents, :codex, n),
    do: Path.join(agents, ".codex/sessions/2026/09/20/rollout-#{n}.jsonl")

  defp new_path(agents, :pi, n), do: Path.join(agents, ".pi/s/--code-app--/rollout-#{n}.jsonl")

  # The session's prompt `k`, from 0: in Pi an entry that follows the one before it.
  defp prompt(:codex, _k, text), do: event(text)

  defp prompt(:pi, k, text) do
    %{
      "type" => "message",
      "id" => "#{k}",
      "parentId" => if(k > 0, do: "#{k - 1}"),
      "message" => %{"role" => "user", "content" => text}
    }
  end

  defp event(text),
    do: %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => text}}

  defp reasoning, do: %{"type" => "response_item", "payload" => %{"type" => "reasoning"}}
end

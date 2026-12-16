defmodule HalC2.AgentSessionsImportPropTest do
  @moduledoc """
  A state machine model of `agentSessions.import` (`HalC2.AgentSessions`) and the
  budgets each transcript is read under.

  Codex transcripts of one project folder are written one at a time, each of a
  kind: `:ok`, or past one of its own budgets (`:records`, `:history`, `:deep`,
  test-sized through config). The commands write a transcript; import the project;
  import it while one transcript changes as it is read; import it while one
  transcript's header read crashes or hangs; and run two imports at once, as two
  clients would. After every import:

  - every `:ok` transcript not changed during this read is imported, and counts as
    imported in every import after it, never as a second thread;
  - every transcript past a budget, and the one that changed, counts as skipped and
    is no thread;
  - a transcript whose header read crashed or hung is dropped from that import,
    neither imported nor counted (which folder it ran in is unknown), while the
    rest import as usual;
  - two imports at once both report what one import alone would, since they read
    one after the other.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @kinds [:ok, :ok, :records, :history, :deep]
  @max_records 20
  @max_history 200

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
            HalC2.Prop.put_env(:agent_sessions_home, agents)
            HalC2.Prop.put_env(:agent_sessions_max_records, @max_records)
            HalC2.Prop.put_env(:agent_sessions_max_history_bytes, @max_history)
            HalC2.Prop.put_env(:agent_sessions_header_timeout, 200)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell
            ])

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

  # The model: each transcript written, by number, with its kind and whether an
  # import took it.
  def initial_state, do: %{transcripts: %{}}

  def command(m) do
    numbers = Map.keys(m.transcripts)

    frequency(
      [
        {3, {:call, __MODULE__, :write, [map_size(m.transcripts), elements(@kinds)]}},
        {2, {:call, __MODULE__, :import, []}},
        {1, {:call, __MODULE__, :import_twice, []}}
      ] ++
        if(numbers == [],
          do: [],
          else: [
            {1, {:call, __MODULE__, :import_changing, [elements(numbers)]}},
            {1,
             {:call, __MODULE__, :import_unreadable,
              [elements(numbers), elements([:crash, :hang])]}}
          ]
        )
    )
  end

  def precondition(m, {:call, _, :write, [n, _]}), do: n == map_size(m.transcripts)
  def precondition(m, {:call, _, :import_changing, [n]}), do: Map.has_key?(m.transcripts, n)
  def precondition(m, {:call, _, :import_unreadable, [n, _]}), do: Map.has_key?(m.transcripts, n)
  def precondition(_m, _call), do: true

  def next_state(m, _result, {:call, _, :write, [n, kind]}),
    do: put_in(m, [:transcripts, n], %{kind: kind, imported: false})

  def next_state(m, _result, {:call, _, :import_changing, [n]}), do: take(m, n)
  def next_state(m, _result, {:call, _, :import_unreadable, [n, _]}), do: take(m, n)
  def next_state(m, _result, {:call, _, _import, []}), do: take(m, nil)

  def postcondition(_m, {:call, _, :write, _}, _result), do: true

  def postcondition(m, {:call, _, :import, []}, result), do: result == expected(m, nil)

  def postcondition(m, {:call, _, :import_twice, []}, results),
    do: results == [expected(m, nil), expected(m, nil)]

  def postcondition(m, {:call, _, :import_changing, [n]}, result),
    do: result == expected(m, n)

  def postcondition(m, {:call, _, :import_unreadable, [n, _]}, result),
    do: result == expected(m, n, n)

  # An import takes every `:ok` transcript but the one that changed under it, unless
  # an earlier import already took that one.
  defp take(m, changed) do
    transcripts =
      Map.new(m.transcripts, fn {n, t} ->
        {n, %{t | imported: t.imported or (t.kind == :ok and n != changed)}}
      end)

    %{m | transcripts: transcripts}
  end

  # `dropped` is a transcript whose header the import could not read: it counts
  # neither way, though a thread an earlier import made of it stays.
  defp expected(m, changed, dropped \\ nil) do
    after_import = take(m, changed).transcripts
    threads = after_import |> Map.values() |> Enum.count(& &1.imported)
    seen = after_import |> Map.delete(dropped) |> Map.values()
    imported = Enum.count(seen, & &1.imported)

    %{
      "importedCount" => imported,
      "skippedCount" => length(seen) - imported,
      "threads" => threads
    }
  end

  # Commands.

  @doc false
  def write(n, kind) do
    %{agents: agents, app: app} = Process.get(:case)
    prompt = event("Task #{n}")

    records =
      case kind do
        :ok ->
          [prompt]

        :records ->
          [prompt | List.duplicate(reasoning(), @max_records)]

        :history ->
          [prompt, event(String.duplicate("h", @max_history))]

        :deep ->
          [
            prompt,
            ~s({"type":"x","v":) <>
              String.duplicate("[", 200) <> String.duplicate("]", 200) <> "}"
          ]
      end

    meta = %{"type" => "session_meta", "payload" => %{"id" => "s#{n}", "cwd" => app}}
    path = path(agents, n)
    File.mkdir_p!(Path.dirname(path))

    lines =
      for record <- [meta | records],
          do: if(is_binary(record), do: record, else: JSON.encode!(record)) <> "\n"

    File.write!(path, lines)
    # Newest first is the order transcripts are read in; keep it the order written.
    File.touch!(path, System.os_time(:second) - 1_000 + n)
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

  # Transcript `n` gains a line as the import opens it.
  @doc false
  def import_changing(n) do
    %{agents: agents} = Process.get(:case)
    path = path(agents, n)
    id = "agent-sessions-prop-#{System.unique_integer([:positive])}"
    line = JSON.encode!(reasoning()) <> "\n"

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
    %{agents: agents} = Process.get(:case)
    path = path(agents, n)

    Application.put_env(:hal_c2, :agent_sessions_before_header, fn
      ^path when how == :crash -> raise "header read crashed"
      ^path -> receive do: (:never -> :ok)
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
    do: File.write!(path, line, [:append])

  def changed(_event, _measurements, _metadata, _config), do: :ok

  defp run_import do
    {:ok, result} = HalC2.AgentSessions.import_project(%{"projectId" => "p1"})
    Map.put(result, "threads", threads())
  end

  # The project's imported threads, read from their streams rather than the sidebar,
  # whose rows trail the writes.
  defp threads do
    %{agents: agents} = Process.get(:case)

    for path <- Path.wildcard(Path.join(agents, ".codex/sessions/**/*.jsonl"), match_dot: true),
        id =
          "import:codex:s" <> (path |> Path.basename(".jsonl") |> String.trim_leading("rollout-")),
        HalC2.Streams.state(id) |> HalC2.StreamState.get("thread") |> Map.has_key?(id),
        reduce: 0,
        do: (count -> count + 1)
  end

  defp path(agents, n), do: Path.join(agents, ".codex/sessions/2026/09/20/rollout-#{n}.jsonl")

  defp event(text),
    do: %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => text}}

  defp reasoning, do: %{"type" => "response_item", "payload" => %{"type" => "reasoning"}}
end

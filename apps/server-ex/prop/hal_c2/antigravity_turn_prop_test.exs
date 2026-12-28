defmodule HalC2.AntigravityTurnPropTest do
  @moduledoc """
  A state machine over one long Antigravity turn (`HalC2.Acp.ThreadRuntime`,
  `HalC2.Acp.Antigravity.Reads`): Antigravity announces reads of a few files, asks
  HAL-C2 for one of them (one of the files is missing, so it is refused), reports reads
  completed or failed, in any order and as often as it likes, and asks the user to
  approve commands, which the user accepts or declines sooner or later. It edits files
  of its own accord: it announces an edit before or after the file holds it, or asks
  about it without a word before, with or without a way to allow it just once, and says
  it again and reports it as it likes. Now and then the turn has said nothing for as
  long as it may (`HalC2.Acp.Antigravity.Silence`), or for less.

  The promise: a read HAL-C2 served is completed and stays so whatever is reported of it
  later, a served file completes exactly one read of it (the oldest still open, else the
  oldest reported failed), and every other read is as Antigravity last reported it. An
  edit shows the diff it was announced or asked about with, and keeps it once the file
  holds the edit; one that was in the file already shows what it says it replaced, and only
  once it ended; one only asked about ends
  when it is declined, or accepted with no way to tell Antigravity so. The turn fails
  for its silence exactly when it said nothing for the whole limit while no read or edit
  ran and no approval waited, and its process is then gone.

  The turn runs on the scripted fake in `test/support/fake_acp_scripted.py`, which holds
  it; the test hands the runtime what Antigravity's connection would.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "antigravity-turn-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @files ~w(a.ts b.ts)
  @missing "missing.ts"

  property "a served read stays completed, and only a silent turn that waits for nothing fails",
    numtests: HalC2.Prop.numtests(50),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("antigravity")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------

  # reads: `{n, file, status, served?}` in the order they were announced. edits:
  # `{n, status, diff?}` likewise. asks: the approvals waiting for the user, `n` for a
  # command, `{:edit, n}` for an edit and `{:always, n}` for one that can only be allowed for
  # good, `next` the number of the next command's.
  # stalled: the turn failed for its silence, which ends the case.
  def initial_state, do: %{reads: [], edits: [], asks: [], next: 1, stalled: false}

  def command(%{stalled: true}), do: {:call, __MODULE__, :status, []}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :read, [length(state.reads) + 1, file()]}},
        {4, {:call, __MODULE__, :ask, [file()]}},
        {5, {:call, __MODULE__, :approve, [state.next]}},
        {4,
         {:call, __MODULE__, :edit, [length(state.edits) + 1, oneof(~w(new late asked always)a)]}},
        # Mostly while the turn waits: a silent one that does not ends the case.
        {if(waits?(state), do: 5, else: 1), {:call, __MODULE__, :quiet, [boolean()]}}
      ] ++
        for(
          n <- state.asks,
          do: {5, {:call, __MODULE__, :answer, [n, oneof(~w(accept decline))]}}
        ) ++
        if(state.reads != [],
          do: [
            {5,
             {:call, __MODULE__, :report,
              [oneof(numbers(state)), oneof(~w(in_progress completed failed))]}}
          ],
          else: []
        ) ++
        if(state.edits != [],
          do: [
            {5,
             {:call, __MODULE__, :report_edit,
              [
                oneof(edit_numbers(state)),
                oneof(~w(pending in_progress completed failed)),
                boolean()
              ]}}
          ],
          else: []
        )
    )
  end

  defp waits?(state) do
    state.asks != [] or Enum.any?(state.reads, &(elem(&1, 2) == "running")) or
      Enum.any?(state.edits, &(elem(&1, 1) == "running"))
  end

  defp file, do: oneof(@files ++ [@missing])
  defp numbers(state), do: Enum.map(state.reads, &elem(&1, 0))
  defp edit_numbers(state), do: Enum.map(state.edits, &elem(&1, 0))

  def precondition(%{stalled: stalled}, {:call, _, :status, []}), do: stalled
  def precondition(%{stalled: true}, _call), do: false
  def precondition(state, {:call, _, :approve, [n]}), do: n == state.next
  def precondition(state, {:call, _, :answer, [n, _]}), do: n in state.asks
  def precondition(_state, {:call, _, :quiet, _}), do: true
  def precondition(state, {:call, _, :read, [n, _]}), do: n == length(state.reads) + 1
  def precondition(state, {:call, _, :report, [n, _]}), do: n in numbers(state)
  def precondition(_state, {:call, _, :ask, _}), do: true
  def precondition(state, {:call, _, :edit, [n, _]}), do: n == length(state.edits) + 1
  def precondition(state, {:call, _, :report_edit, [n, _, _]}), do: n in edit_numbers(state)

  def next_state(state, _result, {:call, _, :status, []}), do: state

  def next_state(state, _result, {:call, _, :approve, [n]}),
    do: %{state | asks: state.asks ++ [n], next: n + 1}

  def next_state(state, _result, {:call, _, :answer, [ask, decision]}) do
    state = %{state | asks: List.delete(state.asks, ask)}

    case {ask, decision} do
      {{:always, n}, _} -> put_edit(state, n, "cancelled")
      {{:edit, n}, "decline"} -> put_edit(state, n, "cancelled")
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, :edit, [n, how]}) do
    asks = for {^how, ask} <- [asked: :edit, always: :always], do: {ask, n}
    edits = state.edits ++ [{n, "running", how != :late}]
    %{state | edits: edits, asks: state.asks ++ asks}
  end

  def next_state(state, _result, {:call, _, :report_edit, [_, status, _]})
      when status in ~w(pending in_progress),
      do: state

  def next_state(state, _result, {:call, _, :report_edit, [n, status, _]}),
    do: put_edit(state, n, status)

  def next_state(state, _result, {:call, _, :quiet, [whole_limit?]}) do
    %{state | stalled: whole_limit? and not waits?(state)}
  end

  def next_state(state, _result, {:call, _, :read, [n, file]}),
    do: %{state | reads: state.reads ++ [{n, file, "running", false}]}

  # A read that ended does not open again.
  def next_state(state, _result, {:call, _, :report, [_, "in_progress"]}), do: state

  def next_state(state, _result, {:call, _, :report, [n, status]}) do
    reads =
      Enum.map(state.reads, fn
        {^n, file, _, false} -> {n, file, status, false}
        read -> read
      end)

    %{state | reads: reads}
  end

  def next_state(state, _result, {:call, _, :ask, [@missing]}), do: state

  def next_state(state, _result, {:call, _, :ask, [file]}) do
    of = fn status -> Enum.find(state.reads, &match?({_, ^file, ^status, false}, &1)) end

    case of.("running") || of.("failed") do
      {n, _, _, _} = read ->
        at = Enum.find_index(state.reads, &(&1 == read))
        %{state | reads: List.replace_at(state.reads, at, {n, file, "completed", true})}

      nil ->
        state
    end
  end

  # Ended by its own report, an edit that was not placed in its file shows what it reported.
  defp put_edit(state, n, status) do
    diff? = diff?(state, n) or status in ~w(completed failed)
    %{state | edits: List.keyreplace(state.edits, n, 0, {n, status, diff?})}
  end

  defp diff?(state, n), do: state.edits |> List.keyfind(n, 0) |> elem(2)

  def postcondition(state, call, {run, reads, edits}) do
    case next_state(state, nil, call) do
      # What a turn that ends does to its open items is not this model's.
      %{stalled: true} ->
        run == "failed"

      state ->
        run != "failed" and edits == state.edits and
          reads == Enum.map(state.reads, &{elem(&1, 0), elem(&1, 2)})
    end
  end

  # --- commands ------------------------------------------------------------------

  def read(n, file) do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "read-#{n}",
      "title" => "Read #{file}",
      "kind" => "read",
      "status" => "in_progress",
      "locations" => [%{"path" => Path.join(work(), file)}]
    })
  end

  def report(n, status) do
    update(%{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "read-#{n}",
      "status" => status
    })
  end

  def ask(file), do: agent({:request, "ask", "fs/read_text_file", %{"path" => file}})

  def approve(n),
    do:
      permission("approve-#{n}", %{
        "toolCallId" => "cmd-#{n}",
        "title" => "npm test",
        "kind" => "execute"
      })

  # An edit of a file of its own, which holds it already when it is told `:late`.
  def edit(n, how) do
    File.write!(edited_file(n), if(how == :late, do: "fee = 2\n", else: "fee = 1\n"))

    case how do
      :asked -> permission("approve-edit-#{n}", edit_call(n, "pending"))
      :always -> permission("approve-edit-#{n}", edit_call(n, "pending"), "allow_always")
      _ -> update(Map.put(edit_call(n, "pending"), "sessionUpdate", "tool_call"))
    end
  end

  # A report of an edit, whole again or only its status, once the file holds the edit.
  def report_edit(n, status, whole?) do
    File.write!(edited_file(n), "fee = 2\n")
    call = edit_call(n, status)
    call = if whole?, do: call, else: Map.take(call, ~w(toolCallId status))
    update(Map.put(call, "sessionUpdate", "tool_call_update"))
  end

  defp edit_call(n, status) do
    %{
      "toolCallId" => "edit-#{n}",
      "title" => "Edit edit-#{n}.ts",
      "kind" => "edit",
      "status" => status,
      "content" => [
        %{
          "type" => "diff",
          "path" => edited_file(n),
          "oldText" => "fee = 1",
          "newText" => "fee = 2"
        }
      ]
    }
  end

  defp edited_file(n), do: Path.join(work(), "edit-#{n}.ts")

  defp permission(id, call, allow \\ "allow_once") do
    {_, state} = runtime()

    agent(
      {:request, id, "session/request_permission",
       %{
         "sessionId" => state.session_id,
         "toolCall" => call,
         "options" => [
           %{"optionId" => "allow", "name" => "Allow", "kind" => allow},
           %{"optionId" => "reject", "name" => "Reject", "kind" => "reject_once"}
         ]
       }}
    )
  end

  def answer(ask, decision) do
    {pid, state} = runtime()
    rpc = with {_, n} <- ask, do: "edit-#{n}"
    {id, _} = Enum.find(state.requests, fn {_, held} -> inspect(held) =~ ~s("approve-#{rpc}") end)
    :ok = HalC2.Acp.ThreadRuntime.respond(@tid, id, %{"decision" => decision})
    seen(:sys.get_state(pid, HalC2.Test.Wait.ms()))
  end

  # The count runs out: the turn has been silent for the whole limit, or for half of it.
  def quiet(whole_limit?) do
    {pid, %{turn: %{ids: %{run: run}}}} = runtime()
    limit = HalC2.Acp.Antigravity.silence_timeout()
    ago = if whole_limit?, do: limit, else: div(limit, 2)
    at = System.monotonic_time(:millisecond) - ago
    :sys.replace_state(pid, &put_in(&1.turn.heard_at, at))
    send(pid, {:antigravity_silence, run})
    seen(:sys.get_state(pid, HalC2.Test.Wait.ms()))
  end

  # A turn that stalled left no process.
  def status do
    {_, state} = runtime()
    nil = state.conn
    seen(state)
  end

  # --- the real side ---------------------------------------------------------------

  defp update(update) do
    {_, state} = runtime()

    agent(
      {:notification, "session/update", %{"sessionId" => state.session_id, "update" => update}}
    )
  end

  defp agent(message) do
    {pid, state} = runtime()
    send(pid, {:json_rpc, state.conn, message})
    seen(:sys.get_state(pid, HalC2.Test.Wait.ms()))
  end

  # The run's status, each read's in the thread and each edit's, with whether the thread
  # shows what it changes as a diff, by number.
  defp seen(state) do
    thread = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    items = StreamState.get(thread, "turn-item")
    [run] = StreamState.list(thread, "run")

    reads =
      for {"read-" <> n, %{id: id}} <- state.items,
          do: {String.to_integer(n), items[id]["status"]}

    edits =
      for {"edit-" <> n, %{id: id}} <- state.items do
        diff = items[id]["diffStr"] || ""
        {String.to_integer(n), items[id]["status"], diff =~ "\n-fee = 1\n+fee = 2\n"}
      end

    {run["status"], Enum.sort(reads), Enum.sort(edits)}
  end

  defp work, do: Path.join(Application.fetch_env!(:hal_c2, :home), "work")

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    {pid, :sys.get_state(pid, HalC2.Test.Wait.ms())}
  end

  defp await_turn do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         %{prompt: true} <- :sys.get_state(pid, HalC2.Test.Wait.ms()) do
      :ok
    else
      _ ->
        receive do
          {:hal_c2_stream, @tid, _} -> await_turn()
        after
          HalC2.Test.Wait.ms() -> raise "the turn did not start"
        end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("antigravity-turn")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    for file <- @files, do: File.write!(Path.join(work, file), "#{file}\n")
    {:ok, _} = Application.ensure_all_started(:erlexec)

    fake = Path.join(home, "fake")
    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{
        "googleAuth" => true,
        "turns" => [%{"match" => "work", "steps" => [%{"waitFile" => "release"}]}]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    registries =
      for name <- [
            HalC2.Codex.Registry,
            HalC2.Claude.Registry,
            HalC2.Acp.Registry,
            HalC2.Pi.Registry
          ],
          do: Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch,
        HalC2.Mcp
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Settings,
          HalC2.Acp.UrlAuth
        ]
    )

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity turn",
        "modelSelection" => @model,
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "work",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_turn()
  end
end

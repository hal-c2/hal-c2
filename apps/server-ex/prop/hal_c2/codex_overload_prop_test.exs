defmodule HalC2.CodexOverloadPropTest do
  @moduledoc """
  A state machine over one Codex run whose turns Codex ends as overloaded
  (`serverOverloaded`, upstream #25611), in `HalC2.Codex.ThreadRuntime`. A turn is
  running; Codex may end it overloaded (its error on the turn, or in an `error` before
  it), say something, retry a request itself (its `willRetry` notice), or finish it, and
  the user may press Stop, or Codex may fail it for another reason. While the run waits to retry, the user may steer or press
  Stop, and the wait may run out, the store refusing the retry's start or not. Once the
  run has ended, a wait armed before may still run out, and the user may send another
  message, which starts a new run.

  The promise: an overloaded turn is retried in the same conversation, at most five
  times over the run (a new run starts again from none), each retry a `turn/start` whose
  input is only the steers Codex never took in (none if there are none): those the
  overloaded turn accepted, then those the user sent during the wait (hal-c2#3402). It
  is the run's next provider turn. The run stays running through each wait, and a sixth
  overloaded end fails it. Stop during a wait ends the run at once, and no retry starts
  after, not even when the wait runs out. The retry entry shows the attempt and its 2 to
  30 second wait while the run waits; it reads "Provider recovered" once Codex goes on
  (a later retry starts a new entry, or, in the same provider turn, reopens that
  turn's), and "Provider error" or "Provider retry stopped" when the run fails or is
  stopped with it open. Codex's own retry notice goes on with the open entry (its
  attempt Codex's, its wait unknown), so a turn never shows two (hal-c2#2905). A retry
  the store refuses to record starts one `turn/start`, never a second one dry
  (`HalC2.Orchestration.Unrecorded`): its runtime stops, and the run fails once the
  store takes it again.

  The user may also steer the running turn: Codex accepts the steer and holds it until
  the turn takes it in (the test says when). A turn Codex ends as overloaded drops what
  it never took in, so the retry carries it, and the retried turn has it as its input:
  no later Stop quotes it, and a retry that completes has not lost it. Stop, a sixth
  overloaded end or any other failure quotes every steer of the turn Codex never took
  in, and every one held for a retry that never started, in one notice (hal-c2#3331,
  hal-c2#3437); a run that completes says nothing of them.

  The run is on the fake app-server in `test/support/fake_codex.py`: its turns wait
  (the user's message and every steer say "wait"), so the test plays Codex's side, and
  fires the retry timer itself (the runtime's own is set far off). Its gate file
  "queue-steer" keeps it from taking in a steer on its own.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-overload-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @message "wait for me"
  @again "wait for me again"
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  # The store refuses every change, as a full disk does, while the test says so.
  def refuse(:append_change, _stream_id) do
    if self() == Process.whereis(HalC2.Store), do: raise("the disk is full"), else: :ok
  end

  def refuse(_stage, _stream_id), do: :ok

  property "a Codex turn ended as overloaded is retried in its conversation, five times at most",
    numtests: HalC2.Prop.numtests(25),
    max_size: 32 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            for key <- [
                  :codex_command,
                  :codex_overload_retry_ms,
                  :store_hook,
                  :unrecorded_retry_ms
                ],
                do: Application.delete_env(:hal_c2, key)

            System.delete_env("FAKE_CODEX_TRACE")
            System.delete_env("FAKE_CODEX_PROCESS_TURN_IDS")
            System.delete_env("FAKE_CODEX_GATE")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # Starts the run, its turn waiting on Codex.
  defp start do
    home = HalC2.Prop.scratch_home("codex-overload")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    trace = Path.join(home, "codex.log")
    Process.put(:trace, trace)
    Process.delete(:hold)
    System.put_env("FAKE_CODEX_TRACE", trace)
    gate = Path.join(home, "gate")
    File.mkdir_p!(gate)
    File.touch!(Path.join(gate, "queue-steer"))
    System.put_env("FAKE_CODEX_GATE", gate)
    # The runtime a refused retry stops starts a new app-server for the next run.
    System.put_env("FAKE_CODEX_PROCESS_TURN_IDS", "1")
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    Application.put_env(:hal_c2, :codex_overload_retry_ms, 3_600_000)
    Application.put_env(:hal_c2, :unrecorded_retry_ms, 20)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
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
        "title" => "Codex",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => @message,
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn -> started?() end, "the turn never started")

    settle_runtime()
  end

  # --- model ---------------------------------------------------------------------

  # phase: :turn (a turn is running on Codex), :held (waiting to retry), :ended, or
  # :gone (ended, its runtime stopped). runs: the thread's runs' statuses, oldest first.
  # attempts: the retries the latest run has had. starts: the `turn/start`s sent, the
  # last with `input` (its texts). steers: what the retry will carry, the steers Codex
  # never took in, oldest first. unread: the steers Codex accepted in the running turn
  # and has not taken in, oldest first. notices: the texts each notice of unread steers
  # (a Stop's or a failure's) quotes, oldest first.
  # entries: the retry entries, as `{status, title, attempt, wait, turn}`, oldest first,
  # the wait nil for Codex's own, and turn the provider turn the entry opened in (its
  # item is that turn's, so a later retry in the turn reopens it).
  def initial_state,
    do: %{
      phase: :turn,
      attempts: 0,
      runs: ["running"],
      starts: 1,
      input: [@message],
      provider_turns: 1,
      steers: [],
      unread: [],
      notices: [],
      entries: []
    }

  # A run that has retried mostly goes on being overloaded, so runs reach the limit.
  def command(%{phase: :turn} = state) do
    frequency([
      {if(state.attempts == 0 and state.unread == [], do: 8, else: 20),
       {:call, __MODULE__, :overload, [oneof([:on_the_turn, :error_first])]}},
      {2, {:call, __MODULE__, :say, []}},
      {2, {:call, __MODULE__, :codex_retries, [oneof([nil, range(1, 5)])]}},
      {1, {:call, __MODULE__, :finish, []}},
      # A failure with steers Codex has yet to take in must quote them too.
      {if(state.unread == [], do: 1, else: 6), {:call, __MODULE__, :fail, []}},
      # A Stop with steers Codex has yet to take in is the one that must quote them.
      {if(state.unread == [], do: 1, else: 4), {:call, __MODULE__, :stop, []}},
      # Each says "wait", so a retry that carries it waits as the first turn does. A steer
      # on the last retry is one the run's sixth overloaded end must quote.
      {if(state.attempts == 5, do: 8, else: 2),
       {:call, __MODULE__, :steer, [oneof(["wait to check the docs", "wait for tests"])]}},
      # Codex echoes the turn's own prompt as a userMessage; no steer is taken in by it.
      {1, {:call, __MODULE__, :echo_prompt, []}}
      | for(text <- Enum.take(state.unread, 1), do: {2, {:call, __MODULE__, :take_in, [text]}})
    ])
  end

  def command(%{phase: :held}) do
    frequency([
      {12, {:call, __MODULE__, :release, []}},
      {1, {:call, __MODULE__, :release_unrecorded, []}},
      {2, {:call, __MODULE__, :steer, [oneof(["wait: check the docs", "wait: run the tests"])]}},
      {1, {:call, __MODULE__, :stop, []}}
    ])
  end

  def command(%{phase: :ended}) do
    frequency([
      {1, {:call, __MODULE__, :stale_retry, []}},
      {3, {:call, __MODULE__, :new_run, []}}
    ])
  end

  def command(%{phase: :gone}), do: {:call, __MODULE__, :new_run, []}

  def precondition(state, {:call, _, name, _})
      when name in [:overload, :say, :finish, :fail, :codex_retries, :echo_prompt],
      do: state.phase == :turn

  def precondition(state, {:call, _, name, _})
      when name in [:release, :release_unrecorded],
      do: state.phase == :held

  def precondition(state, {:call, _, :steer, _}), do: state.phase in [:turn, :held]

  def precondition(state, {:call, _, :take_in, [text]}),
    do: state.phase == :turn and List.first(state.unread) == text

  def precondition(state, {:call, _, :stop, []}), do: state.phase in [:turn, :held]

  def precondition(state, {:call, _, :stale_retry, []}), do: state.phase == :ended

  def precondition(state, {:call, _, :new_run, []}), do: state.phase in [:ended, :gone]

  def next_state(%{attempts: attempts} = state, _result, {:call, _, :overload, [_how]})
      when attempts < 5 do
    attempt = attempts + 1
    entries = open_entry(state, attempt, wait(attempt))

    %{
      state
      | phase: :held,
        attempts: attempt,
        entries: entries,
        steers: state.unread ++ state.steers,
        unread: []
    }
  end

  def next_state(state, _result, {:call, _, :overload, [_how]}),
    do: state |> quote_unread() |> ended("failed", "Provider error")

  # Codex going on with the turn closes the retry entry it recovered from.
  def next_state(state, _result, {:call, _, :say, []}),
    do: %{state | entries: close_entry(state.entries, "completed", "Provider recovered")}

  # Codex's own retry goes on with the open entry, or opens one: its attempt is Codex's
  # "N/5", or counts on from the entry's.
  def next_state(state, _result, {:call, _, :codex_retries, [count]}) do
    attempt =
      case {count, goes_on(state)} do
        {nil, {_, _, previous, _, _}} -> previous + 1
        {nil, nil} -> 1
        {count, _} -> count
      end

    %{state | entries: open_entry(state, attempt, nil)}
  end

  # The run fails with the store's refusal once the store takes it again; the retry
  # Codex started went with the runtime, which stopped, and was never recorded. The run's
  # end TurnWatch records fails the open entry, which reads as a run that failed with it
  # open does (hal-c2#2935).
  def next_state(state, _result, {:call, _, :release_unrecorded, []}) do
    state = ended(state, "failed", "Provider error")

    %{state | phase: :gone, starts: state.starts + 1, input: state.steers, steers: []}
  end

  def next_state(state, _result, {:call, _, :finish, []}),
    do: ended(state, "completed", "Provider recovered")

  def next_state(state, _result, {:call, _, :fail, []}),
    do: state |> quote_unread() |> ended("failed", "Provider error")

  def next_state(state, _result, {:call, _, :stop, []}),
    do: state |> quote_unread() |> ended("interrupted", "Provider retry stopped")

  def next_state(%{phase: :held} = state, _result, {:call, _, :steer, [text]}),
    do: %{state | steers: state.steers ++ [text]}

  def next_state(state, _result, {:call, _, :steer, [text]}),
    do: %{state | unread: state.unread ++ [text]}

  def next_state(state, _result, {:call, _, :take_in, [_text]}),
    do: %{state | unread: tl(state.unread)}

  def next_state(state, _result, {:call, _, :release, []}),
    do: %{
      state
      | phase: :turn,
        starts: state.starts + 1,
        input: state.steers,
        provider_turns: state.provider_turns + 1,
        steers: []
    }

  def next_state(state, _result, {:call, _, :new_run, []}),
    do: %{
      state
      | phase: :turn,
        attempts: 0,
        runs: state.runs ++ ["running"],
        starts: state.starts + 1,
        input: [@again],
        provider_turns: state.provider_turns + 1,
        steers: []
    }

  def next_state(state, _result, _call), do: state

  # A run stopped or failed quotes every steer Codex never took in, in one notice.
  defp quote_unread(state) do
    case state.unread ++ state.steers do
      [] -> state
      texts -> %{state | notices: state.notices ++ [texts]}
    end
  end

  defp ended(state, run, title) do
    {earlier, [_running]} = Enum.split(state.runs, -1)

    %{
      state
      | phase: :ended,
        runs: earlier ++ [run],
        unread: [],
        entries: close_entry(state.entries, run, title)
    }
  end

  # The entry a retry goes on with: the open one, or the one this provider turn opened
  # and Codex recovered from since.
  defp goes_on(state) do
    case List.last(state.entries) do
      {"running", _, _, _, _} = entry -> entry
      {_, _, _, _, turn} = entry when turn == state.provider_turns -> entry
      _ -> nil
    end
  end

  defp open_entry(state, attempt, wait) do
    case goes_on(state) do
      {_, _, _, _, turn} ->
        List.replace_at(state.entries, -1, {"running", "Provider retry", attempt, wait, turn})

      nil ->
        state.entries ++ [{"running", "Provider retry", attempt, wait, state.provider_turns}]
    end
  end

  defp close_entry(entries, status, title) do
    case Enum.split(entries, -1) do
      {earlier, [{"running", _, attempt, wait, turn}]} ->
        earlier ++ [{status, title, attempt, wait, turn}]

      _ ->
        entries
    end
  end

  def postcondition(state, {:call, _, :stale_retry, []} = call, {alive, seen}),
    do: alive and postcondition(state, call, seen)

  def postcondition(state, call, seen) do
    expected = next_state(state, nil, call)

    seen == %{
      runs: expected.runs,
      holding: expected.phase == :held,
      starts: expected.starts,
      input: expected.input,
      provider_turns: expected.provider_turns,
      entries: expected.entries |> Enum.map(fn {s, t, a, _, _} -> {s, t, a} end) |> Enum.sort(),
      waits: for({"running", _, _, wait, _} <- expected.entries, do: wait),
      notices: expected.notices
    }
  end

  # The wait before retry `attempt`, as the entry shows it: 2s doubling, at most 30s.
  defp wait(attempt), do: min(2_000 * Integer.pow(2, attempt - 1), 30_000)

  # --- commands ------------------------------------------------------------------

  # Codex ends the running turn failed as overloaded: the code on the turn's error, or
  # on an `error` Codex sent before it (the turn then carrying none).
  def overload(how) do
    failure = %{
      "message" => "Selected model is at capacity.",
      "codexErrorInfo" => "serverOverloaded"
    }

    turn = native_turn()

    if how == :error_first,
      do: notify("error", %{"turnId" => turn, "error" => failure, "willRetry" => false})

    error = if how == :on_the_turn, do: %{"error" => failure}, else: %{}

    notify(
      "turn/completed",
      %{"turn" => Map.merge(%{"id" => turn, "status" => "failed"}, error)}
    )

    settle_runtime()

    case runtime() do
      {_, %{overload: %{hold: hold}}} when hold != nil -> Process.put(:hold, hold)
      _ -> :ok
    end

    observed()
  end

  # Codex says something in the running turn.
  def say do
    turn = native_turn()
    id = "msg-#{System.unique_integer([:positive])}"
    item = %{"type" => "agentMessage", "id" => id, "text" => ""}
    notify("item/started", %{"turnId" => turn, "item" => item})
    notify("item/completed", %{"turnId" => turn, "item" => %{item | "text" => "on it"}})
    settle_runtime()
    observed()
  end

  def finish do
    notify("turn/completed", %{"turn" => %{"id" => native_turn(), "status" => "completed"}})
    await_until(fn -> run_status() != "running" end, "the run never completed")
    settle_runtime()
    observed()
  end

  # Codex ends the running turn failed, for a reason other than an overload.
  def fail do
    notify("turn/completed", %{
      "turn" => %{
        "id" => native_turn(),
        "status" => "failed",
        "error" => %{"message" => "Something went wrong."}
      }
    })

    await_until(fn -> run_status() != "running" end, "the run never failed")
    settle_runtime()
    observed()
  end

  # The user presses Stop. A running turn ends once Codex reports it interrupted, as the
  # fake does for every turn/interrupt; a run waiting to retry ends at once.
  def stop do
    {pid, _} = runtime()
    :ok = GenServer.call(pid, :interrupt)
    await_until(fn -> run_status() != "running" end, "the run never stopped")
    settle_runtime()
    observed()
  end

  # Codex retries a request in the running turn itself, and says so: "N/5" when
  # `count` is one, else no count.
  def codex_retries(count) do
    message = if count, do: "Reconnecting... #{count}/5", else: "Reconnecting..."

    notify("error", %{
      "turnId" => native_turn(),
      "error" => %{"message" => message},
      "willRetry" => true
    })

    settle_runtime()
    observed()
  end

  # The wait runs out, and the store refuses the retry's start: the runtime stops, and
  # TurnWatch fails the run once the store takes it again.
  def release_unrecorded do
    {pid, %{overload: %{hold: hold}, turn: %{ids: %{run: run}}}} = runtime()
    ref = Process.monitor(pid)
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse, []})
    send(pid, {:overload_retry, hold})
    {:unrecorded, _} = HalC2.Orchestration.TurnWatch.attempted(run)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      @wait_ms -> :ok
    end

    Application.delete_env(:hal_c2, :store_hook)
    await_until(fn -> run_status() != "running" end, "the run never failed")
    observed()
  end

  # The user steers the running turn, or the run waiting to retry.
  def steer(text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    settle_runtime()
    observed()
  end

  # Codex records the turn's own prompt (the run's first message).
  def echo_prompt do
    take_in(@message)
  end

  # The running turn takes in the steer: Codex records it, as it does the turn's input.
  def take_in(text) do
    item = %{
      "type" => "userMessage",
      "id" => "user-#{System.unique_integer([:positive])}",
      "content" => [%{"type" => "text", "text" => text}]
    }

    turn = native_turn()
    notify("item/started", %{"turnId" => turn, "item" => item})
    notify("item/completed", %{"turnId" => turn, "item" => item})
    settle_runtime()
    observed()
  end

  # The wait runs out: the runtime starts the retry and reads Codex's answer.
  def release do
    {pid, %{overload: %{hold: hold}}} = runtime()
    send(pid, {:overload_retry, hold})
    settle_runtime()
    observed()
  end

  # A wait armed before the run ended (if one was) runs out after it.
  def stale_retry do
    {pid, _} = runtime()
    send(pid, {:overload_retry, Process.get(:hold)})

    # Behind the timer in the runtime's mailbox.
    alive =
      try do
        is_map(:sys.get_state(pid))
      catch
        :exit, _ -> false
      end

    {alive, observed()}
  end

  # The user sends another message once the run has ended: a new run.
  def new_run do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => @again,
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn -> started?() end, "the new run's turn never started")
    settle_runtime()
    observed()
  end

  # --- the real side ---------------------------------------------------------------

  # As the app-server would send it; the `:settle` call after rides behind it.
  defp notify(method, params) do
    {pid, runtime} = runtime()
    params = Map.put_new(params, "threadId", runtime.native_thread_id)
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp started?,
    do: match?({_, %{turn: %{native_turn_id: id}}} when is_binary(id), runtime())

  defp native_turn do
    {_, %{turn: %{native_turn_id: turn}}} = runtime()
    turn
  end

  defp settle_runtime do
    case runtime() do
      {pid, _} -> GenServer.call(pid, :settle)
      nil -> :ok
    end
  end

  # One that stopped (`release_unrecorded/0`) may linger in the registry a moment.
  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] ->
        try do
          {pid, :sys.get_state(pid)}
        catch
          :exit, _ -> nil
        end

      [] ->
        nil
    end
  end

  defp run_status, do: current(@tid) |> runs() |> List.last()

  defp runs(state),
    do:
      state
      |> StreamState.list("run")
      |> Enum.sort_by(& &1["requestedAt"])
      |> Enum.map(& &1["status"])

  defp observed do
    state = current(@tid)
    entries = for %{"retry" => %{}} = item <- StreamState.list(state, "turn-item"), do: item

    starts =
      for %{"in" => %{"method" => "turn/start", "params" => params}} <- trace(),
          do: for(%{"type" => "text", "text" => text} <- params["input"], do: text)

    holding =
      case runtime() do
        {_, %{overload: %{hold: hold}}} -> hold != nil
        _ -> false
      end

    %{
      runs: runs(state),
      holding: holding,
      starts: length(starts),
      input: List.last(starts),
      provider_turns: state |> StreamState.list("provider-turn") |> length(),
      entries:
        entries
        |> Enum.map(&{&1["status"], &1["title"], &1["retry"]["attempt"]})
        |> Enum.sort(),
      waits: for(%{"status" => "running"} = item <- entries, do: item["retry"]["retryDelayMs"]),
      notices:
        for(
          %{"type" => "system_notice", "title" => "Codex never read" <> _} = item <-
            state |> StreamState.list("turn-item") |> Enum.sort_by(& &1["createdAt"]),
          do: for([_, quoted] <- Regex.scan(~r/"([^"]*)"/, item["message"]), do: quoted)
        )
    }
  end

  # Every message the fake read, before it answered it.
  defp trace do
    Process.get(:trace)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  # Wakes on the stream's own commits; what it waited for never happening is
  # the failure the postcondition then shows, so it returns rather than raises.
  defp await_until(fun, _what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, nil, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end

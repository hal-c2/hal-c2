defmodule HalC2.ClaudeWakeupPropTest do
  @moduledoc """
  A state machine over what a Claude thread (`HalC2.Claude.ThreadRuntime`) shares with its
  session between turns, on the fake CLI in `test/support/fake_claude.py`: the one wakeup
  Claude schedules for itself (upstream #23648) and the title (upstream #34775, #36879).
  Claude schedules, moves and cancels its wakeup in turns of its own, which it starts by
  itself or for a task that ended; time passes; the user sends a turn, stops the thread,
  renames it, or renames the session with `/rename`.

  The promise: the thread lists a wakeup exactly while one is to come, from the turn that
  schedules it to the end of the turn it starts, its cancelling or the end of Claude's
  process; and a process starts under the thread's title, is told another one once, on the
  first turn after the thread gets it, and never one Claude itself gave.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "claude-wakeup-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  # The runtime's clock (`:claude_clock`) starts here; `pass/1` moves it on.
  @epoch DateTime.to_unix(~U[2026-12-27 13:00:00Z])
  # A turn Claude starts by itself this long before the time may be the wakeup's.
  @margin_s 120
  @titles ["First", "Second", "Third"]

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a Claude thread waits exactly while a wakeup is to come, and keeps its session's title",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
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

  defp start do
    home = HalC2.Prop.scratch_home("claude-wakeup")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    log = Path.join(home, "claude.jsonl")
    Process.put(:log, log)
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, @epoch)
    Process.put(:clock, clock)
    HalC2.Prop.put_env(:claude_clock, fn -> :atomics.get(clock, 1) end)

    HalC2.Prop.put_env(:claude_command, [
      "env",
      "FAKE_CLAUDE_NAMES=#{log}",
      "FAKE_CLAUDE_USAGE=1",
      "python3",
      "-u",
      @fake_claude
    ])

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
        "title" => "First",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # now: seconds passed. wakeup: when Claude's is due, or nil. live: Claude has a process.
  # title: the thread's. session: the session's, as the runtime knows it. told: the titles
  # Claude was given, newest first. n: the next message number.
  def initial_state,
    do: %{now: 0, wakeup: nil, live: false, title: "First", session: nil, told: [], n: 1}

  def command(%{n: n, live: live} = state) do
    frequency(
      [
        {3, {:call, __MODULE__, :user_turn, [n]}},
        {2, {:call, __MODULE__, :retitle, [oneof(@titles)]}},
        {3, {:call, __MODULE__, :pass, [oneof([1, 60, 119, 300, 1000])]}}
      ] ++
        if(live,
          do: [
            {8, {:call, __MODULE__, :wake, [oneof([:itself, :a_task]), said()]}},
            {2, {:call, __MODULE__, :rename, [n, oneof(@titles)]}},
            {if(state.wakeup, do: 3, else: 1), {:call, __MODULE__, :stop, []}}
          ],
          else: []
        )
    )
  end

  # What Claude does about its wakeup in a turn of its own; `:subagents` is a subagent's.
  defp said do
    frequency([
      {4, nil},
      {4, {:schedule, oneof([60, 121, 300, 1000])}},
      {1, :cancel},
      {1, :subagents}
    ])
  end

  def precondition(%{live: live}, {:call, _, fun, _}) when fun in [:wake, :rename, :stop],
    do: live

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :pass, [seconds]}),
    do: %{state | now: state.now + seconds}

  def next_state(state, _res, {:call, _, :retitle, [title]}), do: %{state | title: title}

  # With a wakeup to come Claude's process goes, and the wakeup with it; the next process
  # is started under the title. Nothing else waits, so there is nothing else to stop.
  def next_state(%{wakeup: nil} = state, _res, {:call, _, :stop, []}), do: state

  def next_state(state, _res, {:call, _, :stop, []}),
    do: %{state | live: false, wakeup: nil, session: nil}

  def next_state(state, _res, {:call, _, :user_turn, [n]}),
    do: %{named(state) | n: n + 1, wakeup: unless(due?(state), do: state.wakeup)}

  # The title is Claude's by the turn's end; one the thread had before goes out first.
  def next_state(state, _res, {:call, _, :rename, [n, title]}),
    do: %{named(state) | n: n + 1, title: title, session: title}

  def next_state(state, _res, {:call, _, :wake, [by, said]}) do
    wakeup =
      case said do
        {:schedule, seconds} -> state.now + seconds
        :cancel -> nil
        _ -> unless started?(state, by), do: state.wakeup
      end

    %{state | wakeup: wakeup}
  end

  defp due?(state), do: state.wakeup != nil and state.now >= state.wakeup

  defp started?(state, by),
    do:
      due?(state) or
        (by == :itself and state.wakeup != nil and state.now >= state.wakeup - @margin_s)

  # The turn starts under the thread's title: a new process with it, one that runs told.
  defp named(%{live: true, title: title, session: title} = state), do: state

  defp named(state),
    do: %{state | live: true, session: state.title, told: [state.title | state.told]}

  def postcondition(state, call, _result) do
    next = next_state(state, nil, call)
    thread = current()
    [%{"title" => title}] = StreamState.list(thread, "thread")
    tasks = for t <- StreamState.list(thread, "provider-thread"), do: t["pendingBackgroundTasks"]
    waits? = Enum.any?(tasks, &(&1 not in [nil, []]))

    waits? == (next.wakeup != nil) and title == next.title and told() == Enum.reverse(next.told)
  end

  # --- commands -------------------------------------------------------------------

  def user_turn(n), do: message(n, "hello #{n}")
  def rename(n, title), do: message(n, "/rename #{title}")

  defp message(n, text) do
    runs = run_count()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    ended(runs + 1)
  end

  # Claude starts a turn by itself and ends it.
  def wake(by, said) do
    runs = run_count()
    claude_says(%{"type" => "system", "subtype" => "init"})

    claude_says(%{
      "type" => "assistant",
      "message" => %{
        "id" => "m-woken-#{runs}",
        "content" => [%{"type" => "text", "text" => "Awake"}]
      }
    })

    case said do
      {:schedule, seconds} -> claude_says(scheduled(1000 * (now() + seconds)))
      :cancel -> claude_says(scheduled(0))
      :subagents -> claude_says(Map.put(scheduled(0), "parent_tool_use_id", "agent-1"))
      nil -> :ok
    end

    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 1,
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

    claude_says(
      if by == :a_task,
        do: Map.put(result, "origin", %{"kind" => "task-notification"}),
        else: result
    )

    ended(runs + 1)
  end

  def pass(seconds), do: :atomics.add(Process.get(:clock), 1, seconds)

  def retitle(title) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "title-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "title" => title
      })

    :ok
  end

  def stop do
    run = current() |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    HalC2.Claude.ThreadRuntime.interrupt(@tid, run["id"])
  end

  # --- Claude -------------------------------------------------------------------------

  defp scheduled(at) do
    %{
      "type" => "user",
      "tool_use_result" => %{"scheduledFor" => at},
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "wakeup-1", "content" => "Scheduled."}
        ]
      }
    }
  end

  # The titles Claude's processes were started under or sent, oldest first.
  defp told do
    for line <- File.stream!(Process.get(:log)) |> Stream.map(&JSON.decode!/1), do: line["title"]
  rescue
    File.Error -> []
  end

  defp now, do: :atomics.get(Process.get(:clock), 1)

  # `runs` runs, all ended, and the runtime done with the last.
  defp ended(runs) do
    await(fn ->
      run_count() == runs and
        Enum.all?(StreamState.list(current(), "run"), &(&1["status"] == "completed"))
    end)

    if pid = runtime_pid(), do: :sys.get_state(pid)
    :ok
  end

  defp claude_says(message) do
    pid = runtime_pid()
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp run_count, do: length(StreamState.list(current(), "run"))

  defp runtime_pid do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Until `fun` gives a truthy value, rechecked on each change to the thread's stream.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if value = fun.() do
      value
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end

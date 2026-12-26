defmodule HalC2.CodexArchivedChildPropTest do
  @moduledoc """
  A state machine over delegated Codex children, one after another, as their idle sessions
  are unloaded (`HalC2.Orchestration.IdleSessions` over
  `HalC2.Orchestration.Delegation.laid_aside?/1` and `HalC2.Codex.ThreadRuntime.archive/1`).
  A child's turns complete or fail, its caller reads the results or has yet to and sends
  follow-ups, and the user opens, pins, unpins or writes in it.

  The promise: unloading a session archives its Codex conversation if and only if every task
  the child was given completed, the caller has read of each, and the user never took it up.
  An archived one works again with the next message, also one that comes before its process
  is gone.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which refuses to resume
  or go on with an archived conversation.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Delegation, Entities, IdleSessions}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  property "an idle Codex child is archived once it is done with, and works again when asked",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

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
    home = HalC2.Prop.scratch_home("codex-archived-child")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    # Only a command checks, and to it every thread at rest is idle.
    HalC2.Prop.put_env(:idle_session_check_ms, nil)
    HalC2.Prop.put_env(:session_idle_ms, 0)

    registries =
      for name <- [HalC2.Codex, HalC2.Claude, HalC2.Acp, HalC2.Pi] do
        registry = Module.concat(name, Registry)
        Supervisor.child_spec({Registry, keys: :unique, name: registry}, id: registry)
      end

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        Orchestration.TurnWatch,
        HalC2.Mcp,
        HalC2.Settings,
        Supervisor.child_spec({Registry, keys: :duplicate, name: Delegation.Waits},
          id: Delegation.Waits
        )
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          IdleSessions
        ]
    )

    Process.put(:home, home)
    Process.put(:sent, 0)
  end

  # --- model ---------------------------------------------------------------------

  # n: the latest child; live: whether its session is up; read: whether its caller has read
  # of its last task; failed: whether any task did; seen: whether the user opened it or wrote
  # in it; pinned; archived: whether Codex has its conversation archived.
  def initial_state,
    do: %{
      n: 0,
      live: false,
      read: false,
      failed: false,
      seen: false,
      pinned: false,
      archived: false
    }

  def command(%{n: 0}), do: {:call, __MODULE__, :delegate, [1, ending()]}

  def command(%{n: n} = state) do
    frequency([
      {1, {:call, __MODULE__, :delegate, [n + 1, ending()]}},
      {4, {:call, __MODULE__, :read, [n]}},
      {5, {:call, __MODULE__, :unload, [n]}},
      {2, {:call, __MODULE__, :follow_up, [n, ending()]}},
      {1, {:call, __MODULE__, :user, [n, oneof([:open, :pin, :unpin, :write])]}}
      | if(done_with?(state), do: [{2, {:call, __MODULE__, :raced, [n]}}], else: [])
    ])
  end

  defp ending, do: frequency([{5, :completed}, {1, :failed}])

  def precondition(state, {:call, _, :delegate, [n, _]}), do: n == state.n + 1
  def precondition(state, {:call, _, :raced, [n]}), do: n == state.n and done_with?(state)
  def precondition(state, {:call, _, _, [n | _]}), do: n == state.n and n > 0

  def next_state(_state, _result, {:call, _, :delegate, [n, ending]}),
    do: tasked(%{initial_state() | n: n}, ending)

  def next_state(state, _result, {:call, _, :read, _}), do: %{state | read: true}

  def next_state(state, _result, {:call, _, :follow_up, [_, ending]}),
    do: tasked(state, ending)

  def next_state(state, _result, {:call, _, :raced, _}), do: tasked(state, :completed)

  def next_state(state, _result, {:call, _, :user, [_, act]}) do
    case act do
      :open -> %{state | seen: true}
      :pin -> %{state | pinned: true}
      :unpin -> %{state | pinned: false}
      :write -> %{turned(state) | seen: true}
    end
  end

  def next_state(state, _result, {:call, _, :unload, _}),
    do: %{state | live: false, archived: state.archived or done_with?(state)}

  # The session of a child whose task failed is stopped at once.
  defp tasked(state, :completed), do: %{turned(state) | read: false}
  defp tasked(state, :failed), do: %{turned(state) | read: false, live: false, failed: true}

  # A turn needs the session up and its conversation out of the archive.
  defp turned(state), do: %{state | live: true, archived: false}

  defp done_with?(state),
    do: state.live and state.read and not (state.failed or state.seen or state.pinned)

  def postcondition(state, call, seen) do
    after_it = next_state(state, nil, call)
    wanted = %{archived: after_it.archived, live: after_it.live}
    if seen != wanted, do: IO.puts("#{inspect(call)} left #{inspect(seen)}")
    seen == wanted
  end

  # --- commands ------------------------------------------------------------------

  # A caller at work delegates to a new child, whose turn ends at once.
  def delegate(n, ending) do
    HalC2.Prop.put_system_env("FAKE_CODEX_ARCHIVED_FILE", flag(n))
    :ok = HalC2.Streams.subscribe(child(n), self(), nil)
    :ok = HalC2.Streams.subscribe(caller(n), self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => child(n),
        "projectId" => "project-1",
        "title" => "Child #{n}",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => Path.join(Process.get(:home), "work")
      })

    at = Entities.now()

    commit(caller(n), [
      set("thread", caller(n), %{
        "title" => "Caller #{n}",
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "createdAt" => at,
        "updatedAt" => at
      }),
      set("run", "run-#{n}", %{"ordinal" => 1, "status" => "running", "requestedAt" => at}),
      set("subagent", "task-#{n}", %{
        "origin" => "app_owned",
        "status" => "running",
        "childThreadId" => child(n),
        "completionWake" => "always",
        "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
        "runId" => "run-#{n}",
        "startedAt" => at
      }),
      set("node", "task-#{n}", %{"kind" => "subagent", "status" => "running"}),
      set("turn-item", "turn-item:subagent:task-#{n}", %{
        "nodeId" => "task-#{n}",
        "ordinal" => 1,
        "type" => "subagent",
        "status" => "running"
      })
    ])

    # The caller's turn is this process's, so no check takes it for abandoned.
    Orchestration.TurnWatch.claim(caller(n), "run-#{n}")
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => caller(n)}
    commit(child(n), [{"thread", child(n), %{"s" => %{"lineage" => lineage}}}])
    {:ok, _} = message(n, message_id(), caller(n), text(ending))
    ended(n, ending)
  end

  # The caller's queue moves on: it has read what it was told.
  def read(n) do
    commit(
      caller(n),
      for(
        %{"status" => "queued"} = run <- StreamState.list(current(caller(n)), "run"),
        do: set("run", run["id"], %{"status" => "completed", "completedAt" => Entities.now()})
      )
    )

    observed(n)
  end

  def unload(n) do
    for id <- [child(n), caller(n)], do: :ok = HalC2.Streams.flush_shell(id)
    IdleSessions.check()
    observed(n)
  end

  def follow_up(n, ending) do
    id = message_id()
    send = fn -> message(n, id, caller(n), text(ending)) end
    {{:ok, _}, task} = Delegation.follow_up(caller(n), child(n), id, text(ending), send)
    true = is_binary(task)
    ended(n, ending)
  end

  # A follow-up between the archiving and the end of the process that asked for it.
  def raced(n) do
    true = Delegation.laid_aside?(child(n))
    :ok = HalC2.Codex.ThreadRuntime.archive(child(n))
    true = File.exists?(flag(n))
    follow_up(n, :completed)
  end

  def user(n, :write) do
    {:ok, _} = message(n, message_id(), nil, text(:completed))
    ended(n, :completed)
  end

  def user(n, act) do
    {type, fields} =
      case act do
        :open -> {"thread.visit", %{"visitedAt" => Entities.now()}}
        :pin -> {"thread.pin", %{}}
        :unpin -> {"thread.unpin", %{}}
      end

    {:ok, _} =
      Orchestration.dispatch(Map.merge(fields, %{"type" => type, "threadId" => child(n)}))

    observed(n)
  end

  defp message(n, id, sender, text) do
    command = %{
      "type" => "message.dispatch",
      "threadId" => child(n),
      "messageId" => id,
      "text" => text,
      "attachments" => [],
      "modelSelection" => @selection,
      "dispatchMode" => %{"type" => "start_immediately"}
    }

    Orchestration.dispatch(
      if(sender, do: Map.put(command, "senderThreadId", sender), else: command)
    )
  end

  defp message_id do
    sent = Process.get(:sent) + 1
    Process.put(:sent, sent)
    "message-#{sent}"
  end

  defp text(:completed), do: "say done"
  defp text(:failed), do: "fail"

  # --- observing -----------------------------------------------------------------

  # The turn is over, the caller told of every task, and a failed one's session stopped.
  defp ended(n, ending) do
    sent = "message-#{Process.get(:sent)}"

    await(fn ->
      Enum.any?(
        StreamState.list(current(child(n)), "run"),
        &(&1["userMessageId"] == sent and &1["completedAt"] != nil)
      ) and
        Enum.all?(
          StreamState.list(current(caller(n)), "subagent"),
          &(&1["status"] != "running" and &1["completionDelivery"]["state"] == "delivered")
        )
    end)

    if ending == :failed do
      for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, child(n)) do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, _, _, _}, @wait_ms
      end
    end

    observed(n)
  end

  defp observed(n),
    do: %{
      archived: File.exists?(flag(n)),
      live: Registry.lookup(HalC2.Codex.Registry, child(n)) != []
    }

  defp flag(n), do: Path.join(Process.get(:home), "archived-#{n}")
  defp child(n), do: "child-#{n}"
  defp caller(n), do: "caller-#{n}"

  defp set(kind, id, fields), do: {kind, id, %{"s" => Map.put(fields, "id", id)}}
  defp commit(id, changes), do: {:ok, _} = HalC2.Streams.commit(id, :thread, changes)

  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    fun.() ||
      receive do
        {:hal_c2_stream, _, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never happened"
      end
  end

  defp current(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
end

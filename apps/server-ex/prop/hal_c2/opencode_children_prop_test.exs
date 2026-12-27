defmodule HalC2.OpencodeChildrenPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine over one OpenCode 2 thread (`HalC2.Acp.ThreadRuntime`) whose turns start
  background subagents: a turn starts a child in the background, or steers a child (a
  later `subagent` call naming its session) that either joins the child's run or fails on
  its own; between turns a child says something, or OpenCode reports its run's end
  (`opencode/session/child_update` with status completed, failed or interrupted), which is
  the only end of a background child OpenCode 2's ACP sends.

  A report can also come from outside the thread's own children (hal-c2#1316): a grandchild's
  (whose parent is a child), or one naming a child's session under a parent that is not the
  thread's session. A turn can also run in another runtime mode, which relaunches the
  agent: the new process loads the session the children run in, or fails to and starts a
  new session. A child can also read outside the project, which OpenCode asks about only
  when its own `external_directory` rule says ask (upstream pingdotgg/t3code#35401).

  A turn can also wait to send its model request again (`opencode/retry`), and then go on,
  fail, be stopped by the user or run out of its retry budget. Between turns OpenCode can
  ask a question, woken by its own background work, which the user answers or dismisses,
  and the user can stop the work left running.

  The promise: once a child's run ends, no call attached to it (the start and every steer
  that joined that run) is still running, each ends as the run did, and a steer that
  failed on its own keeps "failed". What a child says belongs to the newest call still
  running on it, so a call whose own report was lost before a later call resumed the
  child (upstream pingdotgg/t3code#36386) ends with its own answer, and the later call
  with the child's new one; a call the child said nothing to ends with the newest answer.
  A report of a child that is not running ends nothing, nor does a report from outside
  the thread's children, and a steer of an ended child starts a run of its own that the
  next report ends. A relaunch that loads the children's session ends no child: each keeps
  running until its own report ends it. One that starts a new session instead ends every
  running child as interrupted, since no report would.
  A child's read outside the project reaches the user only when the thread is not in Full
  access: a Full access process starts with OpenCode's own rule allowing it.
  A turn's retries are one entry, which says how the retrying ended; a turn that did not
  complete ends its running children, and nothing OpenCode says of the retry
  afterwards shows. A question asked between turns stays open until it is answered, and is
  cancelled by whatever comes first of its dismissal, the user's stop and a later turn's end.

  Turns run on `test/support/fake_acp_scripted.py`, which sends the `subagent` tool as
  `opencode acp` 2.2 does; the child's updates and reports go to the runtime as its
  connection delivers them, as the feature steps in `opencode_steps.exs` do. After each
  command the test waits for the turn's run to end, or for the runtime to have handled
  the report, then reads the thread's subagents.

  OpenCode 1, whose subagents run in the foreground and ask over HTTP instead, has a
  machine of its own below (`HalC2.OpencodeChildrenPropTest.Asks`).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @tid "opencode-children-thread"
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @fake_acp Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @ended ~w(completed failed interrupted cancelled)
  @children 3
  @wait_ms 10_000

  property "an OpenCode 2 child's end ends every call attached to its run",
    numtests: HalC2.Prop.numtests(20),
    max_size: 15 do
    holds(__MODULE__, "2.2.0")
  end

  property "an OpenCode 1 child's ask is granted in Full access and else refused, and its turn ends",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    holds(__MODULE__.Asks, "1.19.0")
  end

  property "what an OpenCode 1 says unasked after a background subagent is shown once, in a run that ends",
    numtests: HalC2.Prop.numtests(20),
    max_size: 10 do
    holds(__MODULE__.FollowUps, "1.19.0")
  end

  # That every run of `model`'s commands, on a new thread of an OpenCode `version`, holds.
  defp holds(model, version) do
    forall cmds <- commands(model) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("opencode-children")
            HalC2.Prop.put_env(:opencode_asks_pause_ms, 5)
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            bin = install_fake(home, version)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              HalC2.Orchestration.Wake,
              Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
                id: :codex_registry
              ),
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

            HalC2.Acp.forget("opencode")

            {:ok, _} =
              HalC2.Settings.put(
                %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
                elem(HalC2.Settings.get(), 1)
              )

            create(work)
            :ok = HalC2.Streams.subscribe(@tid, self(), nil)
            {history, state, result} = run_commands(model, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("opencode")
            Process.delete(:fake_dir)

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

  # children: each child's run, "running" or how it ended; calls: [{call, child, status}]
  # in the order the turns made them; next: numbers the next call; turns: turns run;
  # mode: the thread's runtime mode, which a relaunch flips; said: what each call's child
  # last said to it; results: each ended call's result; notes: numbers what children say;
  # rows: each retrying turn's entry as {status, title}; questions: each question's
  # status, in the order asked; live: whether the agent's process is known to run.
  def initial_state,
    do: %{
      children: %{},
      calls: [],
      next: 1,
      turns: [],
      rows: [],
      questions: [],
      live: false,
      mode: "full-access",
      said: %{},
      results: %{},
      notes: 0
    }

  def command(%{children: children, calls: calls, next: next, mode: mode, notes: notes} = state) do
    started = Map.keys(children)
    spawn = {3, {:call, __MODULE__, :spawn, ["c#{next}", map_size(children) + 1]}}
    other = if mode == "full-access", do: "approval-required", else: "full-access"

    idle =
      cond do
        open?(state) ->
          [{4, {:call, __MODULE__, :answer_question, [oneof([:picked, :dismissed])]}}]

        state.live ->
          [{2, {:call, __MODULE__, :ask, []}}]

        true ->
          []
      end

    always =
      [
        spawn,
        {2,
         {:call, __MODULE__, :retry,
          [integer(1, 3), oneof([429, 503]), oneof([:goes_on, :fails, :stopped, :deadline])]}}
      ] ++ idle ++ if(work?(state), do: [{1, {:call, __MODULE__, :stop_idle, []}}], else: [])

    if started == [] do
      frequency(always)
    else
      # Mostly the child the last call named, so a child's own runs, steers, notes and
      # reports interleave often enough to matter.
      {_, last, _} = List.last(calls)
      child = frequency([{2, last}, {1, oneof(started)}])

      told = [
        {3, {:call, __MODULE__, :report, [child, oneof(~w(completed failed interrupted))]}},
        {1,
         {:call, __MODULE__, :stray,
          [child, oneof(~w(completed failed interrupted)), oneof([:grandchild, :elsewhere])]}},
        {3, {:call, __MODULE__, :says, [child, "Note #{notes + 1}."]}}
      ]

      frequency(
        always ++
          if(state.live, do: told, else: []) ++
          [
            {3, {:call, __MODULE__, :steer, ["c#{next}", child, oneof([:joins, :fails])]}},
            {1, {:call, __MODULE__, :outside, [child]}},
            {1, {:call, __MODULE__, :relaunch, [other, oneof([:loads, :lost])]}}
          ]
      )
    end
  end

  defp open?(state), do: List.last(state.questions) == "pending"
  defp work?(state), do: state.live and (open?(state) or "running" in Map.values(state.children))

  def precondition(%{children: children, next: next}, {:call, _, :spawn, [call, child]}),
    do: call == "c#{next}" and child == map_size(children) + 1 and child <= @children

  def precondition(%{children: children, next: next}, {:call, _, :steer, [call, child, _]}),
    do: call == "c#{next}" and Map.has_key?(children, child)

  def precondition(%{mode: mode}, {:call, _, :relaunch, [new_mode, _]}),
    do: new_mode != mode and new_mode in ~w(full-access approval-required)

  def precondition(_state, {:call, _, :retry, _}), do: true
  def precondition(state, {:call, _, :ask, []}), do: state.live and not open?(state)
  def precondition(state, {:call, _, :answer_question, _}), do: open?(state)
  def precondition(state, {:call, _, :stop_idle, []}), do: work?(state)

  def precondition(%{children: children}, {:call, _, :outside, [child]}),
    do: Map.has_key?(children, child)

  # What OpenCode's process says of a child.
  def precondition(%{children: children, live: live}, {:call, _, _, [child | _]}),
    do: live and Map.has_key?(children, child)

  def next_state(state, _result, {:call, _, :spawn, [call, child]}),
    do: run(state, call, child, "running")

  # A steer that joins an ended child's session starts a run of its own.
  def next_state(state, _result, {:call, _, :steer, [call, child, :joins]}),
    do: run(state, call, child, "running")

  def next_state(state, _result, {:call, _, :steer, [call, child, :fails]}) do
    %{state | calls: state.calls ++ [{call, child, "failed"}], next: state.next + 1}
    |> turned("completed")
  end

  def next_state(state, _result, {:call, _, :report, [child, status]}) do
    if state.children[child] == "running" do
      running = for {call, ^child, "running"} <- state.calls, do: call
      newest = running |> Enum.reverse() |> Enum.find_value(&state.said[&1])
      results = Map.new(running, &{&1, state.said[&1] || newest})

      calls =
        for {call, c, s} <- state.calls,
            do: {call, c, if(c == child and s == "running", do: status, else: s)}

      %{
        state
        | children: Map.put(state.children, child, status),
          calls: calls,
          results: Map.merge(state.results, results)
      }
    else
      state
    end
  end

  # The newest call on the child still running hears it, else the newest of them all.
  def next_state(state, _result, {:call, _, :says, [child, text]}) do
    calls = for {call, ^child, status} <- Enum.reverse(state.calls), do: {call, status}

    {call, _} =
      Enum.find(calls, fn {_, status} -> status == "running" end) || List.first(calls)

    %{state | said: Map.put(state.said, call, text), notes: state.notes + 1}
  end

  def next_state(state, _result, {:call, _, :outside, _}), do: turned(state, "completed")
  def next_state(state, _result, {:call, _, :stray, _}), do: state

  # A relaunch runs a turn. One that loads the session ends no child: each keeps whatever
  # it had. One that lost it ends each running child, and its calls, as interrupted.
  def next_state(state, _result, {:call, _, :relaunch, [mode, :loads]}),
    do: turned(%{state | mode: mode}, "completed")

  def next_state(state, _result, {:call, _, :relaunch, [mode, :lost]}),
    do: %{state | mode: mode} |> ended("interrupted") |> turned("completed")

  def next_state(state, _result, {:call, _, :retry, [_attempts, status, how]}) do
    limit = if status == 429, do: "Usage limit reached", else: "Provider error"

    {run, title} =
      case how do
        :goes_on -> {"completed", "Provider recovered"}
        :stopped -> {"interrupted", "Provider retry stopped"}
        _ -> {"failed", limit}
      end

    # A turn out of its retry budget is stopped as the user's Stop does, its children too.
    children = if how == :deadline, do: "interrupted", else: run
    turned(%{state | rows: state.rows ++ [{run, title}]}, run, children)
  end

  def next_state(state, _result, {:call, _, :ask, []}),
    do: %{state | questions: state.questions ++ ["pending"]}

  def next_state(state, _result, {:call, _, :answer_question, [how]}),
    do: settle_question(state, if(how == :picked, do: "resolved", else: "cancelled"))

  def next_state(state, _result, {:call, _, :stop_idle, []}),
    do: %{(state |> settle_question("cancelled") |> ended("interrupted")) | live: false}

  # A turn ended as `run`: it closes a question left open before it, and one that did not
  # complete ends the running children, and with them the agent's process.
  defp turned(state, run, children \\ nil) do
    state = settle_question(%{state | turns: state.turns ++ [run], live: true}, "cancelled")
    if run == "completed", do: state, else: %{ended(state, children || run) | live: false}
  end

  defp settle_question(state, status),
    do: %{
      state
      | questions: Enum.map(state.questions, &if(&1 == "pending", do: status, else: &1))
    }

  # Every running child, and its calls, ended as `status`.
  defp ended(state, status) do
    ended = &if(&1 == "running", do: status, else: &1)

    %{
      state
      | children: Map.new(state.children, fn {c, s} -> {c, ended.(s)} end),
        calls: for({call, c, s} <- state.calls, do: {call, c, ended.(s)})
    }
  end

  defp run(state, call, child, status) do
    %{
      state
      | children: Map.put(state.children, child, status),
        calls: state.calls ++ [{call, child, status}],
        next: state.next + 1
    }
    |> turned("completed")
  end

  def postcondition(state, {:call, _, :outside, _} = call, {asked, seen}),
    do: asked == (state.mode != "full-access") and postcondition(state, call, seen)

  # Each call a report ended shows the result the model gave it.
  def postcondition(state, call, seen) do
    model = next_state(state, nil, call)

    match?(%{results: %{}}, seen) and
      Map.delete(seen, :results) == %{
        turns: model.turns,
        rows: model.rows,
        questions: model.questions,
        calls: statuses(model.calls)
      } and Map.take(seen.results, Map.keys(model.results)) == model.results
  end

  defp statuses(calls), do: for({call, _, status} <- calls, do: {call, status})

  # --- commands ---------------------------------------------------------------------

  defp create(work) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # A turn whose `subagent` call `call` starts child `child` in the background.
  def spawn(call, child) do
    turn(subagent(call, input("Explore", child, false), "completed", working(child), child))
  end

  # A turn whose `subagent` call `call` names child `child`'s session: OpenCode either sends
  # it to the child's run (:joins) or fails to prompt the child (:fails).
  def steer(call, child, :joins),
    do: turn(subagent(call, input("Again", child, true), "completed", working(child), child))

  def steer(call, child, :fails) do
    text = "Failed to prompt subagent: #{session(child)}"
    turn(subagent(call, input("Again", child, true), "failed", text, child))
  end

  # OpenCode's report that child `child`'s run ended as `status`.
  def report(child, status) do
    opencode_child(child, %{"type" => "status", "status" => status, "title" => "Explore"})
  end

  # A report from outside the thread's children: the end of a grandchild that child `child`
  # started, or one naming `child`'s session under another parent.
  def stray(child, status, :grandchild) do
    opencode_child(child, %{
      "type" => "status",
      "status" => status,
      "childSessionId" => "#{session(child)}_grand",
      "parentSessionId" => session(child),
      "depth" => 2
    })
  end

  def stray(child, status, :elsewhere) do
    opencode_child(child, %{
      "type" => "status",
      "status" => status,
      "parentSessionId" => "ses_elsewhere"
    })
  end

  # A turn in another runtime mode, which relaunches the agent on a new process. That
  # process loads the thread's session (:loads), or cannot and starts a new one (:lost).
  def relaunch(mode, how) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    lost = %{"resumeError" => %{"code" => -32603, "message" => "Session not found"}}
    turn([], if(how == :lost, do: lost, else: %{}))
  end

  # A turn in which child `child` reads outside the project, as OpenCode 2 forwards it on
  # the thread's session; the fake asks only if the config its process started with leaves
  # OpenCode's `external_directory` rule at ask. The user accepts. Returns whether the user
  # was asked, and the thread once the turn ended.
  def outside(child) do
    path = "/srv/outside/#{child}.txt"

    read = %{
      "toolCallId" => "read-#{System.unique_integer([:positive])}",
      "name" => "read",
      "title" => "Explore: read #{path}",
      "kind" => "read",
      "locations" => [%{"path" => path}],
      "rawInput" => %{"filePath" => path},
      "_meta" => %{
        "opencode/child-session" => %{"id" => session(child), "depth" => 1, "title" => "Explore"}
      }
    }

    start_turn([%{"permission" => read, "rule" => "external_directory"}], %{})
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    asked = answer(deadline)
    {asked, settled(deadline)}
  end

  # A turn whose model request OpenCode sends again up to `attempts` times, after `status`.
  # The turn then goes on, fails as the request did, is stopped by the user while it waits,
  # or runs out of its retry budget (its deadline fired in place of its timer). The retry
  # OpenCode announces after a stop shows nothing.
  def retry(attempts, status, how) do
    error = %{
      "type" => if(status == 429, do: "provider.rate-limit", else: "provider.unavailable"),
      "status" => status,
      "message" => "The provider answered #{status}"
    }

    waits = for attempt <- 1..attempts, do: %{"update" => retry_update(attempt, error)}

    failed = %{
      "code" => -32_603,
      "message" => error["message"],
      "data" => %{"errorName" => error["type"], "status" => status}
    }

    case how do
      :goes_on ->
        turn(waits)

      :fails ->
        turn(waits ++ [%{"error" => failed}])

      _ ->
        start_turn(waits ++ [%{"waitCancel" => true}], %{})
        deadline = System.monotonic_time(:millisecond) + @wait_ms
        :ok = await_retry(attempts, deadline)
        [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
        %{conn: conn, session_id: session, turn: turn} = :sys.get_state(pid)

        if how == :deadline do
          Process.cancel_timer(turn.retry_window.timer)
          send(pid, {:retry_deadline, turn.retry_window.token})
        else
          :ok = GenServer.call(pid, :interrupt)
        end

        late = %{"sessionId" => session, "update" => retry_update(attempts + 1, error)}
        send(pid, {:json_rpc, conn, {:notification, "session/update", late}})
        settled(deadline)
        send(pid, {:json_rpc, conn, {:notification, "session/update", late}})
        settled(deadline)
    end
  end

  defp retry_update(attempt, error) do
    %{
      "sessionUpdate" => "session_info_update",
      "_meta" => %{
        "opencode/retry" => %{
          "attempt" => attempt,
          "nextRetryAt" => "2030-01-01T00:00:00.000Z",
          "error" => error
        }
      }
    }
  end

  # OpenCode asks the user something between turns, in one its background work woke it for.
  def ask do
    {pid, conn} = runtime()
    id = System.unique_integer([:positive, :monotonic])

    params = %{
      "mode" => "form",
      "message" => "Which one?",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{
          "q0" => %{
            "type" => "string",
            "title" => "Which one?",
            "oneOf" => [%{"const" => "a", "title" => "A"}, %{"const" => "b", "title" => "B"}]
          }
        }
      }
    }

    send(pid, {:json_rpc, conn, {:request, id, "elicitation/create", params}})
    settled(System.monotonic_time(:millisecond) + @wait_ms)
  end

  # The user answers the open question, or dismisses it.
  def answer_question(how) do
    [%{"id" => id}] =
      for %{"status" => "pending"} = r <- StreamState.list(current(), "runtime-request"), do: r

    {:ok, _} =
      Orchestration.dispatch(
        Map.merge(
          %{
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => @tid,
            "requestId" => id
          },
          if(how == :picked,
            do: %{"type" => "runtime-request.respond", "answers" => %{"q0" => ["A"]}},
            else: %{"type" => "thread.user-input.dismiss"}
          )
        )
      )

    settled(System.monotonic_time(:millisecond) + @wait_ms)
  end

  # The user stops the work left running between turns.
  def stop_idle do
    {pid, _conn} = runtime()
    :ok = GenServer.call(pid, :interrupt)
    settled(System.monotonic_time(:millisecond) + @wait_ms)
  end

  # Something child `child` says, outside any turn of the thread: `text`, a message of its own.
  def says(child, text) do
    update = %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "child-#{child}-#{System.unique_integer([:positive])}",
      "content" => %{"type" => "text", "text" => text}
    }

    opencode_child(child, %{"type" => "update", "update" => update})
  end

  defp turn(steps, extra \\ %{}) do
    start_turn(steps, extra)
    settled(System.monotonic_time(:millisecond) + @wait_ms)
  end

  @doc false
  def start_turn(steps, extra) do
    config =
      Map.merge(
        %{
          "version" => "2.2.0",
          "turns" => [%{"match" => "", "steps" => steps ++ [%{"text" => "Started."}]}]
        },
        extra
      )

    File.write!(Path.join(Process.get(:fake_dir), "config.json"), JSON.encode!(config))

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => "go",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # Delivers OpenCode's `opencode/session/child_update` for `child` (a direct child of the
  # thread's session, unless `params` says otherwise) as the runtime's connection does, and
  # reads the thread once the runtime has handled it.
  defp opencode_child(child, params) do
    {pid, conn} = runtime()
    %{session_id: root} = :sys.get_state(pid)

    params =
      Map.merge(
        %{
          "rootSessionId" => root,
          "childSessionId" => session(child),
          "parentSessionId" => root,
          "depth" => 1
        },
        params
      )

    send(pid, {:json_rpc, conn, {:notification, "opencode/session/child_update", params}})
    _ = :sys.get_state(pid)
    flush()
    projection(current())
  end

  # The `subagent` tool as `opencode acp` 2.2 sends it (packages/cli/src/acp/tool.ts): opened
  # with no input, the input streamed after, and the child's session in `rawOutput.metadata`.
  defp subagent(call, input, status, text, child) do
    tool = %{"toolCallId" => call, "title" => "subagent", "kind" => "think"}

    [
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call",
            "status" => "pending",
            "rawInput" => %{}
          })
      },
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call_update",
            "status" => "in_progress",
            "rawInput" => input
          })
      },
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call_update",
            "status" => status,
            "rawInput" => input,
            "content" => [
              %{"type" => "content", "content" => %{"type" => "text", "text" => text}}
            ],
            "rawOutput" => %{
              "metadata" => %{"sessionID" => session(child), "status" => "running"}
            }
          })
      }
    ]
  end

  defp input(description, child, again?) do
    input = %{
      "agent" => "general",
      "description" => description,
      "prompt" => "#{description} #{child}",
      "background" => true
    }

    if again?, do: Map.put(input, "sessionID", session(child)), else: input
  end

  defp working(child),
    do:
      "The subagent is working in the background (sessionID: #{session(child)}). " <>
        "You will be notified automatically when it finishes."

  defp session(child), do: "ses_child#{child}"

  # --- the real side ----------------------------------------------------------------

  defp install_fake(home, version) do
    dir = Path.join(home, "fake-opencode")
    File.mkdir_p!(dir)
    Process.put(:fake_dir, dir)
    File.write!(Path.join(dir, "config.json"), JSON.encode!(%{"version" => version}))
    bin = Path.join([dir, "bin", "opencode"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)}
    exec python3 -u #{sh(@fake_acp)} "$@"
    """)

    File.chmod!(bin, 0o755)
    bin
  end

  defp native_id(sub), do: get_in(sub, ["nativeTaskRef", "nativeId"])

  defp permission?(request),
    do: request["status"] == "pending" and request["kind"] != "user_input"

  defp question_number(%{"id" => id}),
    do: id |> String.split(":") |> List.last() |> String.to_integer()

  defp call_number("c" <> n), do: String.to_integer(n)
  defp call_number(other), do: {:other, other}

  @doc false
  def current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  # Answers the thread's pending request once one comes; false if every run ends first.
  @doc false
  def answer(deadline, decision \\ "accept") do
    flush()
    state = current()

    case Enum.find(StreamState.list(state, "runtime-request"), &permission?/1) do
      %{"id" => id} ->
        {:ok, _} =
          Orchestration.dispatch(%{
            "type" => "runtime-request.respond",
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => @tid,
            "requestId" => id,
            "decision" => decision
          })

        true

      nil ->
        if Enum.all?(StreamState.list(state, "run"), &(&1["status"] in @ended)) do
          false
        else
          receive do
            {:hal_c2_stream, @tid, _} -> answer(deadline, decision)
          after
            max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
          end
        end
    end
  end

  # Waits until every run of the thread ended.
  @doc false
  def settled(deadline) do
    flush()
    state = current()
    projection = projection(state)

    if Enum.all?(StreamState.list(state, "run"), &(&1["status"] in @ended)) do
      # The runtime ends what the turn left running right after the run itself.
      _ = runtime()
      flush()
      projection(current())
    else
      receive do
        {:hal_c2_stream, @tid, _} -> settled(deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, projection}
      end
    end
  end

  # The thread's runtime and its connection, once it handled what it was sent before.
  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    {pid, :sys.get_state(pid).conn}
  end

  # Waits until the running turn shows its retry's attempt number `attempt`.
  defp await_retry(attempt, deadline) do
    flush()
    items = StreamState.list(current(), "turn-item")

    if Enum.any?(items, &(&1["status"] == "running" and &1["retry"]["attempt"] == attempt)) do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_retry(attempt, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  @doc false
  def flush do
    receive do
      {:hal_c2_stream, @tid, _} -> flush()
    after
      0 -> :ok
    end
  end

  # The runs' statuses, their retry entries, the questions' statuses and each subagent
  # call's, in the order they were made, and each call's result.
  defp projection(state) do
    subagents =
      state
      |> StreamState.list("subagent")
      |> Enum.sort_by(&call_number(get_in(&1, ["nativeTaskRef", "nativeId"])))

    %{
      turns:
        for(
          run <- state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"]),
          do: run["status"]
        ),
      rows:
        for(
          %{"retry" => %{}} = item <-
            state |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"]),
          do: {item["status"], item["title"]}
        ),
      questions:
        for(
          request <-
            state
            |> StreamState.list("runtime-request")
            |> Enum.filter(&(&1["kind"] == "user_input"))
            |> Enum.sort_by(&question_number/1),
          do: request["status"]
        ),
      calls: for(sub <- subagents, do: {native_id(sub), sub["status"]}),
      results: Map.new(subagents, &{native_id(&1), &1["result"]})
    }
  end
end

defmodule HalC2.OpencodeChildrenPropTest.Asks do
  @moduledoc """
  A state machine over one OpenCode 1 thread whose subagents ask for permission. OpenCode 1
  leaves such an ask out of ACP, and the subagent waits for its answer without end
  (hal-c2#3139). A subagent asks for one thing or several at once, while the event stream
  is up or just after it broke, of a server that answers or fails a request first. The main
  agent asks too, and the user answers it. The user stops a turn, and changes the runtime
  mode to any other, which relaunches the agent into the thread's session or a new one.

  The promise: every turn ends by itself, or by the user's stop. In Full access each ask of
  a subagent is granted for that one time, and the user is told nothing of it. In any other
  mode, whatever the modes before it, none is granted: each is rejected, the first of a turn
  with a message, and the user is told of each one refused with one. None of the main
  agent's asks is answered but by the user, or by Full access. Work outside the project is
  not asked about in Full access. A failing server is told of at most once a turn, and only
  when it failed. A replaced agent leaves no watcher behind, and the one that runs has one.
  """

  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.OpencodeChildrenPropTest, as: Thread

  @tid "opencode-children-thread"
  @wait_ms 10_000
  @modes ~w(approval-required auto-accept-edits auto full-access)

  # mode: the thread's runtime mode; turns: how each turn ended, in order.
  def initial_state, do: %{mode: "full-access", turns: []}

  def command(%{mode: mode}) do
    # Half of the changes from another mode are to Full access.
    others = if mode == "full-access", do: @modes -- [mode], else: @modes -- [mode, "full-access"]

    other =
      if mode == "full-access", do: oneof(others), else: oneof(["full-access", oneof(others)])

    ask = [rule(), integer(1, 3), oneof([:heard, :missed])]

    frequency([
      {4, {:call, __MODULE__, :child_asks, ask}},
      {2, {:call, __MODULE__, :server_fails, [rule(), oneof(~w(session event list reply))]}},
      {2, {:call, __MODULE__, :both_ask, [oneof(~w(accept decline)), oneof([:heard, :missed])]}},
      {1, {:call, __MODULE__, :stop, [rule()]}},
      {2, {:call, __MODULE__, :relaunch, [other, oneof([:loads, :lost])]}}
    ])
  end

  defp rule, do: oneof(~w(external_directory read doom_loop bash))

  def precondition(%{mode: mode}, {:call, _, :relaunch, [new, _]}), do: new != mode
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :stop, _}), do: turned(state, "interrupted")

  def next_state(state, _result, {:call, _, :relaunch, [mode, _]}),
    do: turned(%{state | mode: mode}, "completed")

  def next_state(state, _result, _call), do: turned(state, "completed")

  defp turned(state, status), do: %{state | turns: state.turns ++ [status]}

  def postcondition(state, {:call, _, command, args} = call, %{replies: replies} = seen) do
    state = next_state(state, nil, call)
    {rule, asks} = asked(command, args)
    asks = if rule == "external_directory" and state.mode == "full-access", do: 0, else: asks
    told = for %{"message" => message} when is_binary(message) <- replies, do: message

    seen.turns == state.turns and
      length(replies) == asks and
      Enum.all?(replies, &match?(%{"session" => "ses_child", "permission" => ^rule}, &1)) and
      answered?(state.mode, replies) and
      watched?(command, seen.watchers) and
      length(seen.refused) == length(told) and
      Enum.all?(seen.refused, &(&1 =~ ~s("#{rule}"))) and
      length(seen.failed) <= if(command == :server_fails, do: 1, else: 0) and
      own?(state.mode, command, args, seen)
  end

  def postcondition(_state, _call, _timeout), do: false

  # Whether a turn's answers to its subagent are those of `mode`.
  defp answered?("full-access", replies),
    do: Enum.all?(replies, &match?(%{"reply" => "once", "message" => nil}, &1))

  defp answered?(_mode, [%{"message" => "HAL-C2 refused" <> _} | _] = replies),
    do: Enum.all?(replies, &(&1["reply"] == "reject"))

  defp answered?(_mode, _replies), do: false

  # One watcher at a time: a stop may end the agent, and its watcher with it.
  defp watched?(:stop, {now, left}), do: now <= 1 and left == 0
  defp watched?(_command, watchers), do: watchers == {1, 0}

  # What the subagent asked for in the command's turn, and how often.
  defp asked(:child_asks, [rule, count, _]), do: {rule, count}
  defp asked(:server_fails, [rule, _]), do: {rule, 1}
  defp asked(:stop, [rule]), do: {rule, 1}
  defp asked(_command, _args), do: {"read", 1}

  # The main agent's ask: whether the user got it, and what OpenCode was answered.
  defp own?("full-access", :both_ask, _, seen), do: {seen.asked, seen.own} == {false, ["once"]}

  defp own?(_mode, :both_ask, [decision, _], seen),
    do: {seen.asked, seen.own} == {true, [if(decision == "accept", do: "once", else: "reject")]}

  defp own?(_mode, _command, _args, seen), do: {seen.asked, seen.own} == {false, []}

  # --- commands ---------------------------------------------------------------------

  # A turn whose subagent asks for `rule`, `count` times at once.
  def child_asks(rule, count, how), do: turn(child(rule, count, how))

  # A turn whose subagent asks as the event stream breaks, of a server that then fails the
  # next request to `endpoint`.
  def server_fails(rule, endpoint),
    do: turn(child(rule, 1, :missed), %{"asksFail" => %{endpoint => [503]}})

  # A turn in which the main agent asks, the user answers `decision` if they are asked, and
  # a subagent asks after it.
  def both_ask(decision, how) do
    push = %{
      "toolCallId" => "bash-#{System.unique_integer([:positive])}",
      "name" => "bash",
      "title" => "git push",
      "kind" => "execute"
    }

    own = %{"permission" => push, "rule" => "bash", "missed" => how == :missed}
    turn([own | child("read", 1, :heard)], %{}, decision)
  end

  # A turn that goes on after its subagent's ask until the user stops it.
  def stop(rule) do
    turn(child(rule, 1, :heard) ++ [%{"waitCancel" => true}], %{}, "accept", fn ->
      [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
      :ok = GenServer.call(pid, :interrupt)
    end)
  end

  # A turn in another runtime mode, on a new process that loads the thread's session or
  # cannot and starts a new one, with a subagent that asks.
  def relaunch(mode, how) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    lost = %{"resumeError" => %{"code" => -32_603, "message" => "Session not found"}}
    turn(child("read", 1, :heard), if(how == :lost, do: lost, else: %{}))
  end

  # The `task` tool of OpenCode 1, and what its subagent asks for before the tool ends.
  defp child(rule, count, how) do
    id = "task-#{System.unique_integer([:positive])}"

    [
      %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => id,
          "title" => "task",
          "kind" => "other",
          "status" => "in_progress",
          "rawInput" => %{"description" => "Explore", "prompt" => "Explore the codebase"}
        }
      },
      %{
        "permission" => %{"toolCallId" => "#{id}-call", "name" => rule, "title" => rule},
        "rule" => rule,
        "child" => true,
        "asks" => count,
        "missed" => how == :missed
      },
      %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => id,
          "status" => "completed"
        }
      }
    ]
  end

  # Runs a turn of `steps`, with `stop` called once they are all taken if it is to be
  # stopped, and reads what came of it; `{:timeout, _, _}` if the turn did not end.
  defp turn(steps, extra \\ %{}, decision \\ "accept", stop \\ nil) do
    lines = length(log())
    shown = MapSet.new(notices(), & &1["id"])
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    before = Map.new(watchers(), &{Process.monitor(&1), &1})

    {:ok, _} = Thread.start_turn(steps, Map.put(extra, "version", "1.19.0"))

    asked =
      if stop do
        # The subagent's call ends right before the turn waits for the stop.
        done = List.last(for %{"update" => %{"toolCallId" => id}} <- steps, do: id)
        await(deadline, fn -> ended?(done) end) && stop.()
        false
      else
        Thread.answer(deadline, decision)
      end

    with false <- asked == :timeout,
         %{turns: turns} <- Thread.settled(deadline) do
      since = Enum.drop(log(), lines)
      replies = for %{"reply" => reply} <- since, do: reply
      told = Enum.count(replies, & &1["message"])

      # The watcher tells of a refusal after OpenCode took it, so maybe after the turn.
      await(deadline, fn -> length(refused(shown)) >= told end)

      %{
        turns: turns,
        asked: asked,
        replies: replies,
        own: for(%{"recv" => %{"result" => %{"outcome" => o}}} <- since, do: o["optionId"]),
        refused: refused(shown),
        watchers: {length(watchers()), left(before, deadline)},
        failed: for(m <- messages(shown), m =~ "keeps trying", do: m)
      }
    else
      _ -> {:timeout, doing(), Enum.drop(log(), lines)}
    end
  end

  # Where the thread's runtime is, for a turn that did not end.
  defp doing do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         do: Process.info(pid, :current_stacktrace)
  end

  # The processes of the thread's runtime that watch its agent's connection.
  defp watchers do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         %{conn: conn} when conn != nil <- :sys.get_state(pid),
         {:links, links} <- Process.info(pid, :links) do
      for link <- links,
          is_pid(link),
          {:monitors, monitors} <- [Process.info(link, :monitors)],
          {:process, conn} in monitors,
          do: link
    else
      _ -> []
    end
  end

  # How many of the watchers `before` the turn (by monitor) still run, although their agent
  # was replaced in it.
  defp left(before, deadline) do
    now = watchers()

    Enum.count(before, fn {ref, watcher} ->
      if watcher in now do
        Process.demonitor(ref, [:flush])
        false
      else
        receive do
          {:DOWN, ^ref, _, _, _} -> false
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> true
        end
      end
    end)
  end

  defp ended?(call) do
    Enum.any?(
      StreamState.list(Thread.current(), "subagent"),
      &(get_in(&1, ["nativeTaskRef", "nativeId"]) == call and &1["status"] == "completed")
    )
  end

  defp refused(shown), do: for(m <- messages(shown), m =~ "HAL-C2 refused", do: m)

  # The notices that are not among `shown`.
  defp messages(shown), do: for(n <- notices(), n["id"] not in shown, do: n["message"])

  defp notices do
    for %{"type" => "system_notice"} = item <- StreamState.list(Thread.current(), "turn-item"),
        do: item
  end

  defp log do
    case File.read(Path.join(Process.get(:fake_dir), "log.jsonl")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  # Waits until `done?` holds, looking again whenever the thread changes.
  defp await(deadline, done?) do
    Thread.flush()

    if done?.() do
      true
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(deadline, done?)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> false
      end
    end
  end
end

defmodule HalC2.OpencodeChildrenPropTest.FollowUps do
  @moduledoc """
  A state machine over one OpenCode 1 thread whose subagents work in the background. Such a
  subagent ends once the turn that launched it is over, or before that; it finishes, is
  aborted or fails, while the server's events are followed or not. OpenCode then replies in
  the thread by itself, which comes to an end, is aborted or fails, with ACP up to the whole
  reply behind the server's word of it. The user stops it, or sends a prompt meanwhile.

  The promise: the subagent runs until its session is at rest, and then has the outcome and
  the answer of it. The reply is shown once and whole, in a run of its own that ends as the
  reply did. OpenCode gets the user's prompts and no other, and nothing is left running.
  """

  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.OpencodeChildrenPropTest, as: Thread
  alias HalC2.Test.OpencodeBackground, as: Background

  @tid "opencode-children-thread"
  @wait_ms 10_000

  # turns: how each run ended; prompts: how many the user sent; next: numbers what is said.
  def initial_state, do: %{turns: [], prompts: 0, next: 1}

  def command(%{next: n}) do
    ending = oneof([:completed, :interrupted, :failed])
    pieces = integer(0, 3)

    frequency([
      {4, {:call, __MODULE__, :follows_up, [n, ending, ending, pieces, pieces]}},
      {1, {:call, __MODULE__, :missed, [n, ending]}},
      {1, {:call, __MODULE__, :within, [n, ending]}},
      {1, {:call, __MODULE__, :stopped, [n]}},
      {1, {:call, __MODULE__, :prompted, [n, pieces]}}
    ])
  end

  def precondition(%{next: next}, {:call, _, _, [n | _]}), do: n == next

  def next_state(state, _result, {:call, _, command, args}) do
    turns = state.turns ++ turns(command, args)
    prompts = state.prompts + if(command == :prompted, do: 2, else: 1)
    %{turns: turns, prompts: prompts, next: state.next + 1}
  end

  defp turns(:follows_up, [_, _, ending, _, _]), do: ["completed", Atom.to_string(ending)]
  defp turns(:missed, _args), do: ["completed", "completed"]
  defp turns(:within, _args), do: ["completed"]
  defp turns(:stopped, _args), do: ["completed", "interrupted"]
  defp turns(:prompted, _args), do: ["completed", "completed", "completed"]

  def postcondition(state, {:call, _, command, [n | _] = args} = call, %{} = seen) do
    state = next_state(state, nil, call)

    seen.turns == state.turns and seen.prompts == state.prompts and
      seen.said == said(command, n) and seen.child == child(command, args)
  end

  def postcondition(_state, _call, _timeout), do: false

  # What the command's runs show, in the order it is said.
  defp said(:within, n), do: ["Started #{n}."]
  defp said(:stopped, n), do: ["Started #{n}.", "Reply #{n}: "]
  defp said(:prompted, n), do: ["Started #{n}.", reply(n), "Next #{n}."]
  defp said(_command, n), do: ["Started #{n}.", reply(n)]

  # The subagent's status while its launch is over and it works, how it ended, and its answer.
  # A subagent whose end was missed is known to be at rest, and no more.
  defp child(:missed, _args), do: {"running", "completed", nil}
  defp child(:within, [n, ending]), do: {nil, Atom.to_string(ending), answer(n, ending)}

  defp child(:follows_up, [n, ending | _]),
    do: {"running", Atom.to_string(ending), answer(n, ending)}

  defp child(_command, [n | _]), do: {"running", "completed", answer(n, :completed)}

  defp answer(n, :completed), do: "Answer #{n}."
  defp answer(_n, _ending), do: nil

  defp reply(n), do: "Reply #{n}: the subagent is done."
  defp pieces(n), do: ["Reply #{n}: ", "the subagent ", "is done."]

  # --- commands ---------------------------------------------------------------------

  # The subagent ends as `ending` after its turn, and OpenCode's reply as `replied`. ACP
  # sends `before` pieces of the reply ahead of the server's word that it is over, and as
  # many of the others as `after_it` behind it.
  def follows_up(n, ending, replied, before, after_it) do
    {early, late} = n |> pieces() |> Enum.split(before)

    turn(n, [
      ends(n, ending),
      Background.wakes(answer(n, ending) || "", "result-#{n}"),
      for(piece <- early, do: Background.said(piece, "reply-#{n}")),
      failure("ROOT", replied),
      Background.replied(reply(n), "reply-#{n}"),
      for(piece <- Enum.take(late, after_it), do: Background.said(piece, "reply-#{n}"))
    ])
  end

  # The events break off, the subagent ends, and OpenCode replies once they are followed
  # again.
  def missed(n, ending) do
    turn(n, [
      %{"hangUp" => true},
      ends(n, ending),
      %{"followed" => true},
      Background.wakes("", "result-#{n}"),
      Background.replied(reply(n), "reply-#{n}")
    ])
  end

  # The subagent ends while its turn runs, which reads its answer.
  def within(n, ending) do
    call = "task-#{n}"

    run(n, fn ->
      start(
        n,
        [
          %{"followed" => true},
          Background.status("ROOT", "busy"),
          Background.call(call),
          Background.launched(call),
          Background.status(Background.child(), "busy"),
          ends(n, ending),
          Background.wakes("", "result-#{n}"),
          %{"text" => "Started #{n}."},
          Background.rest("ROOT")
        ]
      )

      nil
    end)
  end

  # The user stops the reply.
  def stopped(n) do
    steps = [
      ends(n, :completed),
      Background.wakes(answer(n, :completed), "result-#{n}"),
      Background.said("Reply #{n}: ", "reply-#{n}"),
      %{"waitCancel" => true},
      failure("ROOT", :interrupted),
      Background.replied("Reply #{n}: ", "reply-#{n}")
    ]

    turn(n, steps, fn ->
      [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
      :ok = GenServer.call(pid, :interrupt)
    end)
  end

  # The user sends a prompt while OpenCode replies.
  def prompted(n, before) do
    {early, late} = n |> pieces() |> Enum.split(before)

    steps = [
      ends(n, :completed),
      Background.wakes(answer(n, :completed), "result-#{n}"),
      for(piece <- early, do: Background.said(piece, "reply-#{n}")),
      %{"waitFile" => "prompted-#{n}"},
      for(piece <- late, do: Background.said(piece, "reply-#{n}")),
      Background.replied(reply(n), "reply-#{n}")
    ]

    turn(n, steps, fn ->
      send_prompt("next", "queue_after_active")
      let("prompted-#{n}")
    end)
  end

  defp ends(n, ending) do
    [
      Background.message(Background.child(), "child-#{n}", "assistant", answer(n, ending) || ""),
      failure(Background.child(), ending),
      Background.rest(Background.child())
    ]
  end

  defp failure(_session, :completed), do: []

  defp failure(session, :interrupted),
    do: Background.failed(session, %{"name" => "MessageAbortedError"})

  defp failure(session, :failed),
    do: Background.failed(session, %{"name" => "APIError", "data" => %{"message" => "Broke."}})

  # A turn that launches a subagent and ends; `steps` come after. `meanwhile` is called while
  # the reply's run runs.
  defp turn(n, steps, meanwhile \\ nil) do
    launch = Background.launch("Started #{n}.", "task-#{n}")

    run(n, fn ->
      start(n, [launch, %{"waitFile" => "ends-#{n}"}, steps])
      runs = length(runs())
      await(fn -> List.last(runs())["status"] == "completed" end)
      working = subagent(n)["status"]
      let("ends-#{n}")
      await(fn -> length(runs()) > runs end)

      if meanwhile do
        await(fn -> List.last(runs())["status"] == "running" end)
        meanwhile.()
      end

      working
    end)
  end

  defp run(n, turn) do
    before = MapSet.new(texts(), &elem(&1, 0))
    working = turn.()
    deadline = System.monotonic_time(:millisecond) + @wait_ms

    with %{turns: turns} <- Thread.settled(deadline),
         true <- await(fn -> subagent(n)["status"] != "running" end) do
      %{
        turns: turns,
        prompts: prompts(),
        said: for({id, text} <- texts(), id not in before, do: text),
        child: {working, subagent(n)["status"], subagent(n)["result"]}
      }
    end
  end

  defp start(n, steps) do
    turns = [
      %{"match" => "next", "steps" => [%{"text" => "Next #{n}."}]},
      %{"steps" => List.flatten(steps)}
    ]

    {:ok, _} = Thread.start_turn([], %{"version" => "1.19.0", "turns" => turns})
  end

  defp send_prompt(text, mode) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => mode}
      })
  end

  # Lets the agent go on from `{"waitFile": name}`.
  defp let(name), do: File.write!(Path.join(Process.get(:fake_dir), name), "")

  # --- the thread ---------------------------------------------------------------------

  defp runs, do: Enum.sort_by(StreamState.list(Thread.current(), "run"), & &1["ordinal"])

  defp subagent(n) do
    Enum.find(
      StreamState.list(Thread.current(), "subagent"),
      %{},
      &(get_in(&1, ["nativeTaskRef", "nativeId"]) == "task-#{n}")
    )
  end

  # What the agent said, with the ids of it, in order.
  defp texts do
    runs = Map.new(runs(), &{&1["id"], &1["ordinal"]})

    for(
      %{"type" => "assistant_message"} = item <- StreamState.list(Thread.current(), "turn-item"),
      do: item
    )
    |> Enum.sort_by(&{runs[&1["runId"]], &1["ordinal"]})
    |> Enum.map(&{&1["id"], &1["text"]})
  end

  # The prompts OpenCode got.
  defp prompts do
    Path.join(Process.get(:fake_dir), "log.jsonl")
    |> File.stream!()
    |> Enum.count(&match?(%{"recv" => %{"method" => "session/prompt"}}, JSON.decode!(&1)))
  end

  # Waits until `done?` holds, looking again whenever the thread changes.
  defp await(done?), do: await(System.monotonic_time(:millisecond) + @wait_ms, done?)

  defp await(deadline, done?) do
    Thread.flush()

    done?.() ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(deadline, done?)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> false
      end
  end
end

defmodule HalC2.AcpModelSwitchPropTest do
  @moduledoc """
  Model changes on an ACP agent whose session may not offer switching models. Once
  such a session is open, a model change, by a message or by setting the thread's
  model, is refused and leaves the thread's model alone, across session resets and
  runtime restarts, and the session being stopped. A session that offers switching takes every change.
  A message's model that is not refused becomes the thread's.

  A model the session will not switch to fails the turn before the agent hears it, and
  leaves the model the session had for the next turn. So does one the agent took and
  then answered with an error: the next turn still runs on the model it picks.

  A reasoning level a turn picks is the one it runs at, and a turn that picks none runs
  at the level its model starts at, whatever level an earlier turn set (Grok keeps it).

  A restart may also lose the agent's sessions. The next turn then runs in a new
  session that is handed every earlier turn, and the new session switches models as
  the agent's sessions do.

  Settling the thread stops its session and keeps the agent's conversation; a session
  that could switch models still takes a change afterwards, on that conversation.

  A turn stopped while its session is still opening never reaches the agent: neither
  its prompt nor a cancel for it is sent. Its message goes along with the next turn that
  does, once, as does that of a turn whose model switch failed (hal-c2#4185).

  A thread moved to another folder (into a worktree, say) runs its next turn in an
  agent started there, which resumes the thread's session. A turn in the folder the
  last one ran in, with nothing in between, keeps the agent and its session.

  An agent that can neither resume nor load a session loses it whenever it is started
  again: on a move, a restart, a reset, a stop or a settle. Its next turn runs in a new
  session handed the thread (hal-c2#3345).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "model-switch-thread"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  @refused "The active ACP session does not expose a model-switch capability."
  @models ["acme/fast", "acme/smart"]
  @broken "acme/broken"
  # The level each model starts at, on an agent that can switch them.
  @levels %{"acme/fast" => "medium", "acme/smart" => "high"}
  # The agent switches to it and answers with an error.
  @taken "acme/taken"

  property "a session that cannot switch models refuses every model change, and a lost one is handed the thread",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall [switchable, reopen] <- [boolean(), boolean()] do
      forall cmds <- commands(__MODULE__, initial_state(switchable, reopen)) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              run_case(switchable, reopen, cmds)
              |> aggregate(command_names(cmds))
            end,
            fn -> %{switchable: switchable, reopen: reopen, cmds: cmds} end
          )
        end
      end
    end
  end

  # The sequence that shows a moved thread's turn running in the old folder, which the
  # generated cases reach only now and then: every kind of agent runs it on every run.
  test "a thread moved between turns runs its next turn in the new folder" do
    for switchable <- [true, false], reopen <- [true, false] do
      cmds =
        [
          {:call, __MODULE__, :turn, [0, "acme/fast", nil]},
          {:call, __MODULE__, :turn, [1, "acme/fast", nil]},
          {:call, __MODULE__, :move, [1]},
          {:call, __MODULE__, :turn, [2, "acme/fast", nil]}
        ]
        |> Enum.with_index(1)
        |> Enum.map(fn {call, n} -> {:set, {:var, n}, call} end)

      cmds = [{:init, initial_state(switchable, reopen)} | cmds]

      assert run_case(switchable, reopen, cmds),
             inspect(%{switchable: switchable, reopen: reopen})
    end
  end

  # The same for a switch the agent took and then failed: only a next turn at the level
  # the last one ran at shows it, since another level selects the model again anyway.
  test "a turn runs on its model after a switch away that the agent took and then failed" do
    cmds =
      [
        {:call, __MODULE__, :turn, [0, "acme/fast", nil]},
        {:call, __MODULE__, :broken_turn, [1, @taken]},
        {:call, __MODULE__, :turn, [2, "acme/fast", nil]}
      ]
      |> Enum.with_index(1)
      |> Enum.map(fn {call, n} -> {:set, {:var, n}, call} end)

    assert run_case(true, true, [{:init, initial_state(true, true)} | cmds])
  end

  defp run_case(switchable, reopen, cmds) do
    start_case(switchable, reopen)

    try do
      {history, state, result} = run_commands(__MODULE__, cmds)

      if result != :ok,
        do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

      result == :ok
    after
      HalC2.Prop.stop_services()
      HalC2.Acp.forget("grok")
      Application.delete_env(:hal_c2, :acp_commands)
    end
  end

  def initial_state, do: initial_state(true, true)

  # `reopen`: the agent can resume or load the thread's session in a new process.
  def initial_state(switchable, reopen),
    do: %{
      switchable: switchable,
      reopen: reopen,
      sends: 0,
      turns: 0,
      opened: false,
      lost: false,
      model: "acme/fast",
      # Whether a message the agent never got waits to go along with the next turn.
      unread: false,
      # The folder the thread works in (`folder/1`), the one the agent was last started
      # in for a turn, and whether nothing but moves happened since a turn was served.
      dir: 0,
      served: nil,
      quiet: false
    }

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :turn, [state.sends, oneof(@models), level(state)]}},
      {3, {:call, __MODULE__, :set_model, [oneof(@models)]}},
      {1, {:call, __MODULE__, :reset, []}},
      {1, {:call, __MODULE__, :detach, []}},
      {2, {:call, __MODULE__, :settle, []}},
      {2, {:call, __MODULE__, :stop_turn, [state.sends, state.model]}},
      {1, {:call, __MODULE__, :restart, [boolean()]}},
      {3, {:call, __MODULE__, :move, [1 - state.dir]}},
      {2, {:call, __MODULE__, :broken_turn, [state.sends, oneof([@broken, @taken])]}}
    ])
  end

  # A level picked, or none (`nil`), which takes an earlier turn's pick off.
  defp level(%{switchable: true}), do: oneof([nil, "low", "max"])
  defp level(_state), do: nil

  def precondition(state, {:call, _, :turn, [n, _, _]}), do: n == state.sends
  # An agent that cannot switch refuses every change up front (`refused?/2`).
  def precondition(state, {:call, _, :broken_turn, [n, _]}),
    do: state.switchable and n == state.sends

  # The stop lands while the thread's session reopens. A session the agent lost would
  # open as a new one, which the next turn could not be handed the thread through.
  # So would the session an agent that cannot reopen one opens after the stop's detach.
  def precondition(state, {:call, _, :stop_turn, [n, model]}),
    do:
      n == state.sends and model == state.model and state.opened and not state.lost and
        state.reopen

  def precondition(state, {:call, _, :move, [to]}), do: to == 1 - state.dir

  def precondition(_state, _call), do: true

  # A turn the agent served leaves it quiet until anything but a move happens.
  def next_state(state, result, {:call, _, name, _} = call) do
    state = advance(state, result, call)
    if name in [:turn, :move], do: state, else: %{state | quiet: false}
  end

  defp advance(state, _result, {:call, _, :turn, [_, model, _]}) do
    state = %{state | sends: state.sends + 1}
    # A message's model is the thread's from then on, as the composer shows what ran.
    if refused?(state, model),
      do: %{state | quiet: false},
      else: %{
        state
        | model: model,
          opened: true,
          lost: false,
          unread: false,
          turns: state.turns + 1,
          served: state.dir,
          quiet: true
      }
  end

  defp advance(state, _result, {:call, _, :move, [to]}), do: %{state | dir: to}

  # The refused turn's session is open, in an agent started in the thread's folder; what
  # it was to be handed waits for the next turn.
  defp advance(state, _result, {:call, _, :broken_turn, [_, _]}),
    do: %{
      moved(state)
      | sends: state.sends + 1,
        opened: true,
        unread: true,
        served: state.dir
    }

  defp advance(state, _result, {:call, _, :set_model, [model]}),
    do: if(refused?(state, model), do: state, else: %{state | model: model})

  # The stopped message is never sent. Its detach had the agent started again in the
  # thread's folder.
  defp advance(state, _result, {:call, _, :stop_turn, [_, _]}),
    do: %{state | sends: state.sends + 1, unread: true, served: state.dir}

  # Only a session the agent had can be lost.
  defp advance(state, _result, {:call, _, :restart, [true]}),
    do: %{state | lost: state.opened}

  # The next turn starts the agent again, which loses the session when it cannot
  # reopen one.
  defp advance(%{reopen: false} = state, _result, {:call, _, name, _})
       when name in [:restart, :reset, :detach, :settle],
       do: %{state | lost: state.opened}

  defp advance(state, _result, _call), do: state

  # An agent that cannot reopen sessions, started again in a folder the thread moved to,
  # has lost the thread's session.
  defp moved(%{reopen: false, opened: true, served: served, dir: dir} = state)
       when served != dir,
       do: %{state | lost: true}

  defp moved(state), do: state

  def postcondition(state, {:call, _, :turn, [_, model, level]}, result) do
    # A lost session is handed the thread, even when it holds only a refused turn. One
    # that goes on is handed only the messages it never got, none of which asked the
    # model.
    handed =
      cond do
        moved(state).lost -> " with #{state.turns} earlier turns"
        state.unread -> " with 0 earlier turns"
        true -> ""
      end

    if refused?(state, model),
      do: result == {:error, @refused},
      else: served?(state, model, level, handed, result)
  end

  def postcondition(state, {:call, _, :set_model, [model]}, result) do
    expected = if refused?(state, model), do: state.model, else: model
    reply = if refused?(state, model), do: {:error, @refused}, else: :ok
    result == {reply, expected}
  end

  def postcondition(_state, {:call, _, :broken_turn, [_, model]}, result),
    do: result == {"failed", "", unswitched(model)}

  def postcondition(_state, {:call, _, :stop_turn, [_, _]}, result),
    do: result == {"interrupted", [], []}

  def postcondition(_state, {:call, _, :reset, []}, result), do: result == :ok
  def postcondition(_state, {:call, _, :detach, []}, result), do: result == :ok
  def postcondition(_state, {:call, _, :settle, []}, result), do: result == :ok
  def postcondition(_state, {:call, _, :restart, [_]}, result), do: result == :ok
  def postcondition(_state, {:call, _, :move, [_]}, result), do: result == :ok

  defp unswitched(model) do
    why = if model == @taken, do: "switch timed out", else: "model not available"

    "Could not switch to the model #{model} (#{why}), " <>
      "so the turn was not sent. Try again, or pick another."
  end

  defp served?(state, model, level, handed, {status, text, where}) do
    replied =
      if state.switchable,
        do:
          {status, text} ==
            {"completed", "model: #{model} at #{level || @levels[model]}" <> handed},
        else: handed?({status, text}, handed)

    replied and ran_where?(state, where)
  end

  defp served?(_state, _model, _level, _handed, _result), do: false

  # The agent that served a turn was started in the thread's folder. One started
  # elsewhere for the last turn is not kept; a quiet one in the same folder is. The
  # thread's session goes on either way, unless the agent cannot reopen it.
  defp ran_where?(state, %{first: true, dir: dir}), do: dir == state.dir

  defp ran_where?(state, where) do
    kept = state.served == state.dir

    where.dir == state.dir and (kept or not where.same_agent) and
      (not state.quiet or
         (where.same_session == (kept or state.reopen) and (not kept or where.same_agent)))
  end

  # The model an agent that cannot switch reports is its own business.
  defp handed?({"completed", "model: " <> said}, ""), do: not String.contains?(said, " with ")
  defp handed?({"completed", "model: " <> said}, handed), do: String.ends_with?(said, handed)
  defp handed?(_result, _handed), do: false

  defp refused?(state, model), do: not state.switchable and state.opened and model != state.model

  def reset do
    {:ok, _} = HalC2.Acp.ThreadRuntime.rollback(@tid, %{})
    :ok
  end

  # "Stop session": the provider process stops and its session record goes; the next
  # turn resumes the agent's session, which still cannot switch models.
  def detach do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider-session.detach",
        "threadId" => @tid,
        "providerSessionId" => HalC2.Orchestration.Entities.provider_session_id("grok", @tid)
      })

    :ok
  end

  # "Settle": the provider process stops and its session is marked stopped; the next
  # turn resumes the agent's conversation.
  def settle do
    ref =
      case Registry.lookup(HalC2.Acp.Registry, @tid) do
        # The Registry may still list a runtime `restart/1` has just killed.
        [{pid, _}] -> if Process.alive?(pid), do: Process.monitor(pid)
        [] -> nil
      end

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => @tid})

    # A thread with no runtime left has nothing to stop.
    if ref do
      await_stream(fn state ->
        Enum.all?(StreamState.list(state, "provider-session"), &(&1["status"] == "stopped"))
      end)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        30_000 -> raise "the runtime did not stop in 30 s"
      end
    end

    :ok
  end

  # A message whose session opening the agent holds (`sessionHold`) until the user has
  # clicked Stop, with the stop's budget run out so it waits behind the opening. Returns
  # the run's status and the prompts and cancels for it that reached the agent.
  def stop_turn(n, model) do
    detach()
    id = "m#{n}"
    # A later turn handed the thread quotes the stopped message, so only what the agent
    # heard during the stop counts.
    seen = length(agent_log())
    hold = Path.join(Process.get(:home), "session.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    Application.put_env(:hal_c2, :runtime_stop_budget_ms, 50)

    try do
      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :binary,
          :exit_status,
          args: ["-c", "exec 3>'#{hold}'; echo holding; read line; echo go >&3"]
        ])

      sending =
        Task.async(fn ->
          Orchestration.dispatch(%{
            "type" => "message.dispatch",
            "threadId" => @tid,
            "messageId" => id,
            "text" => "stop before it is sent",
            "modelSelection" => %{"instanceId" => "grok", "model" => model}
          })
        end)

      receive do
        {^port, {:data, "holding\n"}} -> :ok
      after
        30_000 -> raise "the agent did not start holding the session in 30 s"
      end

      {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
      File.rm!(hold)
      Port.command(port, "\n")

      receive do
        {^port, {:exit_status, 0}} -> :ok
      after
        30_000 -> raise "the session hold was not released in 30 s"
      end

      {:ok, _} = Task.await(sending, 30_000)
      {status, _text} = await_turn(id)

      heard = Enum.drop(agent_log(), seen)

      prompts =
        for %{"event" => "request", "method" => "session/prompt"} = entry <- heard,
            do: Enum.map_join(entry["params"]["prompt"], &(&1["text"] || ""))

      cancels = for %{"event" => "request", "method" => "session/cancel"} = e <- heard, do: e

      {status, prompts, cancels}
    after
      Application.delete_env(:hal_c2, :runtime_stop_budget_ms)
    end
  end

  defp agent_log do
    case File.read(Path.join(Process.get(:home), "grok.log")) do
      {:ok, text} -> HalC2.Test.Jsonl.decode(text)
      {:error, :enoent} -> []
    end
  end

  # A new runtime resumes the session, unless the agent has lost it (`lose`): the next
  # agent process cannot open a session an earlier one made.
  def restart(lose) do
    if lose, do: File.write!(Path.join(Process.get(:home), "grok.lost"), "")

    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          30_000 -> raise "the killed runtime did not go down in 30 s"
        end

      [] ->
        :ok
    end
  end

  def set_model(model) do
    reply =
      case Orchestration.dispatch(%{
             "type" => "thread.model-selection.set",
             "threadId" => @tid,
             "modelSelection" => %{"instanceId" => "grok", "model" => model}
           }) do
        {:ok, _} -> :ok
        other -> other
      end

    {reply, thread_model()}
  end

  # A turn served returns its run's status and reply, and where it ran (`where/1`).
  def turn(n, model, level) do
    id = "m#{n}"
    options = if level, do: [%{"id" => "reasoningEffort", "value" => level}], else: []
    before = last_prompt()

    case Orchestration.dispatch(%{
           "type" => "message.dispatch",
           "threadId" => @tid,
           "messageId" => id,
           "text" => "which model",
           "modelSelection" => %{"instanceId" => "grok", "model" => model, "options" => options}
         }) do
      {:ok, _} ->
        {status, text} = await_turn(id)
        {status, text, where(before)}

      {:error, _} = refused ->
        refused
    end
  end

  # Moves the thread to folder `to`, as a handoff into a worktree does.
  def move(to) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => @tid,
        "worktreePath" => folder(to)
      })

    :ok
  end

  defp folder(0), do: Path.join(Process.get(:home), "work")
  defp folder(1), do: Path.join(Process.get(:home), "moved")

  # The folder (`folder/1`) the agent that took the last prompt was started in, and
  # whether that agent and its session are the ones that took the prompt `before`.
  defp where(before) do
    log = agent_log()
    prompt = last_prompt()
    [launch] = for %{"event" => "launch", "pid" => pid} = e <- log, pid == prompt["pid"], do: e
    dir = Enum.find_index([folder(0), folder(1)], &(real(&1) == real(launch["cwd"])))

    %{
      first: before == nil,
      dir: dir,
      same_agent: before != nil and before["pid"] == prompt["pid"],
      same_session:
        before != nil and before["params"]["sessionId"] == prompt["params"]["sessionId"]
    }
  end

  # The thread's last prompt to the agent; a title is asked for in a session of its own.
  defp last_prompt do
    agent_log()
    |> Enum.filter(&(&1["event"] == "request" and &1["method"] == "session/prompt"))
    |> Enum.reject(fn e ->
      Enum.any?(e["params"]["prompt"], &((&1["text"] || "") =~ "Return a JSON object"))
    end)
    |> List.last()
  end

  defp real(path) do
    {resolved, 0} = System.cmd("realpath", [path])
    String.trim(resolved)
  end

  # A turn on a model the session will not switch to (its text is not "which model", so
  # no later turn counts it among the turns it was handed).
  def broken_turn(n, model) do
    id = "m#{n}"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => "try the broken model",
        "modelSelection" => %{"instanceId" => "grok", "model" => model}
      })

    {status, text} = await_turn(id)
    {status, text, failure(id)}
  end

  defp failure(id) do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    |> StreamState.list("run")
    |> Enum.find_value(&(&1["userMessageId"] == id && &1["failure"]))
  end

  defp thread_model do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    get_in(StreamState.get(state, "thread"), [@tid, "modelSelection", "model"])
  end

  # Waits on the thread's stream until turn `id`'s run completes or fails; the
  # deadline, as long as `World.await_stream/3`'s, only stops a hung case.
  defp await_turn(id, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    if run && run["status"] in ~w(completed failed interrupted) do
      text =
        state
        |> StreamState.list("message")
        |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
        |> Enum.map_join(&(&1["text"] || ""))

      {run["status"], text}
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_turn(id, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "turn #{id} did not finish in 30 s (its run: #{inspect(run)})"
      end
    end
  end

  # Waits on the thread's stream until `done?` holds of its state.
  defp await_stream(done?, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    if done?.(HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))) do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_stream(done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "the thread's stream did not settle in 30 s"
      end
    end
  end

  # An agent that names no models opens sessions that cannot switch them.
  defp start_case(switchable, reopen) do
    home = HalC2.Prop.scratch_home("acp-model-switch")
    Process.put(:home, home)
    work = Path.join(home, "work")

    # The thread works in "work"; `move/1` takes it to "moved" and back.
    for dir <- [work, Path.join(home, "moved")] do
      File.mkdir_p!(dir)
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: dir)
    end

    control =
      if switchable,
        do: %{"refuseModels" => [@broken], "takeThenFail" => [@taken], "reasoning" => @levels},
        else: %{"models" => []}

    # A session opening waits on `session.hold` while it exists (`stop_turn/2`).
    control =
      Map.merge(control, %{
        "loseSessions" => true,
        "reopen" => reopen,
        "sessionHold" => Path.join(home, "session.hold")
      })

    File.write!(Path.join(home, "control.json"), JSON.encode!(%{"grok" => control}))

    Application.put_env(:hal_c2, :acp_commands, %{
      "grok" => ["python3", "-u", @fake, "--control", home, "--name", "grok"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    HalC2.Acp.forget("grok")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Model switch",
        "modelSelection" => %{"instanceId" => "grok", "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end

defmodule HalC2.AcpOpencodeVariantPropTest do
  @moduledoc """
  OpenCode's reasoning variants belong to a model. A turn that picks a variant runs on
  it, and a turn that picks none runs on its model's own: the variant OpenCode reported
  when the session first landed on that model. That holds whichever models earlier
  turns switched between and came back to, whatever they picked, and whether OpenCode
  keeps a model's last variant across switches or not. The turn is never sent a
  variant its model does not offer, and an options report in the middle of a turn
  never changes what the session opened on.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "opencode-variant-thread"
  @fake Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  # Each model's variants and its own one, the variant OpenCode lands on. A session
  # opens on the first.
  @variants %{
    "oc/a" => {~w(high max), "max"},
    "oc/b" => {~w(low medium high), "medium"},
    "oc/c" => {~w(minimal low), "low"}
  }
  @models Map.keys(@variants)
  @opens "oc/a"

  property "a turn runs on the variant it picks, else on its model's own",
    numtests: HalC2.Prop.numtests(20),
    max_size: 14 do
    forall keep <- boolean() do
      forall cmds <- commands(__MODULE__) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start_case(keep)

              try do
                {history, state, result} = run_commands(__MODULE__, cmds)

                if result != :ok,
                  do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

                result == :ok
              after
                HalC2.Prop.stop_services()
                HalC2.Acp.forget("opencode")
                Application.delete_env(:hal_c2, :acp_commands)
              end
              |> aggregate(command_names(cmds))
            end,
            fn -> %{keep: keep, cmds: cmds} end
          )
        end
      end
    end
  end

  # `session`: the model the session is on, nil when there is none (the next turn
  # opens one, on `@opens`).
  def initial_state, do: %{sends: 0, session: nil}

  def command(state) do
    frequency([
      {6, turn(state.sends)},
      {1, {:call, __MODULE__, :reset, []}}
    ])
  end

  # A turn on any model (so turns switch away and come back), picking one of its
  # variants or none, with or without OpenCode reporting its options mid-turn.
  defp turn(n) do
    let model <- oneof(@models) do
      {variants, _own} = @variants[model]
      {:call, __MODULE__, :turn, [n, model, oneof([nil | variants]), boolean()]}
    end
  end

  def precondition(state, {:call, _, :turn, [n, model, pick, _]}),
    do: n == state.sends and (pick == nil or pick in elem(@variants[model], 0))

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [_, model, _, _]}),
    do: %{state | sends: state.sends + 1, session: model}

  def next_state(state, _result, {:call, _, :reset, []}), do: %{state | session: nil}

  def postcondition(state, {:call, _, :turn, [_, model, pick, _]}, {result, sets}) do
    {_variants, own} = @variants[model]

    result == {"completed", "model: #{model} at #{pick || own}"} and
      offered?(sets, state.session || @opens)
  end

  def postcondition(_state, {:call, _, :reset, []}, result), do: result == :ok

  # Every variant set is one the model the session is on at that point offers.
  defp offered?([], _model), do: true
  defp offered?([{"model", model} | rest], _model), do: offered?(rest, model)

  defp offered?([{"effort", value} | rest], model),
    do: value in elem(@variants[model], 0) and offered?(rest, model)

  defp offered?([_ | rest], model), do: offered?(rest, model)

  def reset do
    {:ok, _} = HalC2.Acp.ThreadRuntime.rollback(@tid, %{})
    :ok
  end

  # The turn's outcome and what OpenCode was asked to set for it, in order.
  def turn(n, model, pick, report) do
    id = "m#{n}"
    seen = length(log())
    options = if pick, do: [%{"id" => "variant", "value" => pick}], else: []

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => if(report, do: "report, then which variant", else: "which variant"),
        "modelSelection" => %{"instanceId" => "opencode", "model" => model, "options" => options}
      })

    result = await_turn(id)

    sets =
      for %{"recv" => %{"method" => "session/set_config_option", "params" => p}} <-
            Enum.drop(log(), seen),
          do: {p["configId"], p["value"]}

    {result, sets}
  end

  defp log do
    case File.read(Path.join(Process.get(:fake_dir), "log.jsonl")) do
      # A last line without its newline is one the fake is still writing.
      {:ok, body} -> HalC2.Test.Jsonl.decode(body)
      {:error, :enoent} -> []
    end
  end

  # Waits on the thread's stream until turn `id`'s run completes or fails; the
  # deadline, as long as `World.await_stream/3`'s, only stops a hung case.
  defp await_turn(id, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    if run && run["status"] in ~w(completed failed) do
      text =
        state
        |> StreamState.list("message")
        |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
        |> Enum.map_join(&(&1["text"] || ""))

      {run["status"], text}
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_turn(id, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "OpenCode turn #{id} did not finish in 30 s (its run: #{inspect(run)})"
      end
    end
  end

  defp effort({variants, own}),
    do: %{
      "id" => "effort",
      "name" => "Effort",
      "type" => "select",
      "currentValue" => own,
      "options" => Enum.map(variants, &%{"value" => &1, "name" => &1})
    }

  # `keep`: OpenCode keeps a model's last variant across switches, so back on a model
  # it reports that one rather than the model's own.
  defp start_case(keep) do
    home = HalC2.Prop.scratch_home("acp-opencode-variant")
    dir = Path.join(home, "fake")
    work = Path.join(home, "work")
    File.mkdir_p!(dir)
    File.mkdir_p!(work)
    Process.put(:fake_dir, dir)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    model = %{
      "id" => "model",
      "name" => "Model",
      "type" => "select",
      "currentValue" => @opens,
      "options" => Enum.map(@models, &%{"value" => &1, "name" => &1})
    }

    echo = %{"echoOptions" => true}

    File.write!(
      Path.join(dir, "config.json"),
      JSON.encode!(%{
        "version" => "1.14.19",
        "configOptions" => [model, effort(@variants[@opens])],
        "modelOptions" => Map.new(@variants, fn {m, v} -> {m, [effort(v)]} end),
        "rejectUnknownValues" => true,
        "keepModelOptions" => keep,
        "turns" => [
          %{"match" => "report", "steps" => [%{"reportOptions" => true}, echo]},
          %{"match" => "which", "steps" => [echo]}
        ]
      })
    )

    Application.put_env(:hal_c2, :acp_commands, %{
      "opencode" => ["env", "FAKE_DIR=#{dir}", "python3", "-u", @fake]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    HalC2.Acp.forget("opencode")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Variants",
        "modelSelection" => %{"instanceId" => "opencode", "model" => @opens},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end

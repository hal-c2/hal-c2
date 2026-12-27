defmodule HalC2.AcpSessionSignInPropTest do
  @moduledoc """
  Turns on a registry agent whose sign-in comes and goes (`HalC2.Acp.SessionSignIn`). A
  turn runs when the agent's session is open or the agent is signed in, and the agent is
  not asked to sign in then. One the agent refuses for want of a sign-in has it sign in by
  itself, with the method the instance is set to use or else one the agent runs on its own,
  and opens the session once more: at most one sign-in and one more opening to a turn,
  whatever the agent answers. A turn that fails says why, and leaves nothing behind that
  keeps a later one from running.

  An agent known to be signed out is started only when a method is set. The thread keeps
  the agent's session through all of it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "session-sign-in-thread"
  @id "acme-work"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  @instead "Sign in to it in the provider's settings, then send the message again."
  @methods [
    %{"id" => "terminal", "name" => "Terminal", "type" => "terminal"},
    %{"id" => "alone", "name" => "This machine's login", "type" => "agent"}
  ]

  property "a refused session is opened once more after the agent signed in by itself",
    numtests: HalC2.Prop.numtests(30),
    max_size: 14 do
    forall cmds <- more_commands(4, commands(__MODULE__)) do
      trap_exit do
        HalC2.Prop.explain(
          fn -> run_case(cmds) |> aggregate(command_names(cmds)) end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # Every way a turn can end, with and without a session of the thread's to go on in, which
  # the generated cases reach only now and then.
  test "each way an agent can answer its sign-in, before and after the thread has a session" do
    calls = [
      sign_out: [true],
      behave: [:fails],
      turn: [0],
      behave: [:forgets],
      turn: [1],
      behave: [:signs_in],
      turn: [2],
      sign_out: [true],
      behave: [:fails],
      turn: [3],
      behave: [:forgets],
      turn: [4],
      set_method: ["gone"],
      turn: [5],
      set_method: ["terminal"],
      turn: [6],
      behave: [:signs_in],
      set_method: ["alone"],
      turn: [7],
      sign_out: [true],
      set_method: [nil],
      turn: [8]
    ]

    cmds =
      for {{name, args}, n} <- Enum.with_index(calls, 1),
          do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

    assert run_case([{:init, initial_state()} | cmds])
  end

  defp run_case(cmds) do
    start_case()

    try do
      {history, state, result} = run_commands(__MODULE__, cmds)
      if result != :ok, do: IO.puts(HalC2.Prop.report(cmds, history, state, result))
      result == :ok
    after
      HalC2.Prop.stop_services()
      HalC2.Acp.drop(@id)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
      for key <- [:acp_commands, :acp_registry_url], do: Application.delete_env(:hal_c2, key)
    end
  end

  # `agent`: the thread's agent, `:open` with its session, `:refused` when it runs without
  # one, nil when none does. `known_out`: the last check found it signed out. `alone`: what
  # an agent does when it is asked to sign in. `recorded`: the thread has a session with it.
  def initial_state,
    do: %{
      turns: 0,
      agent: nil,
      signed_in: true,
      known_out: false,
      method: nil,
      alone: :signs_in,
      recorded: false
    }

  def command(state) do
    frequency([
      {6, {:call, __MODULE__, :turn, [state.turns]}},
      {4, {:call, __MODULE__, :sign_out, [boolean()]}},
      {1, {:call, __MODULE__, :stop_agent, []}},
      {2, {:call, __MODULE__, :set_method, [oneof([nil, "alone", "terminal", "gone"])]}},
      {2, {:call, __MODULE__, :behave, [oneof([:signs_in, :forgets, :fails])]}},
      {1, {:call, __MODULE__, :check, []}}
    ])
  end

  def precondition(state, {:call, _, :turn, [n]}), do: n == state.turns
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [_]}) do
    outcome = outcome(state)
    state = %{state | turns: state.turns + 1, agent: left(outcome)}

    case outcome do
      :ran -> %{state | recorded: true}
      :ran_signed_in -> %{state | recorded: true, signed_in: true}
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, :sign_out, [stopped]}),
    do: %{state | signed_in: false, agent: if(stopped, do: nil, else: state.agent)}

  def next_state(state, _result, {:call, _, :stop_agent, []}), do: %{state | agent: nil}
  def next_state(state, _result, {:call, _, :behave, [how]}), do: %{state | alone: how}
  def next_state(state, _result, {:call, _, :check, []}), do: checked(state)
  # A settings change has the agent checked again.
  def next_state(state, _result, {:call, _, :set_method, [method]}),
    do: checked(%{state | method: method})

  defp checked(state), do: %{state | known_out: not state.signed_in}

  # What becomes of a turn: it runs, with or without a sign-in first, or fails.
  defp outcome(%{agent: :open}), do: :ran
  defp outcome(%{signed_in: true}), do: :ran
  defp outcome(%{agent: nil, known_out: true, method: nil}), do: :not_started
  defp outcome(%{method: method}) when method in ["terminal", "gone"], do: :unusable
  defp outcome(%{alone: :signs_in}), do: :ran_signed_in
  defp outcome(%{alone: :forgets}), do: :refused_again
  defp outcome(%{alone: :fails}), do: :not_signed_in

  # The agent after a turn: one that could not sign in may still be at it, and is stopped.
  defp left(outcome) when outcome in [:ran, :ran_signed_in], do: :open
  defp left(:refused_again), do: :refused
  defp left(_outcome), do: nil

  def postcondition(state, {:call, _, :turn, [_]}, result) do
    outcome = outcome(state)

    said?(outcome, state.method, result.status, result.failure) and
      result.sign_ins == sign_ins(outcome) and
      result.openings == openings(outcome, state) and
      result.prompts == if(left(outcome) == :open, do: 1, else: 0) and
      result.same_session
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp said?(outcome, _method, status, _) when outcome in [:ran, :ran_signed_in],
    do: status == "completed"

  defp said?(outcome, method, status, failure),
    do: status == "failed" and failed?(outcome, method, failure)

  defp failed?(:not_started, _method, failure),
    do: failure == "acme is not signed in. " <> @instead

  defp failed?(:unusable, "gone", failure),
    do: failure == ~s(ACP agent did not advertise configured authentication method "gone")

  defp failed?(:unusable, "terminal", failure),
    do: failure =~ ~s("terminal" requires terminal authentication)

  defp failed?(:refused_again, _method, failure), do: failure =~ "Authentication required"

  defp failed?(:not_signed_in, _method, failure) do
    failure ==
      "acme is not signed in, and could not sign in by itself. no keyring. " <> @instead
  end

  defp sign_ins(outcome) when outcome in [:ran_signed_in, :refused_again, :not_signed_in],
    do: ["alone"]

  defp sign_ins(_outcome), do: []

  # An agent that refuses to reopen the thread's session is asked for a new one too.
  defp openings(_outcome, %{agent: :open}), do: []
  defp openings(:not_started, _state), do: []
  defp openings(:ran, state), do: [reopened(state)]
  defp openings(:ran_signed_in, state), do: refused(state) ++ [reopened(state)]
  defp openings(:refused_again, state), do: refused(state) ++ refused(state)
  defp openings(_outcome, state), do: refused(state)

  defp refused(%{recorded: true}), do: ["session/resume", "session/new"]
  defp refused(_state), do: ["session/new"]

  defp reopened(%{recorded: true}), do: "session/resume"
  defp reopened(_state), do: "session/new"

  # A turn's run, and what the thread's agent was asked during it.
  def turn(n) do
    seen = length(agent_log())
    id = "m#{n}"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => "hello",
        "modelSelection" => %{"instanceId" => @id, "model" => "acme/fast"}
      })

    run = await_turn(id)
    now = agent_log() |> Enum.drop(seen) |> of_thread()

    %{
      status: run["status"],
      failure: run["failure"],
      sign_ins: for(e <- requests(now, ["authenticate"]), do: e["params"]["methodId"]),
      openings: for(e <- requests(now, ~w(session/new session/resume)), do: e["method"]),
      prompts: length(requests(now, ["session/prompt"])),
      # One session through all the thread's turns.
      same_session:
        agent_log()
        |> of_thread()
        |> requests(["session/prompt"])
        |> Enum.uniq_by(& &1["params"]["sessionId"])
        |> length() <= 1
    }
  end

  defp requests(log, methods),
    do: Enum.filter(log, &(&1["event"] == "request" and &1["method"] in methods))

  # A check starts an agent of its own, elsewhere than in the thread's folder.
  defp of_thread(log) do
    pids =
      for %{"event" => "launch", "pid" => pid, "cwd" => cwd} <- agent_log(),
          Path.basename(cwd) == "work",
          do: pid

    Enum.filter(log, &(&1["pid"] in pids))
  end

  defp agent_log do
    case File.read(Path.join(Process.get(:home), "acme.log")) do
      {:ok, text} -> HalC2.Test.Jsonl.decode(text)
      {:error, :enoent} -> []
    end
  end

  # The agent's login ends, and with `stopped` so does the thread's agent: only one started
  # again is refused its session.
  def sign_out(stopped) do
    File.rm(auth_file())
    if stopped, do: stop_agent(), else: :ok
  end

  # The runtime goes, and its agent with it, as when the MC restarts.
  def stop_agent do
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

  def set_method(method) do
    config = %{"agentId" => "acme"}
    config = if method, do: Map.put(config, "authMethodId", method), else: config
    entry = %{"driver" => "acpRegistry", "enabled" => true, "config" => config}
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@id => entry}}, version)
    check()
  end

  def check do
    HalC2.Acp.reload(@id)
    :ok
  end

  def behave(how) do
    answer =
      case how do
        :signs_in -> %{"signsInAlone" => true}
        :forgets -> %{"signsInAlone" => "forgets"}
        :fails -> %{"authenticateError" => "no keyring"}
      end

    control = Map.merge(%{"auth" => "file", "methods" => @methods}, answer)
    path = Path.join(Process.get(:home), "control.json")
    File.write!(path, JSON.encode!(%{"acme" => control}))
  end

  defp auth_file, do: Path.join(Process.get(:home), "acme.auth")

  # Waits on the thread's stream until turn `id`'s run ends; the deadline only stops a
  # hung case.
  defp await_turn(id, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    if run && run["status"] in ~w(completed failed interrupted) do
      run
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_turn(id, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "turn #{id} did not finish in 30 s (its run: #{inspect(run)})"
      end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("acp-session-sign-in")
    Process.put(:home, home)
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    # No registry is ever reached: the index is this one, and its address answers nothing.
    Application.put_env(:hal_c2, :acp_registry_url, "http://127.0.0.1:1/registry.json")
    binary = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}

    agent = %{
      "id" => "acme",
      "name" => "acme",
      "version" => "1.0.0",
      "distribution" => %{"binary" => binary}
    }

    index = {System.system_time(:millisecond), [agent]}
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, index)

    Application.put_env(:hal_c2, :acp_commands, %{
      @id => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    :ok = behave(:signs_in)
    File.write!(auth_file(), "signed in")
    :ok = set_method(nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Sign-in",
        "modelSelection" => %{"instanceId" => @id, "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end

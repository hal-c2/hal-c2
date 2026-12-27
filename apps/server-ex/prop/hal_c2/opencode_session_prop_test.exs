defmodule HalC2.OpencodeSessionPropTest do
  @moduledoc """
  A state machine over one OpenCode thread (`HalC2.Acp.ThreadRuntime`), of OpenCode 1 or 2,
  whose turns meet what can go wrong with OpenCode itself: it dies as it starts, on a
  database another OpenCode holds or on its configuration; its approval, or OpenCode 2's
  question, gets answers that cannot be applied before one that can; the user's Stop is
  heard, or ignored until the user forces it or OpenCode finishes the turn after all.

  The promise, whatever the order:

  - each message reaches OpenCode once, or not at all when it never started;
  - a locked database is tried again up to three times, and nothing else is; a start that
    fails fails its own turn, saying why, and the next turn goes on;
  - an answer without a decision or answers, and one for a request that is not open, are
    refused, leave the request open and tell OpenCode nothing;
  - an ignored Stop leaves the turn running, marked unanswered, and it ends interrupted
    however it ends;
  - a turn's token usage is complete only where OpenCode 2 reported a completed turn's.

  Turns run on `test/support/fake_acp_scripted.py`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @tid "opencode-session-thread"
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @fake Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @ended ~w(completed failed interrupted cancelled)
  # A turn's end is recorded once git has captured its checkpoint, which a busy disk can
  # hold up for longer than any call of the MC's own (`HalC2.Vcs.worktree_timeout/0`).
  @wait_ms 120_000

  @locked "Error: Unexpected error\n\ndatabase is locked\n"
  @misconfigured "Error: Configuration is invalid at /work/opencode.json\n"

  for {major, version} <- [{1, "1.19.6"}, {2, "2.4.5"}] do
    property "an OpenCode #{major} thread goes on after a failed start, a refused answer and an ignored stop",
      numtests: HalC2.Prop.numtests(12),
      max_size: 10 do
      forall cmds <- commands(__MODULE__, initial_state(unquote(major))) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start_case(unquote(version))

              try do
                {history, state, result} = run_commands(__MODULE__, cmds)

                (result == :ok)
                |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
                |> aggregate(command_names(cmds))
              after
                end_case()
              end
            end,
            fn -> %{cmds: cmds} end
          )
        end
      end
    end
  end

  # --- model: the version that runs, and how many turns were sent ---------------------

  def initial_state, do: initial_state(2)
  def initial_state(major), do: %{major: major, turns: 0}

  def command(%{major: major, turns: n}) do
    asks = if major == 2, do: [:approval, :question], else: [:approval]
    # Only OpenCode 1 says that its database is locked.
    deaths = if major == 1, do: [{:locked, integer(1, 5)}, :misconfigured], else: [:misconfigured]

    frequency([
      {2, {:call, __MODULE__, :turn, [n, boolean()]}},
      {3, {:call, __MODULE__, :start_dies, [n, oneof(deaths)]}},
      {3, {:call, __MODULE__, :ask, [n, oneof(asks), wrongs()]}},
      {1, {:call, __MODULE__, :stop, [n]}},
      {3, {:call, __MODULE__, :ignored_stop, [n, oneof([:forced, :finishes])]}}
    ])
  end

  defp wrongs, do: resize(3, list(oneof([:empty, :unknown])))

  def precondition(%{turns: turns}, {:call, _, _, [n | _]}), do: n == turns

  def next_state(state, _result, _call), do: %{state | turns: state.turns + 1}

  def postcondition(state, {:call, _, command, args}, seen),
    do: seen.prompts == prompts(command, args) and holds?(command, args, seen, state.major)

  # How often OpenCode is sent the turn's message.
  defp prompts(:start_dies, [_, :misconfigured]), do: 0
  defp prompts(:start_dies, [_, {:locked, times}]) when times > 3, do: 0
  defp prompts(_command, _args), do: 1

  defp holds?(:turn, [_, counted?], seen, major) do
    usage = if counted?, do: if(major == 2, do: "complete", else: "partial"), else: "unavailable"
    {seen.status, seen.usage} == {"completed", usage}
  end

  defp holds?(:start_dies, [_, :misconfigured], seen, _),
    do:
      {seen.status, seen.usage, seen.starts} == {"failed", nil, 1} and
        seen.error =~ "Configuration is invalid"

  defp holds?(:start_dies, [_, {:locked, times}], seen, _) when times > 3,
    do: seen.status == "failed" and seen.error =~ "database is locked" and seen.starts == 4

  defp holds?(:start_dies, [_, {:locked, times}], seen, _),
    do: seen.status == "completed" and seen.starts == times + 1

  defp holds?(:ask, [_, _, wrongs], seen, _),
    do:
      seen.status == "completed" and length(seen.refusals) == length(wrongs) and
        Enum.all?(seen.refusals, &match?({{:error, "" <> _}, 0, true}, &1)) and
        seen.answers == 1

  defp holds?(:stop, _, seen, _),
    do: seen.status == "interrupted" and seen.usage == "unavailable"

  defp holds?(:ignored_stop, _, seen, _),
    do: seen.unanswered == "running" and seen.status == "interrupted" and seen.usage != "complete"

  # --- commands ------------------------------------------------------------------------

  # A turn OpenCode answers, with what it used or without.
  def turn(n, counted?) do
    used = %{"inputTokens" => 10, "outputTokens" => 5, "totalTokens" => 15}
    reply = if counted?, do: %{"usage" => used}, else: %{}
    configure([%{"text" => "Done."}, Map.put(reply, "stop", "end_turn")])
    send_message(n)
    seen(n)
  end

  # A turn that starts OpenCode afresh, which dies before it answers.
  def start_dies(n, death) do
    crash_runtime()
    File.rm(Path.join(dir(), "deaths"))

    {said, times} =
      case death do
        {:locked, times} -> {@locked, times}
        :misconfigured -> {@misconfigured, nil}
      end

    configure([%{"text" => "Done."}], %{
      "die" => ["initialize"],
      "dieStderr" => said,
      "dieTimes" => times
    })

    before = length(log())
    send_message(n)
    seen = seen(n)

    starts =
      for %{"start" => %{"argv" => argv}} <- Enum.drop(log(), before), "acp" in argv, do: argv

    error =
      stream()
      |> StreamState.list("provider-session")
      |> Enum.find_value("", & &1["lastError"])

    Map.merge(seen, %{starts: length(starts), error: error})
  end

  # A turn that waits on the user, whose answers `wrongs` cannot be applied.
  def ask(n, kind, wrongs) do
    configure([asked(kind)])
    before = length(answers())
    send_message(n)
    %{"id" => id} = await(fn _ -> pending() end)

    refusals =
      for wrong <- wrongs do
        reply =
          case wrong do
            :empty -> respond(id, %{})
            :unknown -> respond("r9", right(kind))
          end

        {reply, length(answers()) - before, match?(%{"id" => ^id}, pending())}
      end

    {:ok, _} = respond(id, right(kind))
    seen = seen(n)
    Map.merge(seen, %{refusals: refusals, answers: length(answers()) - before})
  end

  # A turn the user stops, and OpenCode ends for it.
  def stop(n) do
    configure([%{"text" => "On it."}, %{"waitCancel" => true}])
    run = begin(n)
    {:ok, _} = command("run.interrupt", run)
    seen(n)
  end

  # A turn that goes on after the user's Stop, until they force it or it finishes.
  def ignored_stop(n, ending) do
    File.rm(Path.join(dir(), "finish"))

    configure([
      %{"text" => "On it."},
      %{"waitFile" => "finish"},
      %{"stop" => "end_turn"}
    ])

    run = begin(n)
    {:ok, _} = command("run.interrupt", run)
    request = "turn-item:run:#{run}:signal:interrupt-request"
    await(fn state -> StreamState.get(state, "turn-item")[request]["unresponsiveAt"] end)
    unanswered = StreamState.get(stream(), "run")[run]["status"]

    case ending do
      :forced -> {:ok, _} = command("run.force-stop", run)
      :finishes -> File.write!(Path.join(dir(), "finish"), "")
    end

    Map.put(seen(n), :unanswered, unanswered)
  end

  # Sends message `n` and waits until OpenCode has begun its answer: the turn's run.
  defp begin(n) do
    send_message(n)

    await(fn state ->
      run = run(state, n)

      run &&
        Enum.any?(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "assistant_message" and &1["runId"] == run["id"])
        ) && run["id"]
    end)
  end

  # How turn `n` ended, what usage it reports, and how often OpenCode got its message.
  defp seen(n) do
    run = await(fn state -> (run = run(state, n)) && run["status"] in @ended && run end)

    # A turn whose start failed never was one of OpenCode's.
    usage =
      Enum.find_value(StreamState.list(stream(), "provider-turn"), fn turn ->
        turn["nodeId"] == run["rootNodeId"] && turn["turnTokenUsage"]["usageStatus"]
      end)

    prompts =
      for %{"recv" => %{"method" => "session/prompt"} = prompt} <- log(),
          JSON.encode!(prompt) =~ "message number #{n}.",
          do: prompt

    %{status: run["status"], usage: usage, prompts: length(prompts)}
  end

  defp run(state, n),
    do: Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == "m#{n}"))

  defp asked(:approval) do
    call = %{
      "toolCallId" => "call-#{System.unique_integer([:positive])}",
      "name" => "bash",
      "title" => "bash",
      "kind" => "execute",
      "rawInput" => %{"command" => "npm test"}
    }

    %{"permission" => call}
  end

  defp asked(:question) do
    schema = %{
      "type" => "object",
      "properties" => %{"q0" => %{"type" => "string", "title" => "Which database?"}}
    }

    params = %{"mode" => "form", "message" => "Questions", "requestedSchema" => schema}
    %{"request" => %{"method" => "elicitation/create", "params" => params}}
  end

  defp right(:approval), do: %{"decision" => "accept"}
  defp right(:question), do: %{"answers" => %{"q0" => ["SQLite"]}}

  defp pending,
    do: Enum.find(StreamState.list(stream(), "runtime-request"), &(&1["status"] == "pending"))

  defp respond(request, answer) do
    Orchestration.dispatch(
      Map.merge(answer, %{
        "type" => "runtime-request.respond",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "requestId" => request
      })
    )
  end

  defp command(type, run),
    do: Orchestration.dispatch(%{"type" => type, "threadId" => @tid, "runId" => run})

  defp send_message(n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "This is message number #{n}.",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # The thread's agent goes, idle, with the runtime it served.
  defp crash_runtime do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @wait_ms -> raise "the runtime did not end"
      end
    end
  end

  # --- the fake ------------------------------------------------------------------------

  defp dir, do: Process.get(:fake_dir)

  defp configure(steps, extra \\ %{}) do
    config = %{
      "version" => Process.get(:version),
      "turns" => [%{"match" => "", "steps" => steps}]
    }

    File.write!(Path.join(dir(), "config.json"), JSON.encode!(Map.merge(config, extra)))
  end

  defp log do
    case File.read(Path.join(dir(), "log.jsonl")) do
      {:ok, lines} -> for line <- String.split(lines, "\n", trim: true), do: JSON.decode!(line)
      {:error, :enoent} -> []
    end
  end

  # What OpenCode was answered, over ACP or by OpenCode 1's own server.
  defp answers do
    Enum.filter(
      log(),
      &(match?(%{"reply" => _}, &1) or match?(%{"recv" => %{"id" => "fake-" <> _}}, &1))
    )
  end

  # --- the thread ----------------------------------------------------------------------

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp await(find) do
    find.(stream()) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        @wait_ms -> raise "the turn got no further"
      end
  end

  defp start_case(version) do
    home = HalC2.Prop.scratch_home("opencode-session")
    HalC2.Prop.put_env(:opencode_asks_pause_ms, 5)
    HalC2.Prop.put_env(:stop_unanswered_ms, 50)
    work = Path.join(home, "work")
    fake = Path.join(home, "fake-opencode")
    bin = Path.join([fake, "bin", "opencode"])
    Enum.each([work, Path.dirname(bin)], &File.mkdir_p!/1)
    Process.put(:fake_dir, fake)
    Process.put(:version, version)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(fake)}
    exec python3 -u #{sh(@fake)} "$@"
    """)

    File.chmod!(bin, 0o755)
    configure([])

    registries =
      for name <- ~w(Codex Claude Acp Pi) |> Enum.map(&Module.concat([HalC2, &1, Registry])),
          do: Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Settings
        ]
    )

    HalC2.Acp.forget("opencode")

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    # Read once while it works: a later read of its models would be one more start.
    HalC2.Acp.load()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.forget("opencode")
  end
end

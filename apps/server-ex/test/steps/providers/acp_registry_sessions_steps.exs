defmodule HalC2.Steps.Providers.AcpRegistrySessions do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: how a registry agent's session opens
  and loads, how its turn is stopped, and what becomes of its processes. The general steps
  are in `acp_registry_steps.exs`; the fixtures are its own (`HalC2.Test.AcpFixtures`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.SessionOpening
  alias HalC2.StreamState
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{FakeSystemd, LogTap, Mc}
  alias HalC2.Test.Mc.World

  @thread "Acme"
  @modes ["ask", "code"]
  @plan %{"name" => "plan", "description" => "Plan it"}

  # --- helpers -------------------------------------------------------------------------

  # The registry instance "acme", run as the fake agent "acme" with `control`.
  defp acme(ctx, control \\ %{}) do
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as("acme", "acme")
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    Map.merge(ctx, %{auth_instance: "acme", provider: "acme"})
  end

  # Connected first: a client connecting reads every message the test process gets.
  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp thread(ctx), do: ctx.threads[ctx.thread]

  defp run_on_acme(ctx, text, opts \\ []),
    do: ctx |> Acp.launch(@thread, "acme", text, opts) |> Map.put(:thread, @thread)

  defp end_session(ctx) do
    :ok = HalC2.Orchestration.release_session(thread(ctx))
    ctx
  end

  # A thread whose first turn is done and whose agent process has stopped.
  defp stopped_acme(ctx, control) do
    ctx = ctx |> acme(control) |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    end_session(ctx)
  end

  defp items(ctx), do: ctx |> thread() |> Acp.stream() |> StreamState.list("turn-item")

  defp prompts(ctx), do: Acp.requests(ctx, "acme", "session/prompt")

  defp session_ids(requests), do: Enum.map(requests, & &1["params"]["sessionId"])

  defp said(text, id \\ "old") do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => id,
      "content" => %{"type" => "text", "text" => text}
    }
  end

  defp tool(id, status) do
    %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => "Search the docs",
      "kind" => "search",
      "status" => status
    }
  end

  defp interrupt(ctx) do
    HalC2.Orchestration.dispatch(%{
      "type" => "run.interrupt",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => thread(ctx)
    })
  end

  # The provider list client "default" is sent once "acme" offers `command`.
  defp await_command(ctx, sub, command) do
    offered? = fn entry ->
      entry["instanceId"] == "acme" and
        Enum.any?(entry["slashCommands"] || [], &(&1["name"] == command))
    end

    {_, client} =
      Mc.await(
        World.client(ctx, "default"),
        &(&1["t"] == "config.providers" and &1["id"] == sub and
            Enum.any?(&1["providers"], offered?))
      )

    World.put_client(ctx, "default", client)
  end

  defp watch_commands(ctx) do
    sub = 4000 + System.unique_integer([:positive])
    config = %{"type" => "config", "mc" => Atom.to_string(node())}
    client = ctx |> World.client("default") |> Mc.sub(sub, config)
    {_, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))
    {sub, World.put_client(ctx, "default", client)}
  end

  # The kernel tells when `pid` ends: a pidfd turns readable (a zombie counts as ended).
  @await_exit ~S"""
  import os, select, sys
  try:
      fd = os.pidfd_open(int(sys.argv[1]))
  except ProcessLookupError:
      sys.exit(0)
  sys.exit(0 if select.select([fd], [], [], 15)[0] else 1)
  """

  defp await_exit(pid),
    do:
      assert(
        {_, 0} = System.cmd("python3", ["-c", @await_exit, "#{pid}"], stderr_to_stdout: true)
      )

  defp kill_on_exit(pid) do
    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true)
    end)
  end

  # --- opening and loading ---------------------------------------------------------------

  # The answer still says "ask": what the agent reported first is newer than it.
  step "{string} reports its commands and modes before its session has finished starting",
       %{args: [_]} = context do
    ctx =
      acme(context, %{
        "legacyModes" => @modes,
        "early" => [
          %{"sessionUpdate" => "current_mode_update", "currentModeId" => "code"},
          %{"sessionUpdate" => "available_commands_update", "availableCommands" => [@plan]}
        ]
      })

    {sub, ctx} = watch_commands(ctx)
    ctx = run_on_acme(ctx, "hello", options: [%{"id" => "mode", "value" => "ask"}])
    Map.put(ctx, :commands_sub, sub)
  end

  # The session is in "code", so the "ask" the user picked has to be set.
  step "they are applied once the session has started", context do
    ctx = await_command(context, context.commands_sub, "plan")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)

    assert [%{"params" => %{"modeId" => "ask"}}] = Acp.requests(ctx, "acme", "session/set_mode")
    ctx
  end

  step "an {string} thread whose agent process has stopped", %{args: [_]} = context do
    stopped_acme(context, %{"resume" => false})
  end

  step "the session is loaded and {string} replays the earlier conversation",
       %{args: [_]} = context do
    asked = %{
      "sessionUpdate" => "user_message_chunk",
      "content" => %{"type" => "text", "text" => "replayed question"}
    }

    Acp.control(context, "acme", %{
      "loadReplay" => [asked, tool("replayed", "completed"), said("replayed answer")]
    })

    Acp.follow_up(context, context.thread, "which model")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [_] = Acp.requests(context, "acme", "session/load")
    context
  end

  step "the thread's timeline gains nothing from the replay", context do
    # Besides the MC's own checkpoint of the turn, written after it ends.
    new = for %{"type" => type} when type != "checkpoint" <- items(context), do: type
    assert Enum.frequencies(new) == %{"user_message" => 2, "assistant_message" => 2}
    refute inspect(items(context)) =~ "replayed"
    context
  end

  # What keeps coming is not the session's replay, so it must not hold the load up.
  step "{string} replays a session's history but never answers the load request",
       %{args: [_]} = context do
    ctx = stopped_acme(context, %{"resume" => false})
    keeps = [Map.put(said("elsewhere"), "_session", "someone-else"), said("")]

    Acp.control(ctx, "acme", %{
      "loadReplay" => [said("replayed answer")],
      "loadAnswers" => false,
      "loadKeeps" => keeps
    })
  end

  step "two seconds pass without another replayed update", context do
    assert SessionOpening.quiet_ms() == 2_000
    World.put_app_env(:acp_load_quiet_ms, 300)
    Acp.follow_up(context, context.thread, "which model")
  end

  step "the session is treated as loaded and the turn starts", context do
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    [loaded] = Acp.requests(context, "acme", "session/load")
    assert [id, id] = context |> prompts() |> session_ids()
    assert id == loaded["params"]["sessionId"]
    refute Acp.assistant_text(thread(context)) =~ "replayed"
    context
  end

  # They came all along (`loadKeeps`): had they counted, the load would have run to its own
  # limit, and the turn onto a new session.
  step "updates of other sessions and keep-alive chunks do not count as activity", context do
    assert [_] = Acp.session_requests(context, "acme", "session/new")
    session = context |> prompts() |> session_ids() |> hd()
    chunk = &%{"sessionId" => &1, "update" => said(&2)}
    refute SessionOpening.replays?(chunk.("someone-else", "elsewhere"), session)
    refute SessionOpening.replays?(chunk.(session, ""), session)
    assert SessionOpening.replays?(chunk.(session, "more"), session)
    context
  end

  # The session is one the thread already has, so there is an id to leak.
  step ~r/^"acme" is (?<ended>killed by "SIGKILL"|ended with exit code 3) while the MC opens its session$/,
       %{args: [ended]} = context do
    ctx = stopped_acme(context, %{})
    LogTap.attach()

    how = if ended =~ "SIGKILL", do: %{"dieBy" => "SIGKILL"}, else: %{"exitCode" => 3}
    Acp.control(ctx, "acme", Map.put(how, "die", ["session/resume"]))
    Acp.follow_up(ctx, ctx.thread, "hello again")
    assert [_, %{"status" => "failed"} = run] = Acp.await_runs(thread(ctx), 2)
    [error] = for %{"type" => "error"} = item <- items(ctx), do: item["failure"]["message"]
    assert run["failure"] == error
    Map.put(ctx, :error, error)
  end

  step ~r/^the thread says the agent ended while opening its session, (?<how>.+)$/,
       %{args: [how]} = context do
    assert context.error =~ "acme ended while opening its session, #{how}."
    context
  end

  step "it says to check the MC's logs for details", context do
    assert context.error =~ "Check the MC's logs for details."
    assert_receive {:logged, :warning, "acme turn failed to start" <> _}
    context
  end

  step "it shows no internal session id", context do
    [id] = context |> prompts() |> session_ids()
    refute context.error =~ id
    refute context.error =~ thread(context)
    context
  end

  # --- stopping a turn ------------------------------------------------------------------

  defp unheard(ctx), do: Path.join(Acp.dir(ctx), "acme.uncancelled")

  # An agent that hears neither the cancellation nor the end of its input nor a SIGTERM,
  # with a turn on it.
  defp deaf_acme(context, control) do
    World.put_app_env(:acp_cancel_timeout_ms, 300)
    ctx = context |> acme(Map.merge(%{"deaf" => true}, control)) |> run_on_acme("wait")
    File.write!(unheard(ctx), "")
    await_prompted(ctx)
    [%{"pid" => pid}] = Acp.session_launches(ctx, "acme")
    kill_on_exit(pid)
    Map.put(ctx, :agent_pid, pid)
  end

  defp await_prompted(ctx), do: Acp.await_request(ctx, "acme", "session/prompt")

  step "the user stops the turn and {string} does not confirm the cancellation within 10 seconds",
       %{args: [_]} = context do
    assert HalC2.Acp.cancel_timeout() == 10_000
    World.put_app_env(:acp_cancel_timeout_ms, 300)
    File.write!(unheard(context), "")
    [%{"pid" => pid}] = Acp.session_launches(context, "acme")
    assert {:ok, _} = interrupt(context)
    Map.merge(context, %{provider: "acme", agent_pid: pid})
  end

  # Released: the agent that never answered is not kept either.
  step "the stop reports that the agent did not acknowledge cancellation before the interrupt timeout",
       context do
    assert [%{"message" => message}] = results(context)

    assert message ==
             "Stopped by user; the agent did not acknowledge cancellation before the interrupt timeout"

    assert [_] = Acp.requests(context, "acme", "session/cancel")
    await_exit(context.agent_pid)
    context
  end

  defp results(ctx), do: Enum.filter(items(ctx), &(&1["type"] == "run_interrupt_result"))

  step "{string} is running a tool", %{args: [_]} = context do
    updates = JSON.encode!([tool("t1", "in_progress")])
    ctx = context |> acme() |> run_on_acme("updates #{updates} then hold")
    Acp.await_stream(thread(ctx), fn _ -> match?([%{"status" => "running"}], tools(ctx)) end)
    ctx
  end

  defp tools(ctx),
    do: Enum.filter(items(ctx), &match?(%{"nativeItemRef" => %{"nativeId" => "t1"}}, &1))

  step "the tool is shown as interrupted, not completed", context do
    assert [%{"status" => "interrupted"}] = Acp.await_runs(thread(context), 1)
    assert [%{"status" => "interrupted"}] = tools(context)
    context
  end

  step "the user stopped a turn on an agent that must be killed to stop", context do
    ctx = deaf_acme(context, %{"resume" => false})
    assert {:ok, _} = interrupt(ctx)
    assert [%{"status" => "interrupted"}] = Acp.await_runs(thread(ctx), 1)
    await_exit(ctx.agent_pid)
    # It was asked, and only the kill ended it.
    assert Enum.any?(Acp.log(ctx, "acme"), &(&1["event"] == "signalled"))
    File.rm!(unheard(ctx))
    Acp.control(ctx, "acme", %{"deaf" => false})
  end

  step "a new agent process is started and the same session is loaded into it", context do
    assert [_, %{"pid" => pid}] = Acp.session_launches(context, "acme")
    assert pid != context.agent_pid
    assert [_] = Acp.session_requests(context, "acme", "session/new")
    [first | _] = context |> prompts() |> session_ids()
    assert [^first] = context |> Acp.requests("acme", "session/load") |> session_ids()
    context
  end

  step "the conversation continues", context do
    assert [%{"status" => "interrupted"}, %{"status" => "completed"}] =
             Acp.await_runs(thread(context), 2)

    assert [id, id] = context |> prompts() |> session_ids()
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    context
  end

  # The agent says so itself, on a pipe, as the first SIGTERM reaches it.
  step "the agent is being killed to stop a turn", context do
    ctx = context |> ops() |> Acp.ready()
    pipe = Path.join(Acp.dir(ctx), "acme.signalled")
    {_, 0} = System.cmd("mkfifo", [pipe])
    ctx = deaf_acme(ctx, %{"deaf" => pipe})
    assert {:ok, _} = interrupt(ctx)
    assert {"signalled\n", 0} = System.cmd("head", ["-n", "1", pipe])
    ctx
  end

  step "the user stops the turn again", context do
    assert [%{"status" => status}] = Acp.runs(thread(context))
    refute status in ["interrupted", "failed", "completed", "cancelled"]
    Map.put(context, :second_stop, interrupt(context))
  end

  step "the second stop waits for the first and succeeds with it", context do
    assert {:ok, _} = context.second_stop
    assert [%{"status" => "interrupted"}] = Acp.await_runs(thread(context), 1)
    await_exit(context.agent_pid)
    assert [_] = results(context)
    assert [_] = Acp.session_launches(context, "acme")
    refute Enum.any?(items(context), &(&1["type"] == "error"))
    context
  end

  step "the user stopped a turn on {string}", %{args: [_]} = context do
    late = [
      said("late words", "late"),
      tool("t1", "in_progress"),
      # The session's own, which the MC takes at any time: it says the rest was read.
      %{"sessionUpdate" => "available_commands_update", "availableCommands" => [@plan]}
    ]

    {sub, ctx} = context |> acme(%{"late" => late}) |> watch_commands()
    ctx = run_on_acme(ctx, "wait")
    await_prompted(ctx)
    assert {:ok, _} = interrupt(ctx)
    assert [%{"status" => "interrupted"}] = Acp.await_runs(thread(ctx), 1)
    Map.merge(ctx, %{late: ["late words", "Search the docs"], commands_sub: sub})
  end

  step "{string} still sends updates for that turn afterwards", %{args: [_]} = context do
    await_command(context, context.commands_sub, "plan")
  end

  step "they do not start a new run", context do
    assert [%{"status" => "interrupted"}] = Acp.runs(thread(context))
    context
  end

  # --- the agent's processes --------------------------------------------------------------

  @no_manager {:error, "Failed to connect to bus: No such file or directory"}

  # `Orphans` asks for the user manager as it starts, so it is started again.
  defp systemd(ctx, probe) do
    config = FakeSystemd.install!(probe: probe)
    ExUnit.Callbacks.on_exit(&FakeSystemd.uninstall!/0)
    Map.put(ctx, :systemd, config)
  end

  defp restart_orphans(ctx) do
    ExUnit.Callbacks.stop_supervised(Orphans)
    ExUnit.Callbacks.start_supervised!(Orphans)
    ctx
  end

  defp with_helpers(ctx) do
    ctx = ctx |> acme() |> run_on_acme("start detached helpers")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)

    helpers =
      for %{"event" => "helper"} = helper <- Acp.log(ctx, "acme"), into: %{} do
        kill_on_exit(helper["pid"])
        # Detached: it leads a group of its own.
        assert helper["pgid"] == helper["pid"]
        {helper["helper"], helper["pid"]}
      end

    [%{"pid" => agent}] = Acp.session_launches(ctx, "acme")
    Map.merge(ctx, %{helpers: helpers, agent_pid: agent, end_session: &end_session/1})
  end

  step ~r/^"acme" started helper processes that detached from it on (?<platform>Linux where the MC may create process groups in its cgroup|Linux without that)$/,
       %{args: [platform]} = context do
    probe = if platform =~ "without", do: @no_manager, else: :ok
    context |> systemd(probe) |> restart_orphans() |> with_helpers()
  end

  step "every process in the session's own cgroup is asked to stop, then killed after one second",
       context do
    assert [%{"unit" => unit, "properties" => properties}] =
             Enum.filter(FakeSystemd.events(), &(&1["event"] == "wrap"))

    # systemd's own part: SIGTERM to all the scope holds, and SIGKILL when this is up.
    assert "TimeoutStopSec=1s" in properties
    assert Enum.any?(FakeSystemd.events(), &(&1["event"] == "stop" and &1["unit"] == unit))
    assert_asked_and_killed(context)
    assert FakeSystemd.tagged_pids(unit) == []
    context
  end

  step "every process the MC saw the agent start is asked to stop, then killed after one second",
       context do
    assert FakeSystemd.events() == []
    left = assert_asked_and_killed(context)
    assert left >= 0.8, "killed #{left} s after it was asked"
    context
  end

  # Both helpers were asked and all are gone; how long the one that stayed was left, in s.
  defp assert_asked_and_killed(context) do
    Enum.each([context.agent_pid | Map.values(context.helpers)], &await_exit/1)
    log = Enum.filter(Acp.log(context, "acme"), & &1["helper"])
    at = fn event, helper -> for %{"event" => ^event, "helper" => ^helper} = e <- log, do: e end
    assert [_] = at.("asked", "go")
    assert [%{"at" => asked}] = at.("asked", "stay")
    %{"at" => last} = List.last(at.("alive", "stay"))
    last - asked
  end

  # The kill says it was delivered and the process runs on, as one stuck in the kernel does.
  step "a helper of {string} survives being killed", %{args: [_]} = context do
    ctx = context |> systemd(@no_manager) |> restart_orphans() |> with_helpers()
    killer = Path.join(Acp.dir(ctx), "kills-nothing")
    File.write!(killer, "#!/bin/sh\nexit 0\n")
    File.chmod!(killer, 0o755)
    World.put_app_env(:pid_kill_helper, killer)
    LogTap.attach()
    ctx
  end

  step "the MC logs which processes of the agent are still running", context do
    assert_receive {:logged, :warning,
                    "processes of a stopped program are still running after a kill: " <> left}

    # The one that ended when it was asked is not named.
    assert left =~ ~r/^#{context.helpers["stay"]} \([^,]+\)$/
    assert File.exists?("/proc/#{context.helpers["stay"]}")
    context
  end

  # The scopes of an MC that is gone: no process in them, and no record of a live owner.
  step "an MC that was killed left empty process groups of its agents behind", context do
    ctx = systemd(context, :ok)
    units = for _ <- 1..2, do: Scopes.new_unit()
    slice = Path.join([ctx.systemd.dir, "slices", Scopes.slice()])
    File.mkdir_p!(slice)
    for unit <- units, do: File.write!(Path.join(slice, unit), "")
    assert {:ok, listed} = Scopes.list()
    assert Enum.sort(listed) == Enum.sort(units)
    Map.put(ctx, :left_units, units)
  end

  step "the MC next starts an agent session", context do
    ctx = context |> restart_orphans() |> acme() |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the empty groups of the dead MC are removed", context do
    events = FakeSystemd.events()
    [%{"unit" => own}] = Enum.filter(events, &(&1["event"] == "wrap"))
    assert {:ok, [^own]} = Scopes.list()
    stopped = for %{"event" => "stop", "unit" => unit} <- events, do: unit
    assert Enum.sort(stopped) == Enum.sort(context.left_units)
    context
  end
end

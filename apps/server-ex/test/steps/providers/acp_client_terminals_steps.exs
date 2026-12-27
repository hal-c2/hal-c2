defmodule HalC2.Steps.Providers.AcpClientTerminals do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: the commands an agent has the MC run
  in terminals (`HalC2.Acp.ClientTerminals`). The agent is the scripted "acme"
  (`HalC2.Test.AcpScript`), its commands small shell scripts.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.AcpFixtures, as: Acp

  @mib 1024 * 1024

  # The calls on a terminal an agent holds.
  @calls ~w(output wait_for_exit kill release)

  # --- helpers -----------------------------------------------------------------------

  defp pid_file(ctx, name), do: Path.join(Acp.dir(ctx), "pid-#{name}")

  defp alive?(ctx, name) do
    pid = ctx |> pid_file(name) |> File.read!() |> String.trim() |> String.to_integer()
    Exile.Process.Nif.nif_is_os_pid_alive(pid)
  end

  # A command that prints that many MiB of the letter a.
  defp letters(mib), do: "head -c #{mib * @mib} /dev/zero | tr '\\0' a"

  # Read by the shared "it is refused with {string}".
  defp refused_with(ctx, name) do
    Map.put(ctx, :refused_with, fn ctx, message ->
      assert error(ctx, name)["message"] == message
      ctx
    end)
  end

  # The step `name`, which called `terminal/<call>`, was told there is no such terminal.
  defp unknown!(ctx, name, call) do
    id = result(ctx, "t")["terminalId"]

    assert error(ctx, name)["message"] ==
             "ACP terminal/#{call} received an unknown terminal ID '#{id}'."
  end

  # --- one terminal ------------------------------------------------------------------

  step "{string} runs a command in a terminal it asked the client for", context do
    # What the command is comes with the step after.
    acme(context)
  end

  step "an ACP agent runs a command that spawns a background child holding stdout open",
       context do
    # The child prints once the main command is gone, and holds the output for good.
    Application.put_env(:hal_c2, :acp_terminal_drain_ms, 1_000)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :acp_terminal_drain_ms) end)
    ctx = acme(context)
    child = "while kill -0 $1 2>/dev/null; do sleep 0.01; done; echo late; exec sleep 600"

    script =
      "sh -c #{sh(child)} child $$ & echo $! > #{sh(pid_file(ctx, "child"))}; echo main"

    Map.put(ctx, :script, script)
  end

  step "the main command exits", context do
    hold(context, [
      create("t", context.script),
      on("exit", "wait_for_exit", "t"),
      on("out", "output", "t")
    ])
  end

  step "waiting for the terminal's exit answers after a short output-drain grace period instead of hanging",
       context do
    assert result(context, "exit") == %{"exitCode" => 0, "signal" => nil}
    # Answered while the child still held the output, with what it printed in that period.
    assert alive?(context, "child")
    assert result(context, "out")["output"] == "main\nlate\n"
    assert interrupt(context)["status"] == "interrupted"
    refute alive?(context, "child")
    context
  end

  step "the command prints more than the terminal's limit of 4 MB, or of what the agent asked for up to 8 MB",
       context do
    print = fn mib -> "#{letters(mib)}; printf newest" end

    run(
      context,
      for {name, script, limit} <- [
            {"default", print.(5), nil},
            {"asked", print.(1), 1000},
            {"most", print.(9), 100 * @mib}
          ],
          step <- [
            create(name, script, %{"outputByteLimit" => limit}),
            on("#{name} exit", "wait_for_exit", name),
            on("#{name} output", "output", name)
          ] do
        step
      end
    )
  end

  step "the agent receives the newest output marked as truncated", context do
    for {name, limit} <- [{"default", 4 * @mib}, {"asked", 1000}, {"most", 8 * @mib}] do
      assert result(context, "#{name} exit")["exitCode"] == 0
      %{"output" => output, "truncated" => truncated} = result(context, "#{name} output")
      assert {name, truncated, byte_size(output)} == {name, true, limit}
      assert output == String.duplicate("a", limit - 6) <> "newest"
    end

    context
  end

  step "the command writes the first byte of {string}, then {string} as error output, then the rest of {string}",
       %{args: [letter, error, letter]} = context do
    [first | rest] = for <<byte <- letter>>, do: "\\" <> Integer.to_string(byte, 8)

    run(context, [
      create(
        "t",
        "printf #{sh(first)}; sleep 0.1; printf #{sh(error)} >&2; sleep 0.1; printf #{sh(Enum.join(rest))}"
      ),
      on("exit", "wait_for_exit", "t"),
      on("out", "output", "t")
    ])
  end

  step "the agent receives {string} and {string} whole", %{args: [letter, error]} = context do
    assert result(context, "out")["output"] in [letter <> error, error <> letter]
    context
  end

  step "{string} asks to kill it and the command has not exited after five seconds", context do
    ready = pipe(context, "ready")

    run(context, [
      create("t", "trap '' TERM; echo ready > #{sh(ready)}; while :; do sleep 0.1; done"),
      %{"hear" => ready},
      on("exit", "wait_for_exit", "t", on: true),
      on("kill", "kill", "t"),
      on("running", "output", "t"),
      %{"await" => "exit"}
    ])
  end

  step "the command is force-killed", context do
    # Stopping it was asked for, and it went on until the deadline.
    refute Map.has_key?(result(context, "running"), "exitStatus")
    asked = Enum.find(Acp.log(context, "acme"), &(&1["event"] == "asked" and &1["as"] == "kill"))
    assert context.answers["exit"]["at"] - asked["at"] >= 4.9
    context
  end

  step "the agent's wait for the command's exit returns", context do
    assert result(context, "exit") == %{"exitCode" => nil, "signal" => "SIGKILL"}
    context
  end

  step "the command is ended by the signal {string}", %{args: ["SIG" <> name]} = context do
    run(context, [
      create("t", "kill -s #{sh(name)} $$; echo survived; exit 3"),
      on("exit", "wait_for_exit", "t"),
      on("out", "output", "t")
    ])
  end

  step "waiting for the terminal answers with no exit code and the signal {string}",
       %{args: [signal]} = context do
    ended = %{"exitCode" => nil, "signal" => signal}
    assert result(context, "exit") == ended
    assert %{"output" => "", "exitStatus" => ^ended} = result(context, "out")
    context
  end

  # --- how many ----------------------------------------------------------------------

  step "{string} has 16 commands running in terminals it asked the client for", context do
    Map.put(acme(context), :script, for(n <- 1..16, do: create("t#{n}", "exec sleep 600")))
  end

  step "{string} holds 64 terminals it asked the client for and has released none, most of them already finished",
       context do
    finished =
      for n <- 1..60, step <- [create("t#{n}", "exit 0"), on("exit", "wait_for_exit", "t#{n}")] do
        step
      end

    running = for n <- 61..64, do: create("t#{n}", "exec sleep 600")
    Map.put(acme(context), :script, finished ++ running)
  end

  step "{string} asks for another terminal", context do
    context
    |> run(context.script ++ [create("more", "exit 0")])
    |> made(for %{"ask" => "terminal/create", "as" => name} <- context.script, do: name)
    |> refused_with("more")
  end

  defp made(ctx, names) do
    ids = for name <- names, do: result(ctx, name)["terminalId"]
    assert ids == Enum.uniq(ids)
    ctx
  end

  # --- what outlives what ------------------------------------------------------------

  step "{string} left commands running in terminals it asked the client for", context do
    ctx = acme(context)
    go = pipe(ctx, "go")
    names = ["one", "two"]

    left =
      for name <- names,
          step <- [
            create(
              name,
              "echo $$ > #{sh(pid_file(ctx, name))}; echo > #{sh(go)}; exec sleep 600"
            ),
            %{"hear" => go}
          ],
          do: step

    ctx =
      ctx
      |> start(left ++ [show("shown", "one"), %{"hear" => go}, %{"exit" => 3}])
      |> Map.put(:left, names)

    # Both run once the agent shows one of them.
    Acp.await_stream(thread(ctx), fn _ -> command(ctx, "shown") end)

    Map.put(ctx, :end_session, fn ctx ->
      for name <- names, do: assert(alive?(ctx, name))
      File.write!(go, "\n")
      assert [%{"status" => "failed"}] = Acp.await_runs(thread(ctx), 1)
      ctx
    end)
  end

  step "those commands are stopped", context do
    for name <- context.left, do: refute(alive?(context, name))
    context
  end

  step "{string} ran a command in a terminal it asked the client for and showed that terminal in a tool call",
       context do
    ctx = acme(context)
    ready = pipe(ctx, "ready")

    Map.put(ctx, :script, [
      create(
        "t",
        "echo shown; echo $$ > #{sh(pid_file(ctx, "t"))}; echo > #{sh(ready)}; exec sleep 600"
      ),
      show("work", "t"),
      %{"hear" => ready}
    ])
  end

  step "{string} releases the terminal", context do
    hold(
      context,
      context.script ++
        [on("released", "release", "t")] ++
        for(call <- @calls, do: on(call, call, "t")) ++
        [status("work", "completed")]
    )
  end

  step "the command is stopped if it was still running", context do
    # The turn goes on, so it is the release that ended it.
    assert result(context, "released") == %{}
    refute alive?(context, "t")
    context
  end

  step "asking for that terminal again is refused as an unknown terminal", context do
    for call <- @calls, do: unknown!(context, call, call)
    context
  end

  step "the tool call in the thread still shows the command's output", context do
    interrupt(context)
    assert %{"status" => "completed", "output" => "shown" <> _} = command(context, "work")
    context
  end

  step "{string} has released more than 32 client terminals, or their kept output exceeds 16 MiB",
       context do
    ctx = acme(context)
    small = for n <- 1..33, do: {"small #{n}", "echo small #{n}"}
    # Four of these are the 16 MiB.
    big =
      for n <- 1..5, do: {"big #{n}", "#{letters(5)}; echo big #{n}"}

    Map.put(ctx, :released, %{small: small, big: big})
  end

  step "another terminal is released", context do
    %{small: small, big: big} = context.released

    released = fn {name, script} ->
      [create(name, script), on("exit", "wait_for_exit", name), on("gone", "release", name)]
    end

    # What a released terminal printed is looked at with a tool call that shows it.
    shown = fn name, at -> show("#{name} #{at}", name, %{"status" => "completed"}) end

    ctx =
      run(
        context,
        Enum.flat_map(small, released) ++
          for(name <- ["small 1", "small 2"], do: shown.(name, "before")) ++
          released.({"small 34", "echo small 34"}) ++
          for(name <- ["small 2", "small 3", "small 34"], do: shown.(name, "after")) ++
          Enum.flat_map(Enum.take(big, 4), released) ++
          for(name <- ["small 34", "big 1"], do: shown.(name, "before")) ++
          released.(Enum.at(big, 4)) ++
          for(name <- ["big 1", "big 2", "big 5"], do: shown.(name, "after"))
      )

    Map.put(ctx, :shown, fn call -> String.trim(command(ctx, call)["output"]) end)
  end

  step "the output of the oldest released terminals is forgotten first", context do
    forgotten = fn name -> "[terminal #{result(context, name)["terminalId"]}]" end
    %{shown: shown} = context
    assert shown.("small 1 before") == forgotten.("small 1")
    assert shown.("small 2 before") == "small 2"
    assert shown.("small 2 after") == forgotten.("small 2")
    assert shown.("small 3 after") == "small 3"
    assert shown.("small 34 after") == "small 34"
    assert shown.("small 34 before") == forgotten.("small 34")
    assert shown.("big 1 before") =~ ~r/abig 1\z/
    assert shown.("big 1 after") == forgotten.("big 1")
    assert shown.("big 2 after") =~ ~r/abig 2\z/
    assert shown.("big 5 after") =~ ~r/abig 5\z/
    context
  end

  # --- which terminal ----------------------------------------------------------------

  step "{string} created a client terminal in one session", context do
    Map.put(acme(context), :script, [create("t", "exec sleep 600")])
  end

  step "a request names that terminal from a different session", context do
    foreign =
      for call <- @calls do
        step = on(call, call, "t")
        put_in(step["params"]["sessionId"], "another-session")
      end

    run(context, context.script ++ foreign ++ [on("own", "output", "t")])
  end

  step "it is refused as an unknown terminal", context do
    for call <- @calls, do: unknown!(context, call, call)
    # None of it reached the command.
    assert result(context, "own") == %{"output" => "", "truncated" => false}
    context
  end

  step "{string} asks the client to run {string} in a terminal and it cannot be started",
       %{args: [_agent, tool]} = context do
    context
    |> acme()
    |> run([
      ask("asked", "terminal/create", %{"command" => tool, "args" => ["--now"]})
      | for(n <- 1..16, do: create("t#{n}", "exec sleep 600"))
    ])
  end

  step "{string} is answered {string}", %{args: [_agent, message]} = context do
    # "/w" is the thread's workspace.
    assert error(context, "asked")["message"] ==
             String.replace(message, "'/w/", "'#{root(context)}/")

    context
  end

  step "no terminal is counted for it", context do
    made(context, for(n <- 1..16, do: "t#{n}"))
  end

  # --- Devin ---------------------------------------------------------------------------

  step "the thread lets Devin run commands", context do
    ctx = acme(context)
    Acp.add_registry_instance("acme", "devin")
    ctx
  end

  step "Devin asks the client to run {string} as one command line",
       %{args: [line]} = context do
    npm = Path.join([Acp.dir(context), "npm-bin", "npm"])
    File.mkdir_p!(Path.dirname(npm))
    File.write!(npm, "#!/bin/sh\necho \"npm got $*\"\n")
    File.chmod!(npm, 0o755)
    path = "#{Path.dirname(npm)}:#{System.get_env("PATH")}"

    ctx = Map.merge(context, %{line: line, npm_env: [%{"name" => "PATH", "value" => path}]})
    run(ctx, npm(ctx, %{"command" => line}))
  end

  step "the command line runs in a shell", context do
    assert result(context, "exit")["exitCode"] == 0
    assert result(context, "out")["output"] == "npm got test\nnpm got run lint\n"
    context
  end

  step "another registry agent's command runs as a program with its arguments", context do
    [program | args] = String.split(context.line)
    Acp.add_registry_instance("acme", "acme")
    # A thread of its own, started on the other agent.
    ctx = Map.merge(context, %{threads: Map.delete(context.threads, "Acme"), turns: 0})

    ctx = run(ctx, npm(ctx, %{"command" => program, "args" => args}))
    assert result(ctx, "out")["output"] == "npm got test && npm run lint\n"

    ctx = run(ctx, [ask("line", "terminal/create", %{"command" => ctx.line})])
    assert error(ctx, "line")["message"] =~ ctx.line
    ctx
  end

  defp npm(ctx, fields) do
    [
      ask("t", "terminal/create", Map.put(fields, "env", ctx.npm_env)),
      on("exit", "wait_for_exit", "t"),
      on("out", "output", "t")
    ]
  end

  # --- terminals in tool calls -------------------------------------------------------

  step "{string} shows the terminal {string} in a tool call and the client has no such terminal",
       %{args: [_agent, id]} = context do
    content = %{"content" => [%{"type" => "terminal", "terminalId" => id}]}

    context
    |> acme()
    |> run([
      show("open", "t", %{"content" => []}),
      update(
        Map.merge(content, %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => "open",
          "status" => "in_progress"
        })
      ),
      show("done", "t", Map.put(content, "status", "completed"))
    ])
  end

  step "the tool call shows {string} in place of output", %{args: [text]} = context do
    for call <- ["open", "done"], do: assert(command(context, call)["output"] == text)
    context
  end

  step "the agent marked a tool call complete", context do
    ctx = acme(context)
    go = pipe(ctx, "go")

    ctx =
      hold(ctx, [
        create("t", "echo early; read go < #{sh(go)}; echo late; exec sleep 600"),
        show("work", "t"),
        status("work", "completed")
      ])

    assert command(ctx, "work")["status"] == "completed"
    Map.put(ctx, :go, go)
  end

  step "its linked terminal prints more output", context do
    File.write!(context.go, "\n")
    context
  end

  step "the call still shows as complete", context do
    interrupt(context)
    # The late output is in the thread, and the call was never opened again for it.
    assert %{"status" => "completed", "output" => "early\nlate\n"} = command(context, "work")
    context
  end
end

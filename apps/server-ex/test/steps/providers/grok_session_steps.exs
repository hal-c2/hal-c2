defmodule HalC2.Steps.Providers.GrokSession do
  @moduledoc """
  Steps for `features/providers/grok.feature`: Grok's process and session between turns,
  its home folder, and going back to it from another provider. Grok is the scripted fake
  (`HalC2.Test.FakeAcp`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.Host
  alias HalC2.Test.Mc.Terminal
  alias HalC2.Test.Mc.World
  alias HalC2.Test.Wait

  @thread "Work"

  defp state(context), do: context |> World.thread_id(@thread) |> HalC2.Streams.state()

  defp prompts(context, instance \\ "grok"),
    do: FakeAcp.received(context, "session/prompt", instance)

  # --- a process that ends between turns ---------------------------------------------

  step "the Grok process ends with an error while the conversation is idle", context do
    turn = %{
      "match" => "remember the plan",
      "steps" => [
        %{"text" => "I will."},
        %{"answer" => true},
        %{"waitFile" => "go"},
        %{"exit" => 3}
      ]
    }

    context =
      context
      |> FakeAcp.install("grok", %{"configOptions" => [], "turns" => [turn | FakeAcp.turns()]},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("remember the plan")

    FakeAcp.await_run(context, "completed")
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(:sys.get_state(runtime).conn)
    File.write!(Path.join(FakeAcp.fake(context).dir, "go"), "")
    assert_receive {:DOWN, ^ref, :process, _, _}, Wait.ms()
    context
  end

  step "the user sends a message on the same conversation", context do
    FakeAcp.send_message(context, "and now?")
  end

  step "a fresh Grok process loads the saved session and answers", context do
    FakeAcp.await_runs(context, 2)
    assert [%{"pid" => first}, %{"pid" => second}] = FakeAcp.starts(context)
    assert first != second

    assert [%{"params" => %{"sessionId" => session}}, %{"params" => %{"sessionId" => session}}] =
             prompts(context)

    loads =
      FakeAcp.received(context, "session/load") ++ FakeAcp.received(context, "session/resume")

    assert [%{"params" => %{"sessionId" => ^session}}] = loads
    assert [_] = FakeAcp.received(context, "session/new")
    assert [%{"status" => "completed"}, %{"status" => "completed"}] = runs(context)
    context
  end

  step "the earlier messages stay in the thread", context do
    messages = state(context) |> StreamState.list("message") |> Enum.map(& &1["text"])
    assert ["remember the plan", "I will.", "and now?", _answer] = messages
    context
  end

  defp runs(context), do: StreamState.list(state(context), "run")

  # --- the home folder ---------------------------------------------------------------

  step "the Grok instance's environment sets GROK_HOME to {string}",
       %{args: [value]} = context do
    context =
      context
      |> Terminal.ensure()
      |> FakeAcp.install("grok", %{"configOptions" => []}, enabled: true)

    Host.home(context)

    World.merge_settings(%{
      "providerInstances" => %{
        "grok" => %{
          "driver" => "grok",
          "enabled" => true,
          "config" => %{"binaryPath" => FakeAcp.fake(context).bin},
          "environment" => [%{"name" => "GROK_HOME", "value" => value}]
        }
      }
    })

    context
  end

  step "Grok starts for a thread or in a terminal", context do
    context = context |> FakeAcp.thread(@thread) |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")
    {_, context} = Terminal.open!(context, %{"providerInstanceId" => "grok"})

    {_, context} =
      Terminal.attach!(context, "default", Map.take(context.terminal, ["threadId", "terminalId"]))

    context
  end

  step "it uses {string} in the user's home folder", %{args: [folder]} = context do
    home = Path.join(Host.home(context), folder)
    assert [%{"env" => %{"GROK_HOME" => ^home}} | _] = Enum.reverse(FakeAcp.starts(context))
    {output, context} = Terminal.run(context, "default", ~s(echo "<$GROK_HOME>"))
    assert String.replace(output, ~r/\s/, "") =~ "<#{home}>"
    context
  end

  # --- back from another provider ------------------------------------------------------

  @window 500_000

  step "a thread used Grok before and has since run on another provider", context do
    context
  end

  # What Grok was sent leaves no room in a window of 128,000 tokens. Each message is
  # about as long as one goes whole: a longer one is saved as a file.
  step "the Grok model reports a context window larger than 128,000 tokens", context do
    models = %{
      "currentModelId" => "grok-4",
      "availableModels" => [
        %{
          "modelId" => "grok-4",
          "name" => "Grok 4",
          "_meta" => %{"totalContextTokens" => @window}
        }
      ]
    }

    context =
      context
      |> FakeAcp.install("opencode", %{}, enabled: true)
      |> FakeAcp.install("grok", %{"configOptions" => [], "sessionModels" => models},
        enabled: true
      )
      |> FakeAcp.thread(@thread, "full-access", %{"modelSelection" => selection("grok")})

    for count <- 1..2 do
      FakeAcp.send_message(context, String.duplicate("plan", 29_000))
      FakeAcp.await_runs(context, count)
    end

    context =
      FakeAcp.send_message(context, "what did OpenCode do", nil, %{
        "modelSelection" => selection("opencode")
      })

    FakeAcp.await_runs(context, 3)
    assert [_] = prompts(context, "opencode")
    context
  end

  step "the user switches the thread back to Grok and sends a message", context do
    context =
      FakeAcp.send_message(context, "go on", nil, %{"modelSelection" => selection("grok")})

    FakeAcp.await_runs(context, 4)
    context
  end

  # --- HAL-C2's workers ----------------------------------------------------------------

  step "a Grok session is started", context do
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> FakeAcp.install(
        "grok",
        %{"configOptions" => [], "capabilities" => %{"mcpCapabilities" => %{"http" => true}}},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello")

    FakeAcp.await_run(context, "completed")
    context
  end

  # Grok's `--disallowed-tools` is for `grok -p` alone: `grok agent stdio` is told so.
  step "its task tool is passed as disallowed", context do
    root = World.project(context).root

    assert [%{"env" => %{"GROK_SUBAGENTS" => "0"}}] =
             Enum.filter(FakeAcp.starts(context), &(&1["cwd"] == root))

    # And it is told what to do in place of it.
    assert [%{"params" => %{"prompt" => [%{"text" => text} | _]}}] = prompts(context)
    assert text =~ ~r/built-in subagents\. Delegate child work with `delegate_task`/
    context
  end

  # Its own conversation goes on, with what it missed; a window without room for that
  # would have started another.
  step "the history is handed to Grok within that model's window", context do
    assert [_, _, last] = prompts = prompts(context)
    assert [_] = prompts |> Enum.map(& &1["params"]["sessionId"]) |> Enum.uniq()

    text = Enum.map_join(last["params"]["prompt"], & &1["text"])
    assert text =~ "what did OpenCode do"

    # The model the session opened on is also what no model picked runs.
    [grok] =
      for %{"providerInstanceId" => "grok"} = thread <-
            StreamState.list(state(context), "provider-thread"),
          do: thread

    assert grok["modelWindows"] == %{"grok-4" => @window, "grok-build" => @window}
    context
  end

  step "the turn is not refused for lack of context allowance", context do
    assert Enum.map(runs(context), & &1["status"]) == List.duplicate("completed", 4)
    context
  end

  defp selection("opencode"), do: %{"instanceId" => "opencode", "model" => "fake/one"}
  defp selection("grok"), do: %{"instanceId" => "grok", "model" => "grok-4"}
end

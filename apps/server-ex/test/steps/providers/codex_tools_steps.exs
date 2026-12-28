defmodule HalC2.Steps.Providers.CodexTools do
  @moduledoc """
  Steps for what a thread's own configuration gives Codex in `features/providers/codex.feature`:
  the thread's id in the environment of its commands, HAL-C2's waiting tools outside Code Mode,
  and tool calls beside the reasoning summaries. Codex runs on `fake_codex.py`, whose part in
  this is in `fake_codex_tools.py`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Codex work"
  @waiting ~w(delegate_task hal_c2_thread_wait)

  # --- the thread a command belongs to -------------------------------------------------------

  # Codex puts what a user sets here in the environment of each command it runs. One variable
  # is set in Codex's own config and one in the instance's launch arguments, which are layers
  # of their own.
  @kept %{"SHOP_REGION" => "is-west", "SHOP_STAGE" => "trial run"}

  # The MC gives each thread an app-server process. One home and one instance are what the
  # two share, so nothing but the thread's own configuration can tell them apart.
  step "the Codex thread {string} and the Codex thread {string} share one Codex process",
       %{args: [one, other]} = context do
    home = System.fetch_env!("CODEX_HOME")
    File.mkdir_p!(home)

    File.write!(Path.join(home, "config.toml"), """
    [shell_environment_policy.set]
    SHOP_REGION = "#{@kept["SHOP_REGION"]}"
    """)

    argument = ~s(shell_environment_policy.set.SHOP_STAGE="#{@kept["SHOP_STAGE"]}")

    context =
      context
      |> World.fake_providers()
      |> World.put_settings(%{
        "providers" => %{"codex" => %{"launchArgs" => "-c " <> sh(argument)}}
      })
      |> World.launch_on(one, "codex", "hello")
      |> World.launch_on(other, "codex", "hello")

    for thread <- [one, other], do: World.await_runs(context, thread, ["completed"])
    context
  end

  # The other thread runs the same command, before and after, so an id that reached both
  # shows.
  step "the agent of {string} runs a command in its shell", %{args: [thread]} = context do
    [other] = Map.keys(context.threads) -- [thread]

    named =
      for title <- [other, thread, other], reduce: %{} do
        named ->
          Map.update(named, title, [printed(context, title)], &(&1 ++ [printed(context, title)]))
      end

    Map.merge(context, %{printed: named, other_thread: other})
  end

  step "the command's environment names {string} as its thread", %{args: [thread]} = context do
    # The threads of an ACP agent, with what each printed (`acp_registry_turns_steps.exs`).
    if named = context[:named_threads] do
      assert List.keymember?(named, thread, 0)
      for {title, printed} <- named, do: assert(printed == World.thread_id(context, title))
      context
    else
      codex_named!(context, thread)
    end
  end

  defp codex_named!(context, thread) do
    other = context.other_thread
    id = World.thread_id(context, thread)
    other_id = World.thread_id(context, other)
    assert [%{"HAL_C2_THREAD_ID" => ^id}] = context.printed[thread]

    assert [%{"HAL_C2_THREAD_ID" => ^other_id}, %{"HAL_C2_THREAD_ID" => ^other_id}] =
             context.printed[other]

    # The process itself, whose environment all its threads would share, names none.
    started = for %{"argv" => _} = entry <- World.provider_log(context, "codex"), do: entry
    assert started != []
    for entry <- started, do: assert(entry["thread"] == nil)
    context
  end

  step "the shell environment the user set in Codex's config is kept", context do
    for {_title, commands} <- context.printed, printed <- commands do
      assert Map.delete(printed, "HAL_C2_THREAD_ID") == @kept
    end

    context
  end

  # Only the variables under test: the environment holds more than a log may show.
  defp printed(context, title) do
    names = ["HAL_C2_THREAD_ID" | Map.keys(@kept)]
    command = Enum.map_join(names, "; ", &~s(echo "#{&1}=$#{&1}"))
    before = length(commands(context, title))
    asked = "run command " <> JSON.encode!(%{"command" => command, "run" => true})
    World.post_message(context, title, asked)

    World.await_value(context, title, fn _state ->
      length(commands(context, title)) > before or nil
    end)

    World.await_idle(context, title)

    for line <- String.split(List.last(commands(context, title))["output"], "\n", trim: true),
        [name, value] = String.split(line, "=", parts: 2),
        into: %{},
        do: {name, value}
  end

  # The turn's other command, which the fake runs in every turn, prints none of them.
  defp commands(context, title) do
    for %{"type" => "command_execution", "status" => "completed", "output" => output} = item <-
          context |> World.stream(title) |> StreamState.list("turn-item") |> by_place(),
        output =~ "HAL_C2_THREAD_ID=",
        do: item
  end

  defp by_place(items), do: Enum.sort_by(items, & &1["ordinal"])

  # --- HAL-C2's tools that wait --------------------------------------------------------------

  step "Codex can call {string} directly, outside Code Mode", %{args: [tool]} = context do
    servers = servers(context)
    assert [{_name, server}] = Enum.filter(servers, fn {_, server} -> offers?(server, tool) end)
    assert "code_mode" in server["omit_tools_from"]
    # Nor is it one Codex has to search for first.
    assert "deferred" in server["omit_tools_from"]
    assert tool in tools(context)
    context
  end

  # The server the other tools have always been on, with nothing asked of it but to leave
  # out the two that wait.
  step "Codex's other HAL-C2 tools stay where they were", context do
    servers = servers(context)
    assert %{"hal-c2" => usual} = servers
    refute Map.has_key?(usual, "omit_tools_from")
    others = tools(context) -- @waiting
    assert "hal_c2_thread_list" in others

    for tool <- others do
      assert for({name, server} <- servers, offers?(server, tool), do: name) == ["hal-c2"],
             "#{tool}: #{inspect(Map.keys(servers))}"
    end

    context
  end

  step "a wait Codex makes is shown as the thread waiting", context do
    context = World.launch_on(context, "Checkout", "codex", "wait for it")
    World.await_running(context, "Checkout")
    :ok = HalC2.Shell.subscribe(self())
    awaited = World.thread_id(context, "Checkout")
    asked = %{"tool" => "hal_c2_thread_wait", "arguments" => %{"threadId" => awaited}}
    World.post_message(context, @thread, "call tool " <> JSON.encode!(asked))

    World.await_row(World.thread_id(context, @thread), &(status(&1) == "waiting"))
    assert [%{"status" => "running"} = item] = tool_items(context)
    # Under the name such a call has always been recorded by.
    assert item["toolName"] == "hal-c2.hal_c2_thread_wait"

    World.complete_codex_turn(context, "Checkout")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert [%{"status" => "completed"}] = tool_items(context)
    World.await_row(World.thread_id(context, @thread), &(status(&1) == "ready"))
    context
  end

  step "Codex can use Code Mode", context do
    World.put_os_env("FAKE_CODEX_CODE_MODE", "1")
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    context
  end

  # From a script, the fake would show the script and then each time the model polls it.
  step "it delegates a long task in wait mode", context do
    arguments = %{"task" => "answer from gate", "mode" => "wait"}
    asked = "call tool " <> JSON.encode!(%{"tool" => "delegate_task", "arguments" => arguments})
    context = World.launch_on(context, @thread, "codex", asked)

    child =
      World.await_value(context, @thread, fn state ->
        case StreamState.list(state, "subagent") do
          [%{"childThreadId" => child}] when is_binary(child) -> child
          _ -> nil
        end
      end)

    context = put_in(context, [:threads, "the task"], child)
    World.await_running(context, "the task")
    World.open_gate(context, "answer", "The task is done")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "one direct tool call returns the result without polling a script", context do
    assert [call] = tool_items(context)
    assert %{"toolName" => "hal-c2.delegate_task", "status" => "completed"} = call
    assert inspect(call["output"]) =~ "The task is done"
    assert [reply] = World.replies(context, @thread)
    assert reply =~ "The task is done"
    context
  end

  defp servers(context) do
    start =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/start")
      )

    start["in"]["params"]["config"]["mcp_servers"]
  end

  defp offers?(server, tool),
    do:
      tool in Map.get(server, "enabled_tools", [tool]) and
        tool not in Map.get(server, "disabled_tools", [])

  defp tools(context) do
    {200, %{"result" => %{"tools" => tools}}} = World.mcp(context, @thread, "tools/list")
    Enum.map(tools, & &1["name"])
  end

  defp tool_items(context) do
    for %{"type" => "dynamic_tool"} = item <-
          context |> World.stream(@thread) |> StreamState.list("turn-item"),
        do: item
  end

  defp status(row), do: HalC2.Push.Alerts.thread("env", row, "shop").status

  # --- tool calls and reasoning summaries ----------------------------------------------------

  # A Codex configured with no provider of its own is on OpenAI's.
  step "a Codex thread on Codex's built-in OpenAI provider", context do
    World.fake_providers(context)
  end

  step "a turn reasons and then calls a tool", context do
    World.launch_on(context, @thread, "codex", "reason, then run a tool")
  end

  # The rest of the summary is held back until the gate opens.
  step "the tool call does not wait for the reasoning summary to finish", context do
    items =
      World.await_value(context, @thread, fn state ->
        items = state |> StreamState.list("turn-item") |> by_place()

        if Enum.any?(items, &(&1["type"] == "command_execution" and &1["status"] == "completed")),
          do: items
      end)

    assert %{"streaming" => true} = Enum.find(items, &(&1["type"] == "reasoning"))
    context
  end

  step "the summary is shown a finished section at a time", context do
    first = "**Looking around**\n\nThe tests come first."
    World.await_value(context, @thread, &(reasoning(&1)["text"] == first or nil))
    World.open_gate(context, "summary")
    World.await_runs(context, @thread, ["completed"])

    assert %{"streaming" => false, "text" => text} = reasoning(World.stream(context, @thread))
    assert text == first <> "\n\n**Deciding**\n\nOne file to change."
    context
  end

  defp reasoning(state),
    do: state |> StreamState.list("turn-item") |> Enum.find(%{}, &(&1["type"] == "reasoning"))
end

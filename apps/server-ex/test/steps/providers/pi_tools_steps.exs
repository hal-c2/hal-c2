defmodule HalC2.Steps.Providers.PiTools do
  @moduledoc """
  Steps for HAL-C2's own tools and instructions in Pi (`features/providers/pi.feature`).
  What Pi would be told, offered and answered comes from the real extension
  (`HalC2.Test.PiExtension`), with the environment the thread's Pi was started with; the
  fake Pi then says it to the MC as Pi would.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.{FakeAcp, FakeHttp, Mc, PiExtension}
  alias HalC2.Test.Mc.World

  @session_start %{"type" => "session_start", "reason" => "startup"}
  @missing "hal-c2 MCP unavailable: HAL_C2_MCP_URL or HAL_C2_MCP_BEARER_TOKEN is missing."

  defp install(context, config), do: FakeAcp.install_pi(context, config, enabled: true)

  defp say(context, text) do
    context = FakeAcp.send_message(context, text)
    FakeAcp.await_run(context, "completed")
    context
  end

  defp items(context, type) do
    context
    |> World.state(context.thread)
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == type))
  end

  # The one Pi process that served the thread, not those that read models.
  defp pi_start(context) do
    assert [start] =
             Enum.filter(
               FakeAcp.starts(context),
               &("rpc" in &1["argv"] and "--no-session" not in &1["argv"])
             )

    start
  end

  # A thread whose Pi has HAL-C2's tools; `tools_env` is what Pi was started with.
  defp with_tools(context) do
    Mc.ensure(HalC2.Mcp)
    context = if context[:provider], do: context, else: install(context, %{})
    context = context |> FakeAcp.thread() |> say("hello Pi")
    %{"env" => env} = pi_start(context)
    assert env["HAL_C2_MCP_URL"] =~ "http"
    Map.put(context, :tools_env, env)
  end

  # The tools the MC lists for the thread's Pi, by name.
  defp mc_tools(context) do
    {200, %{"result" => %{"tools" => tools}}} =
      World.mcp(context, context.thread, "tools/list", %{}, "pi")

    assert length(tools) > 10
    Map.new(tools, &{&1["name"], &1})
  end

  # --- the tools cannot be reached ---

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  # Takes connections and never answers one.
  defp silent_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(socket) end)
    {:ok, port} = :inet.port(socket)
    port
  end

  defp tools_at(port),
    do: %{
      "HAL_C2_MCP_URL" => "http://127.0.0.1:#{port}/mcp",
      "HAL_C2_MCP_BEARER_TOKEN" => "a-test-token"
    }

  # What the extension says as the session starts, which the fake Pi then says too.
  defp unavailable(context, env, ctx \\ %{}) do
    told = PiExtension.run("session_start", @session_start, ctx, env)
    assert [%{"type" => "warning"} = notice] = told["notices"]
    assert told["tools"] == []
    ui = %{"method" => "notify", "message" => notice["message"], "notifyType" => notice["type"]}
    context |> install(%{"startupUi" => [ui]}) |> Map.put(:told, told)
  end

  step "the thread has no HAL-C2 tools address or credential", context do
    Mc.ensure(HalC2.Mcp)
    # Either one missing is enough.
    env = tools_at(9)

    for name <- Map.keys(env) do
      told = PiExtension.run("session_start", @session_start, %{}, Map.delete(env, name))
      assert [%{"message" => @missing}] = told["notices"]
    end

    context = unavailable(context, %{})
    FakeAcp.settings(&Map.put(&1, "enableAgentBrowserAccess", false))
    Map.put(context, :without_tools, true)
  end

  step "the HAL-C2 tools refuse the connection", context do
    unavailable(context, tools_at(closed_port()))
  end

  step "the HAL-C2 tools do not answer within 10 seconds", context do
    context = unavailable(context, tools_at(silent_port()), %{"expire" => true})
    assert [_ | _] = context.told["timeouts"]
    assert Enum.uniq(context.told["timeouts"]) == [10_000]
    context
  end

  step "Pi shows the warning {string}", %{args: [warning]} = context do
    assert [%{"message" => message}] = items(context, "system_notice")

    case String.split(warning, " followed by the reason") do
      [prefix, ""] ->
        assert String.starts_with?(message, prefix <> " ")
        assert String.trim(String.replace_prefix(message, prefix, "")) != ""

      [whole] ->
        assert message == whole
    end

    context
  end

  step "the thread still runs", context do
    if context[:without_tools] do
      %{"env" => env} = pi_start(context)
      for name <- Map.keys(tools_at(9)), do: assert(env[name] in [nil, ""])
    end

    context = say(context, "hello again")
    runs = context |> World.state(context.thread) |> StreamState.list("run")
    assert [%{"status" => "completed"}, %{"status" => "completed"}] = runs
    # The same Pi, which said it once.
    pi_start(context)
    assert [_] = items(context, "system_notice")
    context
  end

  # A HAL-C2 tools server that turns the first `failures` connections back.
  defp failing_tools(failures) do
    {:ok, connections} = Agent.start_link(fn -> 0 end)

    {url, log} =
      FakeHttp.start(%{
        "/mcp" => fn conn ->
          case JSON.decode!(conn.assigns.fake_http_body) do
            %{"method" => "initialize", "id" => id} ->
              if Agent.get_and_update(connections, &{&1, &1 + 1}) < failures,
                do: {503, %{"error" => "starting"}},
                else: {200, %{"id" => id, "result" => %{}}}

            %{"method" => "tools/list", "id" => id} ->
              {200, %{"id" => id, "result" => %{"tools" => [%{"name" => "send_to_user"}]}}}

            _notification ->
              {202, %{}}
          end
        end
      })

    {%{"HAL_C2_MCP_URL" => url <> "/mcp", "HAL_C2_MCP_BEARER_TOKEN" => "a-test-token"}, log}
  end

  # One server that is back by the time the session starts, and one that is still away.
  step "the HAL-C2 tools could not be reached when Pi loaded", context do
    Map.merge(context, %{back: failing_tools(1), away: failing_tools(2)})
  end

  step "the Pi session starts", context do
    for key <- [:back, :away], reduce: context do
      context ->
        {env, log} = context[key]
        told = PiExtension.run("session_start", @session_start, %{}, env)

        attempts =
          Enum.count(
            FakeHttp.requests(log),
            &(JSON.decode!(&1["body"])["method"] == "initialize")
          )

        Map.put(context, key, Map.put(told, "attempts", attempts))
    end
  end

  step "Pi connects to the HAL-C2 tools again before warning that they are unavailable",
       context do
    # Back again: the tools are there, and nothing is said.
    assert %{"attempts" => 2, "notices" => [], "tools" => [tool]} = context.back
    assert tool["name"] == "mcp__hal-c2__send_to_user"

    # Still away: one warning, for the second attempt.
    assert %{"attempts" => 2, "notices" => [notice], "tools" => []} = context.away
    assert notice["message"] =~ "hal-c2 MCP unavailable: MCP initialize failed (503)"
    context
  end

  # --- the tools Pi is offered ---

  step "a Pi thread starts with the HAL-C2 tools", context do
    context = with_tools(context)
    told = PiExtension.run("session_start", @session_start, %{}, context.tools_env)
    assert told["notices"] == []
    Map.put(context, :offered, told["tools"])
  end

  step "Pi lists each of them as {string} followed by the tool's name",
       %{args: [prefix]} = context do
    expected = for name <- Map.keys(mc_tools(context)), do: prefix <> name
    assert Enum.sort(Enum.map(context.offered, & &1["name"])) == Enum.sort(expected)
    context
  end

  # Another Pi thread's start writes a newer extension out while this session, which
  # found the older one, is half way through reading it.
  step "one Pi thread is writing out the HAL-C2 tools for Pi", context do
    path = HalC2.Pi.extension_path()
    after_write = File.read!(path)
    before_write = after_write <> "\n// as an earlier HAL-C2 wrote it\n"
    File.write!(path, before_write)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    Map.merge(context, %{path: path, before_write: before_write, after_write: after_write})
  end

  step "another Pi session starts at that moment", context do
    {:ok, file} = :file.open(context.path, [:read, :binary, :raw])
    {:ok, half} = :file.read(file, div(byte_size(context.before_write), 2))
    {:ok, argv, _env} = HalC2.Pi.launch("pi")
    assert context.path in argv
    {:ok, rest} = :file.read(file, 2 * byte_size(context.before_write))
    :ok = :file.close(file)
    Map.merge(context, %{during: half <> rest, later: File.read!(context.path)})
  end

  step "it loads the HAL-C2 tools whole, as they were before the write or after it", context do
    assert context.during == context.before_write
    assert context.later == context.after_write
    told = PiExtension.run("session_start", @session_start)
    assert [%{"message" => @missing}] = told["notices"]
    context
  end

  # --- the tools Pi searches for ---

  @delegation ~w(orchestrator_capabilities delegate_task task_status task_cancel)

  defp ours(names), do: for("mcp__hal-c2__" <> name <- names, do: name) |> Enum.sort()

  step ~r{^Pi (0\.99 or newer|older than 0\.99) is installed$}, %{args: [version]} = context do
    {version, search} =
      case version do
        "0.99 or newer" -> {"0.99.0", "builtin:tool-search"}
        "older than 0.99" -> {"0.98.0", nil}
      end

    args = "--exclude-tools bash,mcp__hal-c2__send_to_user"
    Mc.ensure(HalC2.Mcp)
    context = install(context, %{"version" => version})
    FakeAcp.settings(&put_in(&1, ["providers", "pi", "launchArgs"], args))
    Map.put(context, :search, search)
  end

  # What the thread's Pi, started with `argv`, offers and can find.
  defp told(context, argv \\ []) do
    ctx = %{"argv" => argv}
    ctx = if context.search, do: Map.put(ctx, "search", context.search), else: ctx
    told = PiExtension.run("session_start", @session_start, ctx, pi_start(context)["env"])
    assert told["notices"] == []
    told
  end

  step "Pi finds the optional HAL-C2 tools by searching, and the delegation tools are offered directly",
       context do
    all = Map.keys(mc_tools(context))
    told = told(context)
    assert ours(told["active"]) == Enum.sort(@delegation)
    assert ours(told["found"]) == Enum.sort(all -- @delegation)
    assert "tool_search" in told["active"]
    context
  end

  step "every HAL-C2 tool is offered directly", context do
    told = told(context)
    assert ours(told["active"]) == Enum.sort(Map.keys(mc_tools(context)))
    refute "tool_search" in told["active"]
    context
  end

  # Pi applies its flags itself, to the names the tools are registered under.
  step "tool selections the user made with Pi's tool flags keep applying by tool name", context do
    %{"argv" => argv} = pi_start(context)
    at = Enum.find_index(argv, &(&1 == "--exclude-tools"))
    assert Enum.at(argv, at + 1) == "bash,mcp__hal-c2__send_to_user"
    refute Enum.any?(argv, &(&1 in ["--tools", "-t"]))

    all = context |> mc_tools() |> Map.keys() |> Enum.sort()
    assert ours(Enum.map(told(context)["tools"], & &1["name"])) == all

    # A tool named in `--tools` is offered, not left to be searched for.
    named = told(context, ["--tools", "read,mcp__hal-c2__preview_open"])
    assert ours(named["active"]) == all
    assert named["found"] == []
    context
  end

  step("OmO identifies its built-in search as {string}", %{args: [path]} = context,
    do: Map.put(context, :search, path)
  )

  step "a Pi agent searches for browser tools", context do
    context = with_tools(context)
    Map.put(context, :found, told(context))
  end

  step "the available preview tools appear in the results", context do
    previews = for "preview_" <> _ = name <- Map.keys(mc_tools(context)), do: name
    assert "preview_open" in previews
    assert "tool_search" in context.found["active"]
    assert previews -- ours(context.found["found"]) == []
    context
  end

  # --- a tool call ---

  # The extension's answer to a call of the MC's `name`, and the thread as Pi reports it.
  defp call(context, name, params, model \\ %{}) do
    tool = "mcp__hal-c2__" <> name
    event = %{"name" => tool, "params" => params}
    told = PiExtension.run("run_tool", event, %{"model" => model}, context.tools_env)

    {text, failed} =
      case told["result"] do
        %{"threw" => text} -> {text, true}
        %{"content" => [%{"type" => "text", "text" => text}]} -> {text, false}
      end

    step = %{"tool" => tool, "args" => params, "output" => text, "isError" => failed}
    turn = %{"match" => "use the tool", "steps" => [step, %{"text" => "Done."}]}

    context
    |> FakeAcp.configure(&Map.update(&1, "turns", [turn], fn turns -> [turn | turns] end))
    |> say("use the tool")
    |> Map.merge(%{called: tool, answer: text, failed: failed, offered: told["tools"]})
  end

  defp reached(context, status) do
    assert [item] =
             Enum.filter(items(context, "dynamic_tool"), &(&1["toolName"] == context.called))

    assert item["status"] == status
    assert item["output"] == context.answer
  end

  step "Pi runs a model through an {string} gateway", %{args: [api]} = context do
    context = install(context, %{})
    args = "--exclude-tools bash,mcp__hal-c2__send_to_user"
    FakeAcp.settings(&put_in(&1, ["providers", "pi", "launchArgs"], args))
    Map.put(context, :pi_model, %{"provider" => "gateway", "id" => "some/model", "api" => api})
  end

  step "the Pi model calls {string}", %{args: [name]} = context do
    context = with_tools(context)

    params = %{"threadId" => World.thread_id(context, context.thread)}
    context = call(context, name, params, context.pi_model)
    assert context.answer =~ "hello Pi"
    context
  end

  step "the call runs and its result reaches the model", context do
    refute context.failed
    assert is_map(JSON.decode!(context.answer))
    reached(context, "completed")

    # Each tool is offered by itself, with the arguments the MC lists for it, which is
    # all a completions API can carry.
    for {name, tool} <- mc_tools(context) do
      assert [%{"parameters" => parameters}] =
               Enum.filter(context.offered, &(&1["name"] == "mcp__hal-c2__" <> name))

      assert parameters["type"] == "object"
      assert is_map(parameters["properties"]), "#{name} lists no properties"
      assert parameters["properties"] == (tool["inputSchema"]["properties"] || %{})
      assert parameters["required"] == tool["inputSchema"]["required"]
    end

    context
  end

  step "tools the user excluded with {string} are still left out", %{args: [flag]} = context do
    %{"argv" => argv} = pi_start(context)
    at = Enum.find_index(argv, &(&1 == flag))
    assert Enum.at(argv, at + 1) == "bash,mcp__hal-c2__send_to_user"
    # Nothing HAL-C2 adds names tools to put back.
    refute Enum.any?(argv, &(&1 in ["--tools", "-t"]))
    context
  end

  step "Pi runs a model that refuses tool schemas without a properties list", context do
    Map.put(context, :pi_model, %{"provider" => "strict", "id" => "some/model"})
  end

  step "the Pi model calls a HAL-C2 tool that takes no arguments", context do
    context = with_tools(context)
    name = "hal_c2_environment_read"
    assert Map.get(mc_tools(context)[name]["inputSchema"], "properties", %{}) == %{}
    call(context, name, %{}, context.pi_model)
  end

  step "a HAL-C2 tool Pi called answers with an error", context do
    context = with_tools(context)
    params = %{"threadId" => "no-such-thread"}

    assert {:error, _code, message} =
             World.mcp_tool(context, context.thread, "hal_c2_thread_read", params, "pi")

    context |> call("hal_c2_thread_read", params) |> Map.put(:message, message)
  end

  step "Pi receives the tool's text marked as an error", context do
    # Pi marks a call failed when the tool throws, and only then.
    assert context.failed
    assert JSON.decode!(context.answer)["message"] == context.message
    reached(context, "failed")
    context
  end

  # --- HAL-C2's instructions ---

  defp system_prompt(context, prompt) do
    event = %{"type" => "before_agent_start", "prompt" => "hello Pi", "systemPrompt" => prompt}
    PiExtension.run("before_agent_start", event, %{}, context.tools_env)["result"]
  end

  step "Pi has the prompt command {string}", %{args: ["/" <> name]} = context do
    Mc.ensure(HalC2.Mcp)
    install(context, %{"commands" => [%{"name" => name, "source" => "prompt"}]})
  end

  step "Pi receives the message unchanged and expands {string}",
       %{args: ["/" <> name]} = context do
    assert [%{"message" => message}] = FakeAcp.received_type(context, "prompt")
    assert message == context.sent_text
    assert [^name] = for(%{"expanded" => name} <- FakeAcp.log(context), do: name)
    context
  end

  step "HAL-C2's own instructions reach Pi as part of its system prompt", context do
    %{"env" => env} = pi_start(context)
    # The prompt alone changes, never the message (`message` would add one).
    result = system_prompt(Map.put(context, :tools_env, env), "You are Pi.")
    assert result == %{"systemPrompt" => "You are Pi.\n\n" <> HalC2.Mcp.instructions()}
    context
  end

  step "a Pi extension adds its own context files and skills to the system prompt", context do
    Map.put(
      context,
      :their_prompt,
      "You are Pi.\n\n# Context files\nTHEIRS.md: use tabs\n\n# Skills\n- deploy: ships it"
    )
  end

  step "a Pi thread starts a turn", context do
    context = with_tools(context)
    Map.put(context, :prompt, system_prompt(context, context.their_prompt)["systemPrompt"])
  end

  step "Pi's system prompt holds both that extension's additions and HAL-C2's instructions",
       context do
    assert context.prompt == context.their_prompt <> "\n\n" <> HalC2.Mcp.instructions()
    # Nor does HAL-C2 replace Pi's prompt on its command line.
    refute "--system-prompt" in pi_start(context)["argv"]
    context
  end
end

defmodule HalC2.Steps.Providers.CodexSession do
  @moduledoc """
  The config a Codex thread runs with (`HalC2.Codex.ThreadRuntime`): the thread id its
  commands see, HAL-C2's MCP servers beside the user's, and how long a new thread waits
  for servers still starting. Codex is the fake app-server, which builds each thread's
  config the way Codex does (`test/support/fake_codex_config.py`): the launch arguments'
  overrides, then the thread's own, a dotted key merging into a table and a table
  replacing one.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- the thread a command belongs to ----------------------------------------------

  # Each thread's id reaches its commands through Codex's thread config, never the
  # app-server's own environment, so it holds however many threads one process serves.
  step "the Codex thread {string} and the Codex thread {string} share one Codex process",
       %{args: [first, second]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.put_settings(%{
        "providers" => %{
          "codex" => %{"launchArgs" => ~s(-c 'shell_environment_policy.set={EDITOR="vim"}')}
        }
      })

    for title <- [first, second], reduce: context do
      context -> World.run_turns(context, title, "codex", ["hello"])
    end
  end

  step "the agent of {string} runs a command in its shell", %{args: [title]} = context do
    context = turn(context, title, "show the environment")
    Map.put(context, :shell_env, shell_env(context, title))
  end

  step "the command's environment names {string} as its thread", %{args: [title]} = context do
    assert context.shell_env["HAL_C2_THREAD_ID"] == World.thread_id(context, title)
    context
  end

  step "the shell environment the user set in Codex's config is kept", context do
    assert context.shell_env["EDITOR"] == "vim"
    context
  end

  # --- HAL-C2's waiting tools -------------------------------------------------------

  step "Codex can call {string} directly, outside Code Mode", %{args: [tool]} = context do
    context = tools_listed(context)
    server = context.tools |> Enum.find(&(tool in &1.tools))
    assert server, "no server has #{tool}: #{inspect(context.tools)}"
    assert server.name == "hal-c2-direct"
    assert "code_mode" in server.omitted
    assert "deferred" in server.omitted
    context
  end

  step "Codex's other HAL-C2 tools stay where they were", context do
    assert %{tools: tools, omitted: []} = Enum.find(context.tools, &(&1.name == "hal-c2"))
    assert "hal_c2_thread_read" in tools
    refute "hal_c2_thread_wait" in tools
    refute "delegate_task" in tools
    context
  end

  step "a wait Codex makes is shown as the thread waiting", context do
    context = turn(context, @thread, ~s(call hal_c2_thread_wait {"threadId": "t2"}))
    assert [%{"toolName" => name}] = tool_items(context, @thread)
    # The name every client shows as a wait (`halC2Tools.ts`, `thread_view/summary.rs`).
    assert name == "hal-c2.hal_c2_thread_wait"
    context
  end

  # --- delegating under Code Mode ---------------------------------------------------

  step "Codex can use Code Mode", context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{"providers" => %{"codex" => %{"launchArgs" => "--enable code_mode"}}})
    |> tools_allowed()
  end

  step "it delegates a long task in wait mode", context do
    task = ~s({"mode": "wait", "task": "Port the parser"})
    context = World.launch_on(context, @thread, "codex", "call delegate_task " <> task)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "one direct tool call returns the result without polling a script", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    refute Enum.any?(items, &(&1["type"] == "command_execution")), inspect(items)

    assert [%{"toolName" => "hal-c2.delegate_task", "output" => output}] =
             tool_items(context, @thread)

    assert output == %{"result" => "delegate_task finished"}
    context
  end

  # --- MCP servers from the launch arguments ----------------------------------------

  step "the Codex instance's launch arguments add the MCP server {string}",
       %{args: [name]} = context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{
      "providers" => %{
        "codex" => %{"launchArgs" => ~s(-c 'mcp_servers.#{name}={command="#{name}-mcp"}')}
      }
    })
    |> tools_allowed()
  end

  step "a Codex thread starts, resumes, forks or is rolled back", context do
    # Starts.
    context = World.run_turns(context, @thread, "codex", ["list your tools", "hello"])
    started = latest_listing(context, @thread)
    # Is rolled back.
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context = turn(context, @thread, "list your tools")
    rolled_back = latest_listing(context, @thread)
    # Resumes: a new app-server opens the thread again.
    restart_app_server(context)
    context = turn(context, @thread, "list your tools")
    resumed = latest_listing(context, @thread)
    # Forks.
    context = World.fork(context, @thread, 1, "fork")
    context = turn(context, "fork", "list your tools")
    forked = latest_listing(context, "fork")

    Map.put(context, :listings, [started, resumed, forked, rolled_back])
  end

  step "Codex has both {string} and HAL-C2's tools", %{args: [name]} = context do
    for listing <- context.listings do
      names = Enum.map(listing, & &1.name)
      assert name in names, inspect(listing)
      assert "hal-c2" in names, inspect(listing)
      assert "hal-c2-direct" in names, inspect(listing)
    end

    context
  end

  # --- MCP servers still starting ---------------------------------------------------

  step "the user has an MCP server that takes five seconds to start", context do
    World.put_os_env("FAKE_CODEX_MCP_STARTUP_MS", ~s({"docs": 5000, "slow": 15000}))

    context
    |> World.fake_providers()
    |> World.put_settings(%{
      "providers" => %{
        "codex" => %{
          "launchArgs" =>
            ~s(-c 'mcp_servers.docs={command="docs-mcp"}' -c 'mcp_servers.slow={command="slow-mcp"}')
        }
      }
    })
  end

  step "a new Codex thread starts its first turn", context do
    context = World.launch_on(context, @thread, "codex", "list your tools")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :first_replies, World.replies(context, @thread))
  end

  step "Codex waits up to ten seconds for it", context do
    start =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/start")
      )

    assert get_in(start, ["in", "params", "config", "mcp_optional_startup_grace_ms"]) == 10_000
    # It waited for "docs", and stopped waiting at ten seconds for the slower one.
    assert "waited 10000 ms for MCP servers" in context.first_replies
    context
  end

  step "the server's tools are in the first turn", context do
    assert Enum.any?(context.first_replies, &String.starts_with?(&1, "docs: "))
    context
  end

  step "a server that takes longer is left out of the first turn and joins a later one",
       context do
    refute Enum.any?(context.first_replies, &String.starts_with?(&1, "slow: "))
    context = turn(context, @thread, "list your tools")
    later = World.replies(context, @thread) -- context.first_replies
    assert Enum.any?(later, &String.starts_with?(&1, "slow: "))
    context
  end

  step "the user can still stop the turn while Codex waits", context do
    hold = Path.join(context.mc.home, "mcp-starting")
    File.write!(hold, "")
    World.put_os_env("FAKE_CODEX_MCP_HOLD_FILE", hold)
    context = World.launch_on(context, "Waiting", "codex", "list your tools")
    World.await_runs(context, "Waiting", ["running"])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Waiting"),
        "runId" => World.latest_run(context, "Waiting")["id"]
      })

    World.await_runs(context, "Waiting", ["interrupted"])
    context
  end

  # --- helpers ----------------------------------------------------------------------

  defp tools_listed(%{tools: _} = context), do: context

  defp tools_listed(context) do
    context = turn(context, @thread, "list your tools")
    Map.put(context, :tools, latest_listing(context, @thread))
  end

  # Sends `text` into an idle thread and waits for its turn to end.
  defp turn(context, title, text) do
    count = length(World.runs(context, title))
    context = World.post_message(context, title, text)
    World.await_value(context, title, &(length(StreamState.list(&1, "run")) > count))
    World.await_idle(context, title)
    context
  end

  defp latest_listing(context, title) do
    assert [_ | _] = found = listings(context, title)
    List.last(found)
  end

  # Each "list your tools" answer in a thread: its servers, their tools, and where each
  # keeps its tools out of.
  defp listings(context, title) do
    context
    |> World.replies(title)
    |> Enum.chunk_while(
      nil,
      fn
        "waited " <> _, nil -> {:cont, []}
        "waited " <> _, acc -> {:cont, Enum.reverse(acc), []}
        line, acc when is_list(acc) -> {:cont, [server(line) | acc]}
        _line, nil -> {:cont, nil}
      end,
      fn
        nil -> {:cont, nil}
        acc -> {:cont, Enum.reverse(acc), nil}
      end
    )
    |> Enum.map(fn servers -> Enum.reject(servers, &is_nil/1) end)
  end

  defp server(line) do
    case Regex.run(~r/^([\w-]+): ([^(]*)((?: \(not in \w+\))*)$/, line) do
      [_, name, tools, omitted] ->
        %{
          name: name,
          tools: tools |> String.split(", ", trim: true) |> Enum.map(&String.trim/1),
          omitted: Regex.scan(~r/not in (\w+)/, omitted) |> Enum.map(&List.last/1)
        }

      nil ->
        nil
    end
  end

  defp tools_allowed(context) do
    Mc.ensure(HalC2.Mcp)
    context
  end

  # Text generation runs `codex mcp list` and then `codex exec`; each takes the launch
  # arguments it accepts, and the fake fails a call given one it does not.
  step "Codex is set to launch with {string}", %{args: [args]} = context do
    context
    |> text_writer(args)
    |> Map.put(:launch_args, OptionParser.split(args))
  end

  step "the MC asks Codex for a thread title or a commit message", context do
    root = World.project(context).root
    assert {:ok, %{"title" => _}} = HalC2.TextGeneration.thread_title(root, "Fix the login bug")

    assert {:ok, %{"subject" => _}} =
             HalC2.TextGeneration.commit_message(root, "main", "M README.md", "diff")

    context
  end

  step "Codex runs with those arguments", context do
    assert [_, _] = calls = World.text_calls(context)

    for %{"argv" => ["exec" | argv]} <- calls,
        do: assert(Enum.take(argv, length(context.launch_args)) == context.launch_args)

    # `mcp list` takes the profile, the one argument of these that decides the servers.
    assert [listing, listing] = mcp_listings(context)
    assert listing == ["--profile", "local", "mcp", "list", "--json"]

    context
  end

  step "the Codex provider instance has launch arguments that configure an MCP server",
       context do
    text_writer(
      context,
      ~s(-c 'mcp_servers.docs.url="http://127.0.0.1:1/mcp"' -c 'mcp_servers.docs.enabled_tools=["search"]')
    )
  end

  step "the MC runs Codex text generation for a title or commit message", context do
    root = World.project(context).root

    Map.put(context, :replies, [
      HalC2.TextGeneration.thread_title(root, "Fix the login bug"),
      HalC2.TextGeneration.commit_message(root, "main", "M README.md", "diff")
    ])
  end

  step "text generation completes without failing on the MCP server launch arguments",
       context do
    assert [{:ok, %{"title" => _}}, {:ok, %{"subject" => _}}] = context.replies

    # The server is listed, so each run switches it off rather than dropping the arguments.
    for %{"argv" => argv} <- World.text_calls(context) do
      assert ~s(mcp_servers.docs.url="http://127.0.0.1:1/mcp") in argv
      assert "mcp_servers.docs.enabled=false" in argv
    end

    context
  end

  # The effort is a turn's own (`turn/start`'s `effort`): changing it alone keeps the
  # app-server and its Codex thread.
  step "a Codex thread with a session running at high effort", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello", %{"modelSelection" => effort("high")})

    World.await_runs(context, @thread, ["completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    Map.put(context, :app_server, HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub))
  end

  step "the user switches the effort to low and sends a message", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => effort("low")
      })

    turn(context, @thread, "again")
  end

  step "the message goes to the same Codex session at low effort", context do
    sent =
      for %{"in" => %{"method" => m} = msg} <- World.provider_log(context, "codex"),
          do: {m, msg["params"]}

    assert [{"thread/start", _}] =
             Enum.filter(sent, &(elem(&1, 0) in ~w(thread/start thread/resume thread/fork)))

    assert [%{"effort" => "high"}, %{"effort" => "low"}] = for({"turn/start", p} <- sent, do: p)

    {_, runtime} = World.codex_runtime(context, @thread)
    assert HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub) == context.app_server
    context
  end

  defp effort(level),
    do: %{
      "instanceId" => "codex",
      "model" => "gpt-6-luna",
      "options" => [%{"id" => "reasoningEffort", "value" => level}]
    }

  # The workspace's Codex configuration is its `.codex/config.toml`, which Codex's
  # `config/read` layers in for the turn's cwd.
  step "the workspace's Codex configuration has model_reasoning_summary set to none",
       context do
    workspace_config(context, ~s(model_reasoning_summary = "none"\n))
  end

  step "the workspace's Codex configuration has no model_reasoning_summary set", context do
    workspace_config(context, ~s(model = "gpt-6-luna"\n))
  end

  step "the workspace's Codex configuration has a configuration that fails to read", context do
    workspace_config(context, "model_reasoning_summary = \"none\n")
  end

  step "Codex is asked for {string} reasoning summaries", %{args: [summary]} = context do
    turn =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    assert get_in(turn, ["in", "params", "summary"]) == summary
    context
  end

  defp workspace_config(context, toml) do
    dir = Path.join(World.project(context).root, ".codex")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "config.toml"), toml)
    context
  end

  # A fork's reply carries the thread's turns unless it asks for none; a history past
  # the 8 MiB the MC reads in one line from Codex never arrives.
  step "a Codex thread whose history is larger than Codex's transport limit", context do
    World.put_env("FAKE_CODEX_HISTORY_BYTES", Integer.to_string(9 * 1024 * 1024))

    context =
      context |> World.fake_providers() |> World.run_turns(@thread, "codex", ["hello", "again"])

    {_, runtime} = World.codex_runtime(context, @thread)
    Map.put(context, :source, runtime.native_thread_id)
  end

  step "the user forks from its last turn", context do
    context = World.fork(context, @thread, 2, "fork")
    assert {:ok, _} = context.reply
    turn(context, "fork", "carry on")
  end

  step "a new thread continues from a fork of Codex's thread", context do
    # The fork carries the source's two runs; its own is the third.
    assert [_, _, %{"status" => "completed", "threadId" => fork}] = World.runs(context, "fork")
    assert fork == World.thread_id(context, "fork")

    fork =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "thread/fork"))

    assert %{"threadId" => source, "excludeTurns" => true} = fork["in"]["params"]
    assert source == context.source

    {_, runtime} = World.codex_runtime(context, "fork")
    assert runtime.native_thread_id not in [nil, context.source]
    context
  end

  # The fake's "fill the context" turn compacts and then carries on; context put back into
  # it before it ends fills it again (`test/support/fake_codex.py`, `compact()`).
  step "a Codex turn reaches its context limit and Codex compacts the conversation", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    context = World.run_turns(context, @thread, "codex", ["hello"])
    World.post_message(context, @thread, "fill the context")
  end

  step "the turn carries on after compacting", context do
    World.await_value(context, @thread, &(length(StreamState.list(&1, "run")) == 2))
    World.await_idle(context, @thread)
    context
  end

  step "the turn finishes once", context do
    assert [_, %{"status" => "completed"}] = World.runs(context, @thread)
    assert List.last(World.replies(context, @thread)) =~ "carried on after compacting"

    compactions =
      for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
          item["title"] in ["Context compacted", "Compacting context..."],
          do: item

    assert [_] = compactions
    context
  end

  # The fake logs what it reads: the MC's refusal of the turn's `fake/carryOn` is what lets
  # the turn end, so context put back inside the turn would be read before it.
  step "the thread's context is restored after the turn ends, not inside it", context do
    log = for %{"in" => message} <- World.provider_log(context, "codex"), do: message

    carried_on =
      Enum.find_index(log, &match?(%{"id" => "compacted-1"}, &1)) ||
        flunk("the turn never carried on after compacting")

    restored =
      Enum.find_index(log, &match?(%{"method" => "thread/inject_items"}, &1)) ||
        flunk("the context was not put back")

    assert restored > carried_on
    refute Enum.any?(log, &match?(%{"id" => "compacted-2"}, &1))
    context
  end

  defp text_writer(context, launch_args) do
    context = World.text_writers(context, [:codex])

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4-mini"},
      "providers" => %{"codex" => %{"launchArgs" => launch_args}}
    })

    context
  end

  defp mcp_listings(context) do
    case File.read(Path.join(context.mc.home, "text-calls.jsonl.mcp")) do
      {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: JSON.decode!(line)
      _ -> []
    end
  end

  defp tool_items(context, title) do
    for item <- StreamState.list(World.stream(context, title), "turn-item"),
        item["type"] == "dynamic_tool",
        do: item
  end

  defp shell_env(context, title) do
    output =
      for item <- StreamState.list(World.stream(context, title), "turn-item"),
          item["type"] == "command_execution",
          item["output"] =~ "=",
          reduce: nil,
          do: (_ -> item["output"])

    for line <- String.split(output, "\n", trim: true), into: %{} do
      [key, value] = String.split(line, "=", parts: 2)
      {key, value}
    end
  end

  defp restart_app_server(context) do
    {_, runtime} = World.codex_runtime(context, @thread)
    ref = Process.monitor(runtime.conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  # --- an agent's server HAL-C2 stops on purpose ----------------------------------------

  # The fake runs the server as a real process under the MC, with the variables Codex
  # gives its commands (`CODEX_TOOL_CALL_ID`, and the thread's own `HAL_C2_THREAD_ID`),
  # and reports its end as Codex does once it exits.
  step "a Codex thread started a background dev server", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "run a real server in the background")

    World.await_runs(context, @thread, ["completed"])
    assert background_status(context) == "running"
    context
  end

  # The user stops it from Settings → Diagnostics (`server.signalProcess`), as they
  # would a dev server they no longer want.
  step "the user or HAL-C2 intentionally stops that background server", context do
    {:ok, %{"processes" => processes}} = HalC2.Diagnostics.processes()
    server = Enum.find(processes, &(&1["command"] == "sleep 60.5"))
    assert server, "the agent's server is not among the MC's processes"

    assert {:ok, %{"signaled" => true}} =
             HalC2.Diagnostics.signal(%{
               "pid" => server["pid"],
               "startTimeMs" => server["startTimeMs"],
               "signal" => "SIGINT"
             })

    World.await_thread(context, @thread, fn state ->
      StreamState.list(state, "turn-item")
      |> Enum.any?(&(&1["nativeItemRef"]["nativeId"] == "cmd-bg" and &1["status"] != "running"))
    end)

    context
  end

  step "Codex is not woken with a command-crashed notification", context do
    # The runtime has handled Codex's report of the end, and any wake it sent is out.
    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    HalC2.Orchestration.Wake.drain()

    assert background_status(context) != "running"
    assert [%{"status" => "completed"}] = World.runs(context, @thread)

    refute Enum.any?(
             World.provider_log(context, "codex"),
             &(get_in(&1, ["in", "method"]) == "turn/start" and
                 inspect(get_in(&1, ["in", "params", "input"])) =~ "Background command")
           )

    context
  end

  defp background_status(context) do
    context
    |> World.stream(@thread)
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["nativeItemRef"]["nativeId"] == "cmd-bg"))
    |> Map.get("status")
  end

  # --- a shadow home over the instance's CODEX_HOME ---------------------------------------

  # The instance names its home only through its environment, and signs in in a shadow
  # home of its own over it: the fake keeps its rollouts under the CODEX_HOME it runs
  # with, and has each turn's request use 321 output tokens.
  step "a Codex instance specifies CODEX_HOME and uses a shadow home", context do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "custom-codex")
    shadow = Path.join(Mc.tmp_dir(context.mc, "codex-shadows"), "work")
    File.write!(Path.join(home, "config.toml"), ~s(model = "gpt-6-luna"\n))
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_env("FAKE_CODEX_OUTPUT_TOKENS", "321")

    World.merge_settings(%{
      "providerInstances" => %{
        "codex" => %{
          "driver" => "codex",
          "enabled" => true,
          "environment" => [%{"name" => "CODEX_HOME", "value" => home}],
          "config" => %{"shadowHomePath" => shadow}
        }
      }
    })

    Map.merge(context, %{codex_home: home, codex_shadow: shadow})
  end

  step "the user runs a turn and checks usage", context do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    Mc.ensure(HalC2.Usage)
    today = Date.utc_today()

    input = %{
      "sinceDay" => Date.to_iso8601(Date.add(today, -1)),
      "untilDay" => Date.to_iso8601(today),
      "timeZone" => "UTC"
    }

    {{:ok, usage}, context} = World.call(context, "server.getUsageSummary", input)
    Map.put(context, :usage, usage)
  end

  step "the session and usage for that turn come from the configured CODEX_HOME", context do
    # Codex ran in the shadow home, whose sessions are the configured home's.
    assert {:ok, [{"CODEX_HOME", shadow}]} = HalC2.Codex.Home.env("codex")
    assert shadow == context.codex_shadow
    sessions = Path.join(context.codex_home, "sessions")
    assert {:ok, ^sessions} = File.read_link(Path.join(shadow, "sessions"))
    assert [_] = Path.wildcard(Path.join(sessions, "*/*/*/rollout-*.jsonl"))

    real = real_path(sessions)

    assert %{"status" => "ok", "scannedFiles" => 1} =
             Enum.find(
               context.usage["sources"],
               &(&1["fingerprint"]["provider"] == "codex" and
                   &1["fingerprint"]["resolvedHomePath"] == real)
             ) || flunk("Usage did not read #{real}: #{inspect(context.usage["sources"])}")

    assert 321 ==
             Enum.sum(
               for b <- context.usage["buckets"],
                   b["provider"] == "codex",
                   do: b["totals"]["outputTokens"]
             )

    context
  end

  defp real_path(path) do
    {real, 0} = System.cmd("realpath", ["-m", path])
    String.trim(real)
  end

  # --- Cyber Access (#27928) -------------------------------------------------------------

  @daybreak_only "gpt-6-luna-daybreak"

  # GPT-6 Luna offers Standard and both Daybreak programs; its Daybreak-only sibling
  # runs only under Daybreak.
  step "a catalog Codex model advertises Daybreak cyber access programs", context do
    context = World.fake_providers(context)

    models = [
      %{
        "id" => "gpt-6-luna",
        "model" => "gpt-6-luna",
        "displayName" => "GPT-6 Luna",
        "isDefault" => true,
        "availableAccessPrograms" => %{"cyber" => ["standard", "daybreakBlue", "daybreakRed"]}
      },
      %{
        "id" => @daybreak_only,
        "model" => @daybreak_only,
        "displayName" => "GPT-6 Luna Daybreak",
        "isDefault" => false,
        "availableAccessPrograms" => %{"cyber" => ["daybreakBlue", "daybreakRed"]}
      },
      %{"id" => "gpt-5.5", "model" => "gpt-5.5", "displayName" => "GPT-5.5", "isDefault" => false}
    ]

    World.put_os_env("FAKE_CODEX_MODELS", JSON.encode!(models))
    context
  end

  step "the user selects that model for a thread", context do
    selection = %{
      "instanceId" => "codex",
      "model" => "gpt-6-luna",
      "options" => [%{"id" => "cyberAccessProgram", "value" => "daybreakRed"}]
    }

    context = Map.put(context, :providers, codex_models(context))

    context =
      World.launch_on(context, @thread, "codex", "hello", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the model controls offer a Cyber Access choice that defaults to Standard unless Daybreak is configured or required",
       context do
    luna = cyber(context.providers, "gpt-6-luna")
    assert luna["label"] == "Cyber Access"
    assert ids(luna["options"]) == ["standard", "daybreakBlue", "daybreakRed"]
    assert default(luna) == "standard"
    # Required: a model that runs only under Daybreak defaults to its first program.
    assert default(cyber(context.providers, @daybreak_only)) == "daybreakBlue"
    assert cyber(context.providers, "gpt-5.5") == nil

    # Configured: Codex's `daybreak = true` makes Daybreak Blue the default.
    World.put_os_env("FAKE_CODEX_CONFIG", JSON.encode!(%{"daybreak" => true}))
    assert default(cyber(codex_models(context), "gpt-6-luna")) == "daybreakBlue"
    World.put_os_env("FAKE_CODEX_CONFIG", "")
    assert default(cyber(codex_models(context), "gpt-6-luna")) == "standard"
    context
  end

  step "each started turn sends the selected cyber access program to Codex", context do
    context = turn(context, @thread, "again")
    # A thread that picks nothing sends the model's default.
    plain = "Codex plain"
    selection = %{"instanceId" => "codex", "model" => "gpt-6-luna"}
    context = World.launch_on(context, plain, "codex", "hello", %{"modelSelection" => selection})
    World.await_runs(context, plain, ["completed"])

    # The picked thread's two turns, then the plain thread's one, in that order.
    sent =
      for %{"in" => %{"method" => "turn/start", "params" => params}} <-
            World.provider_log(context, "codex"),
          do: params["cyberAccessProgram"]

    assert sent == ["daybreakRed", "daybreakRed", "standard"]
    context
  end

  step "custom models or API-key logins with cyber access disabled do not show the selector",
       context do
    World.merge_settings(%{"providers" => %{"codex" => %{"customModels" => ["my-codex"]}}})
    models = codex_models(context)
    assert cyber(models, "my-codex") == nil
    # The custom model still borrows the catalog model's other options.
    assert cyber(models, "gpt-6-luna")

    World.put_os_env("FAKE_CODEX_ACCOUNT", "apiKey")
    # An API key with the programs on keeps the choice ...
    assert cyber(codex_models(context), "gpt-6-luna")

    # ... and loses it once Codex's config turns them off.
    World.put_os_env(
      "FAKE_CODEX_CONFIG",
      JSON.encode!(%{"features" => %{"api_key_cyber_access_programs" => false}})
    )

    assert cyber(codex_models(context), "gpt-6-luna") == nil
    context
  end

  # --- resuming a stopped turn ----------------------------------------------------

  # The user stops a turn Codex had taken up, then resumes the thread with nothing new
  # to say: the MC starts a turn with no input on the same Codex thread.
  step "the user resumes a stopped Codex turn whose input was accepted", context do
    context = context |> World.agents() |> World.launch_on("Resumed", "codex", "wait for it")

    World.await_thread(context, "Resumed", fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["startedAt"] != nil))
    end)

    [running] = World.runs(context, "Resumed")
    assert running["startedAt"], "Codex never took the turn up"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Resumed"),
        "runId" => running["id"]
      })

    World.await_runs(context, "Resumed", ["interrupted"])

    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.resume",
        "commandId" => "resume-1",
        "threadId" => World.thread_id(context, "Resumed")
      })

    assert {:ok, _} = reply
    Map.put(context, :stopped_run, running["id"])
  end

  step "Codex continues its saved session with an empty prompt", context do
    World.await_runs(context, "Resumed", ["interrupted", "completed"])
    [_, resumed] = World.runs(context, "Resumed")
    assert resumed["id"] != context.stopped_run
    [first, again] = World.codex_requests(context, "turn/start")
    assert again["threadId"] == first["threadId"]
    assert again["input"] == []
    # No new message from the user shows in the conversation.
    messages = context |> World.stream("Resumed") |> StreamState.list("message")
    shown = for m <- messages, m["role"] == "user", m["text"] != "", do: m["text"]
    assert shown == ["wait for it"]

    assert Enum.any?(
             context |> World.stream("Resumed") |> StreamState.list("turn-item"),
             &(&1["type"] == "notification" and &1["summary"] == "Resumed the stopped turn")
           )

    context
  end

  defp codex_models(context) do
    HalC2.Codex.Provider.load()
    {providers, _} = World.provider_list(context)
    Enum.find(providers, &(&1["instanceId"] == "codex"))["models"]
  end

  defp cyber(models, slug) do
    model = Enum.find(models, &(&1["slug"] == slug))
    assert model, "no model #{slug}"

    Enum.find(
      model["capabilities"]["optionDescriptors"] || [],
      &(&1["id"] == "cyberAccessProgram")
    )
  end

  defp default(descriptor) do
    assert [%{"id" => id}] = Enum.filter(descriptor["options"], & &1["isDefault"])
    assert descriptor["currentValue"] == id
    id
  end

  defp ids(options), do: Enum.map(options, & &1["id"])
end

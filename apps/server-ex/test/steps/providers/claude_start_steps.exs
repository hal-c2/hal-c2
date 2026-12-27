defmodule HalC2.Steps.Providers.ClaudeStart.Proxy do
  @moduledoc false
  # A proxy in front of Anthropic (a CLIProxyAPI hub) with one Claude account. Anthropic's
  # limits answer 429 unless Claude Code is what asks for them.
  @behaviour Plug

  import Plug.Conn

  @usage "https://api.anthropic.com/api/oauth/usage"

  def init(opts), do: opts

  def call(%{request_path: "/v0/management/auth-files"} = conn, _) do
    account = %{"id" => "claude-a", "auth_index" => "0", "provider" => "claude"}
    json(conn, %{"files" => [Map.put(account, "email", "a@example.com")]})
  end

  def call(%{request_path: "/v0/management/api-call"} = conn, _) do
    {:ok, body, conn} = read_body(conn)
    %{"url" => @usage, "header" => headers} = JSON.decode!(body)

    if match?("claude-code/" <> _, headers["User-Agent"]) do
      usage = %{
        "five_hour" => %{"utilization" => 40, "resets_at" => "2099-09-24T15:00:00Z"},
        "seven_day" => %{"utilization" => 60, "resets_at" => "2099-09-28T15:00:00Z"}
      }

      json(conn, %{"status_code" => 200, "body" => JSON.encode!(usage)})
    else
      json(conn, %{"status_code" => 429, "body" => ""})
    end
  end

  defp json(conn, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
  end
end

defmodule HalC2.Steps.Providers.ClaudeStart do
  @moduledoc """
  Steps for how the MC starts Claude, in `features/providers/claude.feature`: the texts it
  writes without a session, the name of a thread's session, the options of a model, a mod
  that waits on its terminal pane, and where and beside what Claude is checked.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.HubSetup
  alias HalC2.Steps.Providers.ClaudeStart.Proxy
  alias HalC2.{TextGeneration, UsageLimitSources}
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude work"

  # --- text generation without a session (upstream #28367) --------------------------------

  step ~r/^Claude writes (?<text>a thread title|a commit message|a pull request's title and body|a branch name)$/,
       %{args: [text]} = context do
    home = Mc.tmp_dir(context.mc, "claude-home")
    World.put_os_env("CLAUDE_CONFIG_DIR", home)
    # The fake then saves a session as Claude does, unless it is told not to.
    World.put_os_env("FAKE_TEXT_SESSIONS", "1")
    dir = Mc.tmp_dir(context.mc, "checkout")

    written =
      case text do
        "a thread title" ->
          TextGeneration.thread_title(dir, "Fix the login form")

        "a commit message" ->
          TextGeneration.commit_message(dir, "main", "M a.txt", "+one")

        "a pull request's title and body" ->
          TextGeneration.pr_content(dir, "main", "login", "Fix it", "a.txt | 1 +", "+one")

        "a branch name" ->
          TextGeneration.branch_name(dir, "Fix the login form")
      end

    assert {:ok, %{} = answer} = written
    assert Enum.all?(Map.values(answer), &(&1 not in [nil, ""]))
    Map.put(context, :claude_home, home)
  end

  step "the user's Claude sessions have no session for that generation", context do
    assert [%{"argv" => ["-p" | _]}] = World.text_calls(context)
    assert Path.wildcard(Path.join(context.claude_home, "projects/**/*.jsonl")) == []
    context
  end

  step "the installed Claude refuses to run without saving its session", context do
    World.put_os_env("FAKE_TEXT_MUST_SAVE", "1")
    context
  end

  step "Claude writes the title", context do
    assert {:ok, %{"title" => title}} = context.title_result
    assert title =~ "claude"
    # Only the run that may save its session got as far as the prompt.
    assert [%{"argv" => argv}] = World.text_calls(context)
    refute "--no-session-persistence" in argv
    context
  end

  # --- the name of a thread's session (upstream #28910) -----------------------------------

  step ~r/^a thread titled "(?<title>Fix the login form)"$/, %{args: [title]} = context do
    names = Path.join(context.mc.home, "claude-names.jsonl")
    World.put_os_env("FAKE_CLAUDE_NAMES", names)
    context |> World.fake_providers() |> Map.merge(%{titled: title, claude_names: names})
  end

  step "the thread's first Claude turn starts", context do
    context = World.launch_on(context, context.titled, "claudeAgent", "hello")
    World.await_runs(context, context.titled, ["completed"])
    context
  end

  step "Claude's session is listed as {string}", %{args: [title]} = context do
    assert [%{"title" => ^title}] = json_lines(context.claude_names)
    context
  end

  step "Claude makes no request of its own to name the session", context do
    assert [%{"asked" => false}] = json_lines(context.claude_names)
    context
  end

  # --- the limits through a proxy (upstream #12069) ---------------------------------------

  step "Claude is signed in with a subscription through a proxy that forwards only Claude Code's requests",
       context do
    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Bandit, plug: Proxy, port: 0, ip: :loopback}, id: :claude_proxy)
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {_id, context} = HubSetup.add_hub(context, "http://127.0.0.1:#{port}")
    context
  end

  step "Claude shows its session and weekly windows", context do
    :ok = UsageLimitSources.refresh()

    assert [%{"accounts" => [%{"driver" => "claudeAgent", "usageLimits" => limits}]}] =
             UsageLimitSources.current()

    assert [%{"kind" => "session", "usedPercent" => 40}, %{"kind" => "weekly"} = weekly] =
             Enum.sort_by(limits["windows"], & &1["kind"])

    assert weekly["usedPercent"] == 60
    context
  end

  # --- a mod's terminal pane (upstream #24320) --------------------------------------------

  step "a Claude Code mod that asks for its terminal pane before a Bash call", context do
    World.fake_providers(context)
  end

  step ~r/^the agent runs "(?<command>rm -r build)"$/, %{args: [command]} = context do
    World.launch_on(context, @thread, "claudeAgent", "mod pane run: " <> command)
  end

  step "the turn fails naming the mod and how to continue without it", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert [%{"class" => "provider_error", "message" => message}] =
             for(
               %{"failure" => failure} <- HalC2.StreamState.list(state, "turn-item"),
               do: failure
             )

    assert message =~ ~s(The Claude Code mod "blast-radius" is waiting for input)
    assert message =~ "Disable the mod for sessions run from HAL-C2, or run the task in"
    context
  end

  step "the next message starts a fresh Claude session rather than the stopped one", context do
    assert [%{"pid" => stopped}] = sessions(context)
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["failed", "completed"])
    assert [_, %{"pid" => fresh}] = sessions(context)
    assert fresh != stopped
    refute File.dir?("/proc/#{stopped}")
    assert "Hello from claude" in World.replies(context, @thread)
    context
  end

  # The processes started for a turn, oldest first, without the MC's checks.
  defp sessions(context) do
    for %{"argv" => argv} = start <- World.provider_log(context, "claude"),
        "--include-partial-messages" in argv,
        do: start
  end

  # --- beside an administrator's managed MCP settings (upstream #18706) -------------------

  step "an administrator installed Claude Code's managed MCP settings on the machine", context do
    context = context |> World.text_writers([:claude]) |> World.fake_providers()
    dir = Mc.tmp_dir(context.mc, "claude-managed")
    managed = Path.join(dir, "managed-mcp.json")
    File.write!(managed, servers("company"))
    World.put_app_env(:claude_managed_settings_path, Path.join(dir, "managed-settings.json"))
    World.put_os_env("FAKE_CLAUDE_MANAGED_MCP", managed)

    home = Mc.tmp_dir(context.mc, "claude-home")
    File.write!(Path.join(home, ".claude.json"), servers("the-users-own"))
    World.put_os_env("CLAUDE_CONFIG_DIR", home)

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
    })

    Map.put(context, :managed_mcp, managed)
  end

  step "the MC checks Claude's status or asks Claude for a thread title", context do
    context = check_claude(context)
    checks = json_lines(context.managed_mcp <> ".log")

    title =
      TextGeneration.thread_title(Mc.tmp_dir(context.mc, "checkout"), "Fix the login form")

    writes = Enum.drop(json_lines(context.managed_mcp <> ".log"), length(checks))
    Map.merge(context, %{title_result: title, claude_checks: checks, claude_writes: writes})
  end

  step "Claude starts and answers", context do
    assert %{"status" => "ready", "version" => "2.1.0"} = claude(context)
    assert {:ok, %{"title" => title}} = context.title_result
    assert title =~ "claude"
    assert [_ | _] = context.claude_checks
    assert [%{"servers" => ["company"]}] = context.claude_writes
    context
  end

  # Neither the ones on this machine nor those of the user's claude.ai account.
  step "the check still starts none of the user's own MCP servers", context do
    for check <- context.claude_checks do
      assert %{"servers" => ["company"], "claudeai" => "false"} = check
    end

    context
  end

  defp servers(name), do: JSON.encode!(%{"mcpServers" => %{name => %{"command" => "true"}}})

  # --- where Claude is checked (upstream #19320) ------------------------------------------

  # The folder the tests run in stands for the home folder the MC was started from.
  step "the claude command refuses to run in the user's home folder", context do
    context = World.fake_providers(context)
    dir = Mc.tmp_dir(context.mc, "wrapper")
    {claude, log} = {Path.join(dir, "claude"), Path.join(dir, "runs")}

    File.write!(claude, """
    #!/bin/sh
    printf '%s\\t%s\\n' "$(pwd -P)" "$*" >> #{sh(log)}
    if [ "$(pwd -P)" = #{sh(File.cwd!())} ]; then
      echo "claude: run me in a project" >&2
      exit 1
    fi
    exec #{sh(context.fakes.claude)} "$@"
    """)

    File.chmod!(claude, 0o755)
    World.put_app_env(:claude_command, [claude])
    Map.put(context, :claude_runs, log)
  end

  step "the MC was started from the home folder", context do
    File.mkdir_p!(HalC2.Paths.state_dir())
    assert {_, 1} = System.cmd(hd(HalC2.Claude.Provider.default_command()), ["--version"])
    File.rm!(context.claude_runs)
    context
  end

  step "Claude's version and capabilities are checked in the MC's state folder", context do
    context = check_claude(context)
    runs = runs(context)
    assert Enum.any?(runs, fn {_, args} -> args == "--version" end)
    assert Enum.any?(runs, fn {_, args} -> args =~ "--input-format stream-json" end)
    assert Enum.uniq(Enum.map(runs, &elem(&1, 0))) == [real(HalC2.Paths.state_dir())]
    context
  end

  step "Claude is shown as ready", context do
    assert %{"status" => "ready", "version" => "2.1.0"} = claude(context)
    context
  end

  step "a thread's session still starts in the thread's folder", context do
    before = length(runs(context))
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    folder = real(World.project(context).root)

    assert [^folder] =
             for(
               {dir, args} <- Enum.drop(runs(context), before),
               args =~ "--include-partial-messages",
               do: dir
             )

    context
  end

  # A folder as the wrapper's `pwd -P` names it.
  defp real(dir) do
    {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
    String.trim(path)
  end

  # The folder and the arguments of each run of the wrapper.
  defp runs(context) do
    for line <- context.claude_runs |> File.read!() |> String.split("\n", trim: true) do
      [dir, args] = String.split(line, "\t")
      {dir, args}
    end
  end

  # The user refreshes the providers, and the MC then reads what Claude can do.
  defp check_claude(context) do
    {%{"providers" => providers}, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    :ok = HalC2.Claude.Provider.load("claudeAgent")
    Map.put(context, :providers, providers)
  end

  defp claude(context), do: Enum.find(context.providers, &(&1["instanceId"] == "claudeAgent"))

  defp json_lines(file),
    do: file |> File.read!() |> HalC2.Test.Jsonl.decode()
end

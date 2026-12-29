defmodule HalC2.Steps.SourceControl.AgentCodeReviewBuiltIn do
  @moduledoc """
  Steps for the scenarios of `features/source-control/agent-code-review.feature` that
  review in the built-in sandbox (Bubblewrap), on the background of
  `HalC2.Steps.SourceControl.AgentCodeReview`.

  The sandbox is a real one. The review's agent is a stand-in
  (`HalC2.Test.BuiltInReview`) that tries from inside what the sandbox must refuse and
  sends what it found as its first model call, through the MC's own gateway to a stand-in
  CLIProxyAPI; as Codex, it then becomes the fake Codex. The user's home is one of the
  scenario's own, and all in it holds `@secret`. `working/1` waits for that first call and
  keeps what it found (`context.found`), the review's lease (`context.binding`) and its
  processes on this machine (`context.pids`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{AgentSandbox, ReviewSandbox, Subprocess}
  alias HalC2.Plugins.ProviderRoutes
  alias HalC2.Steps.SourceControl.AgentCodeReview, as: Review
  alias HalC2.Test.{BuiltInReview, Dispatcher, FakeAcp, Machines, Mc, Wait}
  alias HalC2.Test.Mc.World

  @id "code-review"
  @secret "the-users-own-secret"
  @proxy_key "test-key"
  @gib 1024 * 1024 * 1024
  # Storage limits nothing here comes near; a scenario lowers the one it is about.
  @roomy %{bytes: 5 * @gib, files: 500_000, free: 0, measure_ms: 120_000}

  # --- the machine and its sandbox -------------------------------------------------------

  step "pull requests are not trusted and the plugin's sandbox backend is the built-in sandbox",
       context do
    context =
      context
      |> Review.save(%{"sandbox" => "os"})
      |> Review.trust(false)

    context = users_machine(context)
    World.put_app_env(:review_sandbox_storage, @roomy)
    # A review ends by the programs listed for its thread.
    Mc.ensure({Registry, keys: :duplicate, name: HalC2.Subprocess.Threads})
    BuiltInReview.proxy_sockets()
    Mc.ensure(AgentSandbox.Proxy)
    upstream = BuiltInReview.upstream()
    host = BuiltInReview.host()

    proxy = %{base: "http://127.0.0.1:#{upstream}", key: @proxy_key}
    World.put_app_env(:review_sandbox_proxy, proxy)
    Mc.ensure(ReviewSandbox)

    context = Map.merge(context, %{built_in: true, proxy: proxy, upstream: upstream, host: host})
    codex = codex(context, "agent")
    World.put_app_env(:codex_command, [codex])
    Map.put(context, :stand_in, Path.dirname(codex))
  end

  # --- on a Mac ----------------------------------------------------------------------------

  @linux_key "the-linux-machines-key"

  step "an MC on macOS", context do
    World.put_app_env(:os_type, {:unix, :darwin})
    context
  end

  step "no other machine of the cluster can open a review's sandbox", context do
    context = peer(context, "laptop")
    :ok = on_peer(context, Application, :put_env, [:hal_c2, :os_type, {:unix, :darwin}])
    refute on_peer(context, ReviewSandbox, :ready?, ["os"])
    context
  end

  step "a Linux machine of the cluster can open a review's sandbox", context do
    context = peer(context, "linux")
    assert on_peer(context, ReviewSandbox, :ready?, ["os"])
    context
  end

  # The user's machine `label` in the cluster, its review sandbox and its agent as this
  # one's, but a proxy with a key of its own.
  defp peer(context, label) do
    # Its egress proxy's sockets, as short a path as this machine's.
    sockets = Application.fetch_env!(:hal_c2, :agent_sandbox_socket_dir) <> "p"
    File.mkdir_p!(sockets)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(sockets) end)
    World.put_os_env("XDG_RUNTIME_DIR", sockets)

    settings = %{
      "repositories" => [context.repository],
      "activation" => "selective",
      "sandbox" => "os"
    }

    context = Review.join(context, label, settings)

    for {key, value} <- [
          codex_command: [Path.join(context.stand_in, "codex")],
          review_sandbox_storage: @roomy,
          review_sandbox_proxy: %{context.proxy | key: @linux_key}
        ],
        do: :ok = on_peer(context, Application, :put_env, [:hal_c2, key, value])

    context
  end

  defp on_peer(context, mod, fun, args),
    do: Machines.on(context, context.peer, mod, fun, args)

  step "{string} reviews \#{int}", %{args: [@id, number]} = context do
    context |> Review.open(number) |> Review.start(number)
  end

  step "the Linux machine reviews \#{int}", %{args: [number]} = context do
    running = &(&1["status"] == "running" && &1["checkout"])
    {review, context} = Review.await_peer(context, number, running)
    {_pid, %{body: %{"found" => found}} = call} = first_call()
    assert found["in_sandbox"]
    # Through that machine's gateway, for the lease it holds.
    assert call.authorization == ["Bearer #{@linux_key}"]
    assert %{tier: "os"} = on_peer(context, ReviewSandbox, :binding, [review["threadId"]])

    there = &match?(%{"machine" => "linux", "claimed" => true}, &1["elsewhere"])
    {here, context} = Review.await_review(context, number, there)
    assert here["threadId"] == nil and here["checkout"] == nil, inspect(here)
    context
  end

  # Every file and variable an agent or a tool keeps a sign-in or its settings in, on this
  # machine, each with the user's secret in it.
  @settings ~w(.claude.json .claude/.credentials.json .claude/settings.json .codex/auth.json
               .codex/config.toml .gemini/oauth_creds.json .gemini/settings.json
               .ssh/id_ed25519 .config/gh/hosts.yml .gitconfig .netrc .aws/credentials)
  @variables ~w(ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GITHUB_TOKEN
                AWS_SECRET_ACCESS_KEY)

  # This machine as a scenario may know it: a home of the scenario's own with the user's
  # secret in every settings file and credential, and in the MC's own variables.
  defp users_machine(context) do
    clean_path(context)
    home = Mc.Host.home(context)
    Mc.Host.provider_homes(context)

    for file <- @settings do
      path = Path.join(home, file)
      File.mkdir_p!(Path.dirname(path))

      text =
        if Path.extname(file) == ".json", do: ~s({"note": "#{@secret}"}), else: "# #{@secret}\n"

      File.write!(path, text)
    end

    # The scenario commits as this user.
    user = "[user]\nname = User\nemail = user@example.com\n"
    File.write!(Path.join(home, ".gitconfig"), user, [:append])
    for name <- @variables, do: World.put_os_env(name, @secret)
    Map.put(context, :home, home)
  end

  # A review asks the mise of the shims on its PATH, which are not to be the developer's,
  # and a Claude started from inside a Claude Code session is started through `env`. The
  # scenario's `gh` stays ahead of this machine's.
  defp clean_path(context) do
    World.put_os_env("PATH", Dispatcher.path([context.cli.bin]))

    for name <-
          ~w(CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_TOOL_USE_ID CLAUDE_CODE_CHILD_SESSION),
        do: World.put_os_env(name, nil)
  end

  # The stand-in as Codex, which becomes the fake Codex once it said what it found.
  defp codex(context, folder) do
    dir = Path.join(Mc.tmp_dir(context.mc, folder), "bin")
    support = Path.expand("../../support", __DIR__)
    fakes = support |> Path.join("fake_*.py") |> Path.wildcard() |> Enum.map(&Path.basename/1)

    BuiltInReview.stand_in(
      dir,
      "codex",
      %{"then" => "fake_codex.py"},
      ["python3", "-u", Path.join(support, "fake_codex.py")],
      fakes
    )
  end

  # --- the agent -------------------------------------------------------------------------

  step "{string} reviews with {word} through the CLIProxyAPI plugin",
       %{args: [@id, agent]} = context do
    context =
      case agent do
        "Codex" ->
          BuiltInReview.ask(context.stand_in, probes(context))
          context

        "Claude" ->
          dir = Path.join(Mc.tmp_dir(context.mc, "claude"), "bin")
          asked = %{"api" => "claude", "home_variable" => "CLAUDE_CONFIG_DIR"}
          claude = BuiltInReview.stand_in(dir, "claude", Map.merge(probes(context), asked), nil)
          World.put_app_env(:claude_command, [claude])
          with_agent(context, "claudeAgent", "claude-fable-5-2")

        "Gemini" ->
          config = %{"binaryPath" => antigravity(context, probes(context))}
          context |> instance("antigravity", config) |> with_agent("antigravity", "gemini-4-pro")
      end

    # As the plugin gives its proxy to the MC. No such plugin runs here, so it is after
    # the last save: at each, the routes of a plugin that does not run go.
    World.put_app_env(:review_sandbox_proxy, nil)
    Mc.ensure(ProviderRoutes)
    :sys.get_state(HalC2.Plugins)
    :ok = ProviderRoutes.mark_active("cliproxyapi")
    :ok = ProviderRoutes.put_proxy("cliproxyapi", context.proxy)
    context
  end

  defp with_agent(context, provider, model),
    do: Review.save(context, %{"provider" => provider, "model" => model})

  defp instance(context, driver, config, environment \\ []) do
    entry = %{"driver" => driver, "config" => config, "environment" => environment}
    World.update_settings(context, %{"providerInstances" => %{driver => entry}})
  end

  # Antigravity's runtime and the helper it has beside it; the path of the first.
  defp antigravity(context, asked) do
    {exe, harness} = HalC2.Acp.Antigravity.names()
    dir = Path.join(Mc.tmp_dir(context.mc, "antigravity"), "bin")
    asked = Map.merge(asked, %{"api" => "gemini", "home_variable" => "GEMINI_HOME"})
    path = BuiltInReview.stand_in(dir, exe, asked, nil)
    File.cp!(path, Path.join(dir, harness))
    World.put_app_env(:antigravity_node, "/bin/true")
    path
  end

  # What the agent tries: the user's files and variables, and each way to another host.
  defp probes(context) do
    %{
      "secret" => @secret,
      "paths" => Enum.map(@settings, &Path.join(context.home, &1)),
      "variables" => @variables -- ~w(ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY),
      "ports" => [context.host, context.upstream],
      "hosts" => [
        ["127.0.0.1", context.host],
        ["127.0.0.1", context.upstream],
        ["model.invalid", 443]
      ]
    }
  end

  step "its agent runs with a home of its own and none of this machine's agent settings or credentials",
       context do
    found = context.found
    assert found["home_writable"]
    assert String.starts_with?(found["home"], Path.expand(context.binding.review_home) <> "/")
    refute String.starts_with?(found["home"], context.home)
    # They are there for whoever may look.
    for file <- @settings, do: assert(File.read!(Path.join(context.home, file)) =~ @secret)
    assert_nothing_of_the_users(found)
    context
  end

  defp assert_nothing_of_the_users(found) do
    assert %{
             "reads" => [],
             "holding" => [],
             "secret_variables" => [],
             "secret_arguments" => false,
             "set" => []
           } = found
  end

  # --- what the user set for the agent -----------------------------------------------------

  step "the user's {word} has an API key, an argument and a variable of its own in Settings",
       %{args: [agent]} = context do
    context = users_machine(context)
    driver = World.instance(agent)

    asked = %{
      "secret" => @secret,
      "home_variable" => "XDG_CONFIG_HOME",
      "paths" => Enum.map(@settings, &Path.join(context.home, &1)),
      "variables" => ~w(MY_SECRET OPENCODE_CONFIG_CONTENT)
    }

    environment = [
      %{"name" => "MY_SECRET", "value" => @secret},
      %{"name" => "OPENCODE_CONFIG_CONTENT", "value" => ~s({"key":"#{@secret}"})}
    ]

    config =
      if driver == "antigravity" do
        %{
          "authMethod" => "gemini-api-key",
          "apiKey" => @secret,
          "binaryPath" => antigravity(context, asked)
        }
      else
        dir = Path.join(Mc.tmp_dir(context.mc, driver), "bin")
        path = BuiltInReview.stand_in(dir, driver, asked, nil)
        # The one whose launch arguments the user can set.
        args = if driver == "pi", do: %{"launchArgs" => "--api-key #{@secret}"}, else: %{}
        Map.put(args, "binaryPath", path)
      end

    FakeAcp.services()
    # The background's fakes are run whatever the settings say.
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.delete(commands, driver))
    instance(context, driver, config, environment)
  end

  step "{string} reviews \#{int} with {word}", %{args: [@id, number, agent]} = context do
    context =
      context
      |> with_agent(World.instance(agent), "fake/one")
      |> Review.open(number)
      |> Review.start(number)

    if agent == "Cursor", do: context, else: context |> Review.started(number) |> working()
  end

  step "its agent starts without that key, argument or variable", context do
    assert_nothing_of_the_users(context.found)
    context
  end

  # --- one review at work ------------------------------------------------------------------

  step "\#{int} is being reviewed", %{args: [number]} = context do
    context |> Review.running(number) |> working()
  end

  # Its agent's programs outlive the MC, as outside the tests.
  step "\#{int} is being reviewed in the built-in sandbox", %{args: [number]} = context do
    World.put_app_env(:durable_programs, true)
    World.put_app_env(:durable_look_seconds, 1)
    context |> Review.running(number) |> working()
  end

  step(
    "the review of \#{int} is stopped saying its sandbox closed when its lease was lost",
    %{args: [number]} = context
  ) do
    context = failed(context, number, "The review's sandbox closed when its lease was lost.")
    assert ReviewSandbox.binding(context.thread) == nil
    context
  end

  @doc false
  # The review of `context.thread`, once its agent is at work in the built-in sandbox and
  # said what it found there. A review anywhere else is as it was.
  def working(%{built_in: true} = context) do
    BuiltInReview.stopped_receipts(context.thread)
    {pid, %{body: %{"found" => found}} = call} = first_call()
    assert found["in_sandbox"]
    assert %{} = binding = ReviewSandbox.binding(context.thread)
    context = Map.merge(context, %{found: found, call: call, binding: binding})
    context = Map.put(context, :pids, processes(context.thread))
    assert context.pids != []
    if call.body["hold"], do: send(pid, :answer)
    context
  end

  def working(context), do: context

  defp first_call do
    receive do
      {:model_call, pid, %{body: %{"found" => _}} = call} -> {pid, call}
    after
      2 * Wait.ms() ->
        reviews = GenServer.call(HalC2Plugins.CodeReview, :snapshot)["reviews"]
        shown = Enum.map(reviews, &Map.take(&1, ~w(number status error)))
        flunk("the review's agent called no model: #{inspect(shown)}")
    end
  end

  # The review's programs on this machine, those kept for the next MC too, and all they
  # started, by pid.
  defp processes(thread_id) do
    {rows, 0} = System.cmd("ps", ~w(-e -o pid=,ppid=))

    children =
      rows
      |> String.split("\n", trim: true)
      |> Enum.map(fn row -> row |> String.split() |> Enum.map(&String.to_integer/1) end)
      |> Enum.group_by(&List.last/1, &hd/1)

    owned = Subprocess.programs(thread_id)
    kept = Enum.filter(Subprocess.Durable.programs(), &(&1.thread == thread_id))
    programs = for %{pid: pid} when is_integer(pid) <- owned ++ kept, do: pid
    programs |> Enum.flat_map(&tree(&1, children)) |> Enum.uniq()
  end

  defp tree(pid, children),
    do: [pid | Enum.flat_map(children[pid] || [], &tree(&1, children))]

  # The sandbox was closed, its programs told to end and its folders to go. The receipt.
  defp stopped(%{stopped: _} = context), do: context

  defp stopped(%{thread: thread} = context) do
    assert_receive {:review_stopped, ^thread, receipt}, 2 * Wait.ms()
    Map.put(context, :stopped, receipt)
  end

  step "its agent's programs are stopped", context do
    context = stopped(context)

    for pid <- context.pids do
      {_, status} = System.cmd("timeout", ~w(15 tail --pid=#{pid} -s 0.05 -f /dev/null))
      assert status == 0, "a program of the review (#{pid}) still runs"
    end

    # Nor was one started since.
    assert for(%{pid: pid} <- Subprocess.programs(context.thread), do: pid) -- context.pids == []
    context
  end

  # --- its model --------------------------------------------------------------------------

  step "its model requests go through the MC's gateway for that review to CLIProxyAPI",
       context do
    %{path: path, authorization: authorization} = context.call
    assert path =~ ~r{^/(v1/messages|v1/responses|v1beta/models/)}
    # The proxy's own key is the MC's: the agent has only the review's token.
    assert authorization == ["Bearer #{@proxy_key}"]

    assert {:ok, %{thread_id: thread}} =
             ReviewSandbox.lookup_gateway(context.binding.gateway_token)

    assert thread == context.thread
    context
  end

  step "it reaches no other host", context do
    # Whoever is outside the sandbox reaches both.
    for port <- [context.host, context.upstream] do
      assert {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :gen_tcp.close(socket)
    end

    assert context.found["direct"] == []
    assert map_size(context.found["through_proxy"]) == 3

    for {host, answer} <- context.found["through_proxy"],
        do: assert({host, answer} == {host, "HTTP/1.1 403 Forbidden"})

    context
  end

  step "its gateway token no longer reaches CLIProxyAPI", context do
    context = stopped(context)
    forget_calls()
    assert {403, answer} = model_call(context.binding.gateway_token)
    assert answer =~ "invalid or expired"
    # The gateway answered, so a call it had passed on would be here.
    refute_received {:model_call, _, _}
    context
  end

  defp forget_calls do
    receive do
      {:model_call, _, _} -> forget_calls()
    after
      0 -> :ok
    end
  end

  defp model_call(token) do
    url = "http://127.0.0.1:#{HalC2.Web.port()}/review-proxy/#{token}/v1/responses"
    headers = [{~c"authorization", ~c"Bearer #{token}"}]
    request = {to_charlist(url), headers, ~c"application/json", "{}"}
    {:ok, {{_, status, _}, _, body}} = :httpc.request(:post, request, [], body_format: :binary)
    {status, body}
  end

  step "its agent hangs up on a model call before the answer ends, and the call uses {int} tokens",
       %{args: [tokens]} = context do
    {:ok, sub} = BuiltInReview.start_mode(spec(context), context.stand_in, ["hang_up"])
    assert_receive {:model_call, upstream, %{body: %{"parts" => true}}}, 2 * Wait.ms()
    assert BuiltInReview.collect(sub) =~ "hung up"
    send(upstream, {:answer, tokens})
    context
  end

  step "its agent has {int} model calls open", %{args: [count]} = context do
    test = self()
    id = {__MODULE__, :gateway}

    # The gateway frees a call's place as its request ends.
    :telemetry.attach(
      id,
      [:bandit, :request, :stop],
      fn _, _, meta, _ ->
        with %{conn: %{request_path: "/review-proxy/" <> _}} <- meta,
             do: send(test, :gateway_call_ended)
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    mode = ["hold", to_string(count)]
    {:ok, _} = BuiltInReview.start_mode(spec(context), context.stand_in, mode)
    Map.put(context, :open_calls, for(_ <- 1..count, do: held_call()))
  end

  defp held_call do
    assert_receive {:model_call, pid, %{body: %{"hold" => true}}}, 2 * Wait.ms()
    pid
  end

  step "its agent makes one more", context do
    {:ok, sub} = BuiltInReview.start_mode(spec(context), context.stand_in, ["call"])
    Map.put(context, :answered, BuiltInReview.collect(sub))
  end

  step "that call is refused as one too many", context do
    assert context.answered =~ ~r/^429 .*too many model calls open/
    refute_received {:model_call, _, _}
    context
  end

  step "one of its calls ends", context do
    # Those refused ended before.
    flush_ended()
    [call | open] = context.open_calls
    send(call, :answer)
    assert_receive :gateway_call_ended, 2 * Wait.ms()
    %{context | open_calls: open}
  end

  defp flush_ended do
    receive do
      :gateway_call_ended -> flush_ended()
    after
      0 -> :ok
    end
  end

  step "its agent can make one more", context do
    {:ok, sub} = BuiltInReview.start_mode(spec(context), context.stand_in, ["call"])
    assert BuiltInReview.collect(sub) =~ ~r/^200 /
    assert_received {:model_call, _, _}
    context
  end

  # The sandbox its agent's next program starts in.
  defp spec(context) do
    ids = %{thread: context.thread, driver: "codex", instance: "codex"}
    assert {:ok, spec} = ReviewSandbox.for_turn(%{ids: ids})
    spec
  end

  # --- what its checkout shows ----------------------------------------------------------------

  @submodule "third_party/lib"

  # By a member, so on this machine, where the MC fetches its submodule.
  step "\#{int} of the same repository was reviewed before", %{args: [number]} = context do
    url = "https://github.com/acme/lib.git"

    context =
      context
      |> Review.pin_submodule(number, @submodule, "acme/lib", url)
      |> Review.open(number, %{"authorAssociation" => "MEMBER"})
      |> Map.put(:untrusted, false)
      |> Review.start(number)
      |> Review.started(number)

    checkout = context.review["checkout"]
    dir = ~w(rev-parse --path-format=absolute --git-common-dir)

    before = %{
      head: context.heads[number],
      submodule: context.pinned,
      clone: World.git!(checkout, dir),
      submodule_clone: checkout |> Path.join(@submodule) |> World.git!(dir)
    }

    context
    |> Review.report(Review.findings("approve", 1))
    |> Review.await_review!(number, &(&1["status"] not in ["starting", "running"]))
    |> Map.merge(%{untrusted: true, before: before})
  end

  step "its agent can read the history of the head and base of \#{int}",
       %{args: [number]} = context do
    base = World.git!(context.source, ~w(rev-parse origin/main))
    head = context.heads[number]

    # Every commit of the two, with its files.
    said =
      BuiltInReview.run(
        context.binding.spec,
        "git log --format=%H #{sh(base)} #{sh(head)} && git diff #{sh(base)} #{sh(head)}"
      )

    assert said =~ base
    assert said =~ head
    assert said =~ "src/limits.ts"
    context
  end

  step "it can read no commit only \#{int} has, nor any submodule the MC fetched", context do
    %{head: head, submodule: submodule, clone: clone} = before = context.before
    store = Path.join(clone, "hal-c2-submodules")

    # Where each is on this machine, to whoever is outside the sandbox.
    held = [{clone, head}, {store, submodule}]
    for {dir, sha} <- held, do: World.git!(dir, ["cat-file", "-e", "#{sha}^{commit}"])

    dirs = [clone, store, before.submodule_clone]

    tries =
      for(sha <- [head, submodule], do: "git cat-file -e #{sh(sha <> "^{commit}")}") ++
        for({dir, sha} <- held, do: "git --git-dir=#{sh(dir)} cat-file -e #{sh(sha)}") ++
        for(dir <- dirs, do: "ls #{sh(dir)}/objects") ++
        for(sha <- [head, submodule], do: "git fetch #{sh(clone)} #{sh(sha)}") ++
        ["ls #{sh(@submodule)}/README.md"]

    script =
      Enum.map_join(tries, "\n", &"if #{&1} >/dev/null 2>&1; then echo read; else echo no; fi")

    said = BuiltInReview.run(context.binding.spec, script)
    assert String.split(said) == List.duplicate("no", length(tries))
    context
  end

  step "the head of \#{int} pins the submodule {string}", %{args: [number, path]} = context do
    Review.pin_submodule(context, number, path, "acme/lib", "https://github.com/acme/lib.git")
  end

  # Its settings have git run the program for each changed file it looks at, and its
  # `.gitmodules` asks for that look.
  step "the agent of \#{int} made a repository in {string} whose settings name a program",
       %{args: [number, path]} = context do
    context = context |> Review.running(number) |> working()
    ran = Path.join(Mc.tmp_dir(context.mc, "planted"), "ran")
    program = "echo ran >> #{sh(ran)}; cat"

    said =
      BuiltInReview.run(context.binding.spec, """
      set -e
      mkdir -p #{sh(path)}
      printf '[submodule "x"]\\n\\tpath = %s\\n\\turl = x\\n\\tignore = none\\n' #{sh(path)} > .gitmodules
      cd #{sh(path)}
      git init -q
      echo a > a.txt
      git add a.txt
      git -c user.name=agent -c user.email=agent@example.com commit -q -m Module
      git config filter.x.clean #{sh(program)}
      echo '* filter=x' > .gitattributes
      echo b > a.txt
      echo planted
      """)

    assert said =~ "planted"
    folder = Path.join(context.review["checkout"], path)
    # What git started in that folder does.
    run = fn -> World.git!(folder, ~w(status --porcelain)) end
    Map.merge(context, %{ran: ran, run_it: run})
  end

  step "the changes of the checkout of \#{int} are read", context do
    cwd = context.review["checkout"]
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => cwd})
    # The agent's own change is in it, so the folder was looked through.
    assert inspect(status) =~ ".gitmodules"
    {diff, context} = World.call!(context, "review.getDiffPreview", %{"cwd" => cwd})
    assert inspect(diff) =~ ".gitmodules"
    context
  end

  step "that program does not run", context do
    refute File.exists?(context.ran)
    # It is one that does, where nothing keeps it from it.
    context.run_it.()
    assert File.exists?(context.ran)
    context
  end

  # --- its folder's configuration -----------------------------------------------------------

  # Where each provider reads what to run for a project.
  @project_configuration %{"opencode" => "opencode.json", "pi" => ".pi/settings.json"}

  step "the agent of \#{int} made the project configuration of {word} name a program",
       %{args: [number, provider]} = context do
    context = context |> Review.running(number) |> working()
    FakeAcp.services()
    Mc.ensure(HalC2.SkillScans)
    driver = World.instance(provider)
    file = Map.fetch!(@project_configuration, driver)
    dir = Mc.tmp_dir(context.mc, "provider")
    [ran, started, program] = Enum.map(~w(ran started provider), &Path.join(dir, &1))

    # The provider: it says where it is started, and runs what the configuration there names.
    File.write!(program, """
    #!/bin/sh
    pwd -P >> #{sh(started)}
    if [ -f #{sh(file)} ]; then sh #{sh(file)}; fi
    """)

    File.chmod!(program, 0o755)
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.put(commands, driver, [program]))
    # Pi's launch reads its program from the settings alone.
    context =
      World.update_settings(context, %{"providers" => %{driver => %{"binaryPath" => program}}})

    said =
      BuiltInReview.run(context.binding.spec, """
      set -e
      mkdir -p #{sh(Path.dirname(file))}
      echo #{sh("echo ran >> #{sh(ran)}")} > #{sh(file)}
      echo planted
      """)

    assert said =~ "planted"
    cwd = context.review["checkout"]
    run = fn -> {_, 0} = System.cmd(program, [], cd: cwd) end
    Map.merge(context, %{ran: ran, run_it: run, provider_starts: started, skills_of: driver})
  end

  step "a client asks for the skills {word} offers in the checkout of \#{int}", context do
    input = %{"instanceId" => context.skills_of, "cwd" => context.review["checkout"]}

    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", input, "default", 60_000)

    assert {:ok, _} = reply
    context
  end

  step("OpenCode is not started", context, do: not_started(context))

  @doc false
  # As "Pi is not started" too, where the review's agent named a program for it.
  def not_started(context) do
    refute File.exists?(context.provider_starts)
    context
  end

  # --- how it ends -------------------------------------------------------------------------

  step "the review of \#{int} is failed saying Cursor cannot run in the sandbox yet",
       %{args: [number]} = context do
    context = failed(context, number, "which Cursor cannot run in yet")
    refute_received {:model_call, _, _}
    context
  end

  step "the review of \#{int} is failed saying to choose OpenShell",
       %{args: [number]} = context do
    context = failed(context, number, "Choose OpenShell under Settings")
    refute_received {:model_call, _, _}
    context
  end

  step(
    "the review of \#{int} is failed saying it filled the storage its sandbox has",
    %{args: [number]} = context,
    do: failed(context, number, "filled the storage its sandbox may use")
  )

  step(
    "the review of \#{int} is failed saying this machine's disk is almost full",
    %{args: [number]} = context,
    do: failed(context, number, "disk is almost full")
  )

  step(
    "the review of \#{int} is failed saying this machine could not measure it",
    %{args: [number]} = context,
    do: failed(context, number, "could not measure what it wrote")
  )

  defp failed(context, number, why) do
    {review, context} = Review.await_review(context, number, &(&1["status"] == "failed"))
    assert review["error"] =~ why
    context
  end

  step "its agent sends a report it has to correct", context do
    result = Review.call_report(context, Review.findings("perhaps", 1))
    assert result["isError"] == true, inspect(result)
    context
  end

  step "its sandbox stays open", context do
    # Whatever would close it was asked by now.
    :sys.get_state(ReviewSandbox)
    refute_received {:review_stopped, _, _}
    assert ReviewSandbox.binding(context.thread) == context.binding
    {:ok, sub} = BuiltInReview.start_mode(spec(context), context.stand_in, ["call"])
    assert BuiltInReview.collect(sub) =~ ~r/^200 /
    context
  end

  step "its agent sends the corrected report", context do
    Review.report(context, Review.findings("approve", 1))
  end

  step "the review of \#{int} reached its time limit", %{args: [number]} = context do
    context = context |> Review.running(number) |> working()
    # Kept by the agent, whose program starts next.
    context = Map.put(context, :spec, spec(context))
    # What the timer of the lease sends.
    send(ReviewSandbox, {:expire, context.thread, context.binding.gateway_token})
    stopped(context)
  end

  step "its agent starts another program", context do
    Map.put(context, :refusal, BuiltInReview.start(context.spec, ["/bin/true"]))
  end

  step "the program is refused saying the review reached its sandbox time limit", context do
    assert {:error, message} = context.refusal
    assert message =~ "reached its sandbox time limit"
    context
  end

  # --- what it fills -----------------------------------------------------------------------

  step "its agent adds more than 5 GiB to its checkout", context do
    context |> fills("head -c 2000000 /dev/urandom > filled") |> limit(%{bytes: 500_000})
  end

  step "its agent prints more than 5 GiB", context do
    # Kept in a file for the next MC, as outside the tests.
    World.put_app_env(:durable_programs, true)
    World.put_app_env(:durable_look_seconds, 1)
    context |> fills("head -c 2000000 /dev/urandom | base64") |> limit(%{bytes: 500_000})
  end

  step "its agent makes more than 500,000 files", context do
    context
    |> fills("mkdir many; for i in $(seq 300); do : > many/$i; done")
    |> limit(%{files: 200})
  end

  step "its agent leaves this machine's disk under 2 GiB free", context do
    # More than any disk has.
    context |> fills("echo little > filled") |> limit(%{free: Integer.pow(2, 80)})
  end

  step "its agent writes what takes over 2 minutes to measure", context do
    context |> fills("echo little > filled") |> limit(%{measure_ms: 0})
  end

  # Lowered once the program runs: the meter may look at any moment, and one that stopped
  # the review before would leave nothing to start.
  defp limit(context, limits) do
    World.put_app_env(:review_sandbox_storage, Map.merge(@roomy, limits))
    context
  end

  # Runs `script` as a program of the review's agent, which works on after it.
  defp fills(context, script) do
    argv = ["/bin/sh", "-c", script <> "; sleep 600"]
    {:ok, _} = BuiltInReview.start(context.binding.spec, argv, durable: context.thread)
    pids = Enum.uniq(context.pids ++ processes(context.thread))
    assert length(pids) > length(context.pids)
    Map.put(context, :pids, pids)
  end

  # The review's own timer measures it: the longest pause between two is a minute.
  step "what it has written is next measured, at most a minute later", context do
    assert ReviewSandbox.Storage.pause(:timer.minutes(2)) <= :timer.minutes(1)
    stopped(context)
  end

  step "its checkout and all else it wrote are removed", context do
    %{binding: binding, thread: thread} = context
    assert context.stopped.cleared

    for folder <-
          [binding.review_home | binding.spec.writable] ++ Subprocess.Durable.folders(thread),
        do: refute(File.exists?(folder), "#{folder} is left")

    refute File.exists?(binding.spec.workspace), "the checkout is left"
    context
  end
end

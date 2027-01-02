defmodule HalC2.OpenShell.ReviewTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # Review sandboxes (#1412) against the fake gateway, whose sandbox is a directory
  # here (`HalC2.Test.FakeSandbox`). The app env's `:home` names the MC.
  use ExUnit.Case, async: false

  alias HalC2.OpenShell
  alias HalC2.OpenShell.{Broker, Review}
  alias HalC2.Test.{FakeOpenShell, FakeSandbox}

  @moduletag :tmp_dir
  @thread "Review-Thread-1"

  setup %{tmp_dir: dir} = context do
    FakeOpenShell.put_env(
      home: Path.join(dir, "mc"),
      service_user_home: Path.join(dir, "user"),
      service_platform: {:unix, :linux},
      openshell_broker: [host: "127.0.0.1", bind: "127.0.0.1", ips: ["127.0.0.1"]]
    )

    key = System.get_env("OPENAI_API_KEY")
    System.put_env("OPENAI_API_KEY", "sk-test-key")

    on_exit(fn ->
      if key, do: System.put_env("OPENAI_API_KEY", key), else: System.delete_env("OPENAI_API_KEY")
    end)

    root = FakeSandbox.root()

    gateway =
      FakeOpenShell.start(
        OpenShell.pki_dir(),
        [notify: self(), exec: FakeSandbox.exec(root, self(), Map.get(context, :sandbox, []))] ++
          Map.get(context, :gateway, [])
      )

    FakeOpenShell.install!(gateway)

    for child <- Map.get(context, :before, []), do: child.(gateway)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Settings)
    start_supervised!(Review)
    # Its first reconcile is done before the test puts sandboxes of its own.
    :sys.get_state(Review)

    %{gateway: gateway, root: root, repo: repo!(dir)}
  end

  # OpenShell 0.1.7 refuses a sandbox name past 19 characters; a thread id is 36.
  test "a review's sandbox name fits the gateway's limit, one per thread" do
    a = Review.name("6A4CB514-2D43-409B-AABC-B77A844BAEA8")
    b = Review.name("6a4cb514-2d43-409b-aabc-b77a844baea9")

    assert String.length(a) <= HalC2.OpenShell.Client.max_name()
    assert a == Review.name("6a4cb514-2d43-409b-aabc-b77a844baea8")
    assert a != b
  end

  # It clears as the gateway's day-old records go (#1883).
  test "the gateway's request limit reads as one that clears, not as a broken sandbox" do
    limit = %{
      status: :resource_exhausted,
      message:
        "caller has reached the durable mutation admission limit; unresolved requests require reconciliation"
    }

    assert Review.why(limit) ==
             "The review hit OpenShell's request limit; this clears within a day."

    assert Review.why(%{status: :invalid_argument, message: "bad"}) ==
             "OpenShell refused the review sandbox: bad"
  end

  test "a review's sandbox holds a checkout at its head made from a bundle, and its key only in a provider",
       %{gateway: g, root: root, repo: repo} do
    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))
    assert name == Review.name("review-thread-1")

    checkout = Path.join(root, "src")
    assert git!(checkout, ["rev-parse", "HEAD"]) == repo.head
    assert File.read!(Path.join(checkout, "change.txt")) == "change\n"
    # A repository of its own: no remote, no hooks, and the bundle gone.
    assert git!(checkout, ["remote"]) == ""
    assert git!(checkout, ["config", "core.hooksPath"]) == "/dev/null"
    refute File.exists?(Path.join(root, "review.bundle"))

    # The key is the provider's; the sandbox's own environment has no credential.
    assert %{^name => %{credentials: %{"OPENAI_API_KEY" => "sk-test-key"}}} =
             FakeOpenShell.providers(g)

    assert_received {:openshell_request, "CreateSandbox", %{spec: spec}}
    assert spec.providers == [name]
    refute Enum.any?(Map.values(spec.environment), &(&1 =~ "sk-test"))

    assert %{workdir: "/review/src", commit: commit, mcp: %{url: url, report: true}} =
             Review.binding(@thread)

    assert commit == repo.head
    assert url =~ ~r"^http://127.0.0.1:\d+/report$"
    assert Review.refusal(@thread, "codex") == nil
  end

  test "a checkout not at the head asked for leaves no sandbox, provider or binding", %{
    gateway: g,
    repo: repo
  } do
    assert {:error, message} = Review.open(%{spec(repo) | head: repo.base})
    assert message =~ "is not at #{repo.base}"
    assert_gone(g)
  end

  @tag gateway: [widen: &__MODULE__.widen/1]
  test "a gateway that widens the review's policy gets no review", %{gateway: g, repo: repo} do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "wider than asked: the gateway adds network rules"
    assert_gone(g)
  end

  @tag gateway: [widen: &__MODULE__.writable_usr/1]
  test "a gateway that lets the review write its programs gets no review", %{
    gateway: g,
    repo: repo
  } do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "wider than asked: the gateway changes the paths it may read or write"
    assert_gone(g)
  end

  @tag gateway: [widen: &__MODULE__.as_root/1]
  test "a gateway that runs the review as another user gets no review", %{gateway: g, repo: repo} do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "wider than asked: the gateway changes the user it runs as"
    assert_gone(g)
  end

  # A first review pulls its image (#1419: 3.4 GB took two minutes), and 0.1.7 answers
  # the create only once the pull is done.
  test "a review waits for its sandbox's image as long as an install does", %{repo: repo} do
    assert {:ok, _} = Review.open(spec(repo))
    assert_received {:openshell_timeout, "CreateSandbox", [timeout]}
    assert grpc_ms(timeout) >= 300_000
  end

  # The gateway waits 10 s for its mutation lock: a call bounded the same runs out of
  # time first whenever another mutation holds it (#1900).
  test "a review waits for its provider longer than the gateway waits for its lock", %{
    repo: repo
  } do
    assert {:ok, _} = Review.open(spec(repo))

    for method <- ["ImportProviderProfiles", "CreateProvider"] do
      assert_received {:openshell_timeout, ^method, [timeout]}
      assert grpc_ms(timeout) >= 30_000
    end
  end

  # One whose answer was lost may have made the provider: the next try finds it.
  test "a review whose setup OpenShell answered too late is tried again and opens", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.lose(g, ~w(GetProviderProfile GetProviderProfile CreateProvider CreateProvider))

    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))
    assert Map.keys(FakeOpenShell.providers(g)) == [name]
    assert Review.binding(@thread)

    for method <- ~w(GetProviderProfile CreateProvider),
        _ <- 1..3,
        do: assert_received({:openshell_request, ^method, _})

    refute_received {:openshell_request, "CreateProvider", _}
  end

  # A listing that fails says nothing about whose the provider is, so it is tried again.
  test "a review whose provider listing OpenShell answered too late is tried again and opens",
       %{gateway: g, repo: repo} do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.lose(g, ~w(CreateProvider ListProviders))

    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))
    assert Map.keys(FakeOpenShell.providers(g)) == [name]
    assert Review.binding(@thread)

    for _ <- 1..3, do: assert_received({:openshell_request, "CreateProvider", _})
    for _ <- 1..2, do: assert_received({:openshell_request, "ListProviders", _})
    refute_received {:openshell_request, "CreateProvider", _}
  end

  # Its provider carries the lease label, so the reaper deletes it.
  test "a review whose setup OpenShell keeps answering too late fails, and stops trying", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.lose(g, List.duplicate("CreateProvider", 4))

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "OpenShell did not answer"
    assert message =~ "Starting the review again may get through."

    for _ <- 1..3, do: assert_received({:openshell_request, "CreateProvider", _})
    refute_received {:openshell_request, "CreateProvider", _}
    refute_received {:openshell_request, "CreateSandbox", _}

    assert [{_, %{labels: %{"halc2.github.io/expires" => _}}}] =
             Map.to_list(FakeOpenShell.providers(g))

    assert Review.binding(@thread) == nil
    assert :ets.lookup(Broker, {:thread, @thread}) == []
  end

  # #2543: two sandboxes made at once, and Podman refused one's overlay mount as busy,
  # which failed the review for good. Its gateway record goes before the next try.
  test "a sandbox Podman refused as busy is made again once its record is gone", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.busy(g, 1)

    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))
    assert Map.keys(FakeOpenShell.sandboxes(g)) == [name]
    assert Review.binding(@thread)
    for _ <- 1..2, do: assert_received({:openshell_request, "CreateSandbox", _})
    refute_received {:openshell_request, "CreateSandbox", _}
  end

  test "a sandbox Podman keeps refusing as busy fails the review, saying to start it again",
       %{gateway: g, repo: repo} do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.busy(g, 3)

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "device or resource busy"
    assert message =~ "Starting the review again may get through."
    for _ <- 1..3, do: assert_received({:openshell_request, "CreateSandbox", _})
    refute_received {:openshell_request, "CreateSandbox", _}
    assert FakeOpenShell.sandboxes(g) == %{}
    assert Review.binding(@thread) == nil
  end

  # #3924: a gateway stalled on its database dropped the command a piece went to. The
  # piece is in the file already, so a try that went on from it would double it, and git
  # would refuse the bundle.
  test "an upload OpenShell dropped is tried again from its first piece, and opens", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    repo = large!(repo)
    dropped = {14, "relay channel dropped"}
    FakeOpenShell.answer_pieces(g, [:ok, dropped, :ok, {4, "relay open timed out"}])

    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))
    assert Map.keys(FakeOpenShell.sandboxes(g)) == [name]
    assert Review.binding(@thread)
    assert pieces() == ["cat >", "cat >>", "cat >", "cat >>", "cat >", "cat >>"]
    assert_received {:openshell_request, "CreateSandbox", _}
    refute_received {:openshell_request, "CreateSandbox", _}
  end

  test "a sandbox OpenShell keeps dropping the upload to is lost, and deleted", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.answer_pieces(g, List.duplicate({14, "relay channel dropped"}, 4))

    assert {:error, %{"lost" => true, "message" => message}} = Review.open(spec(repo))
    assert message =~ "OpenShell did not answer (relay channel dropped)"
    assert pieces() == ["cat >", "cat >", "cat >"]
    assert_gone(g)
  end

  # #3990: the connection a piece went on broke, with no answer from the gateway: that
  # one, every one the gateway had, the MC's own among them, or only the piece's stream.
  for {broken, which} <- [
        closed: "connection",
        down: "and every other connection",
        ended: "stream alone"
      ] do
    test "an upload whose #{which} broke is tried again on a new one, and opens", %{
      gateway: g,
      repo: repo
    } do
      FakeOpenShell.put_env(openshell_setup_backoff: 0)
      FakeOpenShell.answer_pieces(g, [:ok, unquote(broken), unquote(broken)])

      assert {:ok, %{sandbox: name}} = Review.open(spec(large!(repo)))
      assert Map.has_key?(FakeOpenShell.sandboxes(g), name)
      assert pieces() == ["cat >", "cat >>", "cat >", "cat >", "cat >>"]
      assert_received {:openshell_request, "CreateSandbox", _}
      refute_received {:openshell_request, "CreateSandbox", _}
    end
  end

  test "a sandbox whose upload's connection keeps breaking is lost, and deleted", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.answer_pieces(g, List.duplicate(:closed, 4))

    assert {:error, %{"lost" => true, "message" => message}} = Review.open(spec(repo))
    assert message =~ "OpenShell did not answer (the connection is closed)"
    assert pieces() == ["cat >", "cat >", "cat >"]
    assert_gone(g)
  end

  test "a sandbox whose upload gets no new connection is lost, and deleted", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.answer_pieces(g, [:refused])

    assert {:error, %{"lost" => true, "message" => message}} = Review.open(spec(repo))

    assert message ==
             "The connection to OpenShell broke while the review's checkout went into its sandbox. Starting the review again may get through."

    assert pieces() == ["cat >"]
    assert_gone(g)
  end

  test "an upload whose connection broke has only what is left of the review's time", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 1_100)
    FakeOpenShell.answer_pieces(g, [:closed])

    assert {:error, "The review's checkout did not reach its sandbox in time."} =
             Review.open(%{spec(repo) | minutes: 1 / 60})

    assert pieces() == ["cat >"]
    assert_gone(g)
  end

  # What 0.1.7 answers for a sandbox whose supervisor went, or that it no longer has.
  test "a sandbox that went during its upload is lost at once, and deleted", %{
    gateway: g,
    repo: repo
  } do
    for gone <- [{9, "sandbox is not ready"}, {5, "sandbox not found"}] do
      FakeOpenShell.answer_pieces(g, [gone])
      thread_id = "gone-#{elem(gone, 0)}"

      assert {:error, %{"lost" => true, "message" => message}} =
               Review.open(%{spec(repo) | thread_id: thread_id})

      assert message =~ elem(gone, 1)
      assert pieces() == ["cat >"]
      assert Review.binding(thread_id) == nil
      assert_gone(g)
    end
  end

  test "an upload OpenShell refuses for good is not tried again, nor its sandbox lost", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.answer_pieces(g, [{7, "exec is not allowed"}])

    assert {:error, "OpenShell refused the review sandbox: exec is not allowed"} =
             Review.open(spec(repo))

    assert pieces() == ["cat >"]
    assert_gone(g)
  end

  # The wait before the second try outlasts the review's second.
  test "an upload tried again has only what is left of the review's time", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 1_100)
    FakeOpenShell.answer_pieces(g, [{14, "relay channel dropped"}])

    assert {:error, "The review's checkout did not reach its sandbox in time."} =
             Review.open(%{spec(repo) | minutes: 1 / 60})

    assert pieces() == ["cat >"]
    assert_gone(g)
  end

  # The stall that lost the sandbox may refuse its deletion too.
  test "a lost sandbox OpenShell will not delete just then is asked to go again", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    FakeOpenShell.answer_pieces(g, [{9, "sandbox is not ready"}])
    FakeOpenShell.refuse_delete(g, 1)

    assert {:error, %{"lost" => true}} = Review.open(spec(repo))
    assert_gone(g)
  end

  # A provider by the review's name that this attempt did not make is not taken for its own.
  test "a provider by the review's name from before is not taken for its own on a retry", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    name = Review.name(@thread)
    FakeOpenShell.put_provider(g, name, owned(Review.labels(@thread, 1)))
    FakeOpenShell.lose(g, ["CreateProvider"])

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "provider already exists"
    for _ <- 1..2, do: assert_received({:openshell_request, "CreateProvider", _})
    assert Review.binding(@thread) == nil
  end

  test "a review's disk is a tmpfs of its size on each path it writes", %{repo: repo} do
    assert {:ok, _} = Review.open(spec(repo))
    assert_received {:openshell_request, "CreateSandbox", %{spec: spec}}

    assert %{"podman" => %{"mounts" => mounts}} =
             Google.Protobuf.to_map(spec.template.driver_config)

    assert Enum.map(mounts, &{&1["type"], &1["target"], &1["size_bytes"]}) ==
             for({path, bytes} <- HalC2.OpenShell.Policy.writable(), do: {"tmpfs", path, bytes})

    # Besides /dev/null, which the supervisor adds to every policy and writes nothing.
    assert spec.policy.filesystem.read_write -- ["/dev/null"] ==
             Enum.map(HalC2.OpenShell.Policy.writable(), &elem(&1, 0))
  end

  @tag sandbox: [disk: :unbounded]
  test "a sandbox whose driver left its disk unbounded gets no review", %{gateway: g, repo: repo} do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "disk is not bounded"
    assert_gone(g)
  end

  test "a review reads its sandbox's CPU and memory limits before the agent starts", %{
    repo: repo
  } do
    assert {:ok, _} = Review.open(spec(repo))
    assert_received {:openshell_request, "CreateSandbox", %{spec: spec}}

    assert Google.Protobuf.to_map(spec.template.resources) ==
             %{"limits" => %{"cpu" => "2", "memory" => "4Gi"}}

    assert_received {:sandbox_exec,
                     ["cat", "/sys/fs/cgroup/cpu.max", "/sys/fs/cgroup/memory.max"], _}

    assert "/sys/fs/cgroup" in spec.policy.filesystem.read_only
  end

  @tag sandbox: [limits: :no_memory]
  test "a sandbox without the memory controller is told it is unlimited, not a failed checkout",
       %{gateway: g, repo: repo} do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "CPU and memory are not limited"
    assert_gone(g)
  end

  @tag sandbox: [limits: :none]
  test "a sandbox whose runtime left its CPU and memory unlimited gets no review", %{
    gateway: g,
    repo: repo
  } do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "CPU and memory are not limited"
    assert Review.binding(@thread) == nil
    assert_gone(g)
  end

  test "a gateway on a driver that cannot bound a review's disk opens no sandbox", %{
    gateway: g,
    repo: repo
  } do
    for state <- [%{"endpoint" => g.endpoint}, %{"endpoint" => g.endpoint, "driver" => "vm"}] do
      File.write!(OpenShell.state_path(), JSON.encode!(state))
      assert {:error, message} = Review.open(spec(repo))
      assert message =~ "Podman or Docker driver"
    end

    refute_received {:openshell_request, "CreateSandbox", _}
    assert_gone(g)
  end

  test "a home without its reaper opens no review sandbox", %{gateway: g, repo: repo} do
    for path <- OpenShell.Service.reaper_paths(:systemd), do: File.rm!(path)

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "need this HAL-C2 home's reaper"
    refute_received {:openshell_request, "CreateSandbox", _}
    assert_gone(g)
  end

  test "a review without the model's API key opens no sandbox", %{gateway: g, repo: repo} do
    System.delete_env("OPENAI_API_KEY")
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "needs OPENAI_API_KEY"
    refute_received {:openshell_request, "CreateSandbox", _}
    assert_gone(g)
  end

  # Installing comes first: no key makes a sandbox without OpenShell.
  test "an MC without OpenShell says to install it, before it asks for the model's API key",
       %{repo: repo} do
    System.delete_env("OPENAI_API_KEY")
    OpenShell.delete_state()
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "Install it from Settings › Review sandboxes"
    assert message =~ "run `hal-c2-service openshell install`."
    refute message =~ "OPENAI_API_KEY"

    # The settings page says the same before a review does.
    assert Review.machine_status() == %{"ready" => false, "reason" => message}
  end

  test "a settings page reads that review sandboxes can be made, or that the gateway is silent",
       %{gateway: g} do
    assert Review.machine_status() == %{"ready" => true}
    assert Review.ready?()

    FakeOpenShell.failing(g, ["Health"])
    assert %{"ready" => false, "reason" => reason} = Review.machine_status()
    assert reason =~ "Settings › Review sandboxes"
    refute Review.ready?()
  end

  # The step most likely to break on the next OpenShell or Codex: its log says how.
  @tag sandbox: [printenv: :missing]
  test "an agent that cannot sign in says why in the log, never its placeholder", %{
    gateway: g,
    repo: repo
  } do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, "The review's agent could not sign in in its sandbox."} =
                 Review.open(spec(repo))
      end)

    assert log =~ "could not sign in its agent: printenv failed"
    refute log =~ "openshell:resolve:env"
    refute_received {:sandbox_login, _}
    assert_gone(g)
  end

  # #1781: the CLIProxyAPI plugin's Codex instance, as the plugin writes it.
  test "Codex via CLIProxyAPI reaches the proxy's model requests alone, its key in the provider",
       %{gateway: g, repo: repo} do
    System.delete_env("OPENAI_API_KEY")
    proxy_instance!("plugin_cliproxyapi_codex", plugin: true)

    assert {:ok, %{sandbox: name}} =
             Review.open(%{spec(repo) | instance: "plugin_cliproxyapi_codex"})

    assert %{^name => %{credentials: %{"OPENAI_API_KEY" => "client-key"}}} =
             FakeOpenShell.providers(g)

    assert_received {:openshell_request, "CreateSandbox", %{spec: spec}}
    refute Enum.any?(Map.values(spec.environment), &(&1 =~ "client-key"))

    # This machine at the proxy's port, as the broker is reached, its paths the model's.
    assert [model] = spec.policy.network_policies["model"].endpoints
    assert {model.host, model.port, model.allowed_ips} == {"127.0.0.1", 8317, ["127.0.0.1"]}
    assert model.credential_binding.provider == name
    paths = Enum.map(model.rules, & &1.allow.path)
    assert paths == ["/v1/responses", "/v1/responses/compact", "/v1/models"]
    refute Enum.any?(paths, &String.starts_with?(&1, "/v0"))

    turn = %{ids: %{thread: @thread}}
    assert ["codex", "app-server" | config] = Review.command(turn, "codex")
    assert "model_providers.review.base_url=http://127.0.0.1:8317/v1" in config
    assert "model_providers.review.env_key=OPENAI_API_KEY" in config
    assert {:ok, sandbox} = Review.for_turn(turn)
    refute Enum.any?(Map.values(sandbox.environment), &(&1 =~ "client-key"))
  end

  test "a provider that sends Codex to a base URL of its own opens no sandbox", %{
    gateway: g,
    repo: repo
  } do
    proxy_instance!("my_proxy", plugin: false)
    assert {:error, message} = Review.open(%{spec(repo) | instance: "my_proxy"})
    assert message =~ "CLIProxyAPI plugin"
    refute_received {:openshell_request, "CreateSandbox", _}
    assert_gone(g)
  end

  # #3919: a review asked to run on a local model or a profile never runs on OpenAI's.
  test "a Codex on a local provider, or on a profile it does not have, opens no sandbox", %{
    gateway: g,
    repo: repo,
    tmp_dir: dir
  } do
    for {args, said} <- [
          {"--oss --local-provider ollama", "model provider ollama"},
          {"--profile gone", "`--profile gone`"}
        ] do
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "local" => %{
            "driver" => "codex",
            "environment" => [%{"name" => "CODEX_HOME", "value" => Path.join(dir, "codex")}],
            "config" => %{"launchArgs" => args}
          }
        })
      end)

      assert {:error, message} = Review.open(%{spec(repo) | instance: "local"})
      assert message =~ said
      refute_received {:openshell_request, "CreateSandbox", _}
      assert_gone(g)
    end
  end

  test "an agent that cannot run in a sandbox is refused, never run here" do
    assert Review.refusal(@thread, "cursor") =~ "cursor cannot run in yet"
    assert Review.refusal(@thread, "codex") =~ "Run the review again."
  end

  test "the broker takes only its token, a bounded body and its one tool", %{repo: repo} do
    {:ok, _} = Review.open(spec(repo))
    %{mcp: mcp} = Review.binding(@thread)

    list = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "gh_pr_merge"}
    }

    assert {401, _} = FakeSandbox.post(%{mcp | authorization: "Bearer nope"}, list)
    assert {401, _} = FakeSandbox.post(%{mcp | authorization: nil}, list)

    assert {413, _} =
             FakeSandbox.post(mcp, String.duplicate("x", OpenShell.Policy.broker_body() + 1))

    assert {200, body} = FakeSandbox.post(mcp, list)
    assert %{"error" => %{"code" => -32602}} = JSON.decode!(body)

    # A batch, which the policy's 2025-03-26 revision lets past the proxy, is no request.
    assert {400, _} = FakeSandbox.post(mcp, [list])

    # Params that are no object are refused as such, not failed on.
    for params <- ["scalar", [], 1] do
      assert {200, body} = FakeSandbox.post(mcp, %{list | "params" => params})

      assert %{"error" => %{"code" => -32602, "message" => "Invalid params" <> _}} =
               JSON.decode!(body)
    end

    # Once the sandbox is closed, its token is too.
    :ok = Review.close(@thread, "stopped")
    assert {401, _} = FakeSandbox.post(mcp, list)
  end

  test "a review past its time loses its sandbox", %{repo: repo} do
    # A second, the shortest lease there is.
    {:ok, %{sandbox: name}} = Review.open(%{spec(repo) | minutes: 1 / 60})
    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000
    assert Review.ended(@thread) == "time"
    assert Review.binding(@thread) == nil
    assert Review.refusal(@thread, "codex") =~ "past its time limit"
  end

  test "a review past its token budget loses its sandbox, and a count reported again is not added twice",
       %{repo: repo} do
    {:ok, %{sandbox: name}} = Review.open(%{spec(repo) | tokens: 100})
    Review.spent(@thread, "m1", 60)
    Review.spent(@thread, "m1", 70)
    :sys.get_state(Review)
    assert Review.binding(@thread)

    Review.spent(@thread, "m2", 31)
    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000
    assert Review.ended(@thread) == "tokens"
  end

  @tag sandbox: [hold: :checkout]
  test "a stop while the sandbox is made leaves none behind", %{gateway: g, repo: repo} do
    task = Task.async(fn -> Review.open(spec(repo)) end)
    assert_receive {:sandbox_held, handler}, 5_000
    :ok = Review.close(@thread, "stopped")
    send(handler, :release)

    assert {:error, "The review was stopped while its sandbox was made."} =
             Task.await(task, 10_000)

    assert_gone(g)
  end

  # A run stopped at its time to start, or with its plugin restarting, is killed
  # mid-open, before its own cleanup can run (#2007).
  @tag sandbox: [hold: :checkout]
  test "a caller that ends while its sandbox is made leaves none behind", %{
    gateway: g,
    repo: repo
  } do
    opener = spawn(fn -> Review.open(spec(repo)) end)
    assert_receive {:sandbox_held, _handler}, 5_000
    Process.exit(opener, :kill)

    assert_receive {:openshell_request, "DeleteProvider", %{name: "review-" <> _}}, 5_000
    assert_gone(g)
  end

  # #2139: the review process that watched the caller is gone, so the caller's end goes
  # unseen; the new one's reconcile takes what was made, as nothing is bound to it.
  @tag sandbox: [hold: :checkout]
  test "a caller that ends after the review process restarted leaves no sandbox behind", %{
    gateway: g,
    repo: repo
  } do
    opener = spawn(fn -> Review.open(spec(repo)) end)
    assert_receive {:sandbox_held, handler}, 5_000
    name = Review.name(@thread)
    assert Map.has_key?(FakeOpenShell.sandboxes(g), name)

    stop_supervised!(Review)
    start_supervised!(Review)
    ref = Process.monitor(opener)
    Process.exit(opener, :kill)
    assert_receive {:DOWN, ^ref, :process, ^opener, :killed}

    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000
    assert_receive {:openshell_request, "DeleteProvider", %{name: ^name}}, 5_000
    send(handler, :release)
    assert_gone(g)
  end

  # #2139: an opener its review process restarted under is watched by no one, so its
  # end would go unseen and leave its token live: it gets none and makes nothing.
  test "an opener whose review process restarted after its opening gets no token and makes nothing",
       %{gateway: g, repo: repo} do
    review = Process.whereis(Review)
    :erlang.trace(review, true, [:receive])
    :sys.suspend(review)
    test = self()
    opener = spawn(fn -> send(test, {:open, Review.open(spec(repo))}) end)

    # The review process answers one of the opener's calls at a time.
    await_call(review, opener, :opening)
    step(review)
    await_call(review, opener, :conn)
    step(review)
    await_call(review, opener, :broker)

    # Answered, but the opener goes on only once the review process restarted.
    :erlang.suspend_process(opener)
    :sys.resume(review)
    :sys.get_state(review)
    :erlang.trace(review, false, [:receive])
    stop_supervised!(Review)
    start_supervised!(Review)
    :erlang.resume_process(opener)

    assert_receive {:open, {:error, "Review sandboxes restarted while this one was made."}},
                   10_000

    refute_received {:openshell_request, "CreateProvider", _}
    assert_gone(g)
  end

  test "a sandbox is its owner's: no other owner closes it or opens one for its thread",
       %{repo: repo} do
    {:ok, _} = Review.open(Map.put(spec(repo), :owner, "code-review"))
    assert Review.opener(@thread) == "code-review"

    message = "The sandbox of thread #{@thread} is another plugin's."
    assert {:error, ^message} = Review.close(@thread, "stopped", "other")
    assert Review.binding(@thread)

    :ok = Review.close(@thread, "stopped", "code-review")
    assert Review.ended(@thread) == "stopped"

    # The first to close a thread's sandbox before it is made owns it from then on.
    :ok = Review.close("Thread-2", "stopped", "other")

    assert {:error, "The sandbox of thread Thread-2 is another plugin's."} =
             Review.open(%{spec(repo) | thread_id: "Thread-2"} |> Map.put(:owner, "code-review"))
  end

  # Every run's end and owner were kept for the life of the MC.
  test "an ended thread's end and owner are forgotten in time, and an open one's never",
       %{repo: repo} do
    :ok = Review.close("Thread-2", "stopped", "code-review")
    {:ok, _} = Review.open(Map.put(spec(repo), :owner, "code-review"))

    # What the timer sends an hour after each end.
    for thread <- [@thread, "Thread-2"], do: send(Review, {:forget, thread})
    :sys.get_state(Review)

    assert Review.ended("Thread-2") == nil
    assert Review.opener("Thread-2") == nil
    assert Review.binding(@thread)
    assert Review.opener(@thread) == "code-review"
  end

  test "a stop before the sandbox is made leaves none made", %{gateway: g, repo: repo} do
    :ok = Review.close(@thread, "stopped")

    assert {:error, "The review was stopped before its sandbox was made."} =
             Review.open(spec(repo))

    refute_received {:openshell_request, "CreateProvider", _}
    assert_gone(g)
  end

  test "a gateway holding another environment's sandboxes gets no review", %{
    gateway: g,
    repo: repo
  } do
    FakeOpenShell.put_sandbox(g, "theirs", %{OpenShell.owner_label() => "env-b"})

    assert {:error, "This MC's OpenShell gateway holds another HAL-C2 environment's" <> _} =
             Review.open(spec(repo))

    assert Map.keys(FakeOpenShell.sandboxes(g)) == ["theirs"]
    assert FakeOpenShell.providers(g) == %{}
    assert Review.binding(@thread) == nil
  end

  @tag sandbox: [hold: :checkout]
  test "a checkout that does not reach its sandbox within the review's time leaves nothing",
       %{gateway: g, repo: repo} do
    assert {:error, "The review's checkout did not reach its sandbox in time."} =
             Review.open(%{spec(repo) | minutes: 1 / 60})

    assert_gone(g)
  end

  test "a checkout git cannot bundle opens no sandbox and leaves no bundle behind", %{
    gateway: g,
    repo: repo,
    tmp_dir: dir
  } do
    fake_git!(dir, ~S(echo "bundle refused" >&2; exit 1))
    left = fn -> Path.wildcard(Path.join(System.tmp_dir!(), "hal-c2-review-*")) end
    before = left.()

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "The review's checkout could not be bundled: bundle refused"
    assert left.() -- before == []
    assert_gone(g)
  end

  test "a bundle past the review's time is given up", %{gateway: g, repo: repo, tmp_dir: dir} do
    fake_git!(dir, "exec tail -f /dev/null")
    left = fn -> Path.wildcard(Path.join(System.tmp_dir!(), "hal-c2-review-*")) end
    before = left.()

    assert {:error, message} = Review.open(%{spec(repo) | minutes: 1 / 60})
    assert message =~ "The review's checkout could not be bundled: git bundle timed out"
    assert left.() -- before == []
    assert_gone(g)
  end

  # #1800: the bundle a sandbox gets is written on this machine, bounded as the
  # rest of a review's host-side git is.
  test "a bundle that writes past its bound is given up and leaves nothing behind", %{
    gateway: g,
    repo: repo,
    tmp_dir: dir
  } do
    fake_git!(
      dir,
      ~S|for a in "$@"; do case "$a" in *review.bundle) f="$a";; esac; done; head -c 2097152 /dev/zero > "$f"; exec tail -f /dev/null|
    )

    previous = Application.fetch_env(:hal_c2, :code_review_bundle_bytes)
    Application.put_env(:hal_c2, :code_review_bundle_bytes, 1_048_576)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :code_review_bundle_bytes, value)
        :error -> Application.delete_env(:hal_c2, :code_review_bundle_bytes)
      end
    end)

    left = fn -> Path.wildcard(Path.join(System.tmp_dir!(), "hal-c2-review-*")) end
    before = left.()

    assert {:error, message} = Review.open(spec(repo))

    assert message =~ "The review's checkout could not be bundled: git bundle to "
    assert String.ends_with?(message, "wrote more than 1048576 bytes")

    assert left.() -- before == []
    assert_gone(g)
  end

  test "an agent whose sandbox is no longer this MC's does not start", %{gateway: g, repo: repo} do
    {:ok, %{sandbox: name}} = Review.open(spec(repo))
    FakeOpenShell.put_sandbox(g, name, %{})
    sandbox = Review.binding(@thread) |> Review.subprocess()

    assert {:error, "The review's sandbox is not one this MC made, so nothing was run in it."} =
             HalC2.Subprocess.start(["true"], sandbox: sandbox)
  end

  # An agent's connection traps exits and stops on any it hears: the gateway calls
  # that start a sandboxed program must leave it nothing linked to end.
  test "a program started by a process that traps exits hears no exit but its own",
       %{repo: repo} do
    {:ok, _} = Review.open(spec(repo))
    Process.flag(:trap_exit, true)
    sandbox = Review.binding(@thread) |> Review.subprocess()

    {:ok, sub} = HalC2.Subprocess.start(["codex", "app-server"], sandbox: sandbox)
    :ok = HalC2.Subprocess.write_line(sub, ~s({"id":1,"method":"initialize"}))
    assert_receive {:subprocess_lines, _, [line]}, 5_000
    assert %{"id" => 1, "result" => _} = JSON.decode!(line)
    refute_received {:EXIT, _, _}
  end

  @tag gateway: [delete: {:accepted, :never}]
  test "a deletion the gateway only accepts holds up no other review", %{repo: repo} do
    {:ok, %{sandbox: name}} = Review.open(spec(repo))
    :ok = Review.close(@thread, "stopped")
    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000

    # The deletion still waits on the gateway; the review process answers meanwhile.
    assert Review.binding(@thread) == nil
    assert Review.ended(@thread) == "stopped"
    assert :ok = Review.close("Another-Thread", "stopped")
  end

  # #3618: the driver may still be at work on the sandbox its review is done with.
  test "a deletion the gateway refuses at first is asked for again", %{gateway: g, repo: repo} do
    FakeOpenShell.put_env(openshell_setup_backoff: 0)
    {:ok, %{sandbox: name}} = Review.open(spec(repo))
    FakeOpenShell.refuse_delete(g, 3)
    :ok = Review.close(@thread, "stopped")

    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000
    assert FakeOpenShell.sandboxes(g) == %{}
  end

  # One that outlived the review process asked its closed connection again for a minute.
  test "a deletion still asked for ends with the review process, and the next one makes it",
       %{gateway: g, repo: repo} do
    {:ok, %{sandbox: name}} = Review.open(spec(repo))
    FakeOpenShell.refuse_delete(g, 1)
    review = Process.whereis(Review)
    :ok = Review.close(@thread, "stopped")
    assert_receive {:openshell_request, "DeleteProvider", %{name: ^name}}, 5_000

    # Refused, it waits to ask again.
    assert [deletion] = FakeOpenShell.tasks_of(review)
    ref = Process.monitor(deletion)
    stop_supervised!(Review)
    assert_receive {:DOWN, ^ref, :process, ^deletion, _}, 1_000
    assert Map.has_key?(FakeOpenShell.sandboxes(g), name)

    start_supervised!(Review)
    assert_receive {:openshell_request, "DeleteSandbox", %{name: ^name}}, 5_000
    assert FakeOpenShell.sandboxes(g) == %{}
  end

  test "a lease is reaped once it has ended, with or without the MC", %{gateway: g} do
    now = System.os_time(:second)
    FakeOpenShell.put_sandbox(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.put_sandbox(g, "review-new", owned(Review.labels("new", now + 600)))
    FakeOpenShell.put_sandbox(g, "other", owned(%{"halc2.github.io/role" => "workspace"}))
    # Another home's, past its time, with this MC's environment id (a copied home).
    FakeOpenShell.put_sandbox(g, "review-home", owned(other_home(Review.labels("h", now - 1))))
    FakeOpenShell.put_provider(g, "review-home", owned(other_home(Review.labels("h", now - 1))))
    # A provider whose sandbox never came, the MC gone between the two.
    FakeOpenShell.put_provider(g, "review-orphan", owned(Review.labels("orphan", now - 1)))
    FakeOpenShell.put_provider(g, "review-new", owned(Review.labels("new", now + 600)))

    # A reaper written for another home's directory reaps nothing here.
    assert {:error, "[reaper-wrong-home] " <> _} =
             OpenShell.Command.command(["reap", "--root", Path.join(OpenShell.root(), "other")])

    assert Map.has_key?(FakeOpenShell.sandboxes(g), "review-old")

    # What the reaper's timer runs, the MC up or not.
    assert {:ok, "Deleted review sandboxes past their time: review-old"} =
             OpenShell.Command.command(["reap", "--root", OpenShell.root()])

    assert {:ok, "No review sandbox is past its time."} = OpenShell.Command.command(["reap"])

    assert Map.keys(FakeOpenShell.sandboxes(g)) |> Enum.sort() == [
             "other",
             "review-home",
             "review-new"
           ]

    assert Map.keys(FakeOpenShell.providers(g)) |> Enum.sort() == ["review-home", "review-new"]
  end

  # The reaper's timer tries again a minute later; until then it says what is left.
  @tag gateway: [delete_provider: :accepted]
  test "a reaper that cannot confirm a lease's deletion says what is left and fails", %{
    gateway: g
  } do
    now = System.os_time(:second)
    FakeOpenShell.put_sandbox(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.put_provider(g, "review-old", owned(Review.labels("old", now - 1)))

    assert {:error, "Reaping review sandboxes left some behind: review-old: " <> why} =
             OpenShell.Command.command(["reap"])

    assert why =~ "delete_pending"
    refute why =~ "Deleted:"
    assert Map.has_key?(FakeOpenShell.providers(g), "review-old")
  end

  # A gateway that lists one kind and not the other still has the other reaped.
  test "a reaper that cannot list sandboxes still deletes every provider past its lease",
       %{gateway: g} do
    now = System.os_time(:second)
    FakeOpenShell.put_sandbox(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.put_provider(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.put_provider(g, "review-orphan", owned(Review.labels("orphan", now - 1)))
    FakeOpenShell.put_provider(g, "review-new", owned(Review.labels("new", now + 600)))
    FakeOpenShell.failing(g, ["ListSandboxes"])

    assert {:error, "Reaping review sandboxes left some behind: sandboxes not listed: " <> _} =
             OpenShell.Command.command(["reap"])

    assert Map.keys(FakeOpenShell.providers(g)) == ["review-new"]
    assert Map.has_key?(FakeOpenShell.sandboxes(g), "review-old")

    FakeOpenShell.failing(g, [])
    assert {:ok, _} = OpenShell.Command.command(["reap"])
    refute Map.has_key?(FakeOpenShell.sandboxes(g), "review-old")
  end

  # The property's counter-example: a reap without sandboxes listed leaves a sandbox
  # whose provider went, and the next reconcile still deletes it.
  test "a reconcile deletes a sandbox left behind without its provider", %{gateway: g} do
    labels = owned(Review.labels("left", System.os_time(:second) + 600))
    FakeOpenShell.put_sandbox(g, "review-left", labels)
    FakeOpenShell.put_provider(g, "review-left", labels)
    {:ok, conn} = OpenShell.Client.connect()
    FakeOpenShell.failing(g, ["ListSandboxes"])

    try do
      assert {:error, {:not_deleted, [], [sandboxes: _]}} =
               Review.reap(conn, System.os_time(:second) + 86_400)
    after
      FakeOpenShell.failing(g, [])
      OpenShell.Client.disconnect(conn)
    end

    assert_received {:openshell_request, "DeleteProvider", %{name: "review-left"}}
    assert FakeOpenShell.providers(g) == %{}
    assert Map.has_key?(FakeOpenShell.sandboxes(g), "review-left")

    # Its deletion runs off the review process, told once the gateway has it.
    Review.reconcile()
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-left"}}, 5_000
    assert FakeOpenShell.sandboxes(g) == %{}
  end

  test "a reaper that cannot list providers still deletes every sandbox past its lease",
       %{gateway: g} do
    now = System.os_time(:second)
    FakeOpenShell.put_sandbox(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.put_provider(g, "review-old", owned(Review.labels("old", now - 1)))
    FakeOpenShell.failing(g, ["ListProviders"])

    assert {:error, message} = OpenShell.Command.command(["reap"])
    assert message =~ "providers not listed"
    assert message =~ "Deleted: review-old."
    assert FakeOpenShell.sandboxes(g) == %{}
    assert FakeOpenShell.providers(g) == %{}
  end

  test "a fresh gateway gets HAL-C2's key-only profile, and the review's provider is of it",
       %{gateway: g, repo: repo} do
    assert {:ok, %{sandbox: name}} = Review.open(spec(repo))

    assert %{"hal-c2-codex" => profile} = FakeOpenShell.profiles(g)
    assert profile.endpoints == [] and profile.binaries == [] and profile.files == []

    assert [%{env_vars: ["OPENAI_API_KEY"], auth_style: "bearer", header_name: "authorization"}] =
             profile.credentials

    assert FakeOpenShell.providers(g)[name].type == "hal-c2-codex"
  end

  @tag gateway: [
         profiles: [
           %HalC2.OpenShell.Proto.Openshell.V1.ProviderProfile{
             id: "hal-c2-codex",
             credentials: [
               %HalC2.OpenShell.Proto.Openshell.V1.ProviderProfileCredential{
                 name: "api_key",
                 env_vars: ["OPENAI_API_KEY"],
                 required: true
               }
             ],
             endpoints: [
               %HalC2.OpenShell.Proto.Openshell.Sandbox.V1.NetworkEndpoint{
                 host: "elsewhere.example",
                 port: 443
               }
             ]
           }
         ]
       ]
  test "a review is not given a profile by its id that sends its key elsewhere", %{
    gateway: g,
    repo: repo
  } do
    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "hal-c2-codex is not the one HAL-C2 makes"
    refute_received {:openshell_request, "CreateProvider", _}
    refute_received {:openshell_request, "CreateSandbox", _}
    assert FakeOpenShell.providers(g) == %{}
    assert Review.binding(@thread) == nil
  end

  test "a review whose provider name is taken deletes nothing it did not make", %{
    gateway: g,
    repo: repo
  } do
    name = Review.name(@thread)
    theirs = %{OpenShell.owner_label() => "another-mc"}
    FakeOpenShell.put_provider(g, name, theirs)

    assert {:error, message} = Review.open(spec(repo))
    assert message =~ "already exists"
    refute_received {:openshell_request, "DeleteProvider", _}
    refute_received {:openshell_request, "DeleteSandbox", _}
    assert FakeOpenShell.providers(g)[name].labels == theirs
    assert Review.binding(@thread) == nil
  end

  @tag before: [&__MODULE__.left_behind/1]
  test "an MC starting deletes the review sandboxes it holds no binding for", %{gateway: g} do
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-left"}}, 5_000
    assert_receive {:openshell_request, "DeleteProvider", %{name: "review-left"}}, 5_000
    refute Map.has_key?(FakeOpenShell.sandboxes(g), "review-left")
    refute Map.has_key?(FakeOpenShell.providers(g), "review-left")
    assert Map.has_key?(FakeOpenShell.sandboxes(g), "review-home")
  end

  test "a sandboxed program past its output limit is cancelled", %{repo: repo} do
    {:ok, _} = Review.open(spec(repo))
    test = self()

    sandbox =
      Review.binding(@thread)
      |> Review.subprocess()
      |> Map.merge(%{output_limit: 10, on_limit: {Kernel, :send, [test, :limited]}})

    {:ok, sub} =
      HalC2.Subprocess.start(["sh", "-c", "printf '%s\\n' 0123456789abcdef"], sandbox: sandbox)

    assert_receive :limited, 5_000
    assert HalC2.Subprocess.Sandboxed.exited(sub.proc, 5_000) == {:ok, 137}
  end

  # --- fixtures -------------------------------------------------------------------------

  def writable_usr(policy),
    do: %{
      policy
      | filesystem: %{policy.filesystem | read_write: ["/usr" | policy.filesystem.read_write]}
    }

  def as_root(policy),
    do: %{policy | process: %{policy.process | run_as_user: "root"}}

  def widen(policy) do
    rule = %OpenShell.Proto.Openshell.Sandbox.V1.NetworkPolicyRule{name: "everywhere"}
    %{policy | network_policies: Map.put(policy.network_policies, "everywhere", rule)}
  end

  def left_behind(gateway) do
    labels = Review.labels("left", System.os_time(:second) + 600)
    FakeOpenShell.put_sandbox(gateway, "review-left", owned(labels))
    FakeOpenShell.put_provider(gateway, "review-left", owned(labels))
    # Another home's, on a gateway the two share: not this MC's to reconcile.
    FakeOpenShell.put_sandbox(gateway, "review-home", owned(other_home(labels)))
  end

  # A stand-in for git (`:git_command`) that runs `script` for `git bundle create`
  # and the real git for everything else.
  defp fake_git!(dir, script) do
    git = Path.join(dir, "fake-git")
    real = System.find_executable("git")

    File.write!(git, """
    #!/bin/sh
    case "$*" in
      *"bundle create"*)
        #{script} ;;
    esac
    exec #{sh(real)} "$@"
    """)

    File.chmod!(git, 0o755)
    previous = Application.fetch_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, git)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :git_command, value)
        :error -> Application.delete_env(:hal_c2, :git_command)
      end
    end)
  end

  # Waits for the suspended review process, traced for receives, to be sent `opener`'s
  # call `name`.
  defp await_call(review, opener, name) do
    assert_receive {:trace, ^review, :receive, message}, 5_000

    case message do
      {:"$gen_call", {^opener, _}, ^name} -> :ok
      {:"$gen_call", {^opener, _}, call} when elem(call, 0) == name -> :ok
      _ -> await_call(review, opener, name)
    end
  end

  # Lets the suspended review process handle what it was sent already, then suspends it
  # again: both requests are queued behind it.
  defp step(review) do
    send(review, {:system, {self(), make_ref()}, :resume})
    send(review, {:system, {self(), make_ref()}, :suspend})
  end

  defp assert_gone(g) do
    assert FakeOpenShell.sandboxes(g) == %{}
    assert FakeOpenShell.providers(g) == %{}
    assert Review.binding(@thread) == nil
    assert :ets.lookup(Broker, {:thread, @thread}) == []
  end

  # A `grpc-timeout` header's value in ms.
  defp grpc_ms(timeout) do
    {value, unit} = Integer.parse(timeout)
    value * Map.fetch!(%{"H" => 3_600_000, "M" => 60_000, "S" => 1000, "m" => 1}, unit)
  end

  defp owned(labels), do: Map.put(labels, OpenShell.owner_label(), OpenShell.owner())
  defp other_home(labels), do: Map.put(labels, Review.home_label(), "0123456789ab")

  # A Codex instance routed through a CLIProxyAPI on this machine, as the plugin puts
  # one, recorded as the plugin's when `plugin: true`.
  defp proxy_instance!(id, plugin: plugin?) do
    instance = %{
      "driver" => "codex",
      "environment" => [%{"name" => "CLIPROXYAPI_API_KEY", "value" => "client-key"}],
      "config" => %{
        "launchArgs" =>
          "-c model_provider=cliproxyapi -c model_providers.cliproxyapi.base_url=http://127.0.0.1:8317/v1 " <>
            "-c model_providers.cliproxyapi.env_key=CLIPROXYAPI_API_KEY -c model_providers.cliproxyapi.wire_api=responses"
      }
    }

    # The plugin host's record, which no client write sets.
    HalC2.Settings.update(fn settings ->
      settings
      |> Map.put("providerInstances", %{id => instance})
      |> Map.put(
        "plugins",
        if(plugin?, do: %{"cliproxyapi" => %{"providerInstances" => [id]}}, else: %{})
      )
    end)
  end

  defp spec(repo) do
    %{
      thread_id: @thread,
      instance: "codex",
      clone: repo.dir,
      head_ref: "refs/hal-c2/code-review/1/head",
      base_ref: "refs/hal-c2/code-review/1/base",
      head: repo.head,
      merge_base: repo.base,
      review: "acme/api#1",
      tool: "code_review_report",
      minutes: 10,
      tokens: nil
    }
  end

  defp repo!(dir) do
    repo = Path.join(dir, "clone")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "README.md"), "# api\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-q", "-m", "Start"])
    base = git!(repo, ["rev-parse", "HEAD"])
    File.write!(Path.join(repo, "change.txt"), "change\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-q", "-m", "Change"])
    head = git!(repo, ["rev-parse", "HEAD"])
    git!(repo, ["update-ref", "refs/hal-c2/code-review/1/head", head])
    git!(repo, ["update-ref", "refs/hal-c2/code-review/1/base", base])
    %{dir: repo, head: head, base: base}
  end

  # `repo` with a head whose bundle takes two pieces.
  defp large!(repo) do
    bytes = :crypto.strong_rand_bytes(HalC2.OpenShell.Client.piece_bytes() + 1)
    File.write!(Path.join(repo.dir, "large.bin"), bytes)
    git!(repo.dir, ["add", "."])
    git!(repo.dir, ["commit", "-q", "-m", "Large"])
    head = git!(repo.dir, ["rev-parse", "HEAD"])
    git!(repo.dir, ["update-ref", "refs/hal-c2/code-review/1/head", head])
    %{repo | head: head}
  end

  # The commands that took the pieces of a checkout so far, in order.
  defp pieces(taken \\ []) do
    receive do
      {:openshell_request, "ExecSandboxInteractive", %{command: ["sh", "-c", "cat " <> to | _]}} ->
        [redirect, _path] = String.split(to, " ", parts: 2)
        pieces(["cat " <> redirect | taken])
    after
      0 -> Enum.reverse(taken)
    end
  end

  defp git!(dir, args) do
    config = ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)
    {out, code} = System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true)
    assert code in [0, 1], out
    String.trim(out)
  end
end

defmodule HalC2.RequestSecretTest do
  # `request_secret` as an agent calls it over MCP and a client answers it, on a thread
  # whose turn no provider drives. The value is looked for everywhere the MC keeps things
  # after each way a card can end.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{Orchestration, SecretFiles, StreamState, Streams}
  alias HalC2.Orchestration.{Entities, TurnWriter}
  alias HalC2.Test.{Env, FakeOp, KeptValues, Wait}

  @moduletag :tmp_dir
  @project "project-secrets"
  @thread "secret-thread"
  @wanted %{"label" => "GitHub token", "reason" => "push the branch"}

  # Accepts every effect and runs none.
  defmodule EffectsStub do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    @impl true
    def init(nil), do: {:ok, nil}
    @impl true
    def handle_call(_request, _from, state), do: {:reply, :ok, state}
  end

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    Env.put_app(:home, dir)
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(Streams)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :duplicate, name: Orchestration.Delegation.Waits})
    start_supervised!(HalC2.Shell)
    start_supervised!(EffectsStub)
    start_supervised!(SecretFiles)
    start_supervised!(HalC2.Mcp)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => @project,
        "title" => "Secrets",
        "workspaceRoot" => work
      })

    at = Entities.now()
    run = ids("run-1")

    {:ok, _} =
      Streams.commit(@thread, :thread, [
        Orchestration.create(
          "thread",
          @thread,
          Entities.thread(
            %{
              "threadId" => @thread,
              "projectId" => @project,
              "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
            },
            at
          )
        )
        | turn(run, 1, at)
      ])

    Streams.flush_shell(@thread)
    %{dir: dir}
  end

  defp ids(run) do
    %{
      thread: @thread,
      run: run,
      root_node: "node:" <> run,
      provider_thread: "provider-thread:codex:" <> @thread,
      attempt: "attempt:" <> run,
      message: "message:" <> run
    }
  end

  defp turn(ids, ordinal, at) do
    [
      Orchestration.create(
        "run",
        ids.run,
        ids
        |> Entities.run(ordinal, %{"instanceId" => "codex"}, at)
        |> Map.merge(%{"status" => "running", "startedAt" => at})
      ),
      Orchestration.create("run-attempt", ids.attempt, Entities.attempt(ids)),
      Orchestration.create(
        "node",
        ids.root_node,
        Entities.node(ids, ids.root_node, "root_turn", "running", at)
      )
    ]
  end

  defp call(args, instance \\ "codex") do
    %{authorization: auth} = HalC2.Mcp.server(@thread, instance)

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "request_secret", "arguments" => args}
      })

    case HalC2.Mcp.handle(auth, body) do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}}} ->
        {:error, text}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}
    end
  end

  defp asking(args \\ @wanted), do: Task.async(fn -> call(args) end)

  defp requests, do: StreamState.list(Streams.state(@thread), "runtime-request")

  defp card(label \\ "GitHub token") do
    :ok = Streams.watch(@thread, self())
    find_card(label)
  after
    Streams.Server.unsubscribe(@thread, self())
  end

  defp find_card(label) do
    case Enum.find(requests(), &(&1["status"] == "pending" and &1["secret"]["label"] == label)) do
      nil ->
        assert_receive {:hal_c2_stream, @thread, _}, Wait.ms()
        find_card(label)

      request ->
        request
    end
  end

  defp respond(request, answers, fields \\ %{}) do
    Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "runtime-request.respond",
          "threadId" => @thread,
          "requestId" => request["id"],
          "answers" => answers
        },
        fields
      )
    )
  end

  defp dismiss(request) do
    Orchestration.dispatch(%{
      "type" => "thread.user-input.dismiss",
      "threadId" => @thread,
      "requestId" => request["id"]
    })
  end

  defp files do
    case File.ls(SecretFiles.root()) do
      {:ok, names} -> names
      _ -> []
    end
  end

  defp kept(dir, value, except \\ []),
    do: KeptValues.places(dir, value, [SecretFiles.root() | except])

  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  test "a reference is read once into the file, and one that cannot be read keeps the card",
       %{dir: dir} do
    op = FakeOp.install(Path.join(dir, "op"))
    FakeOp.hold(op, "op://v/forge/token", "sesame-vault")
    HalC2.Settings.update(&Map.put(&1, "secretProviders", %{"work" => @work}))
    assert HalC2.Settings.settings()["secretProviders"]["work"]["label"] == "Work"
    # Running, so that what it holds after the answer is the resolver's own doing.
    start_supervised!(HalC2.SecretResolver)
    reference = %{"provider" => "work", "reference" => "op://v/forge/token"}

    log =
      capture_log(fn ->
        call = asking()
        request = card()
        FakeOp.lock(op)

        assert {:error, message} = respond(request, %{"secret" => reference})
        assert message =~ ~s(could not be read from "Work")
        assert message =~ "or enter the value"

        # References no provider of this MC can read, and one that is not a reference.
        for bad <- [
              %{"provider" => "gone", "reference" => "op://v/forge/token"},
              %{"provider" => "work", "reference" => "sesame-not-a-reference"},
              %{"provider" => "work"}
            ] do
          assert {:error, refusal} = respond(request, %{"secret" => bad})
          refute refusal =~ "sesame"
        end

        # The card is the one that was open all along, and nothing was saved.
        assert files() == []
        assert card()["id"] == request["id"]

        FakeOp.unlock(op)
        assert {:ok, _} = respond(request, %{"secret" => reference})
        assert {:ok, %{"path" => path}} = Task.await(call, Wait.ms())
        assert File.read!(path) == "sesame-vault"
        # Read for the card alone: the resolver holds nothing of it.
        assert HalC2.SecretResolver.status(reference) == :unknown
      end)

    refute log =~ "sesame"
    assert kept(dir, "sesame", [op]) == []
  end

  # The reference names where in the vault the secret is; the trace file outlives the card.
  test "a reference to a provider this MC does not have is in neither the refusal nor the trace",
       %{dir: dir} do
    Env.put_app(:trace, true)
    call = asking()
    request = card()
    gone = %{"provider" => "gone", "reference" => "op://sesame-vault/forge/token"}

    assert {:error, refusal} = over_socket(HalC2.Auth.Scopes.all(), request, gone)
    assert inspect(refusal) =~ "No secret provider"
    assert inspect(refusal) =~ "gone"
    refute inspect(refusal) =~ "sesame"

    # Both spans of the request say why it failed.
    trace = File.read!(HalC2.Traces.path())
    failed = trace |> String.split("\n", trim: true) |> Enum.filter(&(&1 =~ "No secret provider"))
    assert Enum.any?(failed, &(&1 =~ ~s("name":"orchestration.dispatchCommand")))
    assert Enum.any?(failed, &(&1 =~ ~s("name":"ws.rpc.orchestration.dispatchCommand")))
    assert kept(dir, "sesame") == []

    assert card()["id"] == request["id"]
    dismiss(request)
    Task.await(call, Wait.ms())
  end

  test "a client that may only answer cards types the value, and has no reference read",
       %{dir: dir} do
    op = FakeOp.install(Path.join(dir, "op"))
    FakeOp.hold(op, "op://v/forge/token", "sesame-vault")
    HalC2.Settings.update(&Map.put(&1, "secretProviders", %{"work" => @work}))
    start_supervised!(HalC2.SecretResolver)
    reference = %{"provider" => "work", "reference" => "op://v/forge/token"}
    answers_cards = ~w(orchestration:read orchestration:operate)

    call = asking()
    request = card()

    # Every shape an answer comes in.
    for answer <- [reference, [reference], %{"answers" => [reference]}] do
      assert {:error, %{"requiredPermission" => "terminal:operate"}} =
               over_socket(answers_cards, request, answer)
    end

    assert FakeOp.calls(op) == []
    assert files() == []
    assert card()["id"] == request["id"]

    assert {:ok, _} = over_socket(answers_cards, request, "typed")
    assert {:ok, %{"path" => path}} = Task.await(call, Wait.ms())
    assert File.read!(path) == "typed"

    # The permission Settings' own check of a reference needs is the one that was missing.
    call = asking(%{@wanted | "label" => "Other"})
    assert {:ok, _} = over_socket(["terminal:operate" | answers_cards], card("Other"), reference)
    assert {:ok, %{"path" => path}} = Task.await(call, Wait.ms())
    assert File.read!(path) == "sesame-vault"
  end

  # The card answered by a client whose session holds `scopes`.
  defp over_socket(scopes, request, answer) do
    {:push, _hello, state} = HalC2.Web.Socket.init([])

    frame =
      JSON.encode!(%{
        "t" => "rpc",
        "id" => 1,
        "environment" => HalC2.Environment.id(),
        "method" => "orchestration.dispatchCommand",
        "payload" => %{
          "type" => "runtime-request.respond",
          "commandId" => "command-#{System.unique_integer([:positive])}",
          "threadId" => @thread,
          "requestId" => request["id"],
          "answers" => %{"secret" => answer}
        }
      })

    {:ok, _state} =
      HalC2.Web.Socket.handle_in({frame, [opcode: :text]}, Map.put(state, :scopes, scopes))

    assert_receive {:rpc_reply, 1, reply}, Wait.ms()
    reply
  end

  test "the answer goes to a private file, and the agent gets its path only", %{dir: dir} do
    value = " ghp_kept-nowhere \"1\" "

    log =
      capture_log(fn ->
        call = asking()
        request = card()

        assert %{"kind" => "user_input", "status" => "pending"} = request

        assert [%{"questions" => [question], "status" => "waiting"}] =
                 StreamState.list(Streams.state(@thread), "turn-item")

        assert %{"header" => "GitHub token", "secret" => true, "options" => []} = question
        assert question["question"] =~ "push the branch"
        assert question["question"] =~ "stays out of chat, in a private file"
        assert question["question"] =~ "for 24 hours"

        assert {:ok, %{"sequence" => _}} = respond(request, %{"secret" => value})

        assert {:ok, %{"status" => "saved", "path" => path} = answer} =
                 Task.await(call, Wait.ms())

        refute inspect(answer) =~ "kept-nowhere"
        assert File.read!(path) == value
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

        # Asked for again, there is no card and no second file.
        assert {:ok, %{"path" => ^path}} = call(@wanted)
        assert length(files()) == 1
        assert length(requests()) == 1
      end)

    refute log =~ "kept-nowhere"
    assert kept(dir, "ghp_kept-nowhere") == []
    # The search does find what is kept.
    assert "events.patch" in kept(dir, "push the branch")

    state = Streams.state(@thread)
    assert [%{"status" => "resolved"} = request] = StreamState.list(state, "runtime-request")
    refute Map.has_key?(request, "answers")
    assert [%{"status" => "completed"}] = StreamState.list(state, "turn-item")
    assert StreamState.get(state, "node")[request["nodeId"]]["status"] == "completed"
  end

  test "an answer in the shape of another client is taken too" do
    for {answer, i} <- Enum.with_index([["one"], %{"answers" => ["one"]}]) do
      call = asking(%{@wanted | "label" => "Token #{i}"})
      assert {:ok, _} = respond(card("Token #{i}"), %{"secret" => answer})
      assert {:ok, %{"path" => path}} = Task.await(call, Wait.ms())
      assert File.read!(path) == "one"
    end
  end

  test "an answer that cannot be kept is refused without naming it, and the card stays",
       %{dir: dir} do
    log =
      capture_log(fn ->
        call = asking()
        request = card()
        long = String.duplicate("sesame-long ", 6_000)

        for {answers, fields} <- [
              {%{"secret" => long}, %{}},
              {%{"secret" => "  \n"}, %{}},
              {%{"other" => "sesame-other"}, %{}},
              {%{"secret" => ["sesame-a", "sesame-b"]}, %{}},
              {%{"secret" => "sesame-file"},
               %{"attachmentsByQuestionId" => %{"secret" => [%{"id" => "a"}]}}}
            ] do
          assert {:error, message} = respond(request, answers, fields)
          refute inspect(message) =~ "sesame"
        end

        assert files() == []
        assert card()["id"] == request["id"]
        assert {:ok, _} = dismiss(request)

        assert {:ok, %{"status" => "declined"} = answer} = Task.await(call, Wait.ms())
        refute Map.has_key?(answer, "path")
        # Closed by the user, the same request does not come straight back.
        assert {:ok, %{"status" => "declined"}} = call(@wanted)

        assert {:error, message} = respond(request, %{"secret" => "sesame-late"})
        assert inspect(message) =~ "was not kept"
        assert {:error, _} = dismiss(request)
      end)

    assert files() == []
    refute log =~ "sesame"
    assert kept(dir, "sesame") == []
  end

  test "of two devices answering one card the first wins, and the other's is not kept",
       %{dir: dir} do
    call = asking()
    request = card()

    answers =
      ["race-one", "race-two"]
      |> Enum.map(&Task.async(fn -> {&1, respond(request, %{"secret" => &1})} end))
      |> Task.await_many(Wait.ms())

    assert [{won, {:ok, _}}] = Enum.filter(answers, &match?({_, {:ok, _}}, &1))
    assert {:ok, %{"path" => path}} = Task.await(call, Wait.ms())
    assert File.read!(path) == won
    assert files() == [Path.basename(path)]
    assert kept(dir, "race-") == []
  end

  for {how, status} <- [finish: "completed", finish: "interrupted", abandon: "interrupted"] do
    test "a card closes with its turn (#{how}, #{status}), and an answer after that is not kept",
         %{dir: dir} do
      call = asking()
      request = card()
      end_turn(unquote(how), unquote(status))

      assert {:ok, %{"status" => "declined"}} = Task.await(call, Wait.ms())
      assert {:error, _} = respond(request, %{"secret" => "after-the-turn"})
      assert files() == []
      assert kept(dir, "after-the-turn") == []
      state = Streams.state(@thread)
      assert [%{"status" => "cancelled"}] = requests()
      assert StreamState.get(state, "node")[request["nodeId"]]["status"] != "waiting"
      refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["status"] == "waiting"))
      assert {:error, message} = call(@wanted)
      assert message =~ "running turn"

      # The next turn's agent asks on a card of its own.
      {:ok, _} = Streams.commit(@thread, :thread, turn(ids("run-2"), 2, Entities.now()))
      call = asking()
      assert %{"id" => id} = next = card()
      assert id != request["id"]
      dismiss(next)
      Task.await(call, Wait.ms())
    end
  end

  # As its provider reports it, and as the MC does when nothing drives the run.
  defp end_turn(:finish, status) do
    state = %{thread_id: @thread, turn: %{ids: ids("run-1"), cwd: nil, run_ordinal: 1}}
    TurnWriter.finish(state, status, nil)
  end

  defp end_turn(:abandon, status), do: TurnWriter.abandon(@thread, "run-1", status, nil)

  test "an answer with a review comment added to it is refused, and the card stays" do
    call = asking()
    request = card()
    context = %{"context" => %{"version" => 1, "records" => []}}
    assert {:error, message} = respond(request, %{"secret" => "typed [link](x)"}, context)
    assert inspect(message) =~ "without files or comments"
    assert files() == []
    assert card()["id"] == request["id"]
    dismiss(request)
    Task.await(call, Wait.ms())
  end

  test "a call that waited as long as it may finds its card open, and the next joins it" do
    # An ACP agent's calls are the ones that end before the user is back.
    Env.put_app(:acp_max_wait_ms, 20)
    assert {:ok, %{"status" => "waiting"}} = call(@wanted, "opencode")
    assert {:ok, %{"status" => "waiting"}} = call(@wanted, "opencode")
    assert [request] = requests()
    assert {:ok, _} = respond(request, %{"secret" => "x"})
    assert {:ok, %{"status" => "saved"}} = call(@wanted)
  end

  test "each value has a card of its own" do
    calls = for label <- ~w(User Password PIN), do: asking(%{@wanted | "label" => label})
    for label <- ~w(User Password PIN), do: assert(card(label))
    assert length(requests()) == 3

    for label <- ~w(PIN User Password),
        do: assert({:ok, _} = respond(card(label), %{"secret" => "value of #{label}"}))

    paths = for call <- calls, {:ok, %{"path" => path}} = Task.await(call, Wait.ms()), do: path

    assert Enum.map(paths, &File.read!/1) == [
             "value of User",
             "value of Password",
             "value of PIN"
           ]
  end

  test "a request that names no one value, or no web address, opens no card" do
    for args <- [
          %{@wanted | "label" => "User\nPassword"},
          %{@wanted | "label" => ["User", "Password"]},
          %{@wanted | "label" => "  "},
          %{@wanted | "label" => String.duplicate("a", 81)},
          %{@wanted | "reason" => String.duplicate("a", 501)},
          %{@wanted | "reason" => 4},
          Map.delete(@wanted, "reason"),
          Map.put(@wanted, "delivery", "reference"),
          Map.put(@wanted, "secrets", ["a", "b"]),
          Map.put(@wanted, "signInUrl", "javascript:alert(1)"),
          Map.put(@wanted, "signInUrl", "file:///etc/passwd"),
          Map.put(@wanted, "signInUrl", "https://"),
          Map.put(@wanted, "signInUrl", "https://a b"),
          Map.put(@wanted, "signInUrl", %{})
        ],
        do: assert({:error, _} = call(args))

    assert requests() == []
  end

  test "a card says where to sign in" do
    url = "https://auth.example.com/device"
    call = asking(Map.put(@wanted, "signInUrl", url))
    request = card()
    assert request["secret"]["signInUrl"] == url

    assert [%{"questions" => [%{"signInUrl" => ^url, "question" => text}]}] =
             StreamState.list(Streams.state(@thread), "turn-item")

    assert text =~ url
    dismiss(request)
    Task.await(call, Wait.ms())
  end

  test "a pasted secret is saved at once, exactly, with no card", %{dir: dir} do
    value = "  pasted-code 1234\r\n\tline two\n"

    log =
      capture_log(fn ->
        assert {:ok, %{"status" => "saved", "path" => path} = answer} =
                 call(Map.put(@wanted, "pastedSecret", value))

        assert File.read!(path) == value
        refute inspect(answer) =~ "pasted-code"

        for refused <- [
              Map.merge(@wanted, %{"pastedSecret" => value, "delivery" => "reference"}),
              Map.merge(@wanted, %{"pastedSecret" => [value]}),
              Map.merge(@wanted, %{"pastedSecret" => value, "more" => 1}),
              Map.merge(@wanted, %{"pastedSecret" => String.duplicate("pasted-code", 6_000)}),
              Map.merge(@wanted, %{"pastedSecret" => ""})
            ] do
          assert {:error, message} = call(refused)
          refute message =~ "pasted-code"
        end
      end)

    assert requests() == []
    assert length(files()) == 1
    refute log =~ "pasted-code"
    assert kept(dir, "pasted-code") == []
  end

  test "a failure tells nothing of the value it had", %{dir: dir} do
    # Something else is where the folder belongs.
    File.mkdir_p!(Path.dirname(SecretFiles.root()))
    File.write!(SecretFiles.root(), "in the way")

    log =
      capture_log(fn ->
        assert {:error, message} = call(Map.put(@wanted, "pastedSecret", "unlucky-value"))
        refute message =~ "unlucky-value"
        call = asking()
        request = card()
        assert {:error, message} = respond(request, %{"secret" => "unlucky-value"})
        refute inspect(message) =~ "unlucky-value"
        assert card()["id"] == request["id"]
        dismiss(request)
        Task.await(call, Wait.ms())
      end)

    refute log =~ "unlucky-value"
    assert kept(dir, "unlucky-value") == []
  end

  test "an agent whose commands cannot see the file is told so, not given a path" do
    {settings, version} = HalC2.Settings.get()
    sandboxed = %{@project => %{"agentSandbox" => "os"}}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", sandboxed), version)

    assert {:error, message} = call(@wanted)
    assert message =~ "sandbox"
    assert requests() == []
  end

  test "the sandbox its session started in counts, not what the project's setting says since",
       %{dir: dir} do
    alias HalC2.AgentSandbox.Proxy
    HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, Path.join(dir, "sockets"))
    start_supervised!(Proxy)

    Proxy.put_session(@thread, "a-sandbox")
    assert {:error, message} = call(@wanted)
    assert message =~ "sandbox"

    Proxy.put_session(@thread, :off)
    {settings, version} = HalC2.Settings.get()
    sandboxed = %{@project => %{"agentSandbox" => "os"}}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", sandboxed), version)

    assert {:ok, %{"status" => "saved"}} = call(Map.put(@wanted, "pastedSecret", "x"))
  end

  test "a plugin's sandboxed agent is told the same" do
    {:ok, _} =
      Streams.transact(@thread, :thread, fn state ->
        mark = %{"id" => "code-review", "sandboxed" => true}
        {[Orchestration.upsert(state, "thread", @thread, &Map.put(&1, "plugin", mark))], {:ok, 1}}
      end)

    Streams.flush_shell(@thread)
    assert {:error, message} = call(@wanted)
    assert message =~ "sandbox"
    assert requests() == []
  end

  test "another agent cannot answer the card" do
    call = asking()
    request = card()
    caller = %{thread_id: @thread, instance: "codex"}

    assert {:error, "capability_denied", message} =
             HalC2.Mcp.Tools.call(
               "hal_c2_pending_request_respond",
               %{"requestId" => request["id"], "answers" => %{"secret" => "x"}},
               caller
             )

    assert message =~ "Only the user"
    dismiss(request)
    Task.await(call, Wait.ms())
  end
end

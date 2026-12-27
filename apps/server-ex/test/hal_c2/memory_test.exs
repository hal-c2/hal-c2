for file <- ~w(guard graph memory nodes),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.MemoryTest do
  @moduledoc """
  The memory plugin's rules (`plugins/memory/mc`): what counts as a secret or as a tool
  bringing outside content in, how a project's memory is keyed, and what each change
  does to the graph. These are plain functions; the plugin process, its tools and its
  page are covered by `features/plugins/memory.feature`.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.Memory.{Graph, Guard}
  alias HalC2Plugins.Memory.Nodes.{Extract, Read, Save, Search}

  test "the package reads" do
    dir = Path.expand("../../../../plugins/memory", __DIR__)
    assert {:ok, manifest, sources, _hash} = HalC2.Plugins.Package.read(dir)
    assert manifest.id == "memory"

    assert Enum.map(sources, &Path.basename/1) == [
             "graph.ex",
             "guard.ex",
             "memory.ex",
             "nodes.ex"
           ]

    assert [%{"id" => "memory", "path" => "flows/memory.json"}] =
             manifest.package["contributes"]["flows"]

    assert Enum.map(manifest.package["contributes"]["nodeTypes"], & &1["type"]) ==
             ~w(extract save search read)
  end

  describe "redact/1" do
    test "blanks tokens, keys and assigned secrets, keeping the rest" do
      text =
        "deploy with ghp_abcdefghijklmnopqrstuvwxyz0123 and AKIAABCDEFGHIJKLMNOP; " <>
          "password = hunter22x, Authorization: Bearer abc.def-123456 to https://bob:pa55word@db.example.com/x"

      {redacted, count} = Guard.redact(text)

      assert count == 5
      refute redacted =~ "ghp_"
      refute redacted =~ "AKIA"
      refute redacted =~ "hunter22x"
      refute redacted =~ "abc.def-123456"
      refute redacted =~ "pa55word"
      assert redacted =~ "deploy with [redacted]"
      assert redacted =~ "password = [redacted]"
      assert redacted =~ "Bearer [redacted]"
      assert redacted =~ "https://[redacted]@db.example.com/x"
    end

    test "blanks a whole private key" do
      key =
        "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----"

      assert {"the key: [redacted] ends", 1} = Guard.redact("the key: #{key} ends")
    end

    test "blanks a quoted value whole, whatever it holds, keeping its quotes" do
      assert {~s({"password": "[redacted]", "user": "bob"}), 1} =
               Guard.redact(~s({"password": "correct horse, battery", "user": "bob"}))

      assert {"api_key='[redacted]'", 1} = Guard.redact("api_key='abc'")
      assert {~s(token: "[redacted]"), 0} = Guard.redact(~s(token: "[redacted]"))
    end

    test "a quote that cannot end the value does not close it, so a later secret inside goes too" do
      assert {~s(password="[redacted]"), 1} = Guard.redact(~s(password="abc token="xyz123"))
      assert {~s(password="[redacted]"), 1} = Guard.redact(~s(password="abc token=" xyz123"))
      assert {~s(password="[redacted]"), 1} = Guard.redact(~s(password="abc token="/xyz123"))
      assert {~s(password='[redacted]'), 1} = Guard.redact("password='abc api_key: 'xyz123'")

      assert {~s({"password":"[redacted]","token":"[redacted]"}), 2} =
               Guard.redact(~s({"password":"hunter22","token":"abcdef12"}))
    end

    test "a value may sit on the line after its key, but not prose, a key or an open quote" do
      assert {~s(password=\n"ordinary note), 0} = Guard.redact(~s(password=\n"ordinary note))

      assert {"password:\n  [redacted]\nuser: bob", 1} =
               Guard.redact("password:\n  hunter2000\nuser: bob")

      assert {"token:\r\n  [redacted]", 1} = Guard.redact("token:\r\n  abcdef123456")

      assert {"password:\n  rotate it every month", 0} =
               Guard.redact("password:\n  rotate it every month")

      assert {"password:\n  nested:\n    k: v", 0} =
               Guard.redact("password:\n  nested:\n    k: v")

      assert {~s(password:\n  "[redacted]"\nuser: bob), 1} =
               Guard.redact(~s(password:\n  "hunter22"\nuser: bob))

      assert {~s(password:\n  "[redacted]"\nuser: bob), 1} =
               Guard.redact(~s(password:\n  "sensitive token=xyz"\nuser: bob))

      assert {~s(password:\n  '[redacted]'), 1} =
               Guard.redact("password:\n  'abc token=' xyz123'")
    end

    test "an escaped quote does not end a quoted value, and one never closed runs to the line's end" do
      assert {~s(password="[redacted]" user=bob), 1} =
               Guard.redact(~s(password="abc\\"def ghi" user=bob))

      assert {"secret='[redacted]' next", 1} = Guard.redact("secret='it\\'s hidden' next")

      assert {~s(password="[redacted]"\nuser=bob), 1} =
               Guard.redact(~s(password="abc def ghi\nuser=bob))

      assert {~s(password=""), 0} = Guard.redact(~s(password=""))
    end

    test "leaves ordinary text alone, and redacting twice changes nothing" do
      text = "The API uses tokens that expire after 15 minutes; see docs/auth.md."
      assert {^text, 0} = Guard.redact(text)

      {once, _} = Guard.redact("token: sk-ant-abcdefghijklmnopqrstuvwx")
      assert {^once, 0} = Guard.redact(once)
    end
  end

  test "external?/1 knows the web, the browser and other MCP servers by any provider's name" do
    for tool <-
          ~w(WebFetch WebSearch web_search webfetch mcp__github__get_issue github.get_issue mcp__hal-c2__preview_navigate hal-c2.device_screenshot) do
      assert Guard.external?(tool), tool
    end

    for tool <-
          ~w(Bash Read Edit exec_command apply_patch mcp__hal-c2__memory_search hal-c2.delegate_task mcp__hal_c2__task_status) ++
            [nil, "", "mcp__"] do
      refute Guard.external?(tool), inspect(tool)
    end
  end

  test "project_key/2 keys by the remote, the same for every spelling, else by the MC's project" do
    assert Guard.project_key(%{"host" => "github.com", "repository" => "Acme/API"}, "p1") ==
             "git:github.com/acme/api"

    assert Guard.project_key(%{"host" => "GitHub.com", "repository" => "acme/api"}, "p2") ==
             "git:github.com/acme/api"

    assert Guard.project_key(nil, "p3") == "project:p3"
  end

  describe "memory.extract extraction rules" do
    test "extracts inline markers with typed entities, untyped entities and fallback entity" do
      text = """
      Finished the migration and ran tests.

      Remember: auth-service (service): Issues JWTs that expire after 15 minutes
      - Decision: api-versioning: Always use /v2 prefix for new endpoints
      **Convention:** Keep migrations reversible
      Remember: auth-service: Issues JWTs that expire after 15 minutes
      Remember: auth-service: Rotates signing keys weekly
      """

      assert Extract.extract_entities(text, "Auth work", "note") == [
               %{
                 "name" => "auth-service",
                 "type" => "service",
                 "observations" => [
                   "Issues JWTs that expire after 15 minutes",
                   "Rotates signing keys weekly"
                 ]
               },
               %{
                 "name" => "api-versioning",
                 "type" => "decision",
                 "observations" => ["Always use /v2 prefix for new endpoints"]
               },
               %{
                 "name" => "Auth work",
                 "type" => "convention",
                 "observations" => ["Keep migrations reversible"]
               }
             ]
    end

    test "extracts bullet items inside memory markdown sections and stops at next heading" do
      text = """
      ## Summary
      - Not a memory bullet.

      ## Decisions
      - billing (service): Charges in integer cents
      - Keep webhooks idempotent

      ## Next steps
      - Open PR
      """

      assert Extract.extract_entities(text, "Billing", "note") == [
               %{
                 "name" => "billing",
                 "type" => "service",
                 "observations" => ["Charges in integer cents"]
               },
               %{
                 "name" => "Billing",
                 "type" => "decision",
                 "observations" => ["Keep webhooks idempotent"]
               }
             ]
    end

    test "returns empty list for ordinary turns without memory markers" do
      assert Extract.extract_entities("All 42 tests passed. Nothing else to note.", "Auth") == []
      assert Extract.extract_entities("   \n  ", "Auth") == []
      assert Extract.extract_entities(nil, "Auth") == []
    end

    test "node specs are valid and memory.extract branches" do
      assert Extract.branches?() == true
      assert Extract.spec()["type"] == "extract"
      assert Save.spec()["type"] == "save"
      assert Search.spec()["type"] == "search"
      assert Read.spec()["type"] == "read"
    end
  end

  @by %{"tier" => "agent", "threadId" => "t1", "threadTitle" => "Auth", "provider" => "codex"}

  defp create!(graph, key, input) do
    {:ok, input, _} = Graph.check("create", input)
    {:ok, graph, summary} = Graph.apply_op(graph, key, "acme/api", "create", input, @by, "now")
    {graph, summary}
  end

  describe "changes" do
    test "create adds entities with provenance, then only new facts and relations" do
      {graph, summary} =
        create!(Graph.new(), "git:github.com/acme/api", %{
          "entities" => [
            %{"name" => "auth", "type" => "service", "observations" => ["Uses JWT", "Uses JWT"]},
            %{"name" => "db", "type" => "service"}
          ],
          "relations" => [%{"from" => "auth", "type" => "uses", "to" => "db"}]
        })

      assert summary == %{"created" => ["auth", "db"], "related" => 1}
      [jwt] = graph["scopes"]["git:github.com/acme/api"]["entities"]["auth"]["observations"]

      assert %{"content" => "Uses JWT", "tier" => "agent", "threadId" => "t1", "at" => "now"} =
               jwt

      {graph, summary} =
        create!(graph, "git:github.com/acme/api", %{
          "entities" => [%{"name" => "auth", "observations" => ["Uses JWT", "Tokens last 15m"]}],
          "relations" => [%{"from" => "auth", "type" => "uses", "to" => "db"}]
        })

      assert summary == %{"created" => [], "related" => 0}

      assert ["Uses JWT", "Tokens last 15m"] ==
               Enum.map(
                 graph["scopes"]["git:github.com/acme/api"]["entities"]["auth"]["observations"],
                 & &1["content"]
               )
    end

    test "a relation or observation names entities the scope has" do
      {graph, _} = create!(Graph.new(), "user", %{"entities" => [%{"name" => "me"}]})

      {:ok, input, _} =
        Graph.check("create", %{
          "relations" => [%{"from" => "me", "type" => "likes", "to" => "tea"}]
        })

      assert {:error, "No entity tea in this memory; create it first."} =
               Graph.apply_op(graph, "user", "You", "create", input, @by, "now")

      {:ok, input, _} =
        Graph.check("observe", %{"observations" => [%{"entity" => "tea", "contents" => ["hot"]}]})

      assert {:error, "No entity tea in this memory; create it first."} =
               Graph.apply_op(graph, "user", "You", "observe", input, @by, "now")
    end

    test "check refuses what is empty, too long or too many, and redacts" do
      assert {:error, "Give entities or relations to create."} = Graph.check("create", %{})

      assert {:error, "Give an entity name."} =
               Graph.check("create", %{"entities" => [%{"name" => " "}]})

      assert {:error, "an observation is longer than 2000 characters."} =
               Graph.check("create", %{
                 "entities" => [%{"name" => "x", "observations" => [String.duplicate("a", 2001)]}]
               })

      assert {:error, "entities: at most 50 at once."} =
               Graph.check("create", %{"entities" => for(n <- 1..51, do: %{"name" => "e#{n}"})})

      assert {:ok, %{"entities" => [%{"observations" => ["key [redacted]"]}]}, 1} =
               Graph.check("create", %{
                 "entities" => [
                   %{"name" => "x", "observations" => ["key sk-abcdefghijklmnopqrstuvwxyz"]}
                 ]
               })
    end

    test "delete takes an entity's relations with it, and an empty project scope goes" do
      key = "git:github.com/acme/api"

      {graph, _} =
        create!(Graph.new(), key, %{
          "entities" => [%{"name" => "auth", "observations" => ["a"]}, %{"name" => "db"}],
          "relations" => [%{"from" => "auth", "type" => "uses", "to" => "db"}]
        })

      [%{"id" => id}] = graph["scopes"][key]["entities"]["auth"]["observations"]
      {:ok, input, _} = Graph.check("delete", %{"observations" => [id], "entities" => ["db"]})
      {:ok, graph, summary} = Graph.apply_op(graph, key, nil, "delete", input, @by, "now")

      assert summary == %{"deleted" => 3}
      assert graph["scopes"][key]["relations"] == []
      assert graph["scopes"][key]["entities"]["auth"]["observations"] == []

      {:ok, input, _} = Graph.check("delete", %{"entities" => ["auth"]})
      {:ok, graph, _} = Graph.apply_op(graph, key, nil, "delete", input, @by, "now")
      assert graph["scopes"] == %{}
    end
  end

  test "a delete naming a secret is refused, and one naming what was redacted is not" do
    assert {:error, "A name to delete looks like a secret" <> _} =
             Graph.check("delete", %{"entities" => ["deploy ghp_abcdefghijklmnopqrstuvwxyz0123"]})

    assert {:error, _} =
             Graph.check("delete", %{
               "relations" => [%{"from" => "a", "type" => "password: hunter22x", "to" => "b"}]
             })

    assert {:ok, %{"entities" => ["password: [redacted]"]}, 0} =
             Graph.check("delete", %{"entities" => ["password: [redacted]"]})
  end

  test "a scope holds a bounded number of relations, and a duplicate is not one more" do
    {graph, _} =
      create!(Graph.new(), "user", %{
        "entities" => [%{"name" => "a"}, %{"name" => "b"}]
      })

    full = for n <- 1..5_000, do: %{"from" => "a", "type" => "r#{n}", "to" => "b"}
    graph = put_in(graph, ["scopes", "user", "relations"], full)

    {:ok, again, 0} = Graph.check("create", %{"relations" => [hd(full)]})

    assert {:ok, _, %{"related" => 0}} =
             Graph.apply_op(graph, "user", "You", "create", again, @by, "now")

    {:ok, more, 0} =
      Graph.check("create", %{"relations" => [%{"from" => "b", "type" => "r", "to" => "a"}]})

    assert {:error, "This memory holds at most 5000 relations" <> _} =
             Graph.apply_op(graph, "user", "You", "create", more, @by, "now")
  end

  test "valid?/1 takes only the graph's own shape, with proposals that check as made" do
    assert Graph.valid?(Graph.new())
    {graph, _} = create!(Graph.new(), "user", %{"entities" => [%{"name" => "a"}]})
    assert Graph.valid?(graph)

    {:ok, input, _} =
      Graph.check("observe", %{"observations" => [%{"entity" => "a", "contents" => ["x"]}]})

    {:ok, proposed, _} = Graph.propose(graph, "user", "You", "observe", input, @by, "why", "now")
    assert Graph.valid?(proposed)

    refute Graph.valid?(%{"scopes" => %{"user" => %{}}, "pending" => [], "next" => 1})
    refute Graph.valid?(put_in(graph, ["scopes", "user", "entities", "a", "observations"], [%{}]))
    refute Graph.valid?(put_in(graph, ["scopes", "user", "relations"], [%{"from" => "a"}]))

    unchecked = %{
      "entities" => [%{"name" => "a", "type" => "t", "observations" => ["token: abcdefgh1"]}],
      "relations" => []
    }

    [p] = proposed["pending"]

    refute Graph.valid?(%{
             proposed
             | "pending" => [%{p | "op" => "create", "input" => unchecked}]
           })
  end

  describe "proposals" do
    test "two graphs never give the same id, so an id from one cannot name a thing in the other" do
      {:ok, input, _} =
        Graph.check("create", %{"entities" => [%{"name" => "x", "observations" => ["y"]}]})

      by = %{@by | "tier" => "untrusted-external"}

      {:ok, earlier, earlier_id} =
        Graph.propose(Graph.new(), "user", "You", "create", input, by, "why", "now")

      {:ok, later, later_id} =
        Graph.propose(Graph.new(), "user", "You", "create", input, by, "why", "now")

      assert earlier_id != later_id
      assert {:error, _} = Graph.approve(later, earlier_id, "later")
      assert {:ok, _, _} = Graph.approve(earlier, earlier_id, "later")
    end

    test "approving applies the change as the user's, keeping who proposed it" do
      {:ok, input, _} =
        Graph.check("create", %{"entities" => [%{"name" => "x", "observations" => ["y"]}]})

      by = %{@by | "tier" => "untrusted-external"}

      {:ok, graph, id} =
        Graph.propose(Graph.new(), "user", "You", "create", input, by, "why", "now")

      assert graph["scopes"] == %{}
      assert [%{"id" => ^id, "reason" => "why"}] = graph["pending"]

      {:ok, graph, _} = Graph.approve(graph, id, "later")
      assert graph["pending"] == []

      assert [%{"tier" => "human-approved", "threadId" => "t1", "content" => "y"}] =
               graph["scopes"]["user"]["entities"]["x"]["observations"]

      assert {:error, _} = Graph.approve(graph, id, "later")
    end

    test "rejecting drops the change, and a proposal that no longer applies keeps waiting" do
      {:ok, input, _} =
        Graph.check("observe", %{"observations" => [%{"entity" => "gone", "contents" => ["y"]}]})

      {:ok, graph, id} =
        Graph.propose(Graph.new(), "user", "You", "observe", input, @by, "why", "now")

      assert {:error, "No entity gone in this memory; create it first."} =
               Graph.approve(graph, id, "now")

      assert [%{"id" => ^id}] = graph["pending"]

      {:ok, graph} = Graph.reject(graph, id)
      assert graph["pending"] == []
      assert {:error, _} = Graph.reject(graph, id)
    end
  end

  describe "reading" do
    setup do
      {graph, _} =
        create!(Graph.new(), "git:github.com/acme/api", %{
          "entities" => [
            %{
              "name" => "auth",
              "type" => "service",
              "observations" => ["Uses JWT", "Login at /login"]
            },
            %{
              "name" => "billing",
              "type" => "service",
              "observations" => ["Talks to auth with JWT"]
            }
          ],
          "relations" => [%{"from" => "billing", "type" => "calls", "to" => "auth"}]
        })

      {graph, _} =
        create!(graph, "user", %{
          "entities" => [%{"name" => "style", "observations" => ["Short PRs"]}]
        })

      %{graph: graph}
    end

    test "search needs every word, ranks name matches first and shows matching facts", %{
      graph: graph
    } do
      keys = ["user", "git:github.com/acme/api"]

      assert [%{"name" => "auth"}, %{"name" => "billing"}] = Graph.search(graph, keys, "auth")

      assert [
               %{"name" => "auth", "observations" => [%{"content" => "Uses JWT"}]},
               %{"name" => "billing"}
             ] =
               Graph.search(graph, keys, "jwt")

      assert [] = Graph.search(graph, keys, "jwt postgres")
      assert [] = Graph.search(graph, ["user"], "jwt")
      assert [] = Graph.search(graph, keys, "  ")
    end

    test "open gives whole entities and their relations; read an outline", %{graph: graph} do
      keys = ["user", "git:github.com/acme/api"]

      assert %{
               "entities" => [%{"name" => "auth", "observations" => [_, _]}],
               "relations" => [%{"from" => "billing"}]
             } =
               Graph.open(graph, keys, ["auth", "nothing"])

      both =
        create!(graph, "user", %{"entities" => [%{"name" => "auth", "observations" => ["Mine"]}]})
        |> elem(0)

      assert %{"entities" => [%{"scope" => "user"}, %{"scope" => "git:github.com/acme/api"}]} =
               Graph.open(both, keys, ["auth"])

      outline = Graph.read(graph, keys, 0)
      assert Enum.map(outline["entities"], & &1["name"]) == ["auth", "billing", "style"]
      assert Enum.all?(outline["entities"], &(&1["observations"] == []))
      assert [%{"observationCount" => 2} | _] = outline["entities"]
      assert outline["truncated"] == false

      assert [%{"observations" => [%{"content" => "Login at /login"}]} | _] =
               Graph.read(graph, keys, 1)["entities"]
    end
  end

  test "open gives at most 20 entities across scopes, and only their relations" do
    names = for n <- 1..15, do: "e#{String.pad_leading("#{n}", 2, "0")}"
    entities = for name <- names, do: %{"name" => name}
    relations = [%{"from" => "e14", "type" => "next", "to" => "e15"}]

    {graph, _} = create!(Graph.new(), "user", %{"entities" => entities})
    {graph, _} = create!(graph, "p", %{"entities" => entities, "relations" => relations})

    opened = Graph.open(graph, ["user", "p"], names)
    assert length(opened["entities"]) == 20
    assert Enum.take(opened["entities"], 15) |> Enum.all?(&(&1["scope"] == "user"))
    assert List.last(opened["entities"])["name"] == "e05"
    assert opened["relations"] == []
  end

  test "the user's edit replaces a fact as theirs, redacted" do
    {graph, _} =
      create!(Graph.new(), "user", %{"entities" => [%{"name" => "x", "observations" => ["y"]}]})

    [%{"id" => id}] = graph["scopes"]["user"]["entities"]["x"]["observations"]

    {:ok, graph} = Graph.edit(graph, "user", id, "token: abcdefgh123", "later")

    assert [
             %{
               "content" => "token: [redacted]",
               "tier" => "human-approved",
               "editedAt" => "later"
             }
           ] =
             graph["scopes"]["user"]["entities"]["x"]["observations"]

    assert {:error, "There is no observation o99 in this memory."} =
             Graph.edit(graph, "user", "o99", "z", "now")

    assert {:error, _} = Graph.edit(graph, "nowhere", id, "z", "now")
  end
end

defmodule HalC2.MemoryServerTest do
  @moduledoc """
  Regressions in the memory plugin's process that `prop/hal_c2/memory_prop_test.exs`
  found.
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.Memory
  alias HalC2Plugins.Memory.Nodes.{Extract, Read, Save, Search}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))

    on_exit(fn ->
      case previous do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    data = HalC2.Plugins.Host.data_dir("memory")
    File.mkdir_p!(data)
    {:ok, memory_file: Path.join(data, "memory.json")}
  end

  test "forgetting held memory is refused, so the unreadable file stays", %{memory_file: file} do
    File.write!(file, "not memory")
    start_supervised!({Memory, %{}})

    assert {:error, "Memory is held: " <> _} = Memory.call("forget", %{"key" => "user"}, %{})
    assert File.read!(file) == "not memory"
  end

  @create %{"entities" => [%{"name" => "auth", "observations" => ["Issues JWTs"]}]}

  defp write(thread_id, key \\ "user") do
    {:ok, input, 0} = Memory.Graph.check("create", @create)

    GenServer.call(
      Memory,
      {:write, thread_id, :ok, key, key, "create", input, %{"threadId" => thread_id}}
    )
  end

  defp heard(event), do: GenServer.call(Memory, {:heard, event})

  # A turn starting a new conversation; a thread the plugin does not follow has its
  # earlier turns judged as `judged`.
  defp new_conversation(thread_id, extra \\ %{}, judged \\ :clean) do
    event =
      Map.merge(
        %{"type" => "turn.started", "threadId" => thread_id, "newConversation" => true},
        extra
      )

    case heard(event) do
      {:judge, ^thread_id, _what} -> GenServer.call(Memory, {:judged, thread_id, judged})
      reply -> reply
    end
  end

  # Runs `fun` in a process that is a feed of its own, gone when `fun` returns.
  defp from_another_feed(fun), do: Task.async(fun) |> Task.await()

  # What memory.extract reads from run r1 of t1 for the user's memory.
  defp extract_user_candidate do
    {:ok, %{"candidate" => candidate}} =
      Extract.run(
        %{
          "event" => %{"runId" => "r1"},
          "thread" => %{"threadId" => "t1"},
          "text" => "Remember: auth: Uses JWT"
        },
        %{"scope" => "user"},
        %{}
      )

    candidate
  end

  test "a start the feed delivered from before events it dropped leaves the thread in doubt" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("t1")
    # The feed dropped events and still held one behind this one: both may have been
    # sent before the dropped ones, which may have been t1's.
    :ok = new_conversation("t2", %{"dropped" => 3, "waiting" => 1})
    :ok = new_conversation("t1")
    assert {:ok, %{"pending" => _}} = write("t1")

    # Sent after the dropped events.
    :ok = new_conversation("t1")
    assert {:ok, %{"created" => ["auth"]}} = write("t1")
  end

  test "a thread's writes wait for review once the feed that followed it is gone" do
    start_supervised!({Memory, %{}})
    from_another_feed(fn -> new_conversation("t1") end)
    assert {:ok, %{"pending" => _}} = write("t1")

    # A thread a new feed heard start since is followed again.
    :ok = new_conversation("t1")
    assert {:ok, %{"created" => ["auth"]}} = write("t1")
  end

  test "events a feed that went down held do not leave what the next feed delivers in doubt" do
    start_supervised!({Memory, %{}})

    # The feed dropped events, then went down before delivering those it held behind,
    # and the plugin heard it go before the next feed delivered anything.
    from_another_feed(fn ->
      new_conversation("t0", %{"dropped" => 1, "waiting" => 2})
    end)

    :sys.get_state(Memory)
    :ok = new_conversation("t1")
    assert {:ok, %{"created" => ["auth"]}} = write("t1")
  end

  test "a feed that replaced another leaves what the old one followed in doubt" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("t1")
    from_another_feed(fn -> new_conversation("t2") end)
    assert {:ok, %{"pending" => _}} = write("t1")
  end

  test "reading memory again while it is not held keeps what has not been saved", %{
    memory_file: file
  } do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("t1")
    {:ok, _} = write("t1")
    File.write!(file, JSON.encode!(Memory.Graph.new()))

    assert {:ok, %{}} = Memory.call("readAgain", %{}, %{})
    assert [%{"entities" => 1} | _] = Memory.summary(:sys.get_state(Memory))["scopes"]
  end

  test "starting afresh never gives an id an earlier proposal had", %{memory_file: file} do
    start_supervised!({Memory, %{}})
    {:ok, %{"pending" => earlier}} = write("t1")
    :ok = stop_supervised(Memory)
    File.write!(file, "not memory")
    start_supervised!({Memory, %{}})

    {:ok, _} = Memory.call("startAfresh", %{}, %{})
    assert {:ok, %{"pending" => id}} = write("t1")
    assert id != earlier
  end

  # The process cannot set the clock back; "two graphs never give the same id" covers
  # ids repeating whatever the clock does. This is the page's refusal end to end.
  test "the page's approval of a proposal from memory set aside is refused, and what waits now stays",
       %{memory_file: file} do
    start_supervised!({Memory, %{}})
    {:ok, %{"pending" => stale}} = write("t1")
    :ok = stop_supervised(Memory)
    File.write!(file, "not memory")
    start_supervised!({Memory, %{}})
    {:ok, _} = Memory.call("startAfresh", %{}, %{})
    {:ok, %{"pending" => waiting}} = write("t1")

    assert {:error, _} = Memory.call("approve", %{"id" => stale}, %{})
    assert [%{"id" => ^waiting}] = Memory.summary(:sys.get_state(Memory))["pending"]
  end

  test "a file from before ids had a generation is read, and new ids get one", %{
    memory_file: file
  } do
    File.write!(file, ~s({"scopes":{},"pending":[],"next":7}))
    start_supervised!({Memory, %{}})
    {:ok, %{"pending" => id}} = write("t1")

    assert id =~ ~r/^p[A-Za-z0-9_-]{8}-7$/
  end

  test "starting afresh keeps every unreadable file set aside before", %{memory_file: file} do
    File.write!(file, "not memory")
    start_supervised!({Memory, %{}})
    now = System.os_time(:second)
    earlier = for at <- [now, now + 1], do: "#{file}.unreadable-#{at}"
    Enum.each(earlier, &File.write!(&1, "set aside before"))

    {:ok, %{"keptAs" => kept}} = Memory.call("startAfresh", %{}, %{})
    assert File.read!(Path.join(Path.dirname(file), kept)) == "not memory"
    assert Enum.all?(earlier, &(File.read!(&1) == "set aside before"))
  end

  test "a file of the wrong shape is held, not read", %{memory_file: file} do
    File.write!(file, ~s({"scopes":{"user":{}},"pending":[],"next":1}))
    start_supervised!({Memory, %{}})

    assert {:error, "Memory is held: memory.json is not memory" <> _} =
             GenServer.call(Memory, {:read, &Memory.Graph.read(&1, ["user"], 0)})
  end

  test "memory whose folder cannot be made is held, and the plugin runs", %{tmp_dir: dir} do
    home = Path.join(dir, "a-file")
    File.write!(home, "")
    Application.put_env(:hal_c2, :home, home)
    start_supervised!({Memory, %{}})

    assert {:error, "Memory is held: memory.json's folder could not be made" <> _} =
             GenServer.call(Memory, {:read, &Memory.Graph.read(&1, ["user"], 0)})

    assert {:error, "memory.json's folder could not be made" <> _} =
             Memory.call("startAfresh", %{}, %{})
  end

  defp called(thread_id, tool),
    do: heard(%{"type" => "turn.item", "threadId" => thread_id, "tool" => tool})

  # A turn that continues a conversation the plugin may not know, judged as `judged`.
  defp continued(thread_id, judged, extra \\ %{}) do
    event = Map.merge(%{"type" => "turn.started", "threadId" => thread_id}, extra)

    case heard(event) do
      :ok -> :ok
      {:judge, ^thread_id, _what} -> GenServer.call(Memory, {:judged, thread_id, judged})
    end
  end

  test "a provider's own web search, whose item names no tool, brings outside content in" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("t1")
    :ok = heard(%{"type" => "turn.item", "threadId" => "t1", "itemType" => "web_search"})

    assert {:ok, %{"pending" => _, "message" => message}} = write("t1")
    assert message =~ "(it called web_search)"
  end

  test "a thread delegated from a tainted thread starts tainted, whatever its conversation" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = called("parent", "WebFetch")
    :ok = new_conversation("child", %{"parent" => "parent"})

    assert {:ok, %{"pending" => _, "message" => message}} = write("child")
    assert message =~ "the thread that delegated it took in outside content"

    # The parent starting afresh does not take back what it gave the child.
    :ok = new_conversation("parent")
    assert {:ok, %{"pending" => _}} = write("child")
    assert {:ok, %{"created" => ["auth"]}} = write("parent")
  end

  test "a running child, and its own child, are tainted when the thread that delegated it is" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = new_conversation("child", %{"parent" => "parent"})
    :ok = new_conversation("grandchild", %{"parent" => "child"})
    assert {:ok, %{"created" => ["auth"]}} = write("grandchild")

    :ok = called("parent", "mcp__github__get_issue")
    assert {:ok, %{"pending" => _}} = write("child")
    assert {:ok, %{"pending" => _}} = write("grandchild")
  end

  test "after a restart a child's writes wait until the thread that delegated it is judged again" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = called("parent", "WebFetch")
    :ok = new_conversation("child", %{"parent" => "parent"})

    stop_supervised!(Memory)
    start_supervised!({Memory, %{}})

    # The child's own history brought nothing in; its parent is not followed yet.
    :ok = continued("child", :clean, %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("child")

    # Its parent's history says what the plugin forgot.
    :ok = continued("parent", {:tainted, "it called WebFetch"})
    assert {:ok, %{"pending" => _, "message" => message}} = write("child")
    assert message =~ "the thread that delegated it"
  end

  test "after a restart a child writes once the thread that delegated it is judged clean" do
    start_supervised!({Memory, %{}})
    stop_supervised!(Memory)
    start_supervised!({Memory, %{}})

    :ok = continued("child", :clean, %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("child")
    :ok = continued("parent", :clean)
    assert {:ok, %{"created" => ["auth"]}} = write("child")
  end

  test "a delegated thread keeps what reached it through its own new conversations" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = new_conversation("child", %{"parent" => "parent"})
    :ok = called("parent", "WebFetch")

    # The parent starts afresh, then the child does: what its parent asked of it still
    # came from outside.
    :ok = new_conversation("parent")
    :ok = new_conversation("child", %{"parent" => "parent"})
    assert {:ok, %{"pending" => _, "message" => message}} = write("child")
    assert message =~ "the thread that delegated it took in outside content"

    # So does its own child, even when it had taken in outside content itself first.
    :ok = new_conversation("grandchild", %{"parent" => "child"})
    :ok = new_conversation("grandchild", %{"parent" => "child"})
    assert {:ok, %{"pending" => _}} = write("grandchild")
    assert {:ok, %{"created" => ["auth"]}} = write("parent")
  end

  test "a delegated thread that took in outside content itself keeps its parent's after a new conversation" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = new_conversation("child", %{"parent" => "parent"})
    :ok = called("child", "WebFetch")
    :ok = called("parent", "WebFetch")

    :ok = new_conversation("parent")
    :ok = new_conversation("child", %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("child")
  end

  test "after a restart a parent's new conversation judges its earlier one for its children" do
    start_supervised!({Memory, %{}})
    :ok = new_conversation("parent")
    :ok = called("parent", "WebFetch")
    :ok = new_conversation("child", %{"parent" => "parent"})

    stop_supervised!(Memory)
    start_supervised!({Memory, %{}})

    :ok = continued("child", :clean, %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("child")

    # The parent starts afresh: its own writes go through, but what it took in before
    # reached the child.
    :ok = new_conversation("parent", %{}, {:tainted, "it called WebFetch"})
    assert {:ok, %{"created" => ["auth"]}} = write("parent")
    assert {:ok, %{"pending" => _, "message" => message}} = write("child")
    assert message =~ "the thread that delegated it took in outside content"

    # A child the plugin hears of only now was delegated before, too.
    :ok = continued("other", :clean, %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("other")
  end

  test "after a restart a parent's new conversation judged clean releases its children" do
    start_supervised!({Memory, %{}})
    :ok = continued("child", :clean, %{"parent" => "parent"})
    assert {:ok, %{"pending" => _}} = write("child")

    :ok = new_conversation("parent", %{}, :clean)
    assert {:ok, %{"created" => ["auth"]}} = write("child")
  end

  test "forgetting a scope drops the proposals waiting for it" do
    start_supervised!({Memory, %{}})
    {:ok, %{"pending" => _}} = write("t1", "git:github.com/acme/api")
    {:ok, %{"pending" => kept}} = write("t1", "user")
    {:ok, _} = Memory.call("forget", %{"key" => "git:github.com/acme/api"}, %{})

    assert [%{"id" => ^kept}] = Memory.summary(:sys.get_state(Memory))["pending"]
  end

  test "the page adds nothing to a scope another client forgot" do
    start_supervised!({Memory, %{}})
    change = %{"entities" => [%{"name" => "auth", "observations" => ["Issues JWTs"]}]}
    {:ok, input, 0} = Memory.Graph.check("create", change)

    write =
      {:write, "t1", :ok, "git:github.com/acme/api", "acme/api", "create", input,
       %{"threadId" => "t1"}}

    # A thread the plugin did not follow proposes; approving keeps it.
    {:ok, %{"pending" => id}} = GenServer.call(Memory, write)
    {:ok, _} = Memory.call("approve", %{"id" => id}, %{})
    {:ok, _} = Memory.call("forget", %{"key" => "git:github.com/acme/api"}, %{})

    add = %{"key" => "git:github.com/acme/api", "entity" => "auth", "content" => "x"}
    assert {:error, "There is no such memory."} = Memory.call("add", add, %{})
    assert [%{"key" => "user"}] = Memory.summary(:sys.get_state(Memory))["scopes"]
  end

  describe "flow nodes" do
    # memory.extract asks a turn's thread whether it is still here (`Host.turn_answer/3`):
    # the threads these turns ran in exist, and the plugin may observe turns.
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :settings_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :settings_check_ms) end)
      start_supervised!(HalC2.Settings)
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)

      {settings, version} = HalC2.Settings.get()
      plugins = %{"memory" => %{"enabled" => true, "granted" => ["turns:observe"]}}
      {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)

      for id <- ~w(t1 t-without-project) do
        {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"id" => id}}}])
      end

      :ok
    end

    test "memory.extract emits redacted candidates for clean turns and skips tainted, empty or non-completed turns" do
      start_supervised!({Memory, %{}})

      :ok =
        new_conversation("t1", %{"runId" => "r1", "provider" => "codex", "model" => "gpt-5.4"})

      assert {:ok, %{"candidate" => candidate}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1", "title" => "Auth"},
                   "status" => "completed",
                   "text" =>
                     "Remember: auth-service (service): Uses token ghp_0123456789abcdef0123456789abcdef0123"
                 },
                 %{"scope" => "user"},
                 %{}
               )

      assert candidate["scope"] == "user"
      assert candidate["redactions"] == 1
      assert candidate["by"]["provider"] == "codex"
      assert candidate["by"]["model"] == "gpt-5.4"
      assert candidate["summary"] =~ "[redacted]"
      refute candidate["summary"] =~ "ghp_"

      # Non-completed turn skips cleanly without emitting candidate.
      assert {:ok, %{"skipped" => %{"reason" => "turn ended with status failed"}}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "status" => "failed",
                   "text" => "Remember: auth-service: Broken"
                 },
                 %{"scope" => "user"},
                 %{}
               )

      # Ordinary turn without memory markers skips cleanly.
      assert {:ok, %{"skipped" => %{"reason" => "no candidate memories found in turn"}}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "status" => "completed",
                   "text" => "All tests pass."
                 },
                 %{"scope" => "user"},
                 %{}
               )

      # Tainted turn skips cleanly.
      :ok = called("t1", "WebFetch")

      assert {:ok, %{"skipped" => %{"reason" => reason}}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "status" => "completed",
                   "text" => "Remember: auth-service: Untrusted fact"
                 },
                 %{"scope" => "user"},
                 %{}
               )

      assert reason =~ "WebFetch"
    end

    test "memory.extract skips a turn whose thread has no project, and still refuses an unknown scope" do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})

      turn = %{
        "event" => %{"runId" => "r1"},
        "thread" => %{"threadId" => "t1"},
        "status" => "completed",
        "text" => "Remember: auth: Uses JWT"
      }

      assert {:ok, %{"skipped" => %{"reason" => reason}}} =
               Extract.run(turn, %{"scope" => "project"}, %{})

      assert reason =~ "no project memory"

      assert {:ok, %{"skipped" => %{"reason" => ^reason}}} = Extract.run(turn, %{}, %{})

      assert {:error, "scope is user or project, not \"team\"."} =
               Extract.run(turn, %{"scope" => "team"}, %{})
    end

    test "memory.save enforces secret redaction, persists flow provenance, and memory.search/read read it back" do
      start_supervised!({Memory, %{}})

      raw_candidate = %{
        "scope" => "user",
        "entities" => [
          %{
            "name" => "deploy",
            "type" => "service",
            "observations" => ["Uses key AKIAABCDEFGHIJKLMNOP"]
          }
        ],
        "by" => %{
          "threadId" => "t1",
          "threadTitle" => "Deploy",
          "provider" => "codex",
          "model" => "gpt-5.4"
        }
      }

      assert {:ok, %{"result" => result}} =
               Save.run(%{"candidate" => raw_candidate}, %{}, %{})

      assert result["created"] == ["deploy"]
      assert result["scope"] == "user"
      assert result["redacted"] =~ "1 secret"

      assert {:ok, %{"entities" => [%{"name" => "deploy", "observations" => [obs]}]}} =
               Search.run(%{"query" => "redacted"}, %{"scope" => "user"}, %{})

      assert obs["content"] == "Uses key [redacted]"
      refute obs["content"] =~ "AKIA"
      # No person approved it: nothing in ctx says a proposal fed it.
      assert obs["tier"] == "flow"
      assert obs["threadTitle"] == "Deploy"
      assert obs["provider"] == "codex"

      assert {:ok,
              %{
                "entities" => [%{"observations" => [%{"threadId" => "t1", "model" => "gpt-5.4"}]}]
              }} =
               Memory.call("scope", %{"key" => "user"}, %{})

      assert {:ok, %{"entities" => [%{"name" => "deploy", "observations" => [read_obs]}]}} =
               Read.run(%{}, %{"scope" => "user", "observations" => 1}, %{})

      assert read_obs["content"] == "Uses key [redacted]"
    end

    test "memory.extract redacts a marked note whole before splitting it, so a password's value never stands bare" do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})

      text = """
      Remember: password: hunter2xyz
      Remember: password=hunter3xyz
      Remember: auth-service (service): Uses JWT
      Decision: billing: Invoices go out monthly
      """

      assert {:ok, %{"candidate" => candidate}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "text" => text
                 },
                 %{"scope" => "user"},
                 %{}
               )

      kept = JSON.encode!(candidate)
      refute kept =~ "hunter2"
      refute kept =~ "hunter3"
      assert candidate["redactions"] == 2
      entities = Map.new(candidate["input"]["entities"], &{&1["name"], &1})
      assert entities["auth-service"]["type"] == "service"
      assert entities["auth-service"]["observations"] == ["Uses JWT"]
      assert entities["billing"]["type"] == "decision"
      assert entities["billing"]["observations"] == ["Invoices go out monthly"]
    end

    test "memory.extract skips a finished run once another conversation of its thread started" do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "rA", "provider" => "codex", "model" => "m1"})
      # Run B starts a new conversation before Extract inspects run A.
      :ok = new_conversation("t1", %{"runId" => "rB", "provider" => "codex", "model" => "m2"})

      turn = fn run_id ->
        %{
          "event" => %{"runId" => run_id},
          "thread" => %{"threadId" => "t1"},
          "text" => "Remember: auth: Uses JWT"
        }
      end

      assert {:ok, %{"skipped" => %{"reason" => reason}}} =
               Extract.run(turn.("rA"), %{"scope" => "user"}, %{})

      assert reason =~ "has not followed this run's conversation"

      # A later run of the same conversation leaves B's own provider and model.
      :ok = continued("t1", :clean, %{"runId" => "rC", "provider" => "claude", "model" => "m3"})

      assert {:ok, %{"candidate" => %{"by" => %{"provider" => "codex", "model" => "m2"}}}} =
               Extract.run(turn.("rB"), %{"scope" => "user"}, %{})

      assert {:ok, %{"skipped" => %{"reason" => "turn names no run"}}} =
               Extract.run(Map.delete(turn.("rB"), "event"), %{"scope" => "user"}, %{})
    end

    test "memory.extract keeps what the proposal shows and what approving saves the same" do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})
      long_a = String.duplicate("a", 1_200)
      long_b = String.duplicate("b", 1_200)

      assert {:ok, %{"candidate" => candidate}} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "text" =>
                     "Remember: first (note): #{long_a}\nRemember: second (note): #{long_b}"
                 },
                 %{"scope" => "user"},
                 %{}
               )

      summary = candidate["summary"]
      assert byte_size(summary) <= 2 * 1024
      # What the proposal node shows is the summary whole.
      assert HalC2.Flows.State.cut(summary, 2 * 1024) == summary
      assert summary =~ long_a
      refute summary =~ long_b
      assert summary =~ "1 more left out"
      assert [%{"name" => "first", "observations" => [^long_a]}] = candidate["input"]["entities"]
    end

    test "memory.save trusts as human-approved only what a person approved in the run" do
      start_supervised!({Memory, %{}})

      candidate = %{
        "scope" => "user",
        "entities" => [%{"name" => "auth", "type" => "service", "observations" => ["Uses JWT"]}],
        "by" => %{"threadId" => "t1", "provider" => "codex", "model" => "m1"}
      }

      approved = %{approved?: fn "candidate" -> true end}
      {:ok, _} = Save.run(%{"candidate" => candidate}, %{}, approved)
      applied = %{approved?: fn "candidate" -> false end}
      other = put_in(candidate, ["entities", Access.at(0), "observations"], ["Signs with RS256"])
      {:ok, _} = Save.run(%{"candidate" => other}, %{}, applied)

      {:ok, %{"entities" => [%{"observations" => observations}]}} =
        Memory.call("scope", %{"key" => "user"}, %{})

      tiers = Map.new(observations, &{&1["content"], &1})
      assert %{"tier" => "human-approved", "provider" => "codex"} = tiers["Uses JWT"]

      assert %{"tier" => "flow", "threadId" => "t1", "provider" => "codex", "model" => "m1"} =
               tiers["Signs with RS256"]
    end

    test "memory.save fails saying so when memory cannot be written to disk", %{memory_file: file} do
      start_supervised!({Memory, %{}})
      File.mkdir_p!(file <> ".tmp")

      candidate = %{
        "scope" => "user",
        "entities" => [%{"name" => "auth", "observations" => ["Uses JWT"]}]
      }

      assert {:error, message} = Save.run(%{"candidate" => candidate}, %{}, %{})
      assert message =~ "could not be saved"
      assert message =~ "visible now but not durable"

      assert {:ok, %{"entities" => [%{"name" => "auth"}]}} =
               Search.run(%{"query" => "JWT"}, %{"scope" => "user"}, %{})

      File.rmdir!(file <> ".tmp")
      other = %{candidate | "entities" => [%{"name" => "auth", "observations" => ["Signs"]}]}

      assert {:ok, %{"result" => %{"scope" => "user"}}} =
               Save.run(%{"candidate" => other}, %{}, %{})
    end

    test "memory.save refuses a candidate read before its scope was forgotten, over a restart too" do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})

      extract = fn ->
        {:ok, %{"candidate" => candidate}} =
          Extract.run(
            %{
              "event" => %{"runId" => "r1"},
              "thread" => %{"threadId" => "t1"},
              "text" => "Remember: auth: Uses JWT"
            },
            %{"scope" => "user"},
            %{}
          )

        candidate
      end

      waiting = extract.()
      {:ok, _} = Memory.call("forget", %{"key" => "user"}, %{})
      stop_supervised!(Memory)
      start_supervised!({Memory, %{}})

      assert {:error,
              "That memory was forgotten after this change was proposed, so it is not saved."} =
               Save.run(%{"candidate" => waiting}, %{}, %{})

      assert {:ok, %{"entities" => []}} = Read.run(%{}, %{"scope" => "user"}, %{})

      # A candidate read after the forgetting saves.
      :ok = new_conversation("t1", %{"runId" => "r1"})

      assert {:ok, %{"result" => %{"created" => ["auth"]}}} =
               Save.run(%{"candidate" => extract.()}, %{}, %{})
    end

    # Regression (review of #3023): Forget answered success when its mark could not be
    # written, so a restart could bring the scope back for a waiting candidate.
    test "forgetting answers that it is not durable when memory cannot be written, and still refuses the candidate",
         %{memory_file: file} do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})
      waiting = extract_user_candidate()
      File.mkdir_p!(file <> ".tmp")

      assert {:error, message} = Memory.call("forget", %{"key" => "user"}, %{})
      assert message =~ "could not be saved"
      assert message =~ "forgetting is not durable"

      assert {:error,
              "That memory was forgotten after this change was proposed, so it is not saved."} =
               Save.run(%{"candidate" => waiting}, %{}, %{})

      File.rmdir!(file <> ".tmp")
    end

    # Regression (review of #3023): Start afresh dropped what the memory set aside forgot,
    # so a flow's candidate read before could make a forgotten scope again.
    test "memory.save refuses a candidate read before memory was started afresh, and saves one read after",
         %{memory_file: file} do
      start_supervised!({Memory, %{}})
      :ok = new_conversation("t1", %{"runId" => "r1"})
      waiting = extract_user_candidate()
      {:ok, _} = Memory.call("forget", %{"key" => "user"}, %{})
      stop_supervised!(Memory)
      File.write!(file, "not memory")
      start_supervised!({Memory, %{}})
      {:ok, _} = Memory.call("startAfresh", %{}, %{})

      assert {:error,
              "Memory was started afresh after this change was proposed, so it is not saved."} =
               Save.run(%{"candidate" => waiting}, %{}, %{})

      # Over a restart too, as the file keeps that it was started afresh.
      stop_supervised!(Memory)
      start_supervised!({Memory, %{}})
      assert {:error, _} = Save.run(%{"candidate" => waiting}, %{}, %{})
      assert {:ok, %{"entities" => []}} = Read.run(%{}, %{"scope" => "user"}, %{})

      :ok = new_conversation("t1", %{"runId" => "r1"})

      assert {:ok, %{"result" => %{"created" => ["auth"]}}} =
               Save.run(%{"candidate" => extract_user_candidate()}, %{}, %{})
    end

    test "memory.search and memory.read take a wired Thread's project from the thread, not the configured one" do
      start_supervised!({Memory, %{}})
      # The configured project resolves; the wired thread names no project and has none.
      GenServer.cast(Memory, {:project, "pB", {"project:pB", "B"}})
      config = %{"scope" => "project", "projectId" => "pB"}
      thread = %{"thread" => %{"threadId" => "t-without-project"}}

      assert {:error, "This thread has no project memory; give scope user."} =
               Search.run(Map.put(thread, "query", "auth"), config, %{})

      assert {:error, "This thread has no project memory; give scope user."} =
               Read.run(thread, config, %{})

      # With no Thread wired, the configured project is read.
      assert {:ok, %{"result" => %{"scopes" => %{"project:pB" => "B"}}}} =
               Read.run(%{}, config, %{})
    end

    test "memory.save and memory.extract refuse while memory is held", %{memory_file: file} do
      File.write!(file, "not memory")
      start_supervised!({Memory, %{}})

      assert {:error, "Memory is held: " <> _} =
               Extract.run(
                 %{
                   "event" => %{"runId" => "r1"},
                   "thread" => %{"threadId" => "t1"},
                   "status" => "completed",
                   "text" => "Remember: auth: Uses JWT"
                 },
                 %{"scope" => "user"},
                 %{}
               )

      assert {:error, "Memory is held: " <> _} =
               Save.run(
                 %{
                   "candidate" => %{
                     "scope" => "user",
                     "entities" => [%{"name" => "auth", "observations" => ["Uses JWT"]}]
                   }
                 },
                 %{},
                 %{}
               )
    end
  end
end

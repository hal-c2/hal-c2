for file <- ~w(guard graph memory),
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

  test "the package reads" do
    dir = Path.expand("../../../../plugins/memory", __DIR__)
    assert {:ok, manifest, sources, _hash} = HalC2.Plugins.Package.read(dir)
    assert manifest.id == "memory"
    assert Enum.map(sources, &Path.basename/1) == ["graph.ex", "guard.ex", "memory.ex"]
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

  describe "proposals" do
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

      outline = Graph.read(graph, keys, 0)
      assert Enum.map(outline["entities"], & &1["name"]) == ["auth", "billing", "style"]
      assert Enum.all?(outline["entities"], &(&1["observations"] == []))
      assert [%{"observationCount" => 2} | _] = outline["entities"]
      assert outline["truncated"] == false

      assert [%{"observations" => [%{"content" => "Login at /login"}]} | _] =
               Graph.read(graph, keys, 1)["entities"]
    end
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
end

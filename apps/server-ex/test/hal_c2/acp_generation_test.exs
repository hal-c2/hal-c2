defmodule HalC2.Acp.GenerationTest do
  # The second generation of the Agent Client Protocol, as the first's callers see it
  # (`HalC2.Acp.Generation`), alone and on a connection an earlier MC left.
  use ExUnit.Case, async: true

  alias HalC2.Acp.Generation

  defp answered(result) do
    {:ok, {:ok, init}, gen} = Generation.reply(Generation.new(), 1, "initialize", {:ok, result})
    {init, gen}
  end

  defp second(caps \\ %{"session" => %{}}),
    do: answered(%{"info" => %{"name" => "a"}, "capabilities" => caps})

  defp update(fields, session \\ "s"),
    do: {:notification, "session/update", %{"sessionId" => session, "update" => fields}}

  defp said(messages),
    do: for({:notification, _, %{"update" => update}} <- messages, do: update)

  defp idle(fields \\ %{}),
    do: update(Map.merge(%{"sessionUpdate" => "state_update", "state" => "idle"}, fields))

  defp prompting do
    {_, gen} = second()
    {:ok, _, _, gen} = Generation.call(gen, 7, "session/prompt", %{"sessionId" => "s"})
    gen
  end

  test "the shape of the answer decides, and a first generation agent is passed through" do
    {init, gen} = answered(%{"protocolVersion" => 2, "agentCapabilities" => %{}})
    assert gen.v == 1
    assert init == %{"protocolVersion" => 2, "agentCapabilities" => %{}}

    params = %{"sessionId" => "s", "mcpServers" => [%{"name" => "m", "command" => "c"}]}
    assert {:ok, "session/load", ^params, ^gen} = Generation.call(gen, 2, "session/load", params)
    ending = idle()
    assert {[^ending], nil, ^gen} = Generation.heard(gen, ending)

    # An answer that is no map at all.
    assert {:ok, {:ok, nil}, %{v: 1, caps: %{}}} =
             Generation.reply(Generation.new(), 1, "initialize", {:ok, nil})
  end

  test "the second generation's answer reads as the first's" do
    {init, %{v: 2}} =
      answered(%{
        "protocolVersion" => 2,
        "info" => %{"name" => "a"},
        "capabilities" => %{
          "session" => %{
            "delete" => %{},
            "prompt" => %{"image" => %{}},
            "mcp" => %{"http" => %{}}
          },
          "providers" => %{}
        },
        "authMethods" => [
          %{"type" => "agent", "methodId" => "in", "name" => "In"},
          %{
            "type" => "terminal",
            "methodId" => "tty",
            "name" => "Tty",
            "env" => [%{"name" => "A", "value" => "1"}]
          },
          %{"type" => "hologram", "methodId" => "no"},
          "odd"
        ]
      })

    assert init["agentInfo"] == %{"name" => "a"}
    refute Map.has_key?(init, "info")

    assert init["authMethods"] == [
             %{"type" => "agent", "id" => "in", "name" => "In"},
             %{"type" => "terminal", "id" => "tty", "name" => "Tty", "env" => %{"A" => "1"}}
           ]

    assert init["agentCapabilities"] == %{
             "loadSession" => true,
             "sessionCapabilities" => %{
               "list" => %{},
               "resume" => %{},
               "close" => %{},
               "delete" => %{}
             },
             "promptCapabilities" => %{
               "image" => true,
               "audio" => false,
               "embeddedContext" => false
             },
             "mcpCapabilities" => %{"stdio" => false, "http" => true, "acp" => false},
             "providers" => %{},
             "auth" => %{"logout" => %{}}
           }

    {init, _} = second(%{})
    refute init["agentCapabilities"]["loadSession"]
    refute Map.has_key?(init["agentCapabilities"], "sessionCapabilities")
  end

  test "calls go out under the second generation's names and shapes" do
    {_, gen} = second()

    sent = fn method, params ->
      {:ok, name, params, _} = Generation.call(gen, 2, method, params)
      {name, params}
    end

    assert {"auth/login", %{"methodId" => "in"}} = sent.("authenticate", %{"methodId" => "in"})
    assert {"auth/logout", %{}} = sent.("logout", %{})

    servers = [%{"name" => "m", "command" => "c"}, %{"type" => "http", "url" => "u"}]

    assert {"session/resume",
            %{
              "replayFrom" => %{"type" => "start"},
              "mcpServers" => [%{"type" => "stdio", "command" => "c"}, %{"type" => "http"}]
            }} = sent.("session/load", %{"sessionId" => "s", "mcpServers" => servers})

    {"session/resume", resumed} = sent.("session/resume", %{"sessionId" => "s"})
    refute Map.has_key?(resumed, "replayFrom")

    assert {_, %{"type" => "boolean"}} = sent.("session/set_config_option", %{"value" => false})
    assert {_, %{"type" => "id"}} = sent.("session/set_config_option", %{"value" => "x"})
    assert {"session/list", %{}} = sent.("session/list", %{})
  end

  test "options are known by their id, in answers and in updates" do
    {_, gen} = second()
    option = %{"configId" => "model", "type" => "select", "currentValue" => "a"}
    known = %{"id" => "model", "type" => "select", "currentValue" => "a"}
    given = %{"configOptions" => [option, %{"configId" => "x", "type" => "slider"}]}

    for method <- ["session/new", "session/set_config_option"] do
      assert {:ok, {:ok, %{"configOptions" => [^known]}}, _} =
               Generation.reply(gen, 3, method, {:ok, given})
    end

    {messages, nil, _} =
      Generation.heard(gen, update(Map.put(given, "sessionUpdate", "config_option_update")))

    assert [%{"configOptions" => [^known]}] = said(messages)
  end

  test "a prompt is answered by the idle report, whichever of it and its acknowledgement is first" do
    ending = idle(%{"stopReason" => "max_tokens", "usage" => %{"inputTokens" => 1}})
    answer = {:ok, %{"stopReason" => "max_tokens", "usage" => %{"inputTokens" => 1}}}

    assert {:hold, gen} = Generation.reply(prompting(), 7, "session/prompt", {:ok, %{}})
    assert {[], {7, ^answer}, %{prompts: open}} = Generation.heard(gen, ending)
    assert open == %{}

    assert {[], nil, gen} = Generation.heard(prompting(), ending)

    assert {:ok, ^answer, %{prompts: open}} =
             Generation.reply(gen, 7, "session/prompt", {:ok, %{}})

    assert open == %{}
  end

  test "of two idle reports before the acknowledgement, the first ends the prompt" do
    {_, nil, gen} = Generation.heard(prompting(), idle(%{"stopReason" => "cancelled"}))
    {_, nil, gen} = Generation.heard(gen, idle(%{"stopReason" => "max_tokens"}))

    assert {:ok, {:ok, %{"stopReason" => "cancelled"}}, _} =
             Generation.reply(gen, 7, "session/prompt", {:ok, %{}})
  end

  test "an idle report without a stop reason ends the turn, and one of another session does not" do
    {:hold, gen} = Generation.reply(prompting(), 7, "session/prompt", {:ok, %{}})
    other = update(%{"sessionUpdate" => "state_update", "state" => "idle"}, "elsewhere")
    assert {[], nil, ^gen} = Generation.heard(gen, other)
    running = update(%{"sessionUpdate" => "state_update", "state" => "running"})
    assert {[], nil, ^gen} = Generation.heard(gen, running)
    assert {[], {7, {:ok, %{"stopReason" => "end_turn"}}}, _} = Generation.heard(gen, idle())
  end

  test "an idle report that carries a failure answers the prompt with it" do
    {:hold, gen} = Generation.reply(prompting(), 7, "session/prompt", {:ok, %{}})
    failed = %{"stopReason" => "error", "error" => %{"code" => 5, "message" => "Too long"}}

    assert {[], {7, {:error, %{"code" => 5, "message" => "Too long"}}}, _} =
             Generation.heard(gen, idle(failed))
  end

  test "a refused prompt fails at once, and leaves the session free" do
    refusal = {:error, %{"code" => 1, "message" => "no"}}
    assert {:ok, ^refusal, gen} = Generation.reply(prompting(), 7, "session/prompt", refusal)
    assert {:ok, _, _, _} = Generation.call(gen, 8, "session/prompt", %{"sessionId" => "s"})
  end

  test "a message sent whole says what its chunks have not" do
    {_, gen} = second()

    chunk = fn text ->
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => "m",
        "content" => %{"type" => "text", "text" => text}
      })
    end

    whole = fn text, id ->
      update(%{
        "sessionUpdate" => "agent_message",
        "messageId" => id,
        "content" => [%{"type" => "text", "text" => text}]
      })
    end

    texts = fn messages -> Enum.map(said(messages), & &1["content"]["text"]) end

    {[_], nil, gen} = Generation.heard(gen, chunk.("Hé"))
    {messages, nil, gen} = Generation.heard(gen, whole.("Héllo", "m"))
    assert texts.(messages) == ["llo"]
    assert [%{"sessionUpdate" => "agent_message_chunk", "messageId" => "m"}] = said(messages)

    # Again, and one that says something else than was said.
    assert {[], nil, gen} = Generation.heard(gen, whole.("Héllo", "m"))
    assert {[], nil, gen} = Generation.heard(gen, whole.("Another text", "m"))

    {messages, nil, _} = Generation.heard(gen, whole.("New", "n"))
    assert texts.(messages) == ["New"]
  end

  test "a message without content says nothing, and one without an id is said" do
    {_, gen} = second()

    for kind <- ["agent_message", "agent_thought"], content <- [%{}, %{"content" => nil}] do
      whole = Map.merge(%{"sessionUpdate" => kind, "messageId" => "m"}, content)
      assert {[], nil, ^gen} = Generation.heard(gen, update(whole))
    end

    block = %{"type" => "text", "text" => "Hi"}
    whole = update(%{"sessionUpdate" => "agent_message", "content" => [block]})
    {messages, nil, ^gen} = Generation.heard(gen, whole)
    assert said(messages) == [%{"sessionUpdate" => "agent_message_chunk", "content" => block}]
  end

  describe "what a tool shows piece by piece" do
    defp piece(text), do: %{"type" => "content", "content" => %{"type" => "text", "text" => text}}

    defp chunk(text, id \\ "t"),
      do:
        update(%{
          "sessionUpdate" => "tool_call_content_chunk",
          "toolCallId" => id,
          "content" => piece(text)
        })

    defp call(fields),
      do: update(Map.merge(%{"sessionUpdate" => "tool_call_update", "toolCallId" => "t"}, fields))

    # The updates each message is heard as, and the generation after them.
    defp hear(gen, messages) do
      Enum.map_reduce(messages, gen, fn message, gen ->
        {heard, nil, gen} = Generation.heard(gen, message)
        {said(heard), gen}
      end)
    end

    test "each piece is heard as all of it so far, and an end without content keeps it" do
      {_, gen} = second()

      {heard, _} =
        hear(gen, [
          chunk("one"),
          chunk("other", "u"),
          chunk("two"),
          call(%{"status" => "completed"}),
          chunk("late")
        ])

      assert [
               [%{"sessionUpdate" => "tool_call_update", "toolCallId" => "t"} = first],
               [%{"toolCallId" => "u"} = other],
               [second],
               [%{"status" => "completed"} = ended],
               []
             ] = heard

      assert first["content"] == [piece("one")]
      assert other["content"] == [piece("other")]
      assert second["content"] == [piece("one"), piece("two")]
      assert ended["content"] == second["content"]
    end

    test "content sent whole replaces the pieces, and the next piece goes after it" do
      {_, gen} = second()
      whole = %{"content" => [piece("whole")]}

      {heard, gen} = hear(gen, [chunk("one"), call(whole), call(%{"title" => "T"}), chunk("two")])
      assert [_, [%{"content" => [said]}], [titled], [%{"content" => both}]] = heard
      assert said == piece("whole")
      refute Map.has_key?(titled, "content")
      assert both == [piece("whole"), piece("two")]

      ended = Map.put(whole, "status", "completed")
      assert {[[%{"content" => [^said]}]], _} = hear(gen, [call(ended)])
    end

    # Upstream #35869. The first generation's null says nothing of the field.
    test "a null takes back what the call showed, and its end does not bring it back" do
      {_, gen} = second()
      null = %{"title" => nil, "content" => nil, "rawInput" => nil, "kind" => "read"}

      {[_, [cleared], [ended]], _} =
        hear(gen, [chunk("one"), call(null), call(%{"status" => "completed"})])

      assert cleared == %{
               :cleared => ["title", "content", "rawInput"],
               "sessionUpdate" => "tool_call_update",
               "toolCallId" => "t",
               "content" => [],
               "kind" => "read"
             }

      assert ended["content"] == []

      {[_, [%{:cleared => ["content"], "content" => []}], []], _} =
        hear(gen, [
          chunk("one"),
          call(%{"content" => nil, "status" => "failed"}),
          chunk("late")
        ])

      {_, first} = answered(%{"agentCapabilities" => %{}})
      message = call(null)
      assert {[^message], nil, ^first} = Generation.heard(first, message)
    end

    test "only the newest pieces are kept, and none once the prompt ended" do
      long = String.duplicate("x", div(HalC2.Orchestration.CommandTail.kept(), 3))
      {:hold, gen} = Generation.reply(prompting(), 7, "session/prompt", {:ok, %{}})
      {heard, gen} = hear(gen, for(n <- 1..5, do: chunk("#{n}" <> long)))
      [%{"content" => kept}] = List.last(heard)
      assert for(%{"content" => %{"text" => text}} <- kept, do: String.first(text)) == ["4", "5"]

      assert {[], {7, _}, gen} = Generation.heard(gen, idle())
      assert gen.tools == %{}
    end

    test "an agent adopted from an MC that kept no pieces goes on" do
      {_, gen} = second()
      {[[%{"content" => shown}]], _} = hear(Map.delete(gen, :tools), [chunk("one")])
      assert shown == [piece("one")]
    end
  end

  test "a permission request without a tool call names one" do
    {_, gen} = second()
    asked = &{:request, "p1", "session/request_permission", &1}

    call = fn params ->
      {[{:request, "p1", _, %{"toolCall" => call}}], nil, _} =
        Generation.heard(gen, asked.(params))

      call
    end

    ls = %{"toolCallId" => "t", "title" => "ls"}
    assert call.(%{"subject" => %{"type" => "tool_call", "toolCall" => ls}}) == ls

    assert call.(%{"title" => "Run", "subject" => %{"type" => "command", "toolCallId" => "c"}}) ==
             %{"toolCallId" => "c", "title" => "Run", "kind" => "execute"}

    assert call.(%{"title" => "Go on?"}) ==
             %{"toolCallId" => "p1", "title" => "Go on?", "kind" => "other"}

    older = asked.(%{"toolCall" => ls})
    assert {[^older], nil, _} = Generation.heard(gen, older)
  end
end

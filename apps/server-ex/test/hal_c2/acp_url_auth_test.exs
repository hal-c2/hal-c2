defmodule HalC2.Acp.UrlAuthTest do
  use ExUnit.Case, async: false

  alias HalC2.Acp.UrlAuth

  setup do
    start_supervised!(HalC2.Settings)
    start_supervised!(UrlAuth)
    # Clients hear about a pending page as a provider change.
    :ok = HalC2.Settings.watch(self())
    :ok
  end

  defp ask(id, url \\ "http://localhost:4000/login") do
    Task.async(fn ->
      UrlAuth.request("opencode", %{"mode" => "url", "url" => url, "elicitationId" => id})
    end)
  end

  defp await_action(id) do
    assert_receive {:hal_c2_providers_changed, _}, 1_000

    case UrlAuth.action("opencode") do
      %{"elicitationId" => ^id} = action -> action
      _ -> await_action(id)
    end
  end

  test "an agent's sign-in page waits on the provider until a user opens it" do
    task = ask("e1")
    assert %{"url" => "http://localhost:4000/login", "expiresAt" => _} = await_action("e1")

    assert {:ok, %{"accepted" => false}} =
             UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "other"})

    assert {:ok, %{"accepted" => true}} =
             UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "e1"})

    assert Task.await(task) == %{"action" => "accept"}
    assert UrlAuth.action("opencode") == nil
  end

  test "a newer request declines the older one, and odd URLs are declined outright" do
    first = ask("e1")
    await_action("e1")
    second = ask("e2")
    assert Task.await(first) == %{"action" => "decline"}
    await_action("e2")
    UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "e2"})
    assert Task.await(second) == %{"action" => "accept"}

    assert Task.await(ask("e3", "file:///etc/passwd")) == %{"action" => "decline"}
  end

  test "an agent that says its request is over takes the page back" do
    task = ask("e1")
    await_action("e1")

    # Another request's end, another instance's, or none at all, changes nothing.
    UrlAuth.complete("opencode", %{"elicitationId" => "e2"})
    UrlAuth.complete("grok", %{"elicitationId" => "e1"})

    for params <- [nil, [], %{}, %{"elicitationId" => 7}],
        do: UrlAuth.complete("opencode", params)

    :sys.get_state(UrlAuth)
    assert %{"elicitationId" => "e1"} = UrlAuth.action("opencode")

    UrlAuth.complete("opencode", %{"elicitationId" => " e1 "})
    assert Task.await(task) == %{"action" => "cancel"}
    assert UrlAuth.action("opencode") == nil

    assert {:ok, %{"accepted" => false}} =
             UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "e1"})
  end

  describe "a sign-in page an agent asks for in a session" do
    @page %{"mode" => "url", "url" => "https://login.example.com", "elicitationId" => "e1"}
    @form %{
      "mode" => "form",
      "requestedSchema" => %{"properties" => %{"name" => %{"type" => "string"}}}
    }

    @names ["elicitation/create", "session/elicitation", "_session/elicitation"]

    defp ask_session(state, params \\ @page, method \\ "elicitation/create") do
      message = {:json_rpc, self(), {:request, 7, method, params}}

      assert {:noreply, ^state} = HalC2.Acp.ThreadRuntime.handle_info(message, state)
    end

    test "is shown on the provider" do
      ask_session(%{agent: "opencode", turn: nil})
      assert %{"url" => "https://login.example.com"} = await_action("e1")

      UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "e1"})
      assert_receive {:"$gen_cast", {:respond, 7, {:ok, %{"action" => "accept"}}}}
    end

    test "is asked for under each name the protocol has had, and taken back so too" do
      state = %{agent: "opencode", turn: nil}

      for method <- @names, ended <- ["elicitation/complete", "session/elicitation/complete"] do
        ask_session(state, @page, method)
        await_action("e1")
        message = {:json_rpc, self(), {:notification, ended, %{"elicitationId" => "e1"}}}
        assert {:noreply, ^state} = HalC2.Acp.ThreadRuntime.handle_info(message, state)
        assert_receive {:"$gen_cast", {:respond, 7, {:ok, %{"action" => "cancel"}}}}
        assert UrlAuth.action("opencode") == nil
      end
    end

    test "is refused as invalid when the request does not say what it asks" do
      for params <- [
            nil,
            [],
            %{},
            %{"mode" => 7},
            %{"mode" => "url"},
            %{"mode" => "url", "url" => "https://login.example.com", "elicitationId" => 7},
            %{"mode" => "form"},
            %{@page | "url" => nil},
            Map.put(@form, "message", %{})
          ],
          method <- @names do
        ask_session(%{agent: "opencode", turn: nil}, params, method)

        assert_received {:"$gen_cast", {:respond, 7, {:error, error}}}

        assert error == %{
                 "code" => -32602,
                 "message" => "Invalid payload for ACP extension method '#{method}'."
               }

        assert UrlAuth.action("opencode") == nil
      end
    end

    # The code under review can have its agent ask, and the page would show on every
    # client as the provider's own sign-in.
    test "is refused in a sandboxed review, during a turn and after it" do
      for state <- [
            %{agent: "opencode", turn: %{review_sandbox: true}, review: true},
            %{agent: "opencode", turn: nil, review: true}
          ],
          params <- [@page, @form],
          method <- @names do
        ask_session(state, params, method)

        # Answered before the message was handled, so nothing is left to show a page.
        assert_received {:"$gen_cast", {:respond, 7, {:error, error}}}

        assert error == %{
                 "code" => -32601,
                 "message" => "Method not found: #{method}"
               }

        assert UrlAuth.action("opencode") == nil
      end
    end

    test "is not taken back by a sandboxed review's agent" do
      task = ask("e1")
      await_action("e1")
      state = %{agent: "opencode", turn: nil, review: true}
      message = {:notification, "elicitation/complete", %{"elicitationId" => "e1"}}

      assert {:noreply, ^state} =
               HalC2.Acp.ThreadRuntime.handle_info({:json_rpc, self(), message}, state)

      :sys.get_state(UrlAuth)
      assert %{"elicitationId" => "e1"} = UrlAuth.action("opencode")
      UrlAuth.accept(%{"instanceId" => "opencode", "elicitationId" => "e1"})
      assert Task.await(task) == %{"action" => "accept"}
    end
  end

  describe "unadvertised/1" do
    test "refuses a mode the client did not advertise as invalid parameters" do
      assert {:error, %{"code" => -32602, "message" => message}} =
               UrlAuth.unadvertised(%{"mode" => "voice", "message" => "Your name?"})

      assert message =~ "'voice' was not advertised"
    end

    test "names a form when the mode is missing or not a string" do
      for params <- [%{}, %{"mode" => 7}, nil, "form"] do
        assert {:error, %{"code" => -32602, "message" => message}} = UrlAuth.unadvertised(params)
        assert message =~ "'form' was not advertised"
      end
    end

    test "bounds an agent's own mode name" do
      assert {:error, %{"message" => message}} =
               UrlAuth.unadvertised(%{"mode" => String.duplicate("x", 5_000)})

      assert byte_size(message) < 200
    end
  end
end

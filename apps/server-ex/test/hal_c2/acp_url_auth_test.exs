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

  describe "unadvertised/1" do
    test "refuses a mode the client did not advertise as invalid parameters" do
      assert {:error, %{"code" => -32602, "message" => message}} =
               UrlAuth.unadvertised(%{"mode" => "form", "message" => "Your name?"})

      assert message =~ "'form' was not advertised"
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

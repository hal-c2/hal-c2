defmodule HalC2.Mcp.Preview.SecretsTest do
  use ExUnit.Case, async: true

  alias HalC2.Mcp.Preview.Secrets

  @secret "hunter2-correct-horse"

  defp sign_in(field) do
    %{
      "url" => "http://localhost:5173/login?pw=#{@secret}",
      "title" => "Sign in",
      "visibleText" => "Email\nPassword #{@secret}\nSign in",
      "interactiveElements" => [
        %{"role" => "textbox", "name" => "Email", "value" => "me@example.com"},
        Map.merge(%{"role" => "textbox", "name" => "Password"}, field)
      ],
      "accessibilityTree" => %{
        "role" => "document",
        "children" => [%{"role" => "form", "children" => [Map.put(field, "role", "textbox")]}]
      },
      "consoleEntries" => [%{"level" => "log", "text" => "typed #{@secret}"}],
      "screenshot" => %{"data" => "iVBOR", "mimeType" => "image/png"}
    }
  end

  for {how, field} <- [
        {"type", %{"type" => "password", "value" => @secret}},
        {"autocomplete",
         %{"autocomplete" => "section-login current-password", "value" => @secret}},
        {"protected", %{"protected" => true, "value" => @secret}},
        {"input type", %{"inputType" => "PASSWORD", "text" => @secret}}
      ] do
    test "a field named a password by its #{how} is masked everywhere" do
      masked = Secrets.mask(sign_in(unquote(Macro.escape(field))))

      refute JSON.encode!(masked) =~ "hunter2"
      assert [%{"value" => "me@example.com"}, password] = masked["interactiveElements"]
      assert password |> Map.take(~w(value text)) |> Map.values() == ["••••••••"]
      assert masked["visibleText"] == "Email\nPassword ••••••••\nSign in"
      assert masked["screenshot"] == sign_in(%{})["screenshot"]
    end
  end

  test "a password role masks the node's value" do
    tree = %{
      "role" => "document",
      "children" => [%{"role" => "password text", "value" => @secret}]
    }

    masked = Secrets.mask(%{"visibleText" => @secret, "accessibilityTree" => tree})

    assert masked["visibleText"] == "••••••••"
    assert [%{"value" => "••••••••"}] = masked["accessibilityTree"]["children"]
  end

  test "a longer password is masked before one it contains" do
    page = %{
      "visibleText" => "abcdef abc",
      "interactiveElements" => [
        %{"type" => "password", "value" => "abc"},
        %{"type" => "password", "value" => "abcdef"}
      ]
    }

    assert Secrets.mask(page)["visibleText"] == "•••••••• ••••••••"
  end

  test "a one-character password masks the field but not every such letter in the text" do
    page = %{
      "visibleText" => "a page",
      "interactiveElements" => [%{"type" => "password", "value" => "a"}]
    }

    assert %{"visibleText" => "a page", "interactiveElements" => [%{"value" => "••••••••"}]} =
             Secrets.mask(page)
  end

  test "a snapshot with no password values is returned as it came" do
    page = sign_in(%{"type" => "password"})
    assert Secrets.mask(page) == page
    assert Secrets.mask(nil) == nil
  end
end

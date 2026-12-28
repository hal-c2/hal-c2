defmodule HalC2.SecretInputTest do
  # What each adapter records of a call to `request_secret`, and that a pasted value is
  # in none of it. A new adapter shape that carries tool arguments belongs here.
  use ExUnit.Case, async: true

  alias HalC2.{Orchestration, SecretInput}
  alias HalC2.Orchestration.TurnWriter

  @value "pair-7421 \"quoted\"\nsecond line"
  @args %{"label" => "Pairing code", "reason" => "pair", "pastedSecret" => @value}

  defp item(fields), do: Map.merge(%{"id" => "i", "type" => "dynamic_tool"}, fields)

  defp escaped(json), do: String.replace(json, "pastedSecret", "\\u0070asted\\u0053ecret")

  defp clean?(item) do
    text = inspect(item, printable_limit: :infinity, limit: :infinity)
    not (text =~ "pair-7421" or text =~ "second line")
  end

  for {shape, fields} <- [
        {"arguments as a map", quote(do: %{"input" => @args})},
        {"arguments inside a call", quote(do: %{"input" => %{"arguments" => @args}})},
        {"arguments as JSON text", quote(do: %{"input" => JSON.encode!(@args)})},
        {"JSON text inside a map",
         quote(do: %{"input" => %{"rawInput" => [JSON.encode!(@args)]}})},
        {"JSON text still streaming in",
         quote(do: %{"input" => String.slice(JSON.encode!(@args), 0..-4//1)})},
        {"JSON inside JSON",
         quote(do: %{"input" => JSON.encode!(%{"args" => JSON.encode!(@args)})})},
        {"JSON text that escapes the argument's name",
         quote(do: %{"input" => escaped(JSON.encode!(@args))})},
        {"an escaped name in JSON inside JSON",
         quote(do: %{"input" => JSON.encode!(%{"args" => escaped(JSON.encode!(@args))})})},
        {"an escaped name still streaming in",
         quote(do: %{"input" => @args |> JSON.encode!() |> escaped() |> String.slice(0..-4//1)})},
        {"a script that calls the tool",
         quote(
           do: %{
             "input" =>
               "const v = #{JSON.encode!(@value)};\ntools.request_secret({pastedSecret: v})"
           }
         )},
        {"an approval's text", quote(do: %{"prompt" => "request_secret #{JSON.encode!(@args)}"})},
        {"what a subagent runs now",
         quote(do: %{"progress" => "codex exec 'request_secret #{JSON.encode!(@args)}'"})},
        {"a title", quote(do: %{"title" => "call(pastedSecret: #{inspect(@value)})"})}
      ] do
    test "a pasted secret is hidden from #{shape}" do
      item = item(unquote(fields))
      refute clean?(item)
      assert clean?(SecretInput.hide(item))
      assert {"turn-item", "i", patch} = Orchestration.create("turn-item", "i", item)
      assert clean?(patch)
      assert clean?(TurnWriter.observed_item(Map.put(item, "status", "completed")))
    end
  end

  test "the rest of the call stays readable" do
    assert %{"input" => %{"label" => "Pairing code", "pastedSecret" => "[hidden]"}} =
             SecretInput.hide(item(%{"input" => @args}))

    assert %{"input" => text} = SecretInput.hide(item(%{"input" => JSON.encode!(@args)}))
    assert %{"reason" => "pair", "pastedSecret" => "[hidden]"} = JSON.decode!(text)
  end

  test "an item that only talks of the argument, or has none, is left as it is" do
    for fields <- [
          %{"input" => %{"command" => "rg pastedSecret lib"}},
          %{"input" => "rg pastedSecret lib", "title" => nil},
          %{"input" => ~S({"text": "\u0041 b\u00e9"})},
          %{"input" => %{"label" => "x", "pastedSecret" => nil}},
          %{"prompt" => ["a", 1, nil]},
          %{}
        ],
        do: assert(SecretInput.hide(item(fields)) == item(fields))
  end
end

defmodule HalC2.Acp.FormTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.Form

  # As OpenCode 2.4 builds its question tool's form: a choice with a typed answer beside
  # it, several choices, and text.
  defp form(properties, required \\ []),
    do: %{
      "mode" => "form",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => properties,
        "required" => required
      }
    }

  defp choice(title \\ "Database", options \\ [{"pg", "Postgres"}, {"sq", "SQLite"}]) do
    %{
      "type" => "string",
      "title" => title,
      "description" => "Which database?",
      "oneOf" => for({const, title} <- options, do: %{"const" => const, "title" => title})
    }
  end

  defp several,
    do: %{
      "type" => "array",
      "title" => "Targets",
      "items" => %{
        "anyOf" => [
          %{"const" => "l", "title" => "Linux", "description" => "x86"},
          %{"const" => "m", "title" => "Mac"}
        ]
      }
    }

  defp typed, do: %{"type" => "string", "title" => "Or your own"}

  test "each field is a question, a typed answer part of its choice" do
    params =
      form(%{"q0" => choice(), "q0_custom" => typed(), "q1" => several(), "q2" => typed()}, ["q1"])

    assert [
             %{
               "id" => "q0",
               "header" => "Database",
               "question" => "Which database?",
               "options" => [%{"label" => "Postgres"}, %{"label" => "SQLite"}],
               "multiSelect" => false,
               "allowCustomAnswer" => true,
               "required" => false
             },
             %{
               "id" => "q1",
               "question" => "Targets",
               "options" => [%{"description" => "x86"}, %{"description" => "Mac"}],
               "multiSelect" => true,
               "allowCustomAnswer" => false,
               "required" => true
             },
             %{"id" => "q2", "options" => [], "allowCustomAnswer" => true}
           ] = Form.questions(params)
  end

  test "questions keep their order past the tenth" do
    params = form(for n <- 0..11, into: %{}, do: {"q#{n}", choice()})
    assert Enum.map(Form.questions(params), & &1["id"]) == for(n <- 0..11, do: "q#{n}")
  end

  test "a blank heading, text or option still reads as something" do
    field = %{choice(" ", [{"pg", ""}, {"", " "}]) | "description" => ""}

    assert [
             %{
               "header" => "Question 1",
               "question" => "Question 1",
               "options" => [%{"label" => "pg"}, %{"label" => "Option"}]
             }
           ] = Form.questions(form(%{"q0" => field}))
  end

  test "a form with a field that is no choice and no text is not shown in part" do
    assert Form.questions(form(%{"q0" => choice(), "q1" => %{"type" => "boolean"}})) == nil
    assert Form.questions(form(%{"q0" => "what"})) == nil
    assert Form.questions(form(%{})) == nil
    assert Form.questions(%{"mode" => "form"}) == nil
  end

  test "answers go back as the form's own values" do
    params =
      form(%{"q0" => choice(), "q0_custom" => typed(), "q1" => several(), "q2" => typed()})

    assert Form.content(params, %{
             "q0" => ["Postgres"],
             "q1" => ["Linux", "Mac"],
             "q2" => "words"
           }) == %{"q0" => "pg", "q1" => ["l", "m"], "q2" => "words"}

    # Typed beside a choice, alone or with one picked; the value itself is taken too.
    assert Form.content(params, %{"q0" => ["Oracle"]}) == %{"q0_custom" => "Oracle"}

    assert Form.content(params, %{"q0" => ["sq", "on disk"]}) ==
             %{"q0" => "sq", "q0_custom" => "on disk"}
  end

  test "an unanswered question is left out, and typed text a choice does not take is refused" do
    params = form(%{"q0" => choice(), "q1" => several()})

    assert Form.content(params, %{"q0" => " ", "q1" => []}) == %{}
    assert Form.content(params, %{"q0" => ["Oracle"]}) == nil
    assert Form.content(params, %{"q1" => ["Linux", "BSD"]}) == nil
  end
end

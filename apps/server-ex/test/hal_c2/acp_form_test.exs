defmodule HalC2.Acp.FormTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.Form

  # `choice/2`, `several/0` and `typed/0` are fields as OpenCode 2.4 builds its question
  # tool's form: a choice with a typed answer beside it, several choices, and text.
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

  test "a form with a field no question can show is not shown in part" do
    for odd <- [
          "what",
          %{"type" => "object"},
          %{"type" => "array", "items" => %{"type" => "string"}},
          %{"type" => "array", "items" => %{"anyOf" => []}},
          %{"type" => "string", "oneOf" => [%{"const" => "a"}, %{"const" => 2}]},
          %{"type" => "string", "enum" => ["a", nil]},
          # Limits nothing the user answers could meet.
          %{"type" => "number", "minimum" => 2, "maximum" => 1},
          %{"type" => "string", "minLength" => 3, "maxLength" => 2},
          Map.put(several(), "maxItems", 0),
          Map.put(several(), "minItems", 3)
        ] do
      assert Form.questions(form(%{"q0" => choice(), "q1" => odd})) == nil, inspect(odd)
      assert Form.questions(form(%{"q0" => choice(), "q1" => typed()})) != nil
    end

    # An id the clients would send back changed.
    for key <- ["", " q0", String.duplicate("q", 201)],
        do: assert(Form.questions(form(%{key => typed()})) == nil)

    assert Form.questions(form(%{})) == nil
    assert Form.questions(%{"mode" => "form"}) == nil
  end

  test "a form is bounded before it is stored" do
    fields = fn count -> form(for n <- 1..count, into: %{}, do: {"q#{n}", typed()}) end
    assert length(Form.questions(fields.(50))) == 50
    assert Form.questions(fields.(51)) == nil

    long = String.duplicate("é", 10_000)

    options =
      for n <- 1..500, do: %{"const" => "#{n}", "title" => "#{long}#{n}", "description" => long}

    field = %{"type" => "string", "title" => long, "description" => long, "oneOf" => options}
    params = form(%{"q0" => field})
    assert [question] = Form.questions(params)
    assert String.length(question["header"]) == 200
    assert String.length(question["question"]) == 2_000
    assert length(question["options"]) == 100

    labels = Enum.map(question["options"], & &1["label"])
    assert Enum.uniq(labels) == labels
    assert Enum.all?(labels, &(String.length(&1) <= 210))
    assert Enum.all?(question["options"], &(String.length(&1["description"]) == 500))
    assert Form.content(params, %{"q0" => Enum.at(labels, 41)}) == {:ok, %{"q0" => "42"}}
  end

  test "a field that describes nothing is asked in the form's own words" do
    params =
      Map.put(form(%{"a" => %{"type" => "string"}, "b" => typed()}), "message", "Who are you?")

    assert [
             %{"header" => "Question 1", "question" => "Who are you?"},
             %{"header" => "Or your own", "question" => "Who are you?"}
           ] = Form.questions(params)
  end

  test "a yes or no, a number and plain values are questions too" do
    params =
      form(%{
        "a" => %{"type" => "boolean", "title" => "Seed it"},
        "b" => %{"type" => "integer", "title" => "Port"},
        "c" => %{"type" => "string", "enum" => ["s", "l"], "enumNames" => ["Small", "Large"]},
        "d" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["x", "y"]}}
      })

    assert [
             %{
               "options" => [%{"label" => "Yes"}, %{"label" => "No"}],
               "allowCustomAnswer" => false
             },
             %{"options" => [], "allowCustomAnswer" => true, "multiSelect" => false},
             %{"options" => [%{"label" => "Small"}, %{"label" => "Large"}]},
             %{"options" => [%{"label" => "x"}, %{"label" => "y"}], "multiSelect" => true}
           ] = Form.questions(params)

    assert Form.content(params, %{
             "a" => "No",
             "b" => " 5432 ",
             "c" => "Large",
             "d" => ["y", "x", "y"]
           }) ==
             {:ok, %{"a" => false, "b" => 5432, "c" => "l", "d" => ["y", "x"]}}

    assert Form.content(params, %{"a" => "maybe"}) == :no_option
  end

  test "options that would read the same stay apart" do
    for {values, labels} <- [
          {[" a", "a", "b"], [~s(" a"), ~s("a"), "b"]},
          {[" a", "a", ~s("a")], [~s(" a"), ~s("a"), ~S("\"a\"")]},
          {["a", "a", "b"], ["a", "b"]}
        ] do
      params = form(%{"q0" => %{"type" => "string", "enum" => values}})
      assert [%{"options" => options}] = Form.questions(params)
      assert Enum.map(options, & &1["label"]) == labels

      for {value, label} <- Enum.zip(Enum.uniq(values), labels),
          do: assert(Form.content(params, %{"q0" => label}) == {:ok, %{"q0" => value}})
    end

    # One option's value is the other's name: what the user sees is what is sent.
    params = form(%{"q0" => choice("Swap", [{"on", "off"}, {"off", "on"}])})
    assert Form.content(params, %{"q0" => "on"}) == {:ok, %{"q0" => "off"}}

    params = form(%{"q0" => choice("Same", [{"1", "Keep"}, {"2", "Keep"}])})
    assert [%{"options" => [%{"label" => ~s|Keep ("1")|}, _]}] = Form.questions(params)
  end

  test "a number goes back as one, or not at all" do
    number = fn spec, text ->
      Form.content(form(%{"q0" => Map.put_new(spec, "type", "number")}), %{"q0" => text})
    end

    whole = %{"type" => "integer"}

    for {spec, text, value} <- [
          {%{}, "3", 3},
          {%{}, "-1.5", -1.5},
          {%{}, ".5", 0.5},
          {%{}, "1e3", 1.0e3},
          {whole, "4.0", 4},
          {%{"minimum" => 1, "maximum" => 3}, "3", 3}
        ],
        do: assert(number.(spec, text) === {:ok, %{"q0" => value}})

    for {spec, text} <- [
          {%{}, "three"},
          {%{}, "3 apples"},
          {%{}, "NaN"},
          {%{}, "1e999"},
          {whole, "4.5"},
          {%{"minimum" => 1}, "0.5"},
          {%{"maximum" => 3}, "4"}
        ],
        do: assert(number.(spec, text) == :unfit, text)
  end

  test "text keeps the limits its field declares" do
    for {spec, fits, unfit} <- [
          {%{"minLength" => 2, "maxLength" => 3}, "né", "nées"},
          {%{"pattern" => "^[a-z]+$"}, "abc", "abc\n"},
          {%{"format" => "email"}, "a@acme.test", "acme.test"},
          {%{"format" => "uri"}, "https://acme.test/a", "acme"},
          {%{"format" => "date"}, "2026-12-26", "26 December"},
          {%{"format" => "date-time"}, "2026-12-26T10:00:00Z", "2026-12-26"}
        ] do
      params = form(%{"q0" => Map.put(spec, "type", "string")})
      assert Form.content(params, %{"q0" => fits}) == {:ok, %{"q0" => fits}}
      assert Form.content(params, %{"q0" => unfit}) == :unfit
    end

    # Limits this side cannot read are the agent's to check.
    for spec <- [%{"pattern" => "("}, %{"format" => "hostname"}],
        params = form(%{"q0" => Map.put(spec, "type", "string")}),
        do: assert(Form.content(params, %{"q0" => "x y"}) == {:ok, %{"q0" => "x y"}})
  end

  test "too few or too many choices, and a required field left out, do not fit" do
    params = form(%{"q0" => Map.merge(several(), %{"minItems" => 2, "maxItems" => 2})})
    assert Form.content(params, %{"q0" => ["Linux"]}) == :unfit
    assert Form.content(params, %{"q0" => ["Linux", "Mac"]}) == {:ok, %{"q0" => ["l", "m"]}}
    assert Form.content(params, %{}) == {:ok, %{}}

    assert Form.content(form(%{"q0" => typed()}, ["q0"]), %{"q0" => " "}) == :unfit
  end

  test "answers go back as the form's own values" do
    params =
      form(%{"q0" => choice(), "q0_custom" => typed(), "q1" => several(), "q2" => typed()})

    assert Form.content(params, %{
             "q0" => ["Postgres"],
             "q1" => ["Linux", "Mac"],
             "q2" => "words"
           }) == {:ok, %{"q0" => "pg", "q1" => ["l", "m"], "q2" => "words"}}

    # Typed beside a choice, alone or with one picked; the value itself is taken too.
    assert Form.content(params, %{"q0" => ["Oracle"]}) == {:ok, %{"q0_custom" => "Oracle"}}

    assert Form.content(params, %{"q0" => ["sq", "on disk"]}) ==
             {:ok, %{"q0" => "sq", "q0_custom" => "on disk"}}
  end

  test "an unanswered question is left out, and typed text a choice does not take is refused" do
    params = form(%{"q0" => choice(), "q1" => several()})

    assert Form.content(params, %{"q0" => " ", "q1" => []}) == {:ok, %{}}
    assert Form.content(params, %{"q0" => ["Oracle"]}) == :no_option
    assert Form.content(params, %{"q1" => ["Linux", "BSD"]}) == :no_option
  end

  # Factory Droid's question: `other` is one of the choices, and its words are beside it.
  test "a choice of another answer takes its words in one question" do
    question =
      choice("Database", [{"option_1", "Postgres"}, {"option_2", "SQLite"}, {"other", "Other"}])

    params = form(%{"q_1" => question, "q_1_other" => typed()}, ["q_1"])

    assert [
             %{
               "id" => "q_1",
               "header" => "Database",
               "question" => "Which database?",
               "options" => [%{"label" => "Postgres"}, %{"label" => "SQLite"}],
               "allowCustomAnswer" => true,
               "required" => true
             }
           ] = Form.questions(params)

    for {answer, content} <- [
          {"SQLite", %{"q_1" => "option_2"}},
          {"Oracle", %{"q_1" => "other", "q_1_other" => "Oracle"}},
          {"other", %{"q_1" => "other", "q_1_other" => "other"}},
          {["SQLite", "on disk"], %{"q_1" => "other", "q_1_other" => "SQLite\non disk"}}
        ],
        do: assert(Form.content(params, %{"q_1" => answer}) == {:ok, content})

    assert Form.content(params, %{}) == :unfit
  end

  # Oh My Pi's question, which has its heading in the description.
  test "a choice with an __other field is one question under its own heading" do
    question = Map.merge(choice(), %{"title" => "Which database?", "description" => "Database"})
    params = form(%{"q0" => question, "q0__other" => typed()})

    assert [
             %{
               "id" => "q0",
               "header" => "Database",
               "question" => "Which database?",
               "options" => [_, _],
               "allowCustomAnswer" => true
             }
           ] = Form.questions(params)

    assert Form.content(params, %{"q0" => "SQLite"}) == {:ok, %{"q0" => "sq"}}
    assert Form.content(params, %{"q0" => "Oracle"}) == {:ok, %{"q0__other" => "Oracle"}}

    assert [%{"header" => "Question 1", "question" => "Which database?"}] =
             Form.questions(
               form(%{"q0" => Map.delete(question, "description"), "q0__other" => typed()})
             )
  end

  test "fields that only look like a pair stay two questions" do
    other = choice("Size", [{"s", "Small"}, {"other", "Other"}])

    for {fields, required} <- [
          # No choice says that the answer is another one.
          {%{"q0" => choice(), "q0_other" => typed()}, []},
          # Several choices and words are both answers.
          {%{"q0" => several(), "q0__other" => typed()}, []},
          # The words are asked for, whatever is chosen.
          {%{"q0" => other, "q0_other" => typed()}, ["q0_other"]},
          {%{"q0" => choice(), "q0__other" => typed()}, ["q0__other"]},
          {%{"q0" => choice(), "q0_custom" => typed()}, ["q0_custom"]},
          # A choice the form requires is not answered by the other field.
          {%{"q0" => choice(), "q0__other" => typed()}, ["q0"]},
          # Not words.
          {%{"q0" => choice(), "q0__other" => %{"type" => "integer"}}, []},
          {%{"q0" => other, "q0_other" => choice()}, []},
          {%{"q0" => %{"type" => "boolean"}, "q0_custom" => typed()}, []},
          {%{"q0" => typed(), "q0_custom" => typed()}, []},
          # Another field's name.
          {%{"q0" => choice(), "q1_custom" => typed()}, []}
        ] do
      params = form(fields, required)
      ids = Enum.map(Form.questions(params), & &1["id"])
      assert Enum.sort(ids) == Enum.sort(Map.keys(fields)), inspect(fields)
    end

    # A field two choices could name belongs to one of them.
    params = form(%{"a" => choice(), "a_" => other, "a__other" => typed()})

    assert [
             %{"id" => "a", "allowCustomAnswer" => true},
             %{"id" => "a_", "allowCustomAnswer" => false}
           ] =
             Form.questions(params)
  end

  test "only a marked form with nothing to fill in asks for approval" do
    mark = %{"codex_approval_kind" => "mcp_tool_call"}
    ask = Map.put(form(%{}), "message", " Run the tool? ")

    assert Form.approval(1, Map.put(ask, "_meta", mark)) == {"Run the tool?", "Run the tool?"}
    assert {"Run the tool?", _} = Form.approval("mcp_tool_call_approval_7", ask)

    for {id, params} <- [
          {1, ask},
          {"ask-mcp_tool_call_approval_7", ask},
          {1, Map.put(ask, "_meta", %{"codex_approval_kind" => "tool_suggestion"})},
          {1, Map.put(ask, "_meta", "mcp_tool_call")},
          {1, Map.put(form(%{"q0" => typed()}), "_meta", mark)},
          {1, Map.merge(ask, %{"_meta" => mark, "requestedSchema" => %{"properties" => "odd"}})},
          {1, Map.merge(ask, %{"_meta" => mark, "requestedSchema" => %{"required" => ["q0"]}})}
        ],
        do: assert(Form.approval(id, params) == nil, inspect({id, params}))

    # The text is cut for the event log; what tells two approvals apart is not.
    long = String.duplicate("a", 3_000)
    assert {shown, ^long} = Form.approval(1, %{"message" => long, "_meta" => mark})
    assert String.length(shown) == 2_000
    assert {"Use a tool" <> _, _} = Form.approval(1, %{"_meta" => mark})
  end
end

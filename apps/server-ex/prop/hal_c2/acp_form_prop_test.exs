defmodule HalC2.AcpFormPropTest do
  @moduledoc """
  An ACP agent's form as questions, and the user's answers as its content
  (`HalC2.Acp.Form`), over forms of every supported kind of field, with limits, names that
  pair up as a choice and its own answer or only look like it, and anything the clients can
  send. The promise:

  - what goes back fits the form's own schema, checked here apart from the module, or
    nothing does;
  - an option the user picks goes back as that option's value, however alike they read;
  - every field is a question under its own name, or the free answer of one, and then what
    the user types goes back in it;
  - every text the clients need is there, and options can be told apart.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Acp.Form

  @moduletag timeout: :infinity

  @keys ~w(q0 q1 q10 a a_ a_custom a__other a_other a___other a__custom q0_custom q0__other q0_other
           q1_custom q1__other q1_other q0_custom_custom)
  @words [
    "pg",
    " pg",
    ~s("pg"),
    "sq",
    "other",
    "Yes",
    "",
    " ",
    "4",
    "é",
    String.duplicate("x", 300)
  ]

  property "an answered form fits its schema, and no field is lost",
    numtests: HalC2.Prop.numtests(1000) do
    forall %{params: params, seeds: seeds} <- asked() do
      HalC2.Prop.explain(
        fn ->
          case Form.questions(params) do
            nil ->
              collect(Form.content(params, %{}) == {:ok, %{}}, :declined)

            questions ->
              answers =
                for {question, seed} <- Enum.zip(questions, seeds),
                    into: %{},
                    do: {question["id"], given(question, seed)}

              result = Form.content(params, answers)

              # Checked here and not inside `when_fail`, which would hide what raises.
              broken =
                for {promise, false} <- [
                      readable: readable?(questions),
                      kept: kept?(params, questions),
                      answered: answered?(params, questions, answers, result),
                      typed: Enum.all?(questions, &typed?(params, &1)),
                      picks: Enum.all?(questions, &picks?(params, &1))
                    ],
                    do: promise

              (broken == [])
              |> when_fail(IO.inspect({broken, questions, answers, result}))
              |> collect(if is_tuple(result), do: :accepted, else: result)
          end
        end,
        fn -> %{params: params, seeds: seeds} end
      )
    end
  end

  # --- forms ----------------------------------------------------------------------

  defp asked do
    let {params, seeds} <- {form(), vector(8, answer())}, do: %{params: params, seeds: seeds}
  end

  defp form do
    let {fields, required, message} <-
          {resize(7, non_empty(list({oneof(@keys), field()}))), list(oneof(@keys)),
           oneof(["Which?", " ", nil])} do
      properties = Map.new(fields)
      # Most forms require only fields they have; a pair needs both to be optional.
      required = if :erlang.phash2(required, 3) == 0, do: required, else: []

      %{
        "mode" => "form",
        "message" => message,
        "requestedSchema" => %{
          "type" => "object",
          "properties" => properties,
          "required" => Enum.filter(required, &is_map_key(properties, &1))
        }
      }
    end
  end

  defp field do
    let {kind, title, description} <-
          {frequency([
             {4, exactly(%{"type" => "string"})},
             {2, text()},
             {5, choice()},
             {3, several()},
             {2, exactly(%{"type" => "boolean"})},
             {2, numeric()}
           ]), oneof(["Base", "", nil]), oneof(["Which base?", "\n", nil])} do
      Map.merge(kind, %{"title" => title, "description" => description})
    end
  end

  defp text do
    let {low, high, format} <- {oneof([nil, 0, 2]), oneof([nil, 1, 4]), oneof([nil, "email"])} do
      %{"type" => "string", "minLength" => low, "maxLength" => high, "format" => format}
    end
  end

  defp numeric do
    let {type, low, high} <-
          {oneof(["number", "integer"]), oneof([nil, 0, 2.5]), oneof([nil, 3, 1])} do
      %{"type" => type, "minimum" => low, "maximum" => high}
    end
  end

  defp choice, do: let(choices <- choices("oneOf"), do: Map.put(choices, "type", "string"))

  defp several do
    let {items, low, high} <- {choices("anyOf"), oneof([nil, 0, 1, 2]), oneof([nil, 1, 3])} do
      %{"type" => "array", "items" => items, "minItems" => low, "maxItems" => high}
    end
  end

  defp choices(titled) do
    oneof([
      let values <- non_empty(list({oneof(@words), oneof([nil | @words])})) do
        %{titled => for({value, title} <- values, do: %{"const" => value, "title" => title})}
      end,
      let values <- non_empty(list(oneof(@words))) do
        %{"enum" => values}
      end
    ])
  end

  # --- answers --------------------------------------------------------------------

  # What a client sends for one question: some of its options by name, words, both, or
  # nothing; as one text or a list.
  defp answer do
    {list(non_neg_integer()), list(oneof(@words ++ ["3", "-1.5", "2e0", "a@b.c", "no\nlines"])),
     boolean()}
  end

  defp given(question, {picks, words, alone}) do
    labels = Enum.map(question["options"], & &1["label"])

    picked =
      if labels == [], do: [], else: for(n <- picks, do: Enum.at(labels, rem(n, length(labels))))

    case picked ++ if(picked == [] or question["allowCustomAnswer"], do: words, else: []) do
      [] -> nil
      [one | _] when alone -> one
      all -> all
    end
  end

  # --- what is promised -----------------------------------------------------------

  defp readable?(questions) do
    Enum.all?(questions, fn question ->
      labels = Enum.map(question["options"], & &1["label"])

      Enum.uniq(labels) == labels and
        Enum.all?(
          [question["id"], question["header"], question["question"]] ++
            labels ++ Enum.map(question["options"], & &1["description"]),
          &(is_binary(&1) and &1 != "" and String.trim(&1) == &1 and String.length(&1) <= 2_000)
        )
    end)
  end

  # A field without a question of its own is free text no one must fill, named after the
  # choice whose question takes the user's own words.
  defp kept?(params, questions) do
    %{"properties" => fields, "required" => required} = params["requestedSchema"]
    ids = Enum.map(questions, & &1["id"])
    own = for %{"allowCustomAnswer" => true, "options" => [_ | _]} = q <- questions, do: q["id"]
    folded = Map.keys(fields) -- ids

    Enum.uniq(ids) == ids and ids -- Map.keys(fields) == [] and
      length(folded) == length(own) and
      Enum.all?(folded, fn key ->
        field = fields[key]

        field["type"] == "string" and not is_map_key(field, "oneOf") and
          not is_map_key(field, "enum") and key not in required and
          Enum.any?(own, &(String.starts_with?(key, &1) and key != &1))
      end)
  end

  defp answered?(params, _questions, _answers, {:ok, content}) do
    %{"properties" => fields, "required" => required} = params["requestedSchema"]

    Enum.all?(required, &is_map_key(content, &1)) and
      Enum.all?(content, fn {key, value} ->
        is_map_key(fields, key) and fits?(fields[key], value)
      end)
  end

  # Only words typed to a question that takes none leave it open.
  defp answered?(_params, questions, answers, :no_option),
    do: Enum.any?(questions, &(not &1["allowCustomAnswer"] and answers[&1["id"]] != nil))

  defp answered?(_params, _questions, _answers, :unfit), do: true

  # Each option alone, in a form of its own: the value sent is the one it stands for.
  defp picks?(_params, %{"options" => []}), do: true

  defp picks?(params, %{"id" => id, "options" => options}) do
    field = params["requestedSchema"]["properties"][id]
    alone = %{"requestedSchema" => %{"properties" => %{id => Map.drop(field, ~w(minItems))}}}

    values = if field["type"] == "boolean", do: [true, false], else: Enum.uniq(values(field))
    # An option may stand for the user's own words, and is then not shown.
    values = if length(values) > length(options), do: values -- ["other"], else: values

    Enum.zip(values, options)
    |> Enum.all?(fn {value, %{"label" => label}} ->
      sent = if field["type"] == "array", do: [value], else: value
      Form.content(alone, %{id => label}) == {:ok, %{id => sent}}
    end)
  end

  # The user's own words beside a choice go back whole, in the field that has no question.
  defp typed?(params, %{"id" => id, "options" => [_ | _], "allowCustomAnswer" => true}) do
    ids = Enum.map(Form.questions(params), & &1["id"])

    case Form.content(params, %{id => "a@b"}) do
      {:ok, content} -> Enum.any?(content, fn {key, text} -> key not in ids and text == "a@b" end)
      refused -> refused == :unfit
    end
  end

  defp typed?(_params, _question), do: true

  defp values(%{"type" => "array", "items" => items}), do: values(items)
  defp values(%{"enum" => values}), do: values
  defp values(field), do: for(%{"const" => value} <- field["oneOf"] || field["anyOf"], do: value)

  defp fits?(%{"type" => "boolean"}, value), do: is_boolean(value)

  defp fits?(%{"type" => "array"} = field, value) do
    is_list(value) and value -- values(field) == [] and Enum.uniq(value) == value and
      length(value) >= (field["minItems"] || 0) and
      length(value) <= (field["maxItems"] || length(value))
  end

  defp fits?(%{"type" => "string"} = field, value) do
    if is_map_key(field, "oneOf") or is_map_key(field, "enum") do
      value in values(field)
    else
      size = value |> String.to_charlist() |> length()

      size >= (field["minLength"] || 0) and size <= (field["maxLength"] || size) and
        (field["format"] == nil or value =~ "@")
    end
  end

  defp fits?(%{"type" => type} = field, value) do
    if(type == "integer", do: is_integer(value), else: is_number(value)) and
      value >= (field["minimum"] || value) and value <= (field["maximum"] || value)
  end
end

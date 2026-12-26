defmodule HalC2.Acp.Form do
  @moduledoc """
  An ACP form elicitation (`elicitation/create` in form mode) as questions for the user,
  and their answers as the form's content. Every agent running a thread may ask this way.

  Each field is one question: text, a number, a yes or no, a choice, or several choices.
  The clients show a question as options, several options or free text, pick options by
  their label, and send text for the rest; the form gets its own values and types back.

  A choice may come with a field for the answer the user types instead. The two are one
  question, known by their shape and not by the agent that asks: see `companion?/3`.
  """

  # An agent's form is bounded before it enters the event log: a larger one is not shown,
  # longer texts and lists are cut.
  @max_fields 50
  @max_options 100
  @max_key 200
  @label 200
  @description 500
  @text 2_000

  # How the field for the user's own answer is named after its choice.
  @companions ~w(_custom __other _other)

  @doc """
  The questions of a form, in the order its fields are numbered; `nil` for one the clients
  cannot show or the user cannot answer, which is not shown at all rather than in part.
  A blank heading, text or option still reads as something.
  """
  @spec questions(map) :: [map] | nil
  def questions(params) do
    fields = fields(params)

    if fields != [] do
      for {field, index} <- Enum.with_index(fields, 1) do
        {title, description} = headed(field)
        header = text(title, "Question #{index}", @label)

        %{
          "id" => field.key,
          "header" => header,
          "question" => wording(description, params["message"], header),
          "options" =>
            for({_, label, description} <- field.options, do: option(label, description)),
          "multiSelect" => field.spec["type"] == "array",
          "allowCustomAnswer" => field.custom != nil or field.options == [],
          "required" => field.required
        }
      end
    end
  end

  @doc """
  What a form asks to approve, as `{prompt, message}`: the text to show, and the agent's own
  in full to tell one approval from another. `nil` for a form that is a question.

  Agents built on Codex ask through a form whether they may call a tool of an MCP server,
  and mark it as such; the wording alone never makes a form an approval. A marked form that
  has something to fill in is a question too, as no access mode answers for the user.
  """
  @spec approval(term, map) :: {String.t(), String.t()} | nil
  def approval(rpc_id, params) do
    marked =
      match?(%{"_meta" => %{"codex_approval_kind" => "mcp_tool_call"}}, params) or
        (is_binary(rpc_id) and String.starts_with?(rpc_id, "mcp_tool_call_approval_"))

    empty =
      case params["requestedSchema"] do
        %{} = schema -> schema["properties"] in [nil, %{}] and schema["required"] in [nil, []]
        _ -> true
      end

    if marked and empty do
      message = text(params["message"], "Use a tool of an MCP server", :infinity)
      {text(message, message, @text), message}
    end
  end

  # The forms with a `__other` field put the question in the title and its heading in the
  # description.
  defp headed(%{pair: "__other", spec: %{"title" => <<_, _::binary>> = question} = spec}),
    do: {spec["description"], question}

  defp headed(%{spec: spec}), do: {spec["title"], spec["description"]}

  # A field that describes nothing is asked in the words of the whole form.
  defp wording(nil, message, header), do: text(message, header, @text)
  defp wording(description, _message, header), do: text(description, header, @text)

  @doc """
  The form's content for the user's `answers` (question id to the picked labels and typed
  text), each value of the type its field declares. An unanswered question is left out.

  `:no_option` when an answer is typed to a question that takes only its options, and
  `:unfit` when one breaks what the form declares (no number, too few choices, a required
  field left out).
  """
  @spec content(map, map) :: {:ok, map} | :no_option | :unfit
  def content(params, answers) do
    params
    |> fields()
    |> Enum.reduce_while({:ok, %{}}, fn field, {:ok, content} ->
      given =
        answers[field.key]
        |> List.wrap()
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))

      case fill(field, given) do
        {:ok, filled} when filled == %{} and field.required -> {:halt, :unfit}
        {:ok, filled} -> {:cont, {:ok, Map.merge(content, filled)}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp fill(_field, []), do: {:ok, %{}}
  defp fill(%{options: []} = field, given), do: typed(field.key, field.spec, given)

  defp fill(field, given) do
    {picked, typed} =
      given |> Enum.map(&pick(field.options, &1)) |> Enum.split_with(&match?({:picked, _}, &1))

    typed = for {:typed, text} <- typed, do: text

    cond do
      typed != [] and field.custom == nil ->
        :no_option

      # The choice says that the answer is another one, so what was picked joins the text.
      typed != [] and field.pair == "_other" ->
        with {:ok, own} <- typed(field.custom, field.companion, given),
             do: {:ok, Map.put(own, field.key, "other")}

      true ->
        with {:ok, chosen} <- chosen(field, for({_, value} <- picked, uniq: true, do: value)),
             {:ok, own} <- typed(field.custom, field.companion, typed),
             do: {:ok, Map.merge(chosen, own)}
    end
  end

  # The option the user sees by a name comes before one that only has it as its value.
  defp pick(options, answer) do
    found =
      Enum.find(options, &(elem(&1, 1) == answer)) || Enum.find(options, &(elem(&1, 0) == answer))

    if found, do: {:picked, elem(found, 0)}, else: {:typed, answer}
  end

  defp chosen(_field, []), do: {:ok, %{}}

  defp chosen(%{spec: %{"type" => "array"}} = field, values),
    do: fitting(field.key, values, within?(length(values), field.spec, "minItems", "maxItems"))

  defp chosen(field, [value | _]), do: {:ok, %{field.key => value}}

  defp typed(_key, _spec, []), do: {:ok, %{}}

  defp typed(key, %{"type" => "string"} = spec, given) do
    text = Enum.join(given, "\n")
    long_enough = within?(length(String.codepoints(text)), spec, "minLength", "maxLength")
    fitting(key, text, long_enough and matches?(spec["pattern"], text) and format?(spec, text))
  end

  defp typed(key, spec, given) do
    number = given |> Enum.join("\n") |> number(spec["type"])
    fitting(key, number, number != nil and within?(number, spec, "minimum", "maximum"))
  end

  defp fitting(key, value, true), do: {:ok, %{key => value}}
  defp fitting(_key, _value, false), do: :unfit

  # `3`, `-1.5`, `.5` and `1e3`; a whole number may be written with a fraction of nothing.
  defp number(text, type) do
    text = text |> String.trim() |> String.replace(~r/^([+-]?)\./, "\\g{1}0.")

    number =
      with :error <- whole(Integer.parse(text)),
           :error <- whole(Float.parse(text)),
           do: nil

    cond do
      type == "number" or is_integer(number) or number == nil -> number
      trunc(number) == number -> trunc(number)
      true -> nil
    end
  end

  defp whole({number, ""}), do: number
  defp whole(_parsed), do: :error

  # A pattern this side cannot read is left to the agent.
  defp matches?(pattern, text) when is_binary(pattern) do
    case Regex.compile(pattern, [:unicode, :dollar_endonly]) do
      {:ok, regex} -> Regex.match?(regex, text)
      {:error, _} -> true
    end
  end

  defp matches?(_pattern, _text), do: true

  defp format?(%{"format" => "date"}, text), do: match?({:ok, _}, Date.from_iso8601(text))

  defp format?(%{"format" => "date-time"}, text),
    do: match?({:ok, _, _}, DateTime.from_iso8601(text))

  defp format?(%{"format" => "email"}, text), do: text =~ ~r/\A[^\s@]+@[^\s@]+\z/

  defp format?(%{"format" => "uri"}, text),
    do: match?({:ok, %{scheme: <<_, _::binary>>}}, URI.new(text))

  defp format?(_spec, _text), do: true

  defp within?(size, spec, low, high) do
    not (is_number(spec[low]) and size < spec[low]) and
      not (is_number(spec[high]) and size > spec[high])
  end

  # The form's questions as `%{key:, spec:, options:, required:, pair:, custom:, companion:}`:
  # `custom` is the key its typed answer goes to, `companion` that field and `pair` how it is
  # named, all `nil` without one. `[]` for a form that is not shown. JSON objects lose their
  # order here, so `q10` is put after `q9` by its length.
  defp fields(%{"requestedSchema" => %{"properties" => %{} = properties} = schema})
       when map_size(properties) <= @max_fields do
    required = List.wrap(schema["required"])

    fields =
      for {key, spec} <- Enum.sort_by(properties, fn {key, _} -> {byte_size(key), key} end),
          do: %{key: key, spec: spec, options: options(spec), required: key in required}

    if Enum.all?(fields, &answerable?/1), do: fold(fields), else: []
  end

  defp fields(_params), do: []

  # The clients trim a question's id, and need something to pick.
  defp answerable?(%{options: nil}), do: false

  defp answerable?(%{key: key, spec: spec, options: options}) do
    key != "" and String.trim(key) == key and byte_size(key) <= @max_key and
      Enum.all?([~w(minimum maximum), ~w(minLength maxLength), ~w(minItems maxItems)], fn
        [low, high] -> not is_number(spec[low]) or within?(spec[low], spec, nil, high)
      end) and
      (spec["type"] != "array" or
         (within?(1, spec, nil, "maxItems") and within?(length(options), spec, "minItems", nil)))
  end

  # Each choice takes the field for the user's own answer to it, which is then no question
  # of its own; a field is taken once.
  defp fold(fields) do
    by_key = Map.new(fields, &{&1.key, &1})

    {folded, taken} =
      Enum.map_reduce(fields, [], fn field, taken ->
        pair = Enum.find(@companions, &companion?(&1, field, Map.drop(by_key, taken)))
        companion = pair && by_key[field.key <> pair]

        options =
          if pair == "_other", do: List.keydelete(field.options, "other", 0), else: field.options

        {Map.merge(field, %{
           options: options,
           pair: pair,
           custom: companion && companion.key,
           companion: companion && companion.spec
         }), if(companion, do: [companion.key | taken], else: taken)}
      end)

    Enum.reject(folded, &(&1.key in taken))
  end

  # Whether `field` is a choice whose own answer goes to the text field named after it. Two
  # fields that are only named alike stay two questions.
  #
  # - `q0_custom` beside a choice or several: what is typed stands for the choice, or joins it.
  # - `q0__other` beside a choice: the same, and beside several choices a question of its own.
  # - `q0_other` beside a choice of which one is `other`, which is then not shown: what is
  #   typed goes back with it, so the choice itself may be required.
  defp companion?(pair, %{options: [_ | _] = options, spec: %{"type" => type}} = field, by_key)
       when type in ~w(string array) do
    match?(
      %{options: [], required: false, spec: %{"type" => "string"}},
      by_key[field.key <> pair]
    ) and
      case pair do
        "_custom" -> not field.required
        "__other" -> type == "string" and not field.required
        "_other" -> type == "string" and match?([_, _ | _], options) and other?(options)
      end
  end

  defp companion?(_pair, _field, _by_key), do: false

  defp other?(options), do: List.keymember?(options, "other", 0)

  # `{value, label, description}` of each choice, none for a field the user types in; `nil`
  # for a field no question can show.
  defp options(%{"type" => "string"} = spec), do: choices(spec)
  defp options(%{"type" => type}) when type in ~w(number integer), do: []
  defp options(%{"type" => "boolean"}), do: [{true, "Yes", "Yes"}, {false, "No", "No"}]

  defp options(%{"type" => "array", "items" => %{} = items}) do
    with [] <- choices(items), do: nil
  end

  defp options(_spec), do: nil

  # Titled choices (`oneOf`, or `anyOf` as several choices have them) or plain values, which
  # may have their names beside them.
  defp choices(spec) do
    names = List.wrap(spec["enumNames"])

    choices =
      case {spec["oneOf"] || spec["anyOf"], spec["enum"]} do
        {[_ | _] = titled, _} ->
          titled

        {_, [_ | _] = values} ->
          Enum.with_index(values, &%{"const" => &1, "title" => Enum.at(names, &2)})

        _ ->
          []
      end

    if Enum.all?(choices, &match?(%{"const" => value} when is_binary(value), &1)),
      do: choices |> Enum.uniq_by(& &1["const"]) |> Enum.take(@max_options) |> labelled()
  end

  # The clients answer with an option's label alone, so no two may read the same: those that
  # do name their value too, quoted, or are numbered when even that is cut the same.
  defp labelled(choices) do
    plain =
      for choice <- choices,
          do: text(choice["title"], text(choice["const"], "Option", @label), @label)

    count = Enum.frequencies(plain)

    exact =
      for {choice, label} <- Enum.zip(choices, plain) do
        quoted = JSON.encode!(choice["const"])
        named = if label == String.trim(choice["const"]), do: quoted, else: "#{label} (#{quoted})"
        text(named, label, @label)
      end

    marked = Enum.zip_with(plain, exact, &if(count[&1] == 1, do: &1, else: &2))
    numbered = for {label, index} <- Enum.with_index(plain, 1), do: "#{label} (#{index})"

    labels = Enum.find([plain, marked, exact], numbered, &(Enum.uniq(&1) == &1))

    for {choice, label} <- Enum.zip(choices, labels),
        do: {choice["const"], label, text(choice["description"], label, @description)}
  end

  defp option(label, description), do: %{"label" => label, "description" => description}

  defp text(text, fallback, most) when is_binary(text) do
    case String.trim(text) do
      "" -> fallback
      text when most == :infinity -> text
      text -> text |> String.slice(0, most) |> String.trim()
    end
  end

  defp text(_text, fallback, _most), do: fallback
end

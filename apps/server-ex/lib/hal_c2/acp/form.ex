defmodule HalC2.Acp.Form do
  @moduledoc """
  An ACP form elicitation (`elicitation/create` in form mode) as questions for the user,
  and their answers as the form's content. HAL-C2 offers forms to OpenCode only.

  OpenCode 2 asks this way for its question tool and for its web search provider, and
  cancels a question itself when the client takes no forms. Each field is a choice
  (`q0`), several choices, or text; `q0_custom` beside a choice takes the answer the user
  types instead. OpenCode 1 asks nothing over ACP, and leaves its question tool out there.
  """

  @doc """
  The questions of a form, in the order its fields are numbered; `nil` for a form with a
  field that is no choice and no text, which is not shown at all rather than in part.
  A blank heading, text or option still reads as something.
  """
  @spec questions(map) :: [map] | nil
  def questions(params) do
    fields = fields(params)
    required = List.wrap(params["requestedSchema"]["required"])

    if fields != [] and
         Enum.all?(fields, fn {_, field, _} -> field["type"] in ~w(string array) end) do
      for {{key, field, custom}, index} <- Enum.with_index(fields, 1) do
        header = text(field["title"], "Question #{index}")
        options = options(field)

        %{
          "id" => key,
          "header" => header,
          "question" => text(field["description"], header),
          "options" => for({_, label, description} <- options, do: option(label, description)),
          "multiSelect" => field["type"] == "array",
          "allowCustomAnswer" => custom != nil or options == [],
          "required" => key in required
        }
      end
    end
  end

  @doc """
  The form's content for the user's `answers` (question id to the picked labels and typed
  text), or `nil` when one of them is neither an option nor text the question takes. An
  unanswered question is left out.
  """
  @spec content(map, map) :: map | nil
  def content(params, answers) do
    Enum.reduce_while(fields(params), %{}, fn {key, field, custom}, content ->
      options = options(field)

      {picked, typed} =
        answers[key]
        |> List.wrap()
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
        |> Enum.map(&(value(options, &1) || {:typed, &1}))
        |> Enum.split_with(&is_binary/1)

      typed = Enum.map_join(typed, "\n", &elem(&1, 1))

      cond do
        typed != "" and options != [] and custom == nil -> {:halt, nil}
        true -> {:cont, content |> pick(key, field, picked) |> type(custom || key, typed)}
      end
    end)
  end

  defp pick(content, _key, _field, []), do: content
  defp pick(content, key, %{"type" => "array"}, picked), do: Map.put(content, key, picked)
  defp pick(content, key, _field, [picked | _]), do: Map.put(content, key, picked)

  defp type(content, _key, ""), do: content
  defp type(content, key, typed), do: Map.put(content, key, typed)

  # `{key, field, the key of its typed answer}`. JSON objects lose their order here, so
  # `q10` is put after `q9` by its length.
  defp fields(%{"requestedSchema" => %{"properties" => %{} = properties}}) do
    choices = for {key, %{} = field} <- properties, options(field) != [], do: key
    typed = for key <- choices, is_map_key(properties, key <> "_custom"), do: key <> "_custom"

    for {key, field} <- Enum.sort_by(properties, fn {key, _} -> {byte_size(key), key} end),
        key not in typed do
      {key, if(is_map(field), do: field, else: %{}), Enum.find(typed, &(&1 == key <> "_custom"))}
    end
  end

  defp fields(_params), do: []

  # `{value, label, description}` of each choice.
  defp options(%{"type" => "array", "items" => %{} = items}), do: choices(items["anyOf"])
  defp options(field), do: choices(field["oneOf"])

  defp choices(choices) do
    for %{"const" => value} = choice <- List.wrap(choices), is_binary(value) do
      label = text(choice["title"], text(value, "Option"))
      {value, label, text(choice["description"], label)}
    end
  end

  defp option(label, description), do: %{"label" => label, "description" => description}

  defp value(options, answer) do
    Enum.find_value(options, fn {value, label, _} ->
      if answer in [label, value], do: value
    end)
  end

  defp text(text, fallback) when is_binary(text) do
    case String.trim(text) do
      "" -> fallback
      text -> text
    end
  end

  defp text(_text, fallback), do: fallback
end

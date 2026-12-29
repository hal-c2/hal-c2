defmodule HalC2.Keybindings.Spelling do
  @moduledoc """
  Whether two keybinding rules are the same one written differently: `Shift+Cmd+R` and
  `meta+shift+r`, or `terminalFocus&&!previewFocus` with other spaces. A client's page shows
  a rule in its own spelling, and the file holds the user's. Reads keys and conditions as
  `@hal-c2/shared/keybindings` does; what that cannot read is only itself.
  """

  @modifiers %{
    "cmd" => "meta",
    "meta" => "meta",
    "ctrl" => "ctrl",
    "control" => "ctrl",
    "shift" => "shift",
    "alt" => "alt",
    "option" => "alt",
    "mod" => "mod"
  }
  @keys %{"space" => " ", "esc" => "escape"}

  @doc "What `rule` binds, the same for every spelling of it."
  @spec meaning(map) :: term
  def meaning(%{"key" => key, "command" => command} = rule),
    do: {command, shortcut(key) || key, condition(rule["when"]) || rule["when"]}

  # The key and its modifiers, or nil.
  defp shortcut(text) do
    written = text |> String.downcase() |> String.split("+")
    # "mod++" is the plus key: what follows the last plus is empty.
    {plus, tokens} = written |> Enum.reverse() |> Enum.split_while(&(&1 == ""))
    tokens = Enum.map(tokens, &String.trim/1) ++ if(plus == [], do: [], else: ["+"])
    {modifiers, keys} = Enum.split_with(tokens, &is_map_key(@modifiers, &1))

    case keys do
      [key] when key != "" ->
        {Map.get(@keys, key, key),
         modifiers |> Enum.map(&@modifiers[&1]) |> Enum.uniq() |> Enum.sort()}

      _ ->
        nil
    end
  end

  # The condition's tree, or nil.
  defp condition(nil), do: nil

  defp condition(text) do
    with {:ok, tokens} <- tokens(text, []),
         {tree, []} <- either(tokens) do
      tree
    else
      _ -> nil
    end
  end

  defp tokens(text, read) do
    case Regex.run(~r/\A\s*(&&|\|\||[!()]|[A-Za-z_][A-Za-z0-9_.-]*)/, text) do
      [all, token] -> text |> String.replace_prefix(all, "") |> tokens([token | read])
      nil -> if String.trim(text) == "", do: {:ok, Enum.reverse(read)}
    end
  end

  defp either(tokens), do: chain(both(tokens), "||", &both/1)
  defp both(tokens), do: chain(one(tokens), "&&", &one/1)

  defp chain({left, [operator | rest]}, operator, next) do
    with {right, rest} <- next.(rest), do: chain({{operator, left, right}, rest}, operator, next)
  end

  defp chain(read, _operator, _next), do: read

  defp one(["!" | rest]), do: with({tree, rest} <- one(rest), do: {{"!", tree}, rest})

  defp one(["(" | rest]) do
    with {tree, [")" | rest]} <- either(rest), do: {tree, rest}, else: (_ -> nil)
  end

  defp one([name | rest]) when name not in ["&&", "||", ")"], do: {name, rest}
  defp one(_tokens), do: nil
end

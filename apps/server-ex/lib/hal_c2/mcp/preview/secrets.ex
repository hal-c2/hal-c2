defmodule HalC2.Mcp.Preview.Secrets do
  @moduledoc """
  Masks what password fields hold in a preview snapshot before an agent sees it.

  The desktop already leaves field values out and scrubs them from the page's
  text, but the MC does not rely on the host being honest or current: any
  element or accessibility node the snapshot itself calls a password field
  (`type`, `autocomplete`, `role`, or `protected`) has its value masked, and
  that value is masked in every string of the snapshot, the page text, names,
  address and logs included. The screenshot's pixels are the host's to draw.
  """

  @mask "••••••••"
  @password_autocomplete ~w(current-password new-password)

  @doc "The snapshot with every password field's value masked wherever it appears."
  def mask(%{} = snapshot) do
    {shot, page} = Map.pop(snapshot, "screenshot")

    case page |> secrets([]) |> Enum.uniq() |> Enum.sort_by(&String.length/1, :desc) do
      [] ->
        snapshot

      found ->
        page |> scrub(found) |> then(&if(shot, do: Map.put(&1, "screenshot", shot), else: &1))
    end
  end

  def mask(snapshot), do: snapshot

  defp secrets(%{} = node, acc) do
    acc = if password?(node), do: field_values(node) ++ acc, else: acc
    Enum.reduce(node, acc, fn {_key, value}, acc -> secrets(value, acc) end)
  end

  defp secrets(list, acc) when is_list(list), do: Enum.reduce(list, acc, &secrets/2)
  defp secrets(_other, acc), do: acc

  defp password?(node) do
    lower(node["type"]) == "password" or lower(node["inputType"]) == "password" or
      node["protected"] == true or lower(node["role"]) =~ ~r/password|securetext/ or
      Enum.any?(String.split(lower(node["autocomplete"])), &(&1 in @password_autocomplete))
  end

  defp lower(value) when is_binary(value), do: String.downcase(value)
  defp lower(_value), do: ""

  defp field_values(node) do
    for key <- ~w(value text), is_binary(node[key]), node[key] != "", do: node[key]
  end

  # A field's own value is masked whatever its length; elsewhere a one-character
  # value is left alone, as masking every "a" in the page would hide nothing.
  defp scrub(%{} = node, found) do
    password = password?(node)

    Map.new(node, fn
      {key, value} when password and key in ~w(value text) and is_binary(value) and value != "" ->
        {key, @mask}

      {key, value} ->
        {key, scrub(value, found)}
    end)
  end

  defp scrub(list, found) when is_list(list), do: Enum.map(list, &scrub(&1, found))

  defp scrub(text, found) when is_binary(text) do
    Enum.reduce(found, text, fn secret, text ->
      if String.length(secret) > 1, do: String.replace(text, secret, @mask), else: text
    end)
  end

  defp scrub(other, _found), do: other
end

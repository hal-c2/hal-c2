defmodule HalC2.SecretInput do
  @moduledoc """
  Keeps a secret the user pasted out of the thread when the agent hands it to
  `request_secret` (`HalC2.Mcp.Tools.Secrets`): its `pastedSecret` argument is part of a
  tool call, which every provider reports in its own shape and the thread records. The
  turn items of every adapter pass here on their way to the log (`hide/2`), and what
  plugins and imports are given of one, so no adapter has to know.
  """

  @argument "pastedSecret"
  @tool "request_secret"
  @hidden "[hidden]"
  # Where an item says what a tool was called with.
  @fields ~w(input progress prompt reason title)

  @doc "The argument that holds a pasted secret."
  def argument, do: @argument

  @doc """
  The turn item `item` without a pasted secret. What is as `current`, the item before the
  change, already passed here.
  """
  @spec hide(map, map | nil) :: map
  def hide(item, current \\ nil) do
    Enum.reduce(@fields, item, fn field, item ->
      case item do
        %{^field => value} when value != nil ->
          if current != nil and current[field] == value,
            do: item,
            else: %{item | field => hidden(value)}

        _ ->
          item
      end
    end)
  end

  @doc "`text`, which may hold a tool call an agent wrote, without a pasted secret."
  @spec hide_text(String.t()) :: String.t()
  def hide_text(text) when is_binary(text), do: hidden(text)

  defp hidden(%{} = map) do
    Map.new(map, fn
      {@argument, value} when value != nil -> {@argument, @hidden}
      {key, value} -> {key, hidden(value)}
    end)
  end

  defp hidden(list) when is_list(list), do: Enum.map(list, &hidden/1)

  defp hidden(text) when is_binary(text) do
    plain = unescaped(text)
    if String.contains?(plain, @argument), do: hidden_text(text, plain), else: text
  end

  defp hidden(value), do: value

  # Arguments as JSON text; a script that calls the tool (Codex's code mode), of which any
  # part may hold the value, so none of it is kept; or arguments cut short or still
  # streaming in, kept up to the secret. Text that only names the argument is no call.
  defp hidden_text(text, plain) do
    case JSON.decode(text) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        case hidden(decoded) do
          ^decoded -> text
          hidden -> JSON.encode!(hidden)
        end

      _ ->
        if String.contains?(plain, @tool),
          do: "#{@tool} #{@hidden}",
          else: cut_short(text, plain)
    end
  end

  defp cut_short(text, plain) do
    case Regex.replace(~r/(#{@argument}[\\"'`]*\s*[:=]).*/s, plain, "\\1 #{@hidden}") do
      ^plain -> text
      hidden -> hidden
    end
  end

  # JSON may write any letter of a name as an escape (`pasted\u0053ecret`), with more
  # backslashes the deeper the text is quoted.
  defp unescaped(text) do
    if String.contains?(text, "\\u00"),
      do:
        Regex.replace(~r/\\+u00([2-7][0-9a-f])/i, text, fn _, hex ->
          <<String.to_integer(hex, 16)>>
        end),
      else: text
  end
end

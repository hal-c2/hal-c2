defmodule HalC2.Mcp.Schema do
  @moduledoc """
  Whether a tool call's arguments fit the tool's advertised `inputSchema`
  (`HalC2.Mcp.Tools.list/0`). The schemas are the JSON Schema subset the tool
  definitions in `priv/mcp_tools.json` and `priv/mcp_mc_tools.json` use:
  types, `anyOf`/`allOf`, objects, arrays, and the numeric, string and
  array bounds. A call outside its bounds is refused as an
  `invalid_request` before the tool runs, as the Node server's toolkits
  refused it.

  An arguments object that says `additionalProperties: false` refuses an
  argument it does not take, naming it, the ones it does take and the one
  most likely meant: an agent that named its threads `threadIds` or asked
  for a `worktree` would otherwise have it dropped and the call succeed as
  if it were never given (upstream #26721). The MC holds every tool it
  advertises to this (`HalC2.Mcp`), whatever the published copy says. A key
  that starts with "_" is metadata of the caller's protocol, such as
  `_meta`, and is never refused. Only the top-level arguments are held to
  it; nested objects keep the lenient reading below.

  Presence, vocabularies and types are not checked on their own: the
  exported schemas call fields required that this MC's tools default when
  omitted (a missing `threadId` is the caller's own thread, a missing
  project `title` is the folder's name), the other tools ignore fields they
  do not read and values of a kind they do not use (a numeric `model`
  narrows nothing), and handlers answer values outside an `enum` with their
  own errors ("Unknown action shout."). A type (and, between object branches,
  a property fixed to one value, such as `type: "interval"`) only picks
  which `anyOf` branch a value is measured against; what is measured must
  fit its bounds.
  """

  @doc """
  `validate/2` for a call of an advertised `tool`, which takes only the arguments its
  schema names, whether or not the published copy says so. A preview tool without
  `timeoutMs` answers one itself, saying which tools take it.
  """
  @spec validate_call(map, term) :: :ok | {:error, String.t()}
  def validate_call(%{"name" => name, "inputSchema" => schema}, arguments) do
    schema = Map.put(schema, "additionalProperties", false)

    case {name, arguments} do
      {"preview_" <> _, %{"timeoutMs" => _}} ->
        properties = Map.put_new(schema["properties"] || %{}, "timeoutMs", %{})
        validate(Map.put(schema, "properties", properties), arguments)

      _ ->
        validate(schema, arguments)
    end
  end

  @doc """
  A tool, or any schema in it, as `tools/list` advertises it: without the
  enumerations that hold anything but strings. Gemini refuses every tool of a
  server that lists one, and a plugin's tool may (upstream #37031).
  """
  @spec advertised(term) :: term
  def advertised(schema) when is_map(schema) do
    for {key, value} <- schema, not other_enum?(key, value), into: %{} do
      {key, advertised(value)}
    end
  end

  def advertised(schemas) when is_list(schemas), do: Enum.map(schemas, &advertised/1)
  def advertised(value), do: value

  defp other_enum?("enum", values) when is_list(values), do: not Enum.all?(values, &is_binary/1)
  defp other_enum?(_key, _value), do: false

  @doc "`{:error, message}` naming the first offending field, or `:ok`."
  @spec validate(map, term) :: :ok | {:error, String.t()}
  def validate(schema, value), do: check(schema, value, "arguments")

  defp check(schema, value, at) when is_map(schema) do
    with :ok <- any_of(schema, value, at),
         :ok <- all_of(schema, value, at),
         :ok <- bounds(schema, value, at),
         :ok <- object(schema, value, at),
         :ok <- items(schema, value, at),
         do: :ok
  end

  defp check(_schema, _value, _at), do: :ok

  # Only the branches written for the value's kind measure it; a value of a
  # kind no branch names is the handler's to ignore or answer. Between
  # object branches, a branch whose discriminator property (one fixed to a
  # single value) is present with another value is not written for it
  # either: otherwise `{type: "interval", everyMs: 1000}` would slip past
  # the interval branch's minimum through the `fixed_time` branch, which
  # never declares `everyMs`.
  defp any_of(%{"anyOf" => schemas}, value, at) do
    case Enum.filter(schemas, &(kind?(&1, value) and not discriminated_out?(&1, value))) do
      [] ->
        :ok

      branches ->
        if Enum.any?(branches, &(check(&1, value, at) == :ok)),
          do: :ok,
          else: check(hd(branches), value, at)
    end
  end

  defp any_of(_schema, _value, _at), do: :ok

  defp all_of(%{"allOf" => schemas}, value, at) do
    schemas
    |> Enum.filter(&kind?(&1, value))
    |> Enum.find_value(:ok, fn schema ->
      case check(schema, value, at) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp all_of(_schema, _value, _at), do: :ok

  defp kind?(schema, value) when is_map(schema) do
    case schema["type"] do
      nil -> true
      "object" -> is_map(value)
      "array" -> is_list(value)
      "string" -> is_binary(value)
      "integer" -> is_integer(value)
      "number" -> is_number(value)
      "boolean" -> is_boolean(value)
      "null" -> value in [nil, :null]
      _other -> true
    end
  end

  defp kind?(_schema, _value), do: true

  defp discriminated_out?(%{"properties" => properties}, value) when is_map(value) do
    Enum.any?(properties, fn {field, schema} ->
      case fixed_value(schema) do
        {:ok, fixed} -> Map.has_key?(value, field) and value[field] != fixed
        :none -> false
      end
    end)
  end

  defp discriminated_out?(_schema, _value), do: false

  # The one value a property schema allows, when it allows exactly one.
  defp fixed_value(%{"enum" => [only]}), do: {:ok, only}
  defp fixed_value(%{"const" => only}), do: {:ok, only}

  defp fixed_value(%{"anyOf" => schemas}) do
    schemas
    |> Enum.reject(&(&1["type"] == "null"))
    |> Enum.find_value(:none, fn schema ->
      case fixed_value(schema) do
        {:ok, _} = fixed -> fixed
        :none -> nil
      end
    end)
  end

  defp fixed_value(_schema), do: :none

  defp bounds(schema, value, at) when is_number(value) do
    cond do
      is_number(schema["minimum"]) and value < schema["minimum"] ->
        {:error, "#{at} must be at least #{schema["minimum"]}"}

      is_number(schema["maximum"]) and value > schema["maximum"] ->
        {:error, "#{at} must be at most #{schema["maximum"]}"}

      is_number(schema["exclusiveMinimum"]) and value <= schema["exclusiveMinimum"] ->
        {:error, "#{at} must be greater than #{schema["exclusiveMinimum"]}"}

      is_number(schema["exclusiveMaximum"]) and value >= schema["exclusiveMaximum"] ->
        {:error, "#{at} must be less than #{schema["exclusiveMaximum"]}"}

      true ->
        :ok
    end
  end

  defp bounds(schema, value, at) when is_binary(value) do
    length = String.length(value)

    cond do
      is_integer(schema["minLength"]) and length < schema["minLength"] ->
        {:error, "#{at} must be at least #{schema["minLength"]} characters"}

      is_integer(schema["maxLength"]) and length > schema["maxLength"] ->
        {:error, "#{at} must be at most #{schema["maxLength"]} characters"}

      true ->
        :ok
    end
  end

  defp bounds(schema, value, at) when is_list(value) do
    cond do
      is_integer(schema["minItems"]) and length(value) < schema["minItems"] ->
        {:error, "#{at} must hold at least #{schema["minItems"]} items"}

      is_integer(schema["maxItems"]) and length(value) > schema["maxItems"] ->
        {:error, "#{at} must hold at most #{schema["maxItems"]} items"}

      true ->
        :ok
    end
  end

  defp bounds(_schema, _value, _at), do: :ok

  defp object(schema, value, at) when is_map(value) do
    properties = schema["properties"] || %{}

    with :ok <- known(properties, value, at),
         :ok <- additional(schema, properties, value, at),
         do: :ok
  end

  defp object(_schema, _value, _at), do: :ok

  defp known(properties, value, at) do
    Enum.find_value(properties, :ok, fn {field, schema} ->
      if Map.has_key?(value, field) do
        case check(schema, value[field], "#{at}.#{field}") do
          :ok -> nil
          error -> error
        end
      end
    end)
  end

  defp additional(%{"additionalProperties" => %{} = schema}, properties, value, at) do
    value
    |> Map.reject(fn {field, _} -> Map.has_key?(properties, field) end)
    |> Enum.find_value(:ok, fn {field, extra} ->
      case check(schema, extra, "#{at}.#{field}") do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp additional(%{"additionalProperties" => false}, properties, value, "arguments" = at) do
    unknown =
      for key <- Map.keys(value),
          not Map.has_key?(properties, key),
          not String.starts_with?(key, "_"),
          do: key

    case Enum.sort(unknown) do
      [] ->
        :ok

      [field | _] ->
        takes =
          case properties |> Map.keys() |> Enum.sort() do
            [] -> "it takes no arguments"
            names -> "it takes only " <> Enum.join(names, ", ")
          end

        meant =
          case meant(field, Map.keys(properties)) do
            nil -> ""
            name -> ~s( Did you mean "#{name}"?)
          end

        {:error, "#{at}.#{field} is not an argument of this tool; #{takes}.#{meant}"}
    end
  end

  defp additional(_schema, _properties, _value, _at), do: :ok

  # Names agents reach for that are spelled nothing like the argument they mean.
  @meant %{
    "worktree" => ["workspace", "workspaceStrategy"],
    "prompt" => ["message", "task"],
    "model" => ["modelSelection", "target"]
  }

  # The argument of `names` that `field` was most likely meant to be, or nil.
  defp meant(field, names),
    do: Enum.find(Map.get(@meant, field, []), &(&1 in names)) || closest(field, names)

  defp closest(field, names) do
    plain = &(&1 |> String.downcase() |> String.replace(["_", "-"], ""))

    names
    |> Enum.map(&{String.jaro_distance(plain.(field), plain.(&1)), &1})
    |> Enum.filter(fn {score, _} -> score >= 0.8 end)
    |> Enum.max(fn -> {0, nil} end)
    |> elem(1)
  end

  defp items(%{"items" => schema}, value, at) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {item, index} ->
      case check(schema, item, "#{at}[#{index}]") do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp items(_schema, _value, _at), do: :ok
end

defmodule HalC2.ProviderSettingsPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.ProviderSettings`, the pure reader of a provider
  plugin's declared instance settings:

  - a config built from a declaration's own valid values validates, and
    adding keys the declaration does not know keeps it valid (settings from
    another plugin version must keep saving);
  - a declared key holding a value of a kind its field cannot take, or a
    choice that is not offered, is refused naming that key, however many
    other keys are fine;
  - `wire/1` keeps every declared key once, in `order` (undeclared orders
    last, in declaration order).
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Plugins.ProviderSettings

  @keys ~w(binaryPath apiKey mode count flag)

  defp field do
    let {key, kind, order} <-
          {elements(@keys), elements([:text, :secret, :boolean, :number, :choice]),
           oneof([nil, integer(0, 5)])} do
      base = %{key: key, label: key, order: order}

      case kind do
        :choice ->
          Map.merge(base, %{
            type: "choice",
            options: [
              %{"value" => "a", "label" => "A"},
              %{"value" => "b", "label" => "B"}
            ]
          })

        kind ->
          Map.put(base, :type, Atom.to_string(kind))
      end
    end
  end

  # One field per key, as a manifest would declare them.
  defp fields do
    let drawn <- resize(4, list(field())) do
      Enum.uniq_by(drawn, & &1.key)
    end
  end

  # A value every field of its type takes; the variety that matters here is
  # in the declarations, which the generator draws.
  defp valid_config(fields) do
    Map.new(fields, fn field ->
      value =
        case field.type do
          "boolean" -> true
          "number" -> 3
          "choice" -> "b"
          _ -> "some text"
        end

      {field.key, value}
    end)
  end

  property "a config of the declaration's own values validates, with unknown keys too" do
    forall {fields, extra} <- let(f <- fields(), do: {f, resize(3, list(utf8()))}) do
      config = valid_config(fields)

      with_extra =
        Enum.reduce(extra, config, fn key, acc ->
          Map.put_new(acc, "unknown-#{key}", %{"anything" => [1, true]})
        end)

      ProviderSettings.validate(fields, config) == :ok and
        ProviderSettings.validate(fields, with_extra) == :ok
    end
  end

  property "a value its field cannot take is refused naming that key" do
    forall fields <- fields() do
      config = valid_config(fields)

      case fields do
        [] ->
          ProviderSettings.validate(fields, config) == :ok

        [field | _] ->
          bad =
            case field.type do
              "boolean" -> "yes"
              "number" -> "many"
              "choice" -> "zzz"
              _ -> 42
            end

          match?(
            {:error, key, _message} when key == field.key,
            ProviderSettings.validate(fields, Map.put(config, field.key, bad))
          )
      end
    end
  end

  property "wire keeps every declared key once, ordered as declared" do
    forall fields <- fields() do
      wire = ProviderSettings.wire(fields)
      keys = Enum.map(wire, & &1["key"])
      orders = Enum.map(wire, & &1["order"])

      ordered = Enum.map(orders, &(&1 || 10_000))

      Enum.sort(keys) == Enum.sort(Enum.map(fields, & &1.key)) and
        keys == Enum.uniq(keys) and ordered == Enum.sort(ordered)
    end
  end
end

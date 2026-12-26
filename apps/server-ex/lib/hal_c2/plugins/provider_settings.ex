defmodule HalC2.Plugins.ProviderSettings do
  @moduledoc """
  The settings a provider plugin declares for its instances, in its manifest's
  `provider.instance_settings` (a bundled module's `manifest/0`) or its
  package's `plugin.json` (`provider.instanceSettings`).

  A field is a plugin setting field (`PluginSettingField` in
  `packages/contracts/src/plugin.ts`): `key`, `label` and a `type` (`text`,
  `longText`, `secret`, `boolean`, `number`, `choice`, `list`, `object`), with
  the form hints a Providers form needs — `placeholder`, `clearWhenEmpty`
  (`"omit"` or `"persist"`), `hidden`, `order` — and, for a text field, a
  `pattern` the value must match. A `secret` field renders as a password and a
  `choice` as a select; `secret: true` on any field means the same as the
  `secret` type, which is how the first manifests spelled it.

  This module is the one reader of that shape: `wire/1` is what clients are
  shown, and `validate/2` is what a saved instance `config` is checked
  against (`HalC2.Settings.validate/1`). A key the manifest does not declare
  is never a reason to refuse a save: settings written by a newer plugin
  version, or before a driver declared its fields at all, keep round-tripping.
  """

  alias HalC2.Plugins.Package

  @types ~w(text longText secret boolean number choice list object)

  @doc "The field types a manifest may declare."
  def types, do: @types

  @doc """
  Whether `field` (atom or string keys, as a manifest holds it) is a field
  HAL-C2 can show and check: a key, a known type, options for a choice, a
  default the type can take, and a pattern that compiles. A `list` or
  `object` field must be hidden: the Providers forms edit text, so they
  could show one but never save it; a hidden one is kept and checked all
  the same, and written through the settings API.
  """
  def valid?(field) when is_map(field) do
    field = normalize(field)

    is_binary(field.key) and field.type in @types and
      (field.options == nil or list_of_options?(field.options)) and
      (field.type != "choice" or options?(field.options)) and
      (field.default == nil or typed?(field, field.default)) and
      (field.pattern == nil or
         (is_binary(field.pattern) and match?({:ok, _}, Regex.compile(field.pattern)))) and
      field.clear_when_empty in [nil, "omit", "persist"] and
      (field.hidden == true or field.type not in ~w(list object))
  end

  def valid?(_field), do: false

  @doc """
  The fields as clients are shown them (`instanceSettings` on a plugin entry
  and on a provider entry): string keys, in form order, with the legacy
  `secret` flag beside the type so older clients keep masking secrets.
  """
  def wire(fields) when is_list(fields) do
    fields
    |> Enum.map(&normalize/1)
    |> Enum.with_index()
    |> Enum.sort_by(fn {field, index} -> {field.order || 10_000 + index, index} end)
    |> Enum.map(fn {field, _index} ->
      %{
        "key" => field.key,
        "label" => field.label || field.key,
        "type" => field.type,
        "secret" => secret?(field),
        "description" => field.description,
        "default" => field.default,
        "options" => field.options && Enum.map(field.options, &option/1),
        "placeholder" => field.placeholder,
        "clearWhenEmpty" => field.clear_when_empty,
        "hidden" => field.hidden,
        "order" => field.order,
        "pattern" => field.pattern,
        "exec" => field.exec
      }
      |> Map.reject(fn {_key, value} -> value == nil end)
    end)
  end

  def wire(_fields), do: []

  @doc """
  Whether the setting `key` holds a secret, going by `fields`, its provider's own
  description of its settings (`wire/1`). One the description leaves out, or a provider
  nobody describes, goes by its name, so a password is not kept in plain text because the
  plugin that knows it is not there.
  """
  def secret?(fields, key) do
    case Enum.find(fields, &(&1["key"] == key)) do
      nil -> HalC2.Redact.credential_name?(key)
      field -> field["secret"] == true
    end
  end

  @doc """
  What `config` (an instance's saved `config` map, string keys) gets wrong
  against `fields`, as `{:error, key, message}`, or `:ok`. Only declared keys
  that are present are checked; a field no client may edit is checked all the
  same, and a value of the wrong kind, a choice that is not offered, or text
  outside the field's pattern (other than the `""` an emptied `persist`
  field saves) is refused. A secret field also takes a secret reference
  (`HalC2.SecretProviders`), and its value is never part of the message.
  """
  def validate(fields, config) when is_list(fields) and is_map(config) do
    Enum.find_value(fields, :ok, fn raw ->
      field = normalize(raw)

      case Map.fetch(config, field.key) do
        :error ->
          nil

        {:ok, value} ->
          cond do
            # A secret field may name where a secret provider holds its value.
            secret?(field) and HalC2.SecretProviders.reference?(value) ->
              nil

            not typed?(field, value) ->
              cannot_take(field, value)

            true ->
              check_pattern(field, value)
          end
      end
    end)
  end

  def validate(_fields, _config), do: :ok

  # A `persist` field saves `""` when it is emptied, which its pattern need not take.
  defp check_pattern(%{clear_when_empty: "persist"}, ""), do: nil

  defp check_pattern(%{pattern: pattern} = field, value)
       when is_binary(pattern) and is_binary(value) do
    case Regex.compile(pattern) do
      {:ok, regex} ->
        if Regex.match?(regex, value),
          do: nil,
          else: cannot_take(field, value)

      {:error, _} ->
        nil
    end
  end

  defp check_pattern(_field, _value), do: nil

  # A secret's value is left out: the message is shown and logged.
  defp cannot_take(field, value) do
    shown = if secret?(field), do: "that value", else: inspect(value)
    {:error, field.key, "the setting #{inspect(field.label || field.key)} cannot take #{shown}"}
  end

  defp secret?(field), do: field.type == "secret" or field.secret == true

  # `Package.typed?/2` reads string-keyed fields; a `secret: true` flag makes
  # any field's value a string to check, as the secret type does.
  defp typed?(field, value) do
    string_field = %{
      "type" => if(field.secret == true, do: "secret", else: field.type),
      "options" => field.options && Enum.map(field.options, &option/1)
    }

    Package.typed?(string_field, value)
  end

  defp options?(options) when is_list(options) and options != [] do
    list_of_options?(options)
  end

  defp options?(_options), do: false

  # `options` is enumerated by `typed?/2` and `wire/1`, so wherever a
  # manifest sets it, it must be a list of options HAL-C2 can read —
  # on any field, not only a choice.
  defp list_of_options?(options) when is_list(options) do
    Enum.all?(options, fn option ->
      option = option(option)
      is_binary(option["value"]) and is_binary(option["label"])
    end)
  end

  defp list_of_options?(_options), do: false

  defp option(option) when is_map(option) do
    %{
      "value" => value(option[:value] || option["value"]),
      "label" => option[:label] || option["label"],
      "disabled" => option[:disabled] || option["disabled"]
    }
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  defp option(_option), do: %{}

  defp value(value) when is_atom(value) and not is_boolean(value) and value != nil,
    do: Atom.to_string(value)

  defp value(value), do: value

  # One spelling for a field however its manifest wrote it: a bundled module's
  # atom keys, a package's camelCase JSON, or the string keys `wire/1` made.
  defp normalize(field) when is_map(field) do
    %{
      key: field |> get(:key) |> value(),
      label: get(field, :label),
      type: field |> get(:type) |> value() |> Kernel.||("text"),
      secret: get(field, :secret),
      description: get(field, :description),
      default: get(field, :default),
      options: get(field, :options),
      placeholder: get(field, :placeholder),
      clear_when_empty: get(field, :clear_when_empty) || field["clearWhenEmpty"],
      hidden: get(field, :hidden),
      order: get(field, :order),
      pattern: get(field, :pattern),
      exec: get(field, :exec)
    }
  end

  defp normalize(_field), do: normalize(%{})

  # By presence, not truthiness: an atom-keyed `false` (a boolean field's
  # `default: false`, `hidden: false`) is a value, not an absent key.
  defp get(field, key) do
    case Map.fetch(field, key) do
      {:ok, value} -> value
      :error -> field[Atom.to_string(key)]
    end
  end
end

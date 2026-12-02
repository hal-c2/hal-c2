defmodule HalC2.Plugins.Migration do
  @moduledoc """
  Moving a core feature's settings into the plugin that took it over, as plain
  data: a package declares `"migrates": {"settingsKey", "fields"}` in its
  manifest, and on a scan that finds the package installed the host moves what
  an older core kept under that key of the settings document into the plugin's
  own settings, then drops the key (`HalC2.Plugins` saves the document this
  answers).

  Nobody loses a feature on upgrade, and nobody gains one they had off: the
  plugin is turned on, with exactly the permissions it asks for (the ones the
  core feature already exercised), only when one of the moved fields holds a
  value — when the user had used the core feature. A key whose fields are all
  empty is dropped with the plugin left as it was. A plugin that already has
  settings of its own is never overwritten, and then the old key stays too:
  what is under it is the user's to move. With the plugin absent nothing is
  dropped, so installing it later still migrates.
  """

  @doc """
  `settings` (the whole document) with plugin `id`'s legacy values moved, or
  `:noop` when there is nothing to move: no declaration, no legacy key, a legacy
  value that is not a map, or a plugin that already has settings. `granted` is
  the permission ids the plugin asks for, granted in full when it is turned on.
  Only the named `fields` move, only with scalar values kept as they are.
  """
  def move(settings, id, %{"settingsKey" => key, "fields" => fields}, granted)
      when is_map(settings) and is_binary(id) and is_binary(key) and is_list(fields) and
             is_list(granted) do
    legacy = settings[key]
    held = get_in(settings, ["plugins", id, "settings"])

    cond do
      not is_map(legacy) ->
        :noop

      is_map(held) and held != %{} ->
        :noop

      true ->
        moved =
          fields
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&{&1, legacy[&1]})
          |> Enum.filter(fn {_field, value} ->
            is_binary(value) or is_number(value) or is_boolean(value)
          end)
          |> Map.new()

        settings = Map.delete(settings, key)

        if Enum.any?(moved, fn {_field, value} -> used?(value) end) do
          plugins = settings["plugins"] || %{}
          config = plugins[id] || %{}

          config =
            Map.merge(config, %{
              "enabled" => true,
              "granted" => granted,
              "settings" => moved
            })

          Map.put(settings, "plugins", Map.put(plugins, id, config))
        else
          settings
        end
    end
  end

  def move(_settings, _id, _migrates, _granted), do: :noop

  # A value the user set: text that is not blank, or a number, or `true`.
  defp used?(value) when is_binary(value), do: String.trim(value) != ""
  defp used?(value) when is_number(value), do: true
  defp used?(value), do: value == true
end

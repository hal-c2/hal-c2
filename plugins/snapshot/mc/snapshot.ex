defmodule HalC2Plugins.SnapShot do
  @moduledoc """
  Snap Shot on this MC: the switch, shortcut and cues for capturing the
  window in front into a draft. Capture itself is the desktop app's, on the
  machine the user is sitting at; this part keeps the settings the app
  reads (published on the `config` topic, and the plugin entry's settings)
  and hears the plugin's global shortcut when a client without a native
  capture handler reports it (`plugins.call` method `shortcut`), passing it
  on to UI parts on the `shortcut` topic.

  Settings, as the manifest declares them: `enabled` (capture is on),
  `includeAccessibility`, `shortcut` (the object the settings page
  records: `both-shift-keys`, a `modifier-pair`, or a key chord with a
  modifier), `playSound`, `sound`, `flash` and `animations`. They were the
  core `snapShot*` client settings before Snap Shot became this plugin;
  the manifest's migration moves them here.
  """

  use GenServer
  @behaviour HalC2.Plugins.Extension

  alias HalC2.Plugins.Host

  @id "snapshot"
  @sounds ~w(soft-pop camera-shutter)
  @modifiers ~w(shift meta control alt)
  @booleans ~w(enabled includeAccessibility playSound flash animations)

  @settings Module.concat(__MODULE__, Settings)

  @impl HalC2.Plugins.Extension
  def start_link(settings) do
    Supervisor.start_link(
      [
        %{id: @settings, start: {Agent, :start_link, [fn -> settings end, [name: @settings]]}},
        %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, nil, [name: __MODULE__]]}}
      ],
      strategy: :rest_for_one
    )
  end

  # The host calls this from its own server: hand the settings over and return.
  @impl HalC2.Plugins.Extension
  def settings_changed(_pid, settings, _old) do
    Agent.update(@settings, fn _ -> settings end)
    GenServer.cast(__MODULE__, {:settings, settings})
  end

  @impl HalC2.Plugins.Extension
  def validate_settings(settings) do
    cond do
      bad = Enum.find(@booleans, &(settings[&1] not in [nil, true, false])) ->
        {:error, "#{bad} is on or off."}

      settings["sound"] not in [nil | @sounds] ->
        {:error, "Sound is Soft pop or Camera shutter."}

      not shortcut?(settings["shortcut"]) ->
        {:error, "Shortcut is both Shift keys, a modifier pair, or a key chord with a modifier."}

      true ->
        :ok
    end
  end

  @impl HalC2.Plugins.Extension
  def call("shortcut", %{"id" => id}, _context) when is_binary(id) do
    GenServer.cast(__MODULE__, {:shortcut, id})
    {:ok, %{"id" => id}}
  end

  def call("config", _input, _context), do: {:ok, config(Agent.get(@settings, & &1))}
  def call(method, _input, _context), do: {:error, "Snap Shot does not answer #{method}."}

  @impl GenServer
  def init(_arg) do
    settings = Agent.get(@settings, & &1)
    {:ok, publish(settings, nil)}
  end

  @impl GenServer
  def handle_cast({:settings, settings}, published) do
    {:noreply, publish(settings, published)}
  end

  def handle_cast({:shortcut, id}, published) do
    Host.publish(@id, "shortcut", %{"id" => id})
    {:noreply, published}
  end

  # What clients capture by: the saved settings with the manifest's defaults
  # filled in, so a client never has to know them.
  defp config(settings) do
    %{
      "enabled" => settings["enabled"] == true,
      "includeAccessibility" => settings["includeAccessibility"] != false,
      "shortcut" => settings["shortcut"] || %{"kind" => "both-shift-keys"},
      "playSound" => settings["playSound"] != false,
      "sound" => settings["sound"] || "soft-pop",
      "flash" => settings["flash"] != false,
      "animations" => settings["animations"] != false
    }
  end

  defp publish(settings, published) do
    value = config(settings)
    if value != published, do: Host.publish(@id, "config", value)
    value
  end

  defp shortcut?(nil), do: true
  defp shortcut?(%{"kind" => "both-shift-keys"}), do: true

  defp shortcut?(%{"kind" => "modifier-pair", "modifier" => modifier}),
    do: modifier in @modifiers

  defp shortcut?(%{"key" => key} = chord) when is_binary(key) and key != "" do
    Enum.any?(~w(metaKey ctrlKey shiftKey altKey modKey), &(chord[&1] == true))
  end

  defp shortcut?(_other), do: false
end

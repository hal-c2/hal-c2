defmodule HalC2.Claude.LiveSettings do
  @moduledoc """
  What a running Claude session can take without a new process.

  Claude Code merges the `apply_flag_settings` control request into the settings it
  was launched with, and takes the model (`model`), the effort (`effortLevel`), fast
  mode and ultracode from them at once. A change of only those keeps the process, and
  with it the background agents and commands it runs. Anything else in the launch
  (thinking, MCP servers, trust, launch arguments) is read at startup, and so is an
  effort dropped altogether, as for a model without one (Haiku 4.5): those need a new
  process. An unsure launch counts as running an effort, since the change it half
  took may have set one.

  Only what changed is sent, so a change of effort alone never sets the model again,
  which would override the model a custom `claude` binary chose (Upstream #22272).
  A launch marked `unsure` is one a change may have half reached: its next change
  sends the model, effort and toggles whole.
  """

  # The launch fields a running session takes, and the settings among them.
  @live [:model, :effort, :prompt_effort, :context_window, :unsure]
  @live_settings ["fastMode", "ultracode"]

  @typedoc "A Claude launch (`HalC2.Claude.Provider.launch/3` and what the runtime adds)."
  @type launch :: %{
          required(:model) => String.t() | nil,
          required(:effort) => String.t() | nil,
          required(:settings) => map,
          optional(atom) => term
        }

  @doc """
  How the session launched as `running` takes `wanted`: `{:live, flags}` with the
  flag settings to apply (none when only the prompt changes), or `:restart` when it
  needs a new process.
  """
  @spec change(launch, launch) :: {:live, map} | :restart
  def change(running, wanted) do
    if fixed(running) != fixed(wanted) or (wanted.effort == nil and effort?(running)),
      do: :restart,
      else: {:live, flags(running, wanted)}
  end

  @doc """
  The launch a session runs once it took `wanted`: `running` with `wanted`'s live
  fields, and no longer unsure.
  """
  @spec applied(launch, launch) :: launch
  def applied(running, wanted) do
    settings =
      Enum.reduce(@live_settings, running.settings, fn key, settings ->
        case Map.fetch(wanted.settings, key) do
          {:ok, value} -> Map.put(settings, key, value)
          :error -> Map.delete(settings, key)
        end
      end)

    running
    |> Map.merge(Map.take(wanted, @live -- [:unsure]))
    |> Map.delete(:unsure)
    |> Map.put(:settings, settings)
  end

  @doc """
  Whether `change/2` restarts the session for what the user picks (model, effort,
  options) or for a launch left unsure, rather than for the rest of the launch (MCP
  servers, trust, launch arguments), which needs a new process whatever is picked.
  A session running background work refuses these, since a new process ends it.
  """
  @spec picked_restart?(launch, launch) :: boolean
  def picked_restart?(running, wanted),
    do: change(running, wanted) == :restart and rest(running) == rest(wanted)

  @doc "`running`, marked as a launch a change may have half reached."
  @spec unsure(launch) :: launch
  def unsure(running), do: Map.put(running, :unsure, true)

  # Whether the session may run an effort: a half-reached change may have set one.
  defp effort?(running), do: running.effort != nil or Map.get(running, :unsure, false)

  defp fixed(launch) do
    launch
    |> Map.drop(@live)
    |> Map.update!(:settings, &Map.drop(&1, @live_settings))
  end

  # What the user does not pick: the launch without its live fields and settings,
  # and without the thinking summaries the runtime derives from the thinking setting.
  defp rest(launch), do: launch |> fixed() |> Map.drop([:settings, :thinking_summaries])

  defp flags(running, wanted) do
    unsure = Map.get(running, :unsure, false)

    model =
      if unsure or running.model != wanted.model, do: %{"model" => wanted.model || "default"}

    effort =
      if unsure or running.effort != wanted.effort, do: %{"effortLevel" => wanted.effort}

    toggles =
      for key <- @live_settings,
          value <- [Map.get(wanted.settings, key, false)],
          unsure or value != Map.get(running.settings, key, false),
          into: %{},
          do: {key, value}

    Enum.reduce([model || %{}, effort || %{}], toggles, &Map.merge/2)
  end
end

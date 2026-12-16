defmodule HalC2.ClaudeLiveSettingsPropTest do
  @moduledoc """
  The changes of model and options a running Claude session takes
  (`HalC2.Claude.LiveSettings`), driven the way `HalC2.Claude.ThreadRuntime` drives
  them against a session that merges every `apply_flag_settings` it is sent, and
  that may take only some of a change's flags before it fails.

  Whatever the order of changes and failures, once a change is taken whole, or the
  session restarted for it, the session runs exactly what the user picked. The model
  is only sent when it changed or an earlier change failed, so an effort or fast mode
  change never overrides a model the session chose itself (Upstream #22272).
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Claude.LiveSettings

  @models ["claude-opus-4-6[1m]", "claude-sonnet-5", "claude-haiku-4-5", nil]
  @efforts [nil, "low", "high", "xhigh"]
  @toggles [:absent, true, false]

  property "a session runs what the user picked once a change is taken" do
    forall steps <- list({launch(), outcome()}) do
      [{first, _} | _] = steps = [{launch_of("claude-opus-4-6[1m]", "high", %{}), :ok} | steps]

      Enum.reduce_while(steps, {first, runs(first)}, fn {wanted, outcome}, {running, session} ->
        case step(running, session, wanted, outcome) do
          {:ok, running, session} -> {:cont, {running, session}}
          {:violated, why} -> {:halt, {:violated, why}}
        end
      end)
      |> case do
        {:violated, why} -> when_fail(IO.puts(why), false)
        _ -> true
      end
    end
  end

  # One change: a restart runs `wanted` whole; a live change sends its flags, which the
  # session takes all of (`:ok`) or only the named ones before failing.
  defp step(running, session, wanted, outcome) do
    case LiveSettings.change(running, wanted) do
      :restart ->
        {:ok, wanted, runs(wanted)}

      {:live, flags} ->
        cond do
          Map.has_key?(flags, "model") and running.model == wanted.model and
              not Map.get(running, :unsure, false) ->
            {:violated, "the model was sent again: #{inspect({running, wanted, flags})}"}

          outcome == :ok ->
            session = take(session, flags)

            if session == runs(wanted),
              do: {:ok, LiveSettings.applied(running, wanted), session},
              else:
                {:violated,
                 "#{inspect(session)} after #{inspect(flags)}, not #{inspect(runs(wanted))}"}

          true ->
            {:fail, keys} = outcome
            {:ok, LiveSettings.unsure(running), take(session, Map.take(flags, keys))}
        end
    end
  end

  # What a session launched as `launch` runs.
  defp runs(launch) do
    %{
      model: launch.model,
      effort: launch.effort,
      fast: Map.get(launch.settings, "fastMode", false),
      ultracode: Map.get(launch.settings, "ultracode", false)
    }
  end

  # The session merging flag settings.
  defp take(session, flags) do
    Enum.reduce(flags, session, fn
      {"model", "default"}, session -> %{session | model: nil}
      {"model", model}, session -> %{session | model: model}
      {"effortLevel", effort}, session -> %{session | effort: effort}
      {"fastMode", value}, session -> %{session | fast: value}
      {"ultracode", value}, session -> %{session | ultracode: value}
    end)
  end

  defp launch do
    let {model, effort, fast, ultracode, thinking} <-
          {elements(@models), elements(@efforts), elements(@toggles), elements(@toggles),
           elements(@toggles)} do
      settings =
        [{"fastMode", fast}, {"ultracode", ultracode}, {"alwaysThinkingEnabled", thinking}]
        |> Enum.reject(fn {_, value} -> value == :absent end)
        |> Map.new()

      launch_of(model, effort, settings)
    end
  end

  defp launch_of(model, effort, settings),
    do: %{model: model, effort: effort, settings: settings, mcp: "hal-c2"}

  defp outcome do
    oneof([:ok, :ok, {:fail, sublist(~w(model effortLevel fastMode ultracode))}])
  end

  defp sublist(keys), do: let(picks <- vector(length(keys), boolean()), do: pick(keys, picks))

  defp pick(keys, picks), do: for({key, true} <- Enum.zip(keys, picks), do: key)
end

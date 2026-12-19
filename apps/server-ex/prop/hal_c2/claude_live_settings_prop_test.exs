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

  While background work runs, a restart for what the user picks is refused, as the
  runtime refuses it (`background_change/2`): sending again the selection the session
  last took never ends that work, even after a change it may have half taken; a change
  of the rest of the launch (MCP servers) still restarts.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Claude.LiveSettings

  @models ["claude-opus-4-6[1m]", "claude-sonnet-5", "claude-haiku-4-5", nil]
  @efforts [nil, "low", "high", "xhigh"]
  @toggles [:absent, true, false]

  property "a session runs what the user picked once a change is taken" do
    forall steps <- list({change(), outcome(), boolean()}) do
      first = launch_of("claude-opus-4-6[1m]", "high", %{})
      steps = [{:pick, first, :ok, false} | Enum.map(steps, &to_step/1)]

      Enum.reduce_while(steps, {first, runs(first), first}, fn
        {kind, wanted, outcome, background}, {running, session, taken} ->
          wanted = if kind == :again, do: taken, else: wanted

          case step(running, session, wanted, outcome, background) do
            {:ok, running, session, taken?} ->
              {:cont, {running, session, if(taken?, do: wanted, else: taken)}}

            {:violated, why} ->
              {:halt, {:violated, why}}
          end
      end)
      |> case do
        {:violated, why} -> when_fail(IO.puts(why), false)
        _ -> true
      end
    end
  end

  # One change: a restart runs `wanted` whole, unless background work runs and it is a
  # restart for what the user picks, which is refused; a live change sends its flags,
  # which the session takes all of (`:ok`) or only the named ones before failing. The
  # last element says whether the session took `wanted` whole.
  defp step(running, session, wanted, outcome, background) do
    case LiveSettings.change(running, wanted) do
      :restart when background ->
        rest? = running.mcp != wanted.mcp

        cond do
          LiveSettings.picked_restart?(running, wanted) == rest? ->
            {:violated, "restart misread with background work: #{inspect({running, wanted})}"}

          rest? ->
            {:ok, wanted, runs(wanted), true}

          true ->
            {:ok, running, session, false}
        end

      :restart ->
        {:ok, wanted, runs(wanted), true}

      {:live, flags} ->
        cond do
          Map.has_key?(flags, "model") and running.model == wanted.model and
              not Map.get(running, :unsure, false) ->
            {:violated, "the model was sent again: #{inspect({running, wanted, flags})}"}

          outcome == :ok ->
            session = take(session, flags)

            if session == runs(wanted),
              do: {:ok, LiveSettings.applied(running, wanted), session, true},
              else:
                {:violated,
                 "#{inspect(session)} after #{inspect(flags)}, not #{inspect(runs(wanted))}"}

          true ->
            {:fail, keys} = outcome
            {:ok, LiveSettings.unsure(running), take(session, Map.take(flags, keys)), false}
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

  # A pick of a new selection, or the one the session last took sent again (`:again`).
  defp change, do: frequency([{4, {:pick, launch()}}, {1, :again}])

  defp to_step({{:pick, wanted}, outcome, background}), do: {:pick, wanted, outcome, background}
  defp to_step({:again, outcome, background}), do: {:again, nil, outcome, background}

  defp launch do
    let {model, effort, fast, ultracode, thinking, mcp} <-
          {elements(@models), elements(@efforts), elements(@toggles), elements(@toggles),
           elements(@toggles), frequency([{5, "hal-c2"}, {1, "other"}])} do
      settings =
        [{"fastMode", fast}, {"ultracode", ultracode}, {"alwaysThinkingEnabled", thinking}]
        |> Enum.reject(fn {_, value} -> value == :absent end)
        |> Map.new()

      %{launch_of(model, effort, settings) | mcp: mcp}
    end
  end

  # The runtime shows thinking summaries unless thinking is off
  # (`HalC2.Claude.ThreadRuntime`), so they follow a pick as its settings do.
  defp launch_of(model, effort, settings) do
    %{
      model: model,
      effort: effort,
      settings: settings,
      mcp: "hal-c2",
      thinking_summaries: settings["alwaysThinkingEnabled"] != false
    }
  end

  defp outcome do
    oneof([:ok, :ok, {:fail, sublist(~w(model effortLevel fastMode ultracode))}])
  end

  defp sublist(keys), do: let(picks <- vector(length(keys), boolean()), do: pick(keys, picks))

  defp pick(keys, picks), do: for({key, true} <- Enum.zip(keys, picks), do: key)
end

defmodule HalC2.ClaudeCompactWindowPropTest do
  @moduledoc """
  The window after which Claude compacts the conversation by itself, as a launch
  carries it (`HalC2.Claude.Provider.auto_compact/3`) and the context meter reads it
  (`HalC2.Claude.Provider.compacts_at/3`), for any Auto-compact after setting, any
  `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in Claude's environment, valid or not, and whatever
  Claude's own settings files say (`HalC2.Claude.Provider.own_compaction/3`).

  Claude ranks the variable in its settings' `env` above the one in its environment,
  and that above its `autoCompactWindow` setting; a window outside 100,000 to
  1,000,000 tokens is none. The promise: the meter marks 33,000 tokens before the
  window Claude uses, when that is smaller than the model's; a valid setting is the
  window Claude uses whatever its environment says (Upstream #35737), and without one
  the environment's is (Upstream #33806), and then the settings files' (Upstream
  #29220); with compaction turned off there the meter marks nothing (Upstream #36417);
  the rest of the launch's settings stay.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Claude.Provider

  @var "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

  property "the meter marks where Claude compacts, the setting over the environment",
    numtests: HalC2.Prop.numtests(300) do
    forall {setting, env, base, max, own} <- {window(), window(), base(), max(), own()} do
      launch = Provider.auto_compact(base, setting, env)
      used = claude_window(launch, env)
      window = used || own

      marked =
        if own != :off and is_integer(window) and is_integer(max) and window < max,
          do: window - 33_000

      Provider.compacts_at(launch, max, own) == marked and
        used == (valid(setting) || valid(env)) and
        Map.drop(launch.settings, ["autoCompactWindow", "env"]) ==
          Map.drop(base.settings, ["autoCompactWindow", "env"]) and
        Map.delete(launch.settings["env"] || %{}, @var) ==
          Map.delete(base.settings["env"] || %{}, @var)
    end
  end

  # The window Claude launched as `launch`, in an environment setting the variable to
  # `env`, compacts after.
  defp claude_window(launch, env) do
    valid((launch.settings["env"] || %{})[@var]) || valid(env) ||
      launch.settings["autoCompactWindow"]
  end

  defp valid(window) when is_binary(window) do
    case Integer.parse(String.trim(window)) do
      {tokens, ""} when tokens in 100_000..1_000_000 -> tokens
      _ -> nil
    end
  end

  defp valid(_window), do: nil

  # A window as a setting or variable holds it: unset, blank, not a number, or a
  # number of tokens around the range Claude takes, padded or not.
  defp window do
    oneof([
      nil,
      "",
      "soon",
      let(tokens <- integer(50_000, 1_100_000), do: Integer.to_string(tokens)),
      let(tokens <- integer(100_000, 1_000_000), do: " #{tokens} ")
    ])
  end

  # A launch before its window: other settings and variables of its own.
  defp base do
    let {fast, env} <- {boolean(), oneof([nil, %{}, %{"OTHER" => "1"}])} do
      settings = if fast, do: %{"fastMode" => true}, else: %{}
      settings = if env, do: Map.put(settings, "env", env), else: settings
      %{model: "claude-opus-5-5", effort: nil, settings: settings}
    end
  end

  defp max, do: oneof([nil, 200_000, 1_000_000])

  # What Claude's settings files say: nothing, a window, or never to compact.
  defp own, do: oneof([nil, :off, integer(100_000, 1_000_000)])
end

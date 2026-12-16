defmodule HalC2.Claude.LiveSettingsTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.LiveSettings

  defp launch(model, effort, settings \\ %{}),
    do: %{model: model, effort: effort, settings: settings, mcp: "hal-c2"}

  test "a change of effort alone does not send the model" do
    running = launch("claude-opus-4-6[1m]", "high")
    wanted = launch("claude-opus-4-6[1m]", "max", %{"fastMode" => true})

    assert LiveSettings.change(running, wanted) ==
             {:live, %{"effortLevel" => "max", "fastMode" => true}}

    assert LiveSettings.change(LiveSettings.applied(running, wanted), wanted) == {:live, %{}}
  end

  test "thinking, other launch fields and a dropped effort need a new session" do
    running = launch("claude-haiku-4-5", nil, %{"alwaysThinkingEnabled" => true})
    assert LiveSettings.change(running, launch("claude-haiku-4-5", nil)) == :restart
    assert LiveSettings.change(launch("claude-opus-4-6[1m]", "high"), running) == :restart

    assert LiveSettings.change(launch("x", "high"), %{launch("x", "high") | mcp: "other"}) ==
             :restart
  end

  # Found by prop/hal_c2/claude_live_settings_prop_test.exs: a change that failed after
  # Claude took its ultracode left ultracode on, and the next change never turned it off.
  test "after a failed change the next one sends the model, effort and toggles whole" do
    running = launch("claude-opus-4-8", "high") |> LiveSettings.unsure()

    assert LiveSettings.change(running, launch("claude-opus-4-8", "high")) ==
             {:live,
              %{
                "model" => "claude-opus-4-8",
                "effortLevel" => "high",
                "fastMode" => false,
                "ultracode" => false
              }}

    assert LiveSettings.change(running, launch("claude-haiku-4-5", nil)) == :restart
  end
end

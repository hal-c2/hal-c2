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

  # Review of hal-c2/hal-c2#2895: a failed change on a session without an effort left it
  # unsure, and sending the same selection again restarted it, ending its background
  # work. That restart is the user's to allow; one for the rest of the launch is not.
  test "a restart for a pick or an unsure launch is told from one for the rest" do
    running = launch("claude-haiku-4-5", nil)
    unsure = LiveSettings.unsure(running)

    assert LiveSettings.change(unsure, running) == :restart
    assert LiveSettings.picked_restart?(unsure, running)
    assert LiveSettings.picked_restart?(running, launch("claude-haiku-4-5", nil, %{"x" => 1}))
    refute LiveSettings.picked_restart?(running, running)
    refute LiveSettings.picked_restart?(unsure, %{running | mcp: "other"})

    # The runtime shows thinking summaries only while thinking is on.
    thinking = Map.put(running, :thinking_summaries, true)

    off =
      %{thinking | settings: %{"alwaysThinkingEnabled" => false}, thinking_summaries: false}

    assert LiveSettings.picked_restart?(thinking, off)
  end
end

defmodule HalC2.LiveSessionTest do
  # Which changes end the process Claude runs (`HalC2.Orchestration.LiveSession`).
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.LiveSession

  @effort %{"id" => "effort", "value" => "high"}

  # "claude-nova-1" is in no manifest: it takes the effort it is given, or none.
  defp launched(change \\ %{}) do
    picks = Map.merge(%{cwd: "/work", mode: "full-access", options: []}, change)

    LiveSession.launched(picks.cwd, picks.mode, %{
      "instanceId" => "any",
      "model" => "claude-nova-1",
      "options" => picks.options
    })
  end

  defp restarts?(instance, change),
    do: LiveSession.restarts?(instance, launched(), launched(change))

  test "nothing ends a process that keeps what it runs with" do
    for instance <- ~w(codex claudeAgent opencode cursor pi muse),
        do: refute(restarts?(instance, %{}), instance)
  end

  test "a session that never recorded what it runs with is not said to end" do
    refute LiveSession.restarts?("claudeAgent", nil, launched())
  end

  test "a thread without an access mode runs with full access" do
    assert launched(%{mode: nil}) == launched(%{mode: "full-access"})
  end

  test "another folder ends Claude's process, and it takes another access mode live" do
    assert restarts?("claudeAgent", %{cwd: "/other"})
    refute restarts?("claudeAgent", %{mode: "approval-required"})
  end

  # Codex takes both with the turn. The others load the conversation in a new process,
  # which is no reason to refuse the change.
  test "no change is held against another provider" do
    for instance <- ~w(codex opencode cursor grok muse pi),
        change <- [%{cwd: "/other"}, %{mode: "approval-required"}],
        do: refute(restarts?(instance, change), instance)
  end

  test "Claude takes a new effort live, and only a new process drops one" do
    effortful = launched(%{options: [@effort]})
    refute LiveSession.restarts?("claudeAgent", launched(), effortful)
    assert LiveSession.restarts?("claudeAgent", effortful, launched())
    refute LiveSession.restarts?("codex", effortful, launched())
  end
end

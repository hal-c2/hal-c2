defmodule HalC2.Orchestration.SelectionChangeTest do
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.SelectionChange

  @efforts [
    %{"id" => "low", "label" => "Low"},
    %{"id" => "medium", "label" => "Medium"},
    %{"id" => "high", "label" => "High", "isDefault" => true}
  ]

  @providers [
    %{"instanceId" => "codex", "models" => nil},
    %{
      "instanceId" => "claudeAgent",
      "models" =>
        for {slug, name, aliases} <- [
              {"opus", "Opus 5.5", ["claude-opus-5-5"]},
              {"sonnet", "Sonnet 5.5", []}
            ] do
          %{
            "slug" => slug,
            "name" => name,
            "aliases" => aliases,
            "capabilities" => %{
              "optionDescriptors" => [
                %{"id" => "fastMode", "type" => "boolean"},
                %{"id" => "effort", "options" => @efforts}
              ]
            }
          }
        end ++ [%{"slug" => "haiku", "name" => "Haiku 5.5"}]
    }
  ]

  describe "mark/3" do
    test "names the model, the effort, or both, whichever changed" do
      assert mark(on("opus", "high"), on("sonnet", "high")) == "Opus 5.5 → Sonnet 5.5"
      assert mark(on("opus", "high"), on("opus", "low")) == "High → Low"

      assert mark(on("opus", "high"), on("sonnet", "medium")) ==
               "Opus 5.5 High → Sonnet 5.5 Medium"
    end

    test "is nothing when only the way of saying it changed" do
      assert mark(on("opus", "high"), on("opus")) == nil
      assert mark(on("opus", "high"), on("claude-opus-5-5", "high")) == nil
    end

    test "reads an effort left to the model as its default" do
      assert mark(on("opus"), on("opus", "low")) == "High → Low"
      assert mark(on("opus"), on("sonnet")) == "Opus 5.5 → Sonnet 5.5"
    end

    test "leaves out an effort a model does not have" do
      assert mark(on("opus", "low"), on("haiku")) == "Opus 5.5 Low → Haiku 5.5"
    end

    # An old thread's model its provider no longer lists, or a provider that is not loaded.
    test "falls back to the names the selection has" do
      assert mark(on("claude-old", "xhigh"), on("opus", "low")) ==
               "claude-old Xhigh → Opus 5.5 Low"

      codex = &%{"instanceId" => "codex", "model" => "gpt-5.5", "options" => &1}
      effort = [%{"id" => "reasoningEffort", "value" => "low"}]
      assert mark(codex.([]), codex.(effort)) == "Default → Low"
      assert mark(codex.(nil), codex.(effort)) == "Default → Low"
    end
  end

  # Nothing here differs from what it is compared with, so no provider is read.
  describe "since/2 marks nothing" do
    test "on a thread's first message, or from one no provider began" do
      assert SelectionChange.since([], on("opus")) == nil

      assert SelectionChange.since([run(1, on("sonnet"), %{"startedAt" => nil})], on("opus")) ==
               nil

      assert SelectionChange.since([run(1, on("sonnet"), "rolled_back")], on("opus")) == nil
    end

    test "for the same model and effort as the last started message" do
      runs = [run(2, on("opus", "low")), run(1, on("sonnet", "high"))]
      assert SelectionChange.since(runs, on("opus", "low")) == nil
      rolled_back = run(3, on("sonnet", "high"), "rolled_back")
      assert SelectionChange.since([rolled_back | runs], on("opus", "low")) == nil
    end

    test "for what a steer moved the last message's run to" do
      steered = run(1, on("opus", "high"), %{"steeredSelection" => on("opus", "low")})
      assert SelectionChange.since([steered], on("opus", "low")) == nil
      assert SelectionChange.ran_on(steered) == on("opus", "low")
      assert SelectionChange.ran_on(run(1, on("opus", "high"))) == on("opus", "high")
    end

    # The conversation is handed over, which has a mark of its own.
    test "for another provider's" do
      codex = %{"instanceId" => "codex", "model" => "gpt-5.5"}
      assert SelectionChange.since([run(1, on("opus"))], codex) == nil
    end

    test "for runs of an older MC that kept no selection" do
      assert SelectionChange.since([run(1, nil)], on("opus")) == nil
      assert SelectionChange.since([run(1, on("opus"))], nil) == nil
    end
  end

  defp mark(was, now), do: SelectionChange.mark(was, now, @providers)

  defp on(model, effort \\ nil) do
    options = if effort, do: [%{"id" => "effort", "value" => effort}], else: []
    %{"instanceId" => "claudeAgent", "model" => model, "options" => options}
  end

  defp run(n, selection, fields \\ %{})
  defp run(n, selection, "" <> status), do: run(n, selection, %{"status" => status})

  defp run(n, selection, fields) do
    run = %{"ordinal" => n, "status" => "completed", "startedAt" => "2026-01-01T00:00:00.000Z"}
    run |> Map.put("modelSelection", selection) |> Map.merge(fields)
  end
end

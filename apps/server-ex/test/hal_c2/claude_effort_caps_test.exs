defmodule HalC2.ClaudeEffortCapsTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.EffortCaps

  @labels %{
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra High",
    "max" => "Max",
    "ultracode" => "Ultracode"
  }

  defp model(slug, levels, extra \\ %{}) do
    Map.merge(
      %{
        "slug" => slug,
        "capabilities" => %{
          "optionDescriptors" => [
            %{
              "id" => "effort",
              "options" => for(l <- levels, do: %{"id" => l, "label" => @labels[l]})
            },
            %{"id" => "thinking", "type" => "boolean"}
          ]
        }
      },
      extra
    )
  end

  defp labels(models, layers) do
    for %{"capabilities" => %{"optionDescriptors" => [%{"options" => options} | _]}} <-
          EffortCaps.mark(models, layers),
        do: Enum.map(options, & &1["label"])
  end

  defp one(levels, layers, extra \\ %{}),
    do: hd(labels([model("claude-opus-5-5", levels, extra)], layers))

  test "what is above the cap says what it runs at" do
    assert one(~w(high xhigh max), [%{"maxEffortLevel" => "xhigh"}]) ==
             ["High", "Extra High", "Max (capped to Extra High)"]

    # The highest level the model has under the cap is what Claude Code runs.
    assert one(~w(low high max), [%{"maxEffortLevel" => "xhigh"}]) ==
             ["Low", "High", "Max (capped to High)"]
  end

  test "no cap, max, and one Claude Code does not know mark nothing" do
    for layer <- [%{}, %{"maxEffortLevel" => "max"}, %{"maxEffortLevel" => "huge"}] do
      assert one(~w(high max), [layer]) == ["High", "Max"]
    end

    # Nor does a cap below everything the model offers.
    assert one(~w(high max), [%{"maxEffortLevel" => "low"}]) == ["High", "Max"]
  end

  test "the lowest of the layers holds, and a model's own stands in for its layer's" do
    layers = [%{"maxEffortLevel" => "high"}, %{"maxEffortLevel" => "xhigh"}]
    assert one(~w(high xhigh), layers) == ["High", "Extra High (capped to High)"]

    own = %{
      "maxEffortLevel" => "high",
      "modelSettings" => %{"Opus[1m]" => %{"maxEffortLevel" => "max"}}
    }

    opus = %{"aliases" => ["opus"]}
    assert one(~w(high max), [own], opus) == ["High", "Max"]
    assert one(~w(high max), [own], %{"aliases" => ["other"]}) == ["High", "Max (capped to High)"]
  end

  test "a dated or hosted id names the longest model id it holds" do
    models = [model("claude-opus-5", ~w(high max)), model("claude-opus-5-5", ~w(high max))]

    key = "us.anthropic.claude-opus-5-5-20260101-v1:0"
    layer = %{"modelSettings" => %{key => %{"maxEffortLevel" => "high"}}}
    assert labels(models, [layer]) == [["High", "Max"], ["High", "Max (capped to High)"]]
  end

  test "a level run as another is capped by that one, and a custom model is left alone" do
    ultracode = %{"adapter" => %{"effortMap" => %{"ultracode" => "xhigh"}}}
    levels = ~w(high xhigh ultracode)
    assert List.last(one(levels, [%{"maxEffortLevel" => "xhigh"}], ultracode)) == "Ultracode"

    assert List.last(one(levels, [%{"maxEffortLevel" => "high"}], ultracode)) ==
             "Ultracode (capped to High)"

    assert one(~w(high max), [%{"maxEffortLevel" => "high"}], %{"isCustom" => true}) ==
             ["High", "Max"]
  end

  test "settings of another shape are not a cap" do
    for settings <- ["x", %{"opus" => 5}, %{"opus" => %{}}, nil] do
      assert one(~w(high max), [%{"modelSettings" => settings}]) == ["High", "Max"]
    end
  end
end

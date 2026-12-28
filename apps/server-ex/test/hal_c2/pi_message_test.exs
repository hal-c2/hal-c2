defmodule HalC2.PiMessageTest do
  use ExUnit.Case, async: true

  @history "<conversation_history>\nUser: please $review it\n\nAssistant: done\n</conversation_history>"

  test "without history the user's skills lead, as Pi expands them" do
    assert HalC2.Pi.message("please $review this", nil, ["review"]) == "/skill:review please this"
  end

  # #1342: read in the whole text, the history's `$review` ran again and the history
  # lost its lines.
  test "history goes whole ahead of words that name no skill" do
    assert HalC2.Pi.message(@history <> "\n\nWhere were we?", @history, ["review"]) ==
             @history <> "\n\nWhere were we?"
  end

  test "a skill the user names leads, with the history as its words ahead of theirs" do
    assert HalC2.Pi.message(@history <> "\n\nnow $deploy it", @history, ["deploy", "review"]) ==
             "/skill:deploy " <> @history <> "\n\nnow it"

    assert HalC2.Pi.message(@history <> "\n\n/skill:deploy", @history, []) ==
             "/skill:deploy " <> @history
  end

  # A plugin's context goes ahead of a handed-over turn as its history does
  # (`HalC2.Orchestration.RunShape.apply/2`), so the history's skill stays unrun and
  # the user's still leads.
  test "a plugin's context ahead of the history is read as part of it" do
    turn =
      HalC2.Orchestration.Handoff.ahead(
        %{text: @history <> "\n\nnow $deploy it", history: @history},
        "Keep answers short."
      )

    assert HalC2.Pi.message(turn.text, turn.history, ["deploy", "review"]) ==
             "/skill:deploy Keep answers short.\n\n" <> @history <> "\n\nnow it"
  end

  # The runtime looks skills and commands up from these words only, so a `$` in the
  # history never waits on Pi's command list.
  test "the user's words are the text without the history ahead of them" do
    assert HalC2.Pi.said(@history <> "\n\nWhere were we?", @history) == "Where were we?"
    assert HalC2.Pi.said("please $review this", nil) == "please $review this"
  end

  # A provider's id can hold a slash (upstream's "anthropic/claude"), as a model's can.
  test "a model's slug names the provider and id Pi lists it under" do
    lists = fn models -> fn -> {:ok, %{"models" => models}} end end
    model = &%{"provider" => &1, "id" => &2}
    unasked = fn -> flunk("Pi was asked for its models") end

    assert HalC2.Pi.model_ref("openai/gpt", unasked) == {"openai", "gpt"}

    slug = "open/router/some/model"
    listed = lists.([model.("open", "other"), model.("open/router", "some/model")])
    assert HalC2.Pi.model_ref(slug, listed) == {"open/router", "some/model"}

    # Not listed, or Pi cannot say: the provider is what precedes the first slash.
    first = {"open", "router/some/model"}
    assert HalC2.Pi.model_ref(slug, lists.([])) == first
    assert HalC2.Pi.model_ref(slug, fn -> {:error, :closed} end) == first

    for none <- ["default", "", "/model", "provider/"],
        do: assert(HalC2.Pi.model_ref(none, unasked) == nil)
  end
end

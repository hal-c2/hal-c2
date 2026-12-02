defmodule HalC2.Steps.Space.SearchAndLinks do
  @moduledoc """
  Steps for `features/space/search-and-links.feature`, exercising `space.search`,
  `space.page.links`, and `space.links.dead` over the MC WebSocket RPC surface.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Space, StreamState, Streams}
  alias HalC2.Test.Mc.World

  step "the page {string} has a subpage link to {string}", %{args: [parent, target]} = context do
    {reply, context} =
      World.call(context, "space.block.insert", %{
        "spaceId" => context.space,
        "pageId" => page_id!(context, parent),
        "kind" => "subpage_link",
        "linkedPageId" => page_id!(context, target)
      })

    assert {:ok, _} = reply
    context
  end

  step "the user searches the Space for {string}", %{args: [query]} = context do
    {reply, context} =
      World.call(context, "space.search", %{
        "spaceId" => context.space,
        "query" => query
      })

    assert {:ok, %{"results" => results}} = reply
    Map.put(context, :space_search_results, results)
  end

  step "the search results are {string}", %{args: [expected]} = context do
    titles = Enum.map_join(context.space_search_results, ", ", & &1["title"])
    assert titles == expected
    context
  end

  step "the search results are empty", context do
    assert context.space_search_results == []
    context
  end

  step "the search result for {string} matched in {string}",
       %{args: [title, location]} = context do
    hit = Enum.find(context.space_search_results, &(&1["title"] == title))
    assert hit != nil, "expected search hit for #{inspect(title)}"
    assert hit["matchedIn"] == location
    context
  end

  step "the user inspects links on {string}", %{args: [title]} = context do
    id = page_id!(context, title)

    {reply, context} =
      World.call(context, "space.page.links", %{
        "spaceId" => context.space,
        "pageId" => id
      })

    assert {:ok, links} = reply
    Map.put(context, :space_page_links, links)
  end

  step "{string} has backlinks from {string}", %{args: [_title, expected]} = context do
    actual = Enum.map_join(context.space_page_links["backlinks"], ", ", & &1["sourceTitle"])
    assert actual == expected
    context
  end

  step "{string} has no backlinks", %{args: [_title]} = context do
    assert context.space_page_links["backlinks"] == []
    context
  end

  step "{string} has outgoing links to {string}", %{args: [_title, expected]} = context do
    actual = Enum.map_join(context.space_page_links["outgoing"], ", ", & &1["targetTitle"])
    assert actual == expected
    context
  end

  step "the user checks dead links in the Space", context do
    {reply, context} =
      World.call(context, "space.links.dead", %{"spaceId" => context.space})

    assert {:ok, %{"deadLinks" => dead}} = reply
    Map.put(context, :space_dead_links, dead)
  end

  step "the dead links include {string} with reason {string}", %{args: [raw, reason]} = context do
    assert Enum.any?(context.space_dead_links, &(&1["raw"] == raw and &1["reason"] == reason)),
           "expected dead link #{inspect(raw)} (#{reason}) in #{inspect(context.space_dead_links)}"

    context
  end

  step "the dead links do not include {string}", %{args: [raw]} = context do
    refute Enum.any?(context.space_dead_links, &(&1["raw"] == raw))
    context
  end

  step "there are no dead links in the Space", context do
    assert context.space_dead_links == []
    context
  end

  defp page_id!(context, title) do
    state = Streams.state(Space.stream_id(context.space))
    page = Enum.find(StreamState.all(state, "page"), &(&1["title"] == title))
    assert page != nil, "no page named #{inspect(title)}"
    page["id"]
  end
end

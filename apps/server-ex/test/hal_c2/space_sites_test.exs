defmodule HalC2.SpaceSitesTest do
  use ExUnit.Case, async: true

  alias HalC2.{Patch, StreamState}
  alias HalC2.Space.Sites

  @reached %{"address" => "http://mc.test:1", "localOnly" => false}

  defp state_with(entities) do
    Enum.reduce(entities, %StreamState{}, fn {kind, id, entity}, state ->
      StreamState.apply_event(state, %{
        seq: state.seq + 1,
        kind: kind,
        entity: id,
        patch: Patch.diff(nil, entity)
      })
    end)
  end

  @page %{"id" => "p", "spaceId" => "s", "title" => "Roadmap", "trashedAt" => nil}

  # Found by the Space property: the empty patch crashed the Space's stream.
  test "publishing again with nothing changed writes nothing and keeps the date" do
    state = state_with([{"page", "p", @page}])
    at = "2026-11-01T00:00:00.000Z"
    later = "2026-11-02T00:00:00.000Z"

    page = {:page, "p"}
    {:ok, taken} = Sites.take(state, page)
    {[{"site", token, patch}], {:ok, site}} = Sites.publish(state, page, @reached, taken, at: at)
    state = StreamState.apply_event(state, %{seq: 2, kind: "site", entity: token, patch: patch})

    assert {[], {:ok, ^site}} = Sites.publish(state, page, @reached, taken, at: at)
    assert {[], {:ok, ^site}} = Sites.publish(state, page, @reached, taken, at: later)

    # Moving the link is a change.
    moved = %{@reached | "address" => "http://other.test:1"}

    assert {[{"site", ^token, _}], {:ok, %{"publishedAt" => ^later}}} =
             Sites.publish(state, page, moved, taken, at: later, move: true)
  end

  test "a footnote shows its label, and each collapsed section is closed once" do
    blocks = [
      %{"kind" => "details_end", "text" => ""},
      %{"kind" => "footnote", "label" => "1", "text" => "A <note>"},
      %{"kind" => "details", "text" => "Logs"},
      %{"kind" => "paragraph", "text" => "Inside"}
    ]

    site = %{
      "snapshot" => %{"title" => "Roadmap", "blocks" => blocks},
      "publishedAt" => "2026-11-01T00:00:00.000Z"
    }

    main = site |> Sites.html() |> IO.iodata_to_binary()
    [_, main] = String.split(main, "</h1>")

    assert main =~
             "<p><sup>1</sup> A &lt;note&gt;</p><details><summary>Logs</summary><p>Inside</p></details></main>"
  end

  test "a deck fills the window slide by slide, stepping by links and no script" do
    slides = [
      %{"title" => "One <b>", "body" => "Why\nnow"},
      %{"title" => "", "body" => ""},
      %{"title" => "Three", "body" => ""}
    ]

    site = %{
      "snapshot" => %{"title" => "Pitch", "slides" => slides},
      "publishedAt" => "2026-11-01T00:00:00.000Z"
    }

    html = site |> Sites.html() |> IO.iodata_to_binary()
    assert [_, one, two, three] = String.split(html, "<section id=")
    assert one =~ ~s("s1"><h1>One &lt;b&gt;</h1><p>Why\nnow</p>)
    assert one =~ "<span>1 / 3</span>"
    assert Regex.scan(~r/href="([^"]*)"/, one, capture: :all_but_first) == [["#s2"]]
    assert Regex.scan(~r/href="([^"]*)"/, two, capture: :all_but_first) == [["#s1"], ["#s3"]]
    assert Regex.scan(~r/href="([^"]*)"/, three, capture: :all_but_first) == [["#s2"]]
    refute html =~ "<script"

    blank = put_in(site, ["snapshot", "slides"], [])

    assert blank |> Sites.html() |> IO.iodata_to_binary() =~
             "<main><section><h1>Pitch</h1></section></main>"
  end

  test "only a site with pictures may load any, and only from the MC" do
    refute Sites.policy(%{}) =~ "img-src"
    assert Sites.policy(%{"pictures" => [%{"id" => "x"}]}) =~ ~r/; img-src 'self'$/
  end
end

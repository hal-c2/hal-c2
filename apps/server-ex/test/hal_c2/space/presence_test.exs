defmodule HalC2.Space.PresenceTest do
  @moduledoc """
  Where the clients on a page are on it, and whether they type there. The model of who is
  on a page at all is `prop/hal_c2/space_presence_prop_test.exs`.
  """
  use ExUnit.Case, async: false

  alias HalC2.Space
  alias HalC2.Space.Presence

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    start_supervised!({HalC2.Store, path: Path.join(tmp, "db.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(Presence)
    {:ok, %{"id" => space}} = Space.create("Research")
    {:ok, %{"id" => page}} = Space.create_page(space, "Roadmap", nil)
    {:ok, %{"id" => other}} = Space.create_page(space, "Notes", nil)
    %{space: space, page: page, other: other, block: block(space, page)}
  end

  test "a client that says again what is known tells nobody", at do
    phone = client(at, "phone")
    watch(at)

    place(at, phone, at.block, true)
    assert_receive {:hal_c2_space_presence, _, _, %{places: [place]}}
    assert place == %{key: "phone", label: "phone", block: at.block, typing: true}

    place(at, phone, at.block, true)
    place(at, phone, at.block, true)
    assert places(at) == [place]
    refute_received {:hal_c2_space_presence, _, _, _}
  end

  test "typing lapses once the client stops saying it, and the client stays at the block", at do
    Application.put_env(:hal_c2, :presence_typing_idle, 20)
    on_exit(fn -> Application.delete_env(:hal_c2, :presence_typing_idle) end)
    phone = client(at, "phone")
    watch(at)

    place(at, phone, at.block, true)
    assert_receive {:hal_c2_space_presence, _, _, %{places: [%{typing: true}]}}
    assert_receive {:hal_c2_space_presence, _, _, %{places: [%{typing: false}]}}
  end

  test "a deleted block takes its mark along, and so does its page's deletion", at do
    phone = client(at, "phone")
    tablet = client(at, "tablet")
    second = block(at.space, at.page)
    place(at, phone, at.block, false)
    place(at, tablet, second, true)
    assert [%{key: "phone"}, %{key: "tablet"}] = places(at)

    {:ok, _} = Space.delete_block(at.space, at.block)
    assert [%{key: "tablet"}] = places(at)

    {:ok, _} = Space.trash_page(at.space, at.page)
    {:ok, _} = Space.delete_page(at.space, at.page)
    assert places(at) == []
  end

  test "nobody is at a block of another page, at one that is gone, or on a page not open", at do
    phone = client(at, "phone")
    elsewhere = block(at.space, at.other)
    place(at, phone, elsewhere, true)
    assert places(at) == []

    {:ok, _} = Space.delete_block(at.space, at.block)
    place(at, phone, at.block, true)
    assert places(at) == []

    Presence.place(node(), phone, at.space, at.other, elsewhere, true)
    assert %{devices: [], places: []} = Presence.view(at.space, at.other)
  end

  # What a release from before places leaves in the running service.
  test "a client from before places is on the page, at no block", at do
    phone = client(at, "phone")
    [{^phone, device}] = Map.to_list(:sys.get_state(Presence).pages[{at.space, at.page}].devices)
    assert device == %{key: "phone", label: "phone"}
    assert %{devices: [^device], places: []} = Presence.view(at.space, at.page)
  end

  defp block(space, page) do
    {:ok, %{"id" => id}} =
      Space.insert_block(space, page, %{"kind" => "paragraph", "text" => "x"})

    id
  end

  # A process with the page open on `device`.
  defp client(at, device) do
    pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end}, id: device)
    Presence.subscribe(pid, at.space, at.page, %{key: device, label: device})
    pid
  end

  defp watch(at),
    do: Presence.subscribe(self(), at.space, at.page, %{key: "desk", label: "desk"})

  defp place(at, pid, block, typing),
    do: Presence.place(node(), pid, at.space, at.page, block, typing)

  defp places(at), do: Presence.view(at.space, at.page).places
end

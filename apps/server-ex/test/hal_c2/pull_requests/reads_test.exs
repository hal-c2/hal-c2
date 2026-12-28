defmodule HalC2.PullRequests.ReadsTest do
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Reads

  @now 1_000_000_000

  setup do
    HalC2.Test.Mc.ensure(Reads)
    Reads.forget_all()
    on_exit(fn -> if GenServer.whereis(Reads), do: Reads.forget_all() end)
  end

  defp key(what, opts \\ []) do
    {opts[:account] || "octo", "github.com", opts[:repository] || "acme/shop",
     Keyword.get(opts, :number, 42), what}
  end

  # A read that says it ran, and answers `value`.
  defp says(value) do
    test = self()

    fn ->
      send(test, :read)
      {:ok, value}
    end
  end

  # A reader in its own process, held in its read until told what to answer.
  defp reader(key, now \\ @now) do
    test = self()

    spawn(fn ->
      answer =
        Reads.fetch(key, now, 15_000, fn ->
          send(test, {:reading, self()})

          receive do
            {:answer, answer} -> answer
            :raise -> exit(:shutdown)
          after
            30_000 -> exit(:never_told_what_to_answer)
          end
        end)

      send(test, {:answered, self(), answer})
    end)
  end

  # Until `count` readers wait on the read under way.
  defp waiting(count) do
    flights = :sys.get_state(Reads).flights
    held = flights |> Map.values() |> Enum.map(fn {_, waiting} -> length(waiting) end)
    if Enum.sum(held) < count, do: waiting(count)
  end

  test "answers from what is kept while it is fresh, with the time it was read" do
    assert {:ok, 1, @now} = Reads.fetch(key(:detail), @now, 15_000, says(1))
    assert_received :read
    assert {:ok, 1, @now} = Reads.fetch(key(:detail), @now + 15_000, 15_000, says(2))
    refute_received :read
    at = @now + 15_001
    assert {:ok, 2, ^at} = Reads.fetch(key(:detail), at, 15_000, says(2))
  end

  test "an answer is only for its account, repository, pull request and kind" do
    Reads.fetch(key(:detail), @now, 15_000, says(1))

    for other <- [
          key(:checks),
          key(:detail, account: "other"),
          key(:detail, repository: "acme/blog"),
          key(:detail, number: 43)
        ] do
      assert {:ok, 2, _} = Reads.fetch(other, @now, 15_000, says(2))
    end
  end

  test "a failure is returned and not kept" do
    failed = {:error, {:failed, "HTTP 502"}}
    assert ^failed = Reads.fetch(key(:diff), @now, 60_000, fn -> failed end)
    assert {:ok, 1, _} = Reads.fetch(key(:diff), @now, 60_000, says(1))
  end

  test "readers of one key at once share one read, its failure included" do
    for answer <- [{:ok, 1}, {:error, {:failed, "HTTP 502"}}] do
      Reads.forget_all()
      leader = reader(key(:detail))
      assert_receive {:reading, ^leader}
      others = for _ <- 1..2, do: reader(key(:detail))
      waiting(2)
      send(leader, {:answer, answer})

      for pid <- [leader | others] do
        assert_receive {:answered, ^pid, got}
        assert got == with({:ok, value} <- answer, do: {:ok, value, @now})
      end

      refute_received {:reading, _}
    end
  end

  test "a reader that raises or is killed hands the read to the next one waiting" do
    first = reader(key(:detail))
    assert_receive {:reading, ^first}
    second = reader(key(:detail))
    waiting(1)
    third = reader(key(:detail))
    waiting(2)
    send(first, :raise)
    assert_receive {:reading, ^second}
    Process.exit(second, :kill)
    assert_receive {:reading, ^third}
    send(third, {:answer, {:ok, 3}})
    assert_receive {:answered, ^third, {:ok, 3, @now}}
  end

  test "a read begun before its pull request was forgotten is not kept or joined" do
    slow = reader(key(:detail))
    assert_receive {:reading, ^slow}
    Reads.forget("GitHub.com", "Acme/Shop", 42)
    assert {:ok, :new, _} = Reads.fetch(key(:detail), @now, 15_000, says(:new))
    send(slow, {:answer, {:ok, :old}})
    assert_receive {:answered, ^slow, {:ok, :old, _}}
    assert {:ok, :new, _} = Reads.fetch(key(:detail), @now, 15_000, says(:newer))
  end

  test "a value put after its kind was forgotten is dropped" do
    token = Reads.token()
    Reads.forget_kinds("github.com", "acme/shop", 42, [:files_viewed])
    Reads.put(key(:files_viewed), @now, 1, token)
    Reads.put(key(:detail), @now, 1, token)
    assert Reads.last_good(key(:files_viewed), @now, 1_000) == nil
    assert {:ok, 1, _} = Reads.last_good(key(:detail), @now, 1_000)

    Reads.forget("github.com", "acme/blog")
    Reads.put(key(:diff), @now, 1, token)
    assert Reads.last_good(key(:diff), @now, 1_000) == nil
  end

  test "forgetting a pull request drops its reads and its repository's listings alone" do
    kept = [key(:detail, number: 43), key({:list, %{}}, number: nil, repository: "acme/blog")]
    gone = [key(:detail), key({:diff, nil}), key({:list, %{}}, number: nil)]
    for key <- kept ++ gone, do: Reads.fetch(key, @now, 15_000, says(1))
    Reads.forget("github.com", "acme/shop", 42)
    for key <- kept, do: assert({:ok, 1, _} = Reads.last_good(key, @now, 1_000))
    for key <- gone, do: assert(Reads.last_good(key, @now, 1_000) == nil)
  end

  test "forgetting a kind drops it of every pull request, and nothing else" do
    gone = [key(:files_viewed), key(:files_viewed, account: "other", repository: "acme/blog")]
    kept = [key(:detail), key({:diff, nil}), key({:list, %{}}, number: nil)]
    for key <- kept ++ gone, do: Reads.fetch(key, @now, 15_000, says(1))
    token = Reads.token()
    Reads.forget_kinds([:files_viewed])
    Reads.put(hd(gone), @now, 1, token)
    for key <- kept, do: assert({:ok, 1, _} = Reads.fetch(key, @now, 15_000, says(2)))
    for key <- gone, do: assert(Reads.last_good(key, @now, 1_000) == nil)
  end

  test "an expired detail is read again, and stands in for a read that fails" do
    for what <- [:detail, {:diff, nil}], do: Reads.fetch(key(what), @now, 15_000, says(1))
    Reads.expire("github.com", "acme/shop", 42)
    failed = {:error, {:failed, "HTTP 502"}}
    assert ^failed = Reads.fetch(key(:detail), @now, 15_000, fn -> failed end)
    assert {:ok, 1, @now} = Reads.last_good(key(:detail), @now + 600_000, 600_000)
    assert Reads.last_good(key(:detail), @now + 600_001, 600_000) == nil
    assert Reads.last_good(key({:diff, nil}), @now, 600_000) == nil
  end

  test "an older summary never replaces a newer one, nor an open one a merged one" do
    put = &Reads.put(key(:summary), &1, &2, Reads.token())
    held = fn -> elem(Reads.last_good(key(:summary), @now, 60_000), 1) end
    new = %{"state" => "open", "updatedAt" => "2026-01-01T10:05:00Z"}
    old = %{"state" => "open", "updatedAt" => "2026-01-01T10:00:00Z"}
    merged = %{old | "state" => "merged"}

    put.(@now, new)
    put.(@now + 1, old)
    assert held.() == new
    # The reader whose late answer lost is given the one that stands.
    assert {:ok, ^new, @now} = Reads.fetch(key(:summary), @now + 20_000, 15_000, says(old))
    put.(@now + 2, merged)
    put.(@now + 3, %{new | "updatedAt" => "2026-01-01T11:00:00Z"})
    assert held.() == merged
  end

  @open %{
    "state" => "open",
    "headSha" => "one",
    "mergeability" => "mergeable",
    "updatedAt" => "2026-01-01T10:00:00Z"
  }
  @merged %{"state" => "merged", "headSha" => "one", "updatedAt" => "2026-01-01T10:05:00Z"}

  defp listing!(state, token) do
    key = key({:list, %{state: state, query: nil, cursor: nil}}, number: nil)
    Reads.put(key, @now, %{items: [%{"number" => 41}, Map.put(@open, "number", 42)]}, token)
    key
  end

  test "a host's reply brings up to date what is kept, and the rest is read again" do
    others = [key({:diff, nil}), key({:list, %{state: "open", query: "tax", cursor: nil}})]
    token = Reads.token()
    for key <- others, do: Reads.put(key, @now, 1, token)
    Reads.put(key(:detail), @now, @open, token)
    [open, all] = for state <- ["open", "all"], do: listing!(state, token)

    Reads.follow("GitHub.com", "Acme/Shop", 42, @merged, @now + 1)
    assert {:ok, %{"state" => "merged"}, at} = Reads.last_good(key(:detail), @now + 1, 0)
    assert at == @now + 1
    assert {:ok, %{items: [%{"number" => 41}]}, @now} = Reads.last_good(open, @now, 0)
    assert {:ok, %{items: [_, %{"state" => "merged"}]}, @now} = Reads.last_good(all, @now, 0)
    for key <- others, do: assert(Reads.last_good(key, @now, 60_000) == nil)
  end

  test "a host's reply never replaces what was read since, nor lets an older read in" do
    slow = reader(key(:detail))
    assert_receive {:reading, ^slow}
    newer = %{@open | "updatedAt" => "2026-01-01T10:06:00Z"}
    Reads.put(key(:summary), @now + 5, newer, Reads.token())

    closed = %{@merged | "state" => "closed"}
    Reads.follow("github.com", "acme/shop", 42, closed, @now + 1)
    assert {:ok, ^newer, _} = Reads.last_good(key(:summary), @now + 5, 60_000)

    # Begun before the action, answered after it.
    send(slow, {:answer, {:ok, @open}})
    assert_receive {:answered, ^slow, _}
    assert Reads.last_good(key(:detail), @now + 5, 60_000) == nil
  end

  test "what is kept is bounded, in answers and bytes, the oldest going first" do
    for n <- 1..501, do: Reads.fetch(key(:detail, number: n), @now + n, 0, says(n))
    assert {500, _} = Reads.size()
    assert Reads.last_good(key(:detail, number: 1), @now, 60_000) == nil
    assert {:ok, 501, _} = Reads.last_good(key(:detail, number: 501), @now, 60_000)

    Reads.forget_all()
    page = String.duplicate("x", 1_000_000)
    for n <- 1..40, do: Reads.fetch(key(:diff, number: n), @now + n, 0, says(page))
    {entries, bytes} = Reads.size()
    assert entries < 40 and bytes <= 32 * 1024 * 1024
  end

  # Found by the property: old answers were told by the time of the one arriving.
  test "an answer that comes very late does not drop the newer ones" do
    slow = reader(key(:detail, number: 1))
    assert_receive {:reading, ^slow}
    later = @now + 662_000
    assert {:ok, :new, ^later} = Reads.fetch(key(:detail), later, 15_000, says(:new))

    send(slow, {:answer, {:ok, :old}})
    assert_receive {:answered, ^slow, {:ok, :old, @now}}
    assert {:ok, :new, ^later} = Reads.last_good(key(:detail), later, 0)
  end

  test "a late answer that says the same as the newer one is told with the newer time" do
    slow = reader(key(:detail))
    assert_receive {:reading, ^slow}
    later = @now + 14_000
    assert {:ok, 1, ^later} = Reads.fresh(key(:detail), later, says(1))

    send(slow, {:answer, {:ok, 1}})
    assert_receive {:answered, ^slow, {:ok, 1, ^later}}
  end

  test "a clock set back does not keep an answer from being remembered again" do
    ahead = @now + 3_600_000
    assert {:ok, :ahead, ^ahead} = Reads.fetch(key(:detail), ahead, 15_000, says(:ahead))
    assert {:ok, :new, @now} = Reads.fetch(key(:detail), @now, 15_000, says(:new))
    assert {:ok, :new, @now} = Reads.fetch(key(:detail), @now, 15_000, says(:again))
  end

  test "an answer too large to keep is returned whole and read again" do
    page = String.duplicate("x", 1024 * 1024 + 1)

    for _ <- 1..2 do
      assert {:ok, ^page, _} = Reads.fetch(key(:diff), @now, 60_000, says(page))
      assert_received :read
    end

    assert Reads.size() == {0, 0}
  end
end

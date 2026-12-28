defmodule HalC2.PullRequests.ReplyTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Reply

  @asked 1_000
  @before %{
    "state" => "open",
    "isDraft" => false,
    "updatedAt" => "2026-09-02T00:00:00Z",
    "headSha" => "one",
    "mergeability" => "mergeable",
    "title" => "Add tax"
  }
  @merged %{
    "state" => "merged",
    "isDraft" => false,
    "updatedAt" => "2026-09-20T00:00:00Z",
    "mergedAt" => "2026-09-20T00:00:00Z",
    "closedAt" => "2026-09-20T00:00:00Z",
    "headSha" => "one",
    "autoMergeEnabled" => false
  }

  test "what was read before follows the reply, and keeps what the reply says nothing of" do
    assert Reply.follow(@before, @asked - 1, @merged, @asked) ==
             {:follows,
              @merged
              |> Map.drop(["autoMergeEnabled"])
              |> Map.merge(%{"mergeability" => "unknown", "title" => "Add tax"})}
  end

  test "what was updated since, or merged since, stands" do
    closed = %{@merged | "state" => "closed", "mergedAt" => nil}
    reopened = %{@before | "updatedAt" => "2026-09-21T00:00:00Z"}
    assert Reply.follow(reopened, @asked + 1, closed, @asked) == :stands

    merged = %{@merged | "updatedAt" => "2026-09-19T00:00:00Z"}
    assert Reply.follow(merged, @asked + 1, closed, @asked) == :stands
  end

  test "what was read while the action was under way, at the same second, is unsure" do
    reopened = %{@before | "updatedAt" => @merged["updatedAt"]}
    closed = %{@merged | "state" => "closed", "mergedAt" => nil}
    assert Reply.follow(reopened, @asked, closed, @asked) == :unsure
    assert {:follows, %{"state" => "closed"}} = Reply.follow(reopened, @asked - 1, closed, @asked)

    # One that says the same is no question.
    {:follows, same} = Reply.follow(@before, @asked - 1, closed, @asked)
    assert Reply.follow(same, @asked + 1, closed, @asked) == :stands
  end

  test "a time is the same with its milliseconds or without" do
    closed = %{@before | "state" => "closed"}
    reopened = %{@before | "updatedAt" => "2026-09-02T00:00:00.000Z"}
    assert {:follows, %{"state" => "open"}} = Reply.follow(closed, @asked - 1, reopened, @asked)
    assert Reply.follow(@before, @asked + 1, reopened, @asked) == :stands
  end

  test "a reply of another head commit says too little: its checks and diff are others" do
    assert Reply.follow(%{@before | "headSha" => "two"}, @asked - 1, @merged, @asked) == :unsure
  end

  test "auto-merge is said the way a detail, and a row, say it" do
    armed =
      Map.merge(@before, %{
        "updatedAt" => "2026-09-20T00:00:00Z",
        "autoMergeEnabled" => true,
        "autoMergeMethod" => "squash"
      })

    detail = Map.merge(@before, %{"viewerPermissions" => %{}, "autoMergeEnabled" => false})
    assert {:follows, followed} = Reply.follow(detail, 0, armed, @asked)
    assert %{"autoMergeEnabled" => true, "autoMergeMethod" => "squash"} = followed

    assert {:follows, row} = Reply.follow(@before, 0, armed, @asked)
    assert row["autoMergeEnabled"] == true
    refute Map.has_key?(row, "autoMergeMethod")

    off = %{armed | "autoMergeEnabled" => false, "updatedAt" => "2026-09-21T00:00:00Z"}
    assert {:follows, %{"autoMergeEnabled" => false} = shown} = Reply.follow(followed, 0, off, 1)
    refute Map.has_key?(shown, "autoMergeMethod")
    assert {:follows, row} = Reply.follow(row, 0, off, @asked)
    refute Map.has_key?(row, "autoMergeEnabled")
  end

  test "a finished pull request's detail offers nothing that only an open one can be asked for" do
    detail =
      Map.merge(@before, %{
        "baseComparison" => "behind",
        "behindBy" => 3,
        "maintainerEdits" => %{"allowed" => true},
        "viewerPermissions" => %{
          "actions" => ~w(merge revert update-branch stop-maintainer-edits),
          "updateMethods" => ["merge"]
        }
      })

    assert {:follows, merged} = Reply.follow(detail, 0, @merged, @asked)
    assert merged["viewerPermissions"] == %{"actions" => ~w(merge revert)}
    assert merged["baseComparison"] == "unknown"
    refute Map.has_key?(merged, "behindBy")
    refute Map.has_key?(merged, "maintainerEdits")
  end

  describe "a listing" do
    @first %{state: "open", query: nil, cursor: nil}

    defp page, do: %{items: [Map.put(@before, "number", 7), %{"number" => 8}], sorted: true}

    defp listing(opts, number \\ 7),
      do: Reply.kept({:list, Map.merge(@first, opts)}, page(), 5, number, @merged, @asked)

    test "has the row follow, at the time the page was read" do
      assert {:ok, %{sorted: true, items: [row, %{"number" => 8}]}, 5} = listing(%{state: "all"})
      assert %{"number" => 7, "state" => "merged", "title" => "Add tax"} = row
    end

    test "loses a row that is no longer of its state" do
      assert {:ok, %{items: [%{"number" => 8}]}, 5} = listing(%{})
    end

    test "is read again when it cannot tell whether the row is now in it" do
      assert listing(%{}, 9) == nil
      assert listing(%{query: "tax"}) == nil
      assert listing(%{cursor: "2"}) == nil
    end
  end
end

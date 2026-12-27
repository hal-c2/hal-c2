defmodule HalC2.PullRequests.LinesByKindTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.LinesByKind

  @kinds [
    {"src/cart.ts", "code"},
    {"src/contest.py", "code"},
    {"src/Latest.java", "code"},
    {"src/FooTest.java", "tests"},
    {"src/agent.eval.ts", "tests"},
    {"evals/title-generation.ts", "tests"},
    {"vitest.setup.ts", "tests"},
    {"tests/README.md", "tests"},
    {"test/fixtures/pr.json", "mocks"},
    {"src\\__mocks__\\cart.ts", "mocks"},
    {"src/cart.snap", "mocks"},
    {"pnpm-lock.yaml", "generated"},
    {"ios/Podfile.lock", "generated"},
    {"convex/_generated/api.d.ts", "generated"},
    {"proto/cart_pb2_grpc.py", "generated"},
    {"README.md", "docs"},
    {"requirements-dev.txt", "code"},
    {"CMakeLists.txt", "code"}
  ]

  for {path, kind} <- @kinds do
    test "#{path} is #{kind}" do
      assert LinesByKind.kind(unquote(path)) == unquote(kind)
    end
  end

  test "each kind's lines add up to the total" do
    files = [{"src/cart.ts", 5, 1}, {"src/tax.ts", 2, 0}, {"README.md", 1, 1}]
    none = %{"additions" => 0, "deletions" => 0}

    assert LinesByKind.split(files, {8, 2}) == %{
             "code" => %{"additions" => 7, "deletions" => 1},
             "docs" => %{"additions" => 1, "deletions" => 1},
             "tests" => none,
             "mocks" => none,
             "generated" => none
           }
  end

  test "files that fall short of the total, or a total nobody gave, split nothing" do
    assert LinesByKind.split([{"src/cart.ts", 5, 1}], {8, 2}) == nil
    assert LinesByKind.split([{"src/cart.ts", 5, 1}], {nil, nil}) == nil
    assert LinesByKind.split([], nil) == nil
  end
end

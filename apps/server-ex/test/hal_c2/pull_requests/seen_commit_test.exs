defmodule HalC2.PullRequests.SeenCommitTest do
  @moduledoc """
  A merge, auto-merge or viewed mark that names the commit the user was shown
  (`expectedHeadSha`) acts on that commit or on nothing, on every host that has it, against
  a pull request that moves (`HalC2.Test.FakePullRequest`). The random orders are
  `prop/hal_c2/pull_request_seen_commit_prop_test.exs`.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests
  alias HalC2.Test.FakePullRequest, as: Pull

  @moduletag :tmp_dir
  @files %{"lib/tax.ex" => "t1", "docs/tax.md" => "d1", "README.md" => "r1", "vendor/sdk" => "s1"}
  @merging ["github", "gitlab", "forgejo", "azure-devops"]
  @moved ~r/^There are new commits since you read this, so .+\. Refresh it before trying again\.$/

  setup %{tmp_dir: dir} = tags do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      with {:ok, home} <- previous, do: Application.put_env(:hal_c2, :home, home)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.PullRequests.Refreshes)
    start_supervised!({Pull, files: @files, undeletable: tags[:undeletable] == true})
    Pull.install(dir, &put_env/2, &put_system_env/2)
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, was} -> Application.put_env(:hal_c2, key, was)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  defp put_system_env(name, value) do
    System.put_env(name, value)
    on_exit(fn -> System.delete_env(name) end)
  end

  defp run(host, action, seen, more \\ %{}) do
    input = %{"action" => action, "mergeMethod" => "squash", "expectedHeadSha" => seen}
    host |> Pull.ref() |> Map.merge(input) |> Map.merge(more) |> PullRequests.run_action()
  end

  defp versions_asked,
    do: for({"glab", asked} <- Pull.state().asked, asked =~ "blobs(", do: asked)

  defp mark(host, files, seen) do
    files = for {path, viewed} <- files, do: %{"path" => path, "viewed" => viewed}
    input = %{"files" => files, "expectedHeadSha" => seen}
    host |> Pull.ref() |> Map.merge(input) |> PullRequests.set_files_viewed()
  end

  # `forgotten` is what a client asks to have read again first.
  defp marks(host, forgotten \\ %{}) do
    {:ok, nil} = PullRequests.invalidate(forgotten)
    assert {:ok, %{"files" => files}} = PullRequests.files_viewed(Pull.ref(host))

    for %{"state" => state} = file when state != "unviewed" <- files,
        into: %{},
        do: {file["path"], state}
  end

  defp refusal(reply) do
    assert {:error, %{"_tag" => "PullRequestOperationError", "detail" => detail}} = reply
    detail
  end

  defp asked(host, fun) do
    before = length(Pull.state().asked)
    result = fun.()
    cli = %{"github" => "gh", "gitlab" => "glab", "azure-devops" => "az"}[host] || host
    {result, for({^cli, what} <- Enum.drop(Pull.state().asked, before), do: what)}
  end

  for host <- @merging do
    describe "a merge on #{host}" do
      @describetag host: host

      test "of the commit the user was shown is made", %{host: host} do
        assert {:ok, nil} = run(host, "merge", Pull.commit(1))
        assert %{merged: {1, :user}} = Pull.state()
      end

      test "merges nothing once a commit was pushed, and says so", %{host: host} do
        Pull.push()
        assert refusal(run(host, "merge", Pull.commit(1))) =~ @moved
        assert %{merged: nil} = Pull.state()

        assert {:ok, nil} = run(host, "merge", Pull.commit(2))
        assert %{merged: {2, :user}} = Pull.state()
      end

      test "that somebody else made at another commit is not this one", %{host: host} do
        Pull.push()
        Pull.merge_elsewhere()
        assert refusal(run(host, "merge", Pull.commit(1))) =~ @moved
      end

      test "that the host refuses for its own reason says that reason", %{host: host} do
        Pull.fail(:refused)
        refute refusal(run(host, "merge", Pull.commit(1))) =~ "new commits"
        assert %{merged: nil} = Pull.state()
      end

      test "is told apart by the commit however it is cased", %{host: host} do
        assert {:ok, nil} = run(host, "merge", String.upcase(Pull.commit(1)))
      end

      test "names no commit when the client sends none", %{host: host} do
        Pull.push()
        assert {:ok, nil} = run(host, "merge", nil)
        assert %{merged: {2, :user}} = Pull.state()
      end

      test "with a commit that is not one is refused before the host is asked", %{host: host} do
        for odd <- ["", "  ", "abc", "--admin", Pull.commit(1) <> "\n--admin", "main", 7, ["a"]] do
          {reply, asked} = asked(host, fn -> run(host, "merge", odd) end)
          assert refusal(reply) =~ "not a full commit id"
          assert asked == []
        end

        assert %{merged: nil} = Pull.state()
      end

      test "costs one request more at most", %{host: host} do
        # A refusal is what costs the most, with and without a commit.
        Pull.fail(:refused)
        {_, plain} = asked(host, fn -> run(host, "merge", nil) end)
        Pull.fail(:refused)
        {_, named} = asked(host, fn -> run(host, "merge", Pull.commit(1)) end)
        assert length(named) <= length(plain) + 1

        {_, made} = asked(host, fn -> run(host, "merge", Pull.commit(1)) end)
        assert length(made) <= length(plain)
      end
    end
  end

  for host <- ["github", "azure-devops"] do
    test "auto-merge on #{host} is arranged for the commit the user was shown alone" do
      host = unquote(host)
      Pull.waits(true)
      Pull.push()
      assert refusal(run(host, "enable-auto-merge", Pull.commit(1))) =~ @moved
      assert %{auto: nil} = Pull.state()
      assert {:ok, nil} = run(host, "enable-auto-merge", Pull.commit(2))
      assert %{auto: 2} = Pull.state()
    end
  end

  # gh asks for the merge a moment after the pull request was read, and the others likewise.
  for {host, nth} <- [{"github", 2}, {"gitlab", 2}, {"forgejo", 4}] do
    test "a commit pushed between #{host}'s read and its merge is not merged" do
      host = unquote(host)
      Pull.push_before(unquote(nth), %{})
      {reply, asked} = asked(host, fn -> run(host, "merge", Pull.commit(1)) end)
      assert Enum.at(asked, unquote(nth) - 1) =~ "merge"
      assert refusal(reply) =~ @moved
      assert %{merged: nil, head: 2} = Pull.state()
    end
  end

  # GitHub's merge is left to `gh` while the base branch waits for something.
  for {host, waits?} <- [{"github", true} | Enum.map(@merging, &{&1, false})] do
    test "a merge #{host} made but answered with an error is made, waiting: #{waits?}" do
      Pull.waits(unquote(waits?))
      Pull.fail(:lost)
      assert {:ok, nil} = run(unquote(host), "merge", Pull.commit(1))
      assert %{merged: {1, :user}} = Pull.state()
    end
  end

  test "a commit the action does not read is not looked at" do
    assert {:ok, nil} = run("github", "close", "not a commit")
  end

  @tag :undeletable
  test "Forgejo refusing a moved head is no merge that kept its branch" do
    Pull.push()
    assert refusal(run("forgejo", "merge", Pull.commit(1))) =~ @moved
    assert {:ok, nil} = run("forgejo", "merge", Pull.commit(2))
    assert %{merged: {2, :user}} = Pull.state()
  end

  for host <- ["github", "gitlab"] do
    describe "a file marked viewed on #{host}" do
      @describetag host: host

      test "from the head's diff is viewed until a commit changes it", %{host: host} do
        assert {:ok, nil} = mark(host, [{"lib/tax.ex", true}], Pull.commit(1))
        assert marks(host) == %{"lib/tax.ex" => "viewed"}
        Pull.push(%{"lib/tax.ex" => "t2"})
        assert marks(host) == %{"lib/tax.ex" => "dismissed"}
      end

      test "from an older diff is viewed when no commit since touched it", %{host: host} do
        Pull.push(%{"docs/tax.md" => "d2"})
        files = [{"lib/tax.ex", true}, {"README.md", true}, {"vendor/sdk", true}]
        assert {:ok, nil} = mark(host, files, Pull.commit(1))

        assert marks(host) ==
                 %{"lib/tax.ex" => "viewed", "README.md" => "viewed", "vendor/sdk" => "viewed"}
      end

      test "deleted by the pull request in both commits is viewed", %{host: host} do
        Pull.push(%{"docs/tax.md" => "d2"})
        assert {:ok, nil} = mark(host, [{"lib/gone.ex", true}], Pull.commit(1))
      end

      test "is forgotten whatever was pushed", %{host: host} do
        {:ok, nil} = mark(host, [{"lib/tax.ex", true}], Pull.commit(1))
        Pull.push(%{"lib/tax.ex" => "t2"})
        assert {:ok, nil} = mark(host, [{"lib/tax.ex", false}], Pull.commit(1))
        assert marks(host) == %{}
      end

      test "with a commit that is not one is refused before the host is asked", %{host: host} do
        for odd <- ["", "abc", "HEAD", "\") { x }"] do
          {reply, asked} = asked(host, fn -> mark(host, [{"lib/tax.ex", true}], odd) end)
          assert refusal(reply) =~ "not a full commit id"
          assert asked == []
        end
      end

      test "costs one request more at most", %{host: host} do
        # Who is signed in is asked once and believed after.
        mark(host, [{"README.md", true}], nil)
        {_, plain} = asked(host, fn -> mark(host, [{"lib/tax.ex", true}], nil) end)
        {_, same} = asked(host, fn -> mark(host, [{"lib/tax.ex", true}], Pull.commit(1)) end)
        Pull.push(%{"lib/tax.ex" => "t2"})

        {_, moved} =
          asked(host, fn ->
            mark(host, [{"lib/tax.ex", true}, {"README.md", true}], Pull.commit(1))
          end)

        assert length(same) <= length(plain)
        assert length(moved) <= length(plain) + 1
      end
    end
  end

  describe "a file marked from an older diff" do
    setup do
      Pull.push(%{"lib/tax.ex" => "t2", "docs/tax.md" => nil, "vendor/sdk" => "s2"})
    end

    test "is not marked on GitHub once it changed, and the rest of the batch is" do
      :ok = Pull.push(%{"lib/other.ex" => "o1"})
      seen = Pull.commit(1)
      files = [{"lib/tax.ex", true}, {"README.md", true}, {"docs/tax.md", true}]
      said = refusal(mark("github", files, seen))
      assert said =~ @moved
      assert said =~ "lib/tax.ex"
      assert said =~ "docs/tax.md"
      refute said =~ "README.md"
      assert marks("github") == %{"README.md" => "viewed"}

      # A submodule has no content of its own to compare, only the commit it is at.
      assert refusal(mark("github", [{"vendor/sdk", true}], seen)) =~ @moved
      assert marks("github") == %{"README.md" => "viewed"}
    end

    test "is not marked on GitHub from a commit GitHub does not have" do
      files = [{"README.md", true}, {"lib/gone.ex", true}]
      assert refusal(mark("github", files, String.duplicate("f", 40))) =~ @moved
      assert marks("github") == %{}
    end

    test "names a few of many files" do
      paths = for n <- 1..9, do: "lib/f#{n}.ex"
      Pull.push(Map.new(paths, &{&1, "x"}))
      said = refusal(mark("github", Enum.map(paths, &{&1, true}), Pull.commit(1)))
      assert said =~ "lib/f1.ex, lib/f2.ex, lib/f3.ex and 6 more"
    end

    test "reads as changed on GitLab" do
      files = [{"lib/tax.ex", true}, {"README.md", true}, {"docs/tax.md", true}]
      assert {:ok, nil} = mark("gitlab", files, Pull.commit(1))

      assert marks("gitlab") ==
               %{
                 "lib/tax.ex" => "dismissed",
                 "README.md" => "viewed",
                 "docs/tax.md" => "dismissed"
               }
    end

    test "asks GitLab for a file's version once for each commit" do
      start_supervised!(HalC2.PullRequests.Reads)
      again = %{"filesViewedOnly" => true}
      assert {:ok, nil} = mark("gitlab", [{"lib/tax.ex", true}], Pull.commit(2))
      assert {:ok, nil} = mark("gitlab", [{"README.md", true}], Pull.commit(2))
      assert marks("gitlab", again) == %{"lib/tax.ex" => "viewed", "README.md" => "viewed"}
      assert [first, second] = versions_asked()
      assert first =~ "lib/tax.ex"
      refute second =~ "lib/tax.ex"

      # The versions of the head before say nothing of a new one.
      Pull.push(%{"lib/tax.ex" => "t3"})
      assert marks("gitlab", again) == %{"lib/tax.ex" => "dismissed", "README.md" => "viewed"}
      assert length(versions_asked()) == 3
    end

    test "asks GitLab again for a file the commit was said not to have" do
      start_supervised!(HalC2.PullRequests.Reads)
      assert {:ok, nil} = mark("gitlab", [{"lib/gone.ex", true}], Pull.commit(1))
      assert marks("gitlab", %{"filesViewedOnly" => true}) == %{"lib/gone.ex" => "viewed"}
      assert length(versions_asked()) == 2
    end

    test "asks GitLab again for a file it did not answer about" do
      start_supervised!(HalC2.PullRequests.Reads)
      # One of the two is remembered, so the other's answer is what is missing.
      assert {:ok, nil} = mark("gitlab", [{"README.md", true}], Pull.commit(1))
      files = [{"lib/tax.ex", true}, {"README.md", true}]
      Pull.fail(:unanswered)
      assert refusal(mark("gitlab", files, Pull.commit(1))) =~ "GitLab did not say"
      assert {:ok, nil} = mark("gitlab", files, Pull.commit(1))
      assert [_, unanswered, again] = versions_asked()
      assert unanswered =~ "lib/tax.ex"
      assert again =~ "lib/tax.ex"
      refute again =~ "README.md"

      # Marked at the version it had, so what changed it since shows.
      assert marks("gitlab") == %{"lib/tax.ex" => "dismissed", "README.md" => "viewed"}
    end

    test "is not marked on GitLab when it cannot say what that commit had" do
      {:ok, nil} = mark("gitlab", [{"README.md", true}], Pull.commit(1))
      Pull.fail(:unanswered)
      files = [{"lib/tax.ex", true}, {"README.md", false}]
      assert refusal(mark("gitlab", files, Pull.commit(1))) =~ "GitLab did not say"
      assert marks("gitlab") == %{}

      # As before for a client that names no commit: the mark stands, never to go stale.
      Pull.fail(:unanswered)
      assert {:ok, nil} = mark("gitlab", [{"lib/tax.ex", true}], nil)
      assert marks("gitlab") == %{"lib/tax.ex" => "viewed"}
    end
  end
end

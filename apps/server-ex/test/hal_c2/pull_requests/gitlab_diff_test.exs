defmodule HalC2.PullRequests.GitLabDiffTest do
  @moduledoc """
  A GitLab merge request's changed files, which of them GitLab left out, which commits are
  its own, and its conversation's reactions, against a fake `glab`.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitLab

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @env ~w(FAKE_GH_RULES FAKE_GH_LOG)
  @mr "api projects/acme%2Fshop/merge_requests/5"
  @commits "api projects/acme%2Fshop/repository/commits"
  @sha String.duplicate("ab", 20)

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake_gh, glab)
    command = Application.fetch_env(:hal_c2, :glab_command)
    previous = Map.new(@env, &{&1, System.get_env(&1)})
    Application.put_env(:hal_c2, :glab_command, glab)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.jsonl"))

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

      case command do
        {:ok, command} -> Application.put_env(:hal_c2, :glab_command, command)
        :error -> Application.delete_env(:hal_c2, :glab_command)
      end
    end)

    %{project: %{kind: "gitlab", host: "gitlab.test", repository: "acme/shop", root: dir}}
  end

  defp rules!(%{root: dir}, rules) do
    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!(Enum.map(rules, &Map.put(&1, "cmd", "glab")))
    )

    File.rm(Path.join(dir, "calls.jsonl"))
  end

  defp calls(%{root: dir}, asked) do
    case File.read(Path.join(dir, "calls.jsonl")) do
      {:ok, log} ->
        for line <- String.split(log, "\n", trim: true),
            args = Enum.join(JSON.decode!(line)["args"], " "),
            args =~ asked,
            do: args

      {:error, :enoent} ->
        []
    end
  end

  defp answer(args, stdout), do: %{"args" => List.wrap(args), "stdout" => stdout}

  defp refuse(args, stderr),
    do: %{"args" => List.wrap(args), "exit" => 1, "stderr" => stderr}

  defp file(path, kind, diff \\ "", extra \\ %{}) do
    kind =
      case kind do
        :new -> %{"new_file" => true, "a_mode" => "0"}
        :deleted -> %{"deleted_file" => true, "b_mode" => "0"}
        :renamed -> %{"renamed_file" => true, "old_path" => "old/" <> path}
        :mode -> %{"b_mode" => "100755"}
        :changed -> %{}
      end

    %{
      "old_path" => path,
      "new_path" => path,
      "a_mode" => "100644",
      "b_mode" => "100644",
      "new_file" => false,
      "renamed_file" => false,
      "deleted_file" => false,
      "diff" => diff
    }
    |> Map.merge(kind)
    |> Map.merge(extra)
  end

  defp stats(counts) do
    stats =
      for {path, {added, removed}} <- counts,
          do: %{"path" => path, "additions" => added, "deletions" => removed}

    answer(
      ["api graphql", "diffStats { path"],
      %{"data" => %{"project" => %{"mergeRequest" => %{"diffStats" => stats}}}}
    )
  end

  # Raw files: https://docs.gitlab.com/api/repository_files/
  describe "both sides of a file" do
    @files "api projects/acme%2Fshop/repository/files"
    @refs %{"base_sha" => "base", "start_sha" => "start", "head_sha" => "head"}

    defp expand(project, type, old, new, commit \\ nil),
      do:
        GitLab.file_contents(project, 5, %{
          "changeType" => type,
          "oldPath" => old,
          "newPath" => new,
          "commit" => commit
        })

    defp merge_request(files, refs \\ @refs),
      do: [
        answer("#{@mr}/diffs?per_page=100&page=1", files),
        answer("#{@mr} ", %{"iid" => 5, "diff_refs" => refs})
      ]

    defp commit(files, parents),
      do: [
        answer("#{@mr}/commits?per_page=100&page=1", [%{"id" => @sha}]),
        answer("#{@commits}/#{@sha}/diff?per_page=100&page=1", files),
        answer("#{@commits}/#{@sha} ", %{"id" => @sha, "parent_ids" => parents})
      ]

    defp raw(path, ref, text), do: answer("#{@files}/#{path}/raw?ref=#{ref} ", text)

    test "are read where the merge request's diff is drawn from", %{project: project} do
      rules!(
        project,
        merge_request([file("cart.ts", :renamed)]) ++
          [raw("old%2Fcart.ts", "base", "a\nb\n"), raw("cart.ts", "head", "a\nc\n")]
      )

      assert expand(project, "rename-changed", "old/cart.ts", "cart.ts") ==
               {:ok, %{"oldContents" => "a\nb\n", "newContents" => "a\nc\n"}}
    end

    test "leave out the one an added or deleted file does not have", %{project: project} do
      rules!(
        project,
        merge_request([file("new.ts", :new), file("gone.ts", :deleted)]) ++
          [raw("new.ts", "head", "n\n"), raw("gone.ts", "base", "g\n")]
      )

      assert expand(project, "new", "new.ts", "new.ts") ==
               {:ok, %{"oldContents" => "", "newContents" => "n\n"}}

      assert expand(project, "deleted", "gone.ts", "gone.ts") ==
               {:ok, %{"oldContents" => "g\n", "newContents" => ""}}

      assert length(calls(project, "/repository/files/")) == 2
    end

    test "are read at a commit and its parent", %{project: project} do
      rules!(
        project,
        commit([file("cart.ts", :changed)], ["parent", "other"]) ++
          [raw("cart.ts", "parent", "a\n"), raw("cart.ts", @sha, "b\n")]
      )

      assert expand(project, "change", "cart.ts", "cart.ts", @sha) ==
               {:ok, %{"oldContents" => "a\n", "newContents" => "b\n"}}
    end

    test "are only the new one in a commit with no parent", %{project: project} do
      files = [file("new.ts", :new), file("cart.ts", :changed)]
      rules!(project, commit(files, []) ++ [raw("new.ts", @sha, "n\n")])

      assert expand(project, "new", "new.ts", "new.ts", @sha) ==
               {:ok, %{"oldContents" => "", "newContents" => "n\n"}}

      assert {:error, {:failed, "Commit " <> _}} =
               expand(project, "change", "cart.ts", "cart.ts", @sha)
    end

    test "are not read of a file or commit that is not the merge request's", %{project: project} do
      rules!(project, merge_request([file("cart.ts", :renamed)]) ++ commit([], ["parent"]))

      assert {:error, {:not_found, _}} = expand(project, "change", "secrets", "secrets")
      # A renamed file is read under both of its names, not the new one twice.
      assert {:error, {:not_found, _}} = expand(project, "change", "cart.ts", "cart.ts")

      stranger = String.duplicate("cd", 20)
      assert {:error, {:failed, told}} = expand(project, "new", "x", "x", stranger)
      assert told =~ "not one of this merge request's"

      assert {:error, {:failed, _}} = expand(project, "new", "x", "x", "../../users")
      assert calls(project, "users") == []
      assert calls(project, "/repository/files/") == []
    end

    test "say why they cannot be shown", %{project: project} do
      files = [file("logo.png", :new), file("seed.sql", :new)]
      large = String.duplicate("x", 1_100_000)

      rules!(
        project,
        merge_request(files) ++
          [raw("logo.png", "head", "PNG\0"), raw("seed.sql", "head", large)]
      )

      assert {:error, {:failed, "The diff file 'logo.png' is binary."}} =
               expand(project, "new", "logo.png", "logo.png")

      assert {:error, {:failed, "The diff file 'seed.sql' exceeds the 1 MB expansion limit."}} =
               expand(project, "new", "seed.sql", "seed.sql")

      rules!(project, merge_request(files, nil))
      assert {:error, {:failed, told}} = expand(project, "new", "logo.png", "logo.png")
      assert told =~ "no usable base and head"
    end
  end

  test "the lines per file come with the merge request's own totals", %{project: project} do
    stats = [%{"path" => "a.ts", "additions" => 4, "deletions" => 1}]
    mr = %{"diffStats" => stats, "diffStatsSummary" => %{"additions" => 9, "deletions" => 1}}

    rules!(project, [
      answer("api graphql", %{"data" => %{"project" => %{"mergeRequest" => mr}}})
    ])

    assert GitLab.file_lines(project, 5) == {:ok, [{"a.ts", 4, 1}], {9, 1}}

    # A GitLab that refuses the read has said nothing about the files.
    rules!(project, [refuse("api graphql", "glab: 500 Internal Server Error\n")])
    assert {:error, _} = GitLab.file_lines(project, 5)
  end

  defp omitted(%{"omittedFileStats" => stats}),
    do: Map.new(stats, &{&1["path"], {&1["additions"], &1["deletions"]}})

  defp omitted(_), do: %{}

  # hal-c2#3084: GitLab before 18.4 sends a file it withheld as an empty diff and nothing else.
  describe "a file of an older GitLab with an empty diff" do
    for kind <- [:new, :deleted, :renamed, :mode] do
      test "that is #{kind} is left out when it has lines, and empty when it has none",
           %{project: project} do
        files = [
          file("big.sql", unquote(kind)),
          file("empty.md", unquote(kind)),
          file("a.ts", :changed, "@@ -1 +1 @@\n-a\n+b\n")
        ]

        listing = answer("#{@mr}/diffs", files)

        rules!(project, [
          listing,
          stats([{"big.sql", {9_000, 0}}, {"empty.md", {0, 0}}, {"a.ts", {1, 1}}])
        ])

        assert {:ok, %{"truncated" => true} = diff} = GitLab.diff(project, 5, nil, nil)
        assert omitted(diff) == %{"big.sql" => {9_000, 0}}
        assert [_] = calls(project, "graphql")

        rules!(project, [
          answer("#{@mr}/diffs", tl(files)),
          stats([{"empty.md", {0, 0}}, {"a.ts", {1, 1}}])
        ])

        assert {:ok, %{"truncated" => false} = diff} = GitLab.diff(project, 5, nil, nil)
        assert omitted(diff) == %{}
      end
    end

    test "may be cut short when GitLab cannot say how many lines it has", %{project: project} do
      listing = answer("#{@mr}/diffs", [file("big.sql", :new)])

      for unread <- [
            [refuse("api graphql", "glab: 500 Internal Server Error\n")],
            [stats([])],
            [stats([{"other.sql", {1, 0}}])],
            [stats([{"big.sql", {nil, nil}}])]
          ] do
        rules!(project, [listing | unread])
        assert {:ok, %{"truncated" => true} = diff} = GitLab.diff(project, 5, nil, nil)
        assert omitted(diff) == %{}
      end
    end

    test "costs nothing where GitLab says what it withheld, or left nothing empty",
         %{project: project} do
      said = %{"too_large" => false, "collapsed" => false}

      rules!(project, [
        answer("#{@mr}/diffs", [
          file("empty.md", :new, "", said),
          file("a.ts", :renamed, "", said),
          file("b.ts", :new, "@@ -0,0 +1 @@\n+b\n")
        ])
      ])

      assert {:ok, %{"truncated" => false}} = GitLab.diff(project, 5, nil, nil)
      assert calls(project, "graphql") == []
    end

    # The counts of a merge request are not a commit's, which GitLab sums over its files.
    test "in one commit is told by that commit's line counts", %{project: project} do
      own = answer("#{@mr}/commits", [%{"id" => @sha}])
      shown = file("a.ts", :changed, "@@ -1,2 +1,2 @@\n-a\n--- b\n+b\n+++ c\n")
      listing = &answer("#{@commits}/#{@sha}/diff", [file("new.sql", :new), shown | &1])

      count =
        &answer("#{@commits}/#{@sha}", %{"stats" => %{"additions" => &1, "deletions" => &2}})

      for {rules, cut_short} <- [
            {[listing.([]), count.(2, 2)], false},
            {[listing.([]), count.(9_002, 2)], true},
            {[listing.([]), count.(2, 9)], true},
            {[listing.([]), refuse("#{@commits}/#{@sha}", "glab: 500\n")], true},
            {[listing.([]), answer("#{@commits}/#{@sha}", %{"id" => @sha})], true},
            # One page of several does not add up to the commit.
            {[listing.(List.duplicate(shown, 98)), count.(198, 198)], true}
          ] do
        rules!(project, [own | rules])
        assert {:ok, %{"truncated" => ^cut_short}} = GitLab.diff(project, 5, nil, @sha)
        assert length(calls(project, ~r"commits/#{@sha}$")) <= 1
        assert calls(project, "graphql") == []
      end

      # Nothing empty, or something known to be left out: the commit is not asked for.
      for {file, cut_short} <- [{shown, false}, {file("big.sql", :changed), true}] do
        rules!(project, [own, answer("#{@commits}/#{@sha}/diff", [file])])
        assert {:ok, %{"truncated" => ^cut_short}} = GitLab.diff(project, 5, nil, @sha)
        assert calls(project, ~r"commits/#{@sha}$") == []
      end
    end
  end

  # hal-c2#3080: GitLab is asked for the newest thousand of a merge request's commits.
  describe "a commit older than the commits that are listed" do
    # Commit pages that never end, none of them the one asked for.
    defp many,
      do: answer("#{@mr}/commits", for(n <- 1..100, do: %{"id" => "#{n}" <> @sha}))

    defp holding(rows), do: answer("#{@commits}/#{@sha}/merge_requests", rows)

    setup %{project: project} do
      %{diff: answer("#{@commits}/#{@sha}/diff", [file("a.ts", :new, "@@ -0,0 +1 @@\n+a\n")])}
      |> Map.put(:project, project)
    end

    test "is shown when GitLab names the merge request among those that hold it",
         %{project: project, diff: diff} do
      merged = %{"iid" => 5, "merge_commit_sha" => "ffff", "squash_commit_sha" => nil}
      rules!(project, [diff, holding([%{"iid" => 9}, merged]), many()])

      assert {:ok, %{"patch" => patch}} = GitLab.diff(project, 5, nil, @sha)
      assert patch =~ "+a\n"
      assert [_] = calls(project, "#{@sha}/merge_requests")
    end

    test "is refused when it is another's, or GitLab cannot say", %{project: project, diff: diff} do
      stranger = "The named commit is not one of this merge request's."

      for {rule, message} <- [
            {holding([]), stranger},
            {holding([%{"iid" => 9}, %{"iid" => "5"}, nil]), stranger},
            # What the merge request became is not one of the commits it is made of.
            {holding([%{"iid" => 5, "merge_commit_sha" => @sha}]), stranger},
            {holding([%{"iid" => 5, "squash_commit_sha" => @sha}]), stranger},
            {refuse("#{@sha}/merge_requests", "glab: 404 Commit Not Found (HTTP 404)\n"),
             stranger},
            {refuse("#{@sha}/merge_requests", "glab: 502 Bad Gateway\n"), "502 Bad Gateway"},
            {holding(%{"message" => "odd"}), "unexpected shape"}
          ] do
        rules!(project, [diff, rule, many()])
        assert {:error, {_, said}} = GitLab.diff(project, 5, nil, @sha)
        assert said =~ message
      end
    end

    test "is not looked for when every commit was listed", %{project: project, diff: diff} do
      rules!(project, [
        diff,
        holding([%{"iid" => 5}]),
        answer("#{@mr}/commits", [%{"id" => "c1"}])
      ])

      assert {:error, {:failed, _}} = GitLab.diff(project, 5, nil, @sha)
      assert calls(project, "#{@sha}/merge_requests") == []
    end
  end

  # hal-c2#3060
  describe "the reactions of a conversation" do
    defp award(name, by), do: %{"name" => name, "user" => by && %{"username" => by}}
    defp awards({:cut, list}), do: %{"nodes" => list, "pageInfo" => %{"hasNextPage" => true}}
    defp awards(list), do: %{"nodes" => list, "pageInfo" => %{"hasNextPage" => false}}

    defp note(id, awards),
      do: %{"id" => "gid://gitlab/DiscussionNote/#{id}", "awardEmoji" => awards(awards)}

    defp reactions(asked, notes, next, own) do
      answer(["api graphql", "awardEmoji" | asked], %{
        "data" => %{
          "currentUser" => %{"username" => "Mona"},
          "project" => %{
            "mergeRequest" => %{
              "awardEmoji" => awards(own),
              "notes" => %{
                "nodes" => notes,
                "pageInfo" => %{"hasNextPage" => next != nil, "endCursor" => next}
              }
            }
          }
        }
      })
    end

    defp conversation(ids) do
      notes =
        for id <- ids do
          %{
            "id" => id,
            "body" => "note #{id}",
            "created_at" => "2026-12-01T00:0#{id}:00Z",
            "resolvable" => true
          }
        end

      [
        answer("#{@mr}/discussions", [%{"id" => "d", "notes" => notes}]),
        answer("#{@mr}/commits", []),
        answer(@mr, %{"iid" => 5, "web_url" => "https://gitlab.test/acme/shop/-/merge_requests/5"})
      ]
    end

    defp given(comments),
      do: for(c <- comments, do: for(r <- c["reactions"] || [:unread], do: r))

    test "are read a page of notes at a time, the viewer's own marked", %{project: project} do
      own = [award("rocket", "ada")]
      thumbs = [award("thumbsup", "ada"), award("thumbsup", "mona"), award("THUMBSUP", nil)]

      rules!(
        project,
        [
          reactions(["after=next"], [note(3, [award("tada", "ada")])], nil, own),
          reactions(
            [],
            [note(1, [award("heart", "bo"), award("bow", "bo") | thumbs]), note(2, [])],
            "next",
            own
          )
        ] ++ conversation([1, 2, 3])
      )

      assert {:ok, activity} = GitLab.activity(project, 5)

      hearts = %{
        "content" => "heart",
        "count" => 1,
        "actors" => ["bo"],
        "viewerHasReacted" => false
      }

      up = %{
        "content" => "thumbs-up",
        "count" => 3,
        "actors" => ["ada"],
        "viewerHasReacted" => true
      }

      assert [[^up, ^hearts], [], [%{"content" => "hooray"}]] = given(activity["comments"])
      assert [%{"comments" => thread}] = activity["overviewThreads"]
      assert given(thread) == given(activity["comments"])
      assert [%{"content" => "rocket", "actors" => ["ada"]}] = activity["reactions"]
      assert [_, _] = calls(project, "graphql")
    end

    # GitLab gives a hundred, and the viewer's may be the next one.
    test "are left out where there are more than it gave", %{project: project} do
      cut = {:cut, for(n <- 1..100, do: award("thumbsup", "u#{n}"))}

      rules!(
        project,
        [reactions([], [note(1, cut), note(2, [award("heart", "bo")])], nil, cut)] ++
          conversation([1, 2])
      )

      assert {:ok, activity} = GitLab.activity(project, 5)
      assert [[:unread], [%{"content" => "heart"}]] = given(activity["comments"])
      refute Map.has_key?(activity, "reactions")
      # The question asks both lists whether they go on.
      assert [asked] = calls(project, "graphql")
      assert length(Regex.scan(~r/awardEmoji \{.*hasNextPage/, asked)) == 2
    end

    test "are left out where GitLab does not answer them", %{project: project} do
      for unread <- [
            refuse("api graphql", "glab: 500 Internal Server Error\n"),
            answer("api graphql", %{"errors" => [%{"message" => "no such field"}]}),
            answer("api graphql", %{"data" => %{"project" => nil}}),
            answer("api graphql", [])
          ] do
        rules!(project, [unread | conversation([1, 2])])
        assert {:ok, activity} = GitLab.activity(project, 5)
        assert ["note 1", "note 2"] = Enum.map(activity["comments"], & &1["body"])
        assert given(activity["comments"]) == [[:unread], [:unread]]
        refute activity["commentsTruncated"]
        refute Map.has_key?(activity, "reactions")
      end
    end

    # A discussion's author says nothing of being a bot; the reactions' question does.
    test "come with which accounts are bots, by GitLab's word and not by the name",
         %{project: project} do
      by = fn read, name, bot -> Map.put(read, "author", %{"username" => name, "bot" => bot}) end

      wrote = fn {id, name} ->
        %{
          "id" => id,
          "body" => "note #{id}",
          "created_at" => "2026-12-01T00:0#{id}:00Z",
          "resolvable" => true,
          "author" => %{"username" => name}
        }
      end

      names = [{1, "project_7_bot_89f9"}, {2, "abbot"}, {3, "Release-Helper"}]
      many = {:cut, for(n <- 1..100, do: award("thumbsup", "u#{n}"))}

      rules!(
        project,
        [
          # A bot is one whether or not its note's reactions could be counted.
          reactions(["after=next"], [by.(note(3, many), "release-helper", true)], nil, []),
          reactions(
            [],
            [by.(note(1, []), "project_7_bot_89f9", true), by.(note(2, []), "abbot", false)],
            "next",
            []
          ),
          answer("#{@mr}/discussions", [%{"id" => "d", "notes" => Enum.map(names, wrote)}]),
          answer("#{@mr}/commits", []),
          answer(@mr, %{
            "iid" => 5,
            "author" => %{"username" => "project_7_bot_89f9"},
            "reviewers" => [%{"username" => "abbot"}]
          })
        ]
      )

      assert {:ok, activity} = GitLab.activity(project, 5)
      assert [%{"comments" => thread}] = activity["overviewThreads"]
      assert [true, nil, true] = Enum.map(activity["comments"], & &1["author"]["isBot"])
      assert [true, nil, true] = Enum.map(thread, & &1["author"]["isBot"])
      assert activity["author"]["isBot"] == true
      assert [reviewer] = activity["reviewers"]
      refute Map.has_key?(reviewer, "isBot")
    end

    test "a later page that fails takes nothing from the first", %{project: project} do
      rules!(
        project,
        [
          refuse(["api graphql", "after=next"], "glab: 500 Internal Server Error\n"),
          reactions([], [note(1, [award("heart", "bo")])], "next", [])
        ] ++ conversation([1, 2])
      )

      assert {:ok, activity} = GitLab.activity(project, 5)
      assert [[%{"content" => "heart"}], [:unread]] = given(activity["comments"])
    end

    test "are read for the first thousand notes at most", %{project: project} do
      rules!(project, [reactions([], [note(1, [])], "again", []) | conversation([1])])
      assert {:ok, _} = GitLab.activity(project, 5)
      assert length(calls(project, "graphql")) == 10
    end
  end
end

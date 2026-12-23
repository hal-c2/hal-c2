defmodule HalC2.PullRequests.GitLabReviewTest do
  @moduledoc """
  A review of a GitLab merge request, sent in pieces to a GitLab that keeps them
  (`HalC2.Test.FakeGitLab`): their order, what the user is told when one fails, and that
  the same review sent again posts only what is missing. The random orders of failures,
  deaths and pushes are `prop/hal_c2/gitlab_review_prop_test.exs`.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.{GitLab, GitLabReview}
  alias HalC2.Test.FakeGitLab

  @moduletag :tmp_dir
  @again "Send the same review again to post only what is missing."

  setup %{tmp_dir: dir} = tags do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!({FakeGitLab, Map.to_list(Map.take(tags, [:version, :refs, :seat]))})
    previous = Application.fetch_env(:hal_c2, :glab_command)
    Application.put_env(:hal_c2, :glab_command, FakeGitLab.write_cli(dir))

    on_exit(fn ->
      case previous do
        {:ok, command} -> Application.put_env(:hal_c2, :glab_command, command)
        :error -> Application.delete_env(:hal_c2, :glab_command)
      end
    end)

    %{project: %{kind: "gitlab", host: "gitlab.test", repository: "acme/shop", root: dir}}
  end

  defp review(verdict, more \\ %{}) do
    lines =
      for line <- [11, 12, 14] do
        %{
          "path" => "src/cart.ts",
          "body" => "Remark on line #{line}.",
          "position" => %{"kind" => "added", "newLine" => line}
        }
      end

    Map.merge(%{"verdict" => verdict, "body" => "Nearly there.", "comments" => lines}, more)
  end

  defp bodies, do: Enum.map(FakeGitLab.state().notes, & &1.body)
  defp paths, do: Enum.map(FakeGitLab.state().writes, &elem(&1, 0))
  @all ["Remark on line 11.", "Remark on line 12.", "Remark on line 14.", "Nearly there."]

  test "the line comments go first, then the summary, then the approval of the commit read",
       %{project: project} do
    assert :ok = GitLabReview.submit(project, 7, review("approve"))

    assert paths() == ~w(mr/discussions mr/discussions mr/discussions mr/notes mr/approve)
    assert bodies() == @all
    assert %{approved: "head-1", changes_requested: 0} = FakeGitLab.state()

    assert [%{position: at} | _] = FakeGitLab.state().notes

    assert at == %{
             "base_sha" => "base",
             "start_sha" => "start",
             "head_sha" => "head-1",
             "position_type" => "text",
             "old_path" => "src/cart.ts",
             "new_path" => "src/cart.ts",
             "new_line" => 11
           }
  end

  test "a comment GitLab refuses stops the review there, and says what was posted",
       %{project: project} do
    FakeGitLab.fail([:ok, :refused])

    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review("approve"))

    assert said ==
             "GitLab did not take the comment on src/cart.ts line 12: 422 Unprocessable " <>
               "(HTTP 422). 1 of the review's 4 comments are posted, and the merge request " <>
               "is not approved. " <> @again

    assert bodies() == ["Remark on line 11."]
    assert FakeGitLab.state().approved == nil

    assert :ok = GitLabReview.submit(project, 7, review("approve"))
    assert bodies() == @all
    assert FakeGitLab.state().approved == "head-1"
  end

  test "a comment GitLab posted without an answer is found, not posted again",
       %{project: project} do
    FakeGitLab.remark("ann", "Remark on line 11.")
    FakeGitLab.fail([:lost])

    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review("approve"))
    assert said =~ "It may have arrived all the same. " <> @again

    assert :ok = GitLabReview.submit(project, 7, review("approve"))
    assert bodies() == ["Remark on line 11." | @all]
  end

  test "a review whose sender died goes on from where it was", %{project: project} do
    for {moment, posted} <- [before: 1, after: 2] do
      body = "Nearly there, #{moment}."
      before = length(bodies())

      {pid, ref} =
        spawn_monitor(fn ->
          receive do: (:go ->
                         GitLabReview.submit(project, 7, review("comment", %{"body" => body})))
        end)

      FakeGitLab.fail([:ok, {:dies, pid, moment}])
      send(pid, :go)
      assert_receive {:DOWN, ^ref, _, _, :killed}, 10_000
      :sys.get_state(:global_name_server)
      assert length(bodies()) == before + posted

      assert :ok = GitLabReview.submit(project, 7, review("comment", %{"body" => body}))
      assert length(bodies()) == before + 4
    end
  end

  test "the same review asked for again posts nothing; another one does", %{project: project} do
    assert :ok = GitLabReview.submit(project, 7, review("approve"))
    assert :ok = GitLabReview.submit(project, 7, review("approve"))
    assert bodies() == @all

    assert :ok = GitLabReview.submit(project, 7, review("comment", %{"body" => "And this."}))
    assert length(bodies()) == 8
  end

  test "a merge request that moved on is not approved, nor told of lines that moved",
       %{project: project} do
    FakeGitLab.push()
    review = review("approve", %{"commitId" => "head-1"})

    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review)

    assert said =~
             "The merge request has moved on to head-2 since this review was written on head-1."

    assert paths() == []
  end

  @tag refs: false
  test "without diff revisions a line comment is refused, a summary is not", %{project: project} do
    assert {:error, {:failed, "The merge request reported no diff revisions."}} =
             GitLabReview.submit(project, 7, review("comment"))

    assert paths() == []
    assert :ok = GitLabReview.submit(project, 7, review("comment", %{"comments" => []}))
    assert bodies() == ["Nearly there."]
  end

  test "changes are requested before anything is posted, and once", %{project: project} do
    FakeGitLab.fail([:lost])

    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review("request-changes"))
    assert said =~ "GitLab did not take the request for changes: "
    assert said =~ "It may have arrived all the same."
    assert bodies() == []

    assert :ok = GitLabReview.submit(project, 7, review("request-changes"))
    assert %{changes_requested: 1, approved: nil} = FakeGitLab.state()
    assert bodies() == @all

    assert [{"graphql", %{"variables" => variables}} | _] = FakeGitLab.state().writes
    assert variables == %{"projectPath" => "acme/shop", "iid" => "7", "viewer" => ["tanuki"]}
  end

  test "a retry that cannot read what arrived before asks for nothing again",
       %{project: project} do
    FakeGitLab.fail([:lost])
    assert {:error, _} = GitLabReview.submit(project, 7, review("request-changes"))

    FakeGitLab.lose_notes()
    assert {:error, _} = GitLabReview.submit(project, 7, review("request-changes"))
    assert %{changes_requested: 1, writes: [_]} = FakeGitLab.state()

    assert :ok = GitLabReview.submit(project, 7, review("request-changes"))
    assert FakeGitLab.state().changes_requested == 1
    assert bodies() == @all
  end

  # GitLab announces such a request and then answers "Reviewer not found".
  @tag seat: false
  test "changes are requested, once, where somebody else is the only reviewer",
       %{project: project} do
    FakeGitLab.fail([:ok, :refused])

    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review("request-changes"))
    assert said =~ "GitLab did not take the comment on src/cart.ts line 11: "
    assert said =~ "changes are requested. " <> @again

    assert :ok = GitLabReview.submit(project, 7, review("request-changes"))
    assert %{changes_requested: 1, standing: "REQUESTED_CHANGES"} = FakeGitLab.state()
    assert bodies() == @all
  end

  test "changes are requested again once the user has approved in between",
       %{project: project} do
    approval = %{"verdict" => "approve", "body" => "", "comments" => []}
    assert :ok = GitLabReview.submit(project, 7, review("request-changes"))
    assert :ok = GitLabReview.submit(project, 7, approval)
    assert FakeGitLab.state().standing == nil

    assert :ok = GitLabReview.submit(project, 7, review("request-changes"))
    assert %{changes_requested: 2, standing: "REQUESTED_CHANGES"} = FakeGitLab.state()
    assert bodies() == @all
  end

  @tag version: "18.8.0-ee"
  test "a server that cannot take a request for changes says so, and nothing is posted",
       %{project: project} do
    assert {:error, {:failed, said}} = GitLabReview.submit(project, 7, review("request-changes"))

    assert said ==
             "GitLab did not take the request for changes: Field 'mergeRequestRequestChanges' " <>
               "doesn't exist on type 'Mutation'. Nothing was posted."

    assert bodies() == []
  end

  test "an approval the user had given already is one", %{project: project} do
    assert :ok = GitLabReview.submit(project, 7, review("approve", %{"comments" => []}))

    assert :ok =
             GitLabReview.submit(project, 7, %{
               "verdict" => "approve",
               "body" => "",
               "comments" => []
             })

    assert paths() == ~w(mr/notes mr/approve mr/approve)
  end

  test "a range is named by the line code of each end", %{project: project} do
    comment = %{
      "path" => "src/cart.ts",
      "body" => "All of this.",
      "startPosition" => %{"kind" => "deleted", "oldLine" => 11},
      "position" => %{"kind" => "added", "newLine" => 14}
    }

    assert :ok = GitLabReview.submit(project, 7, review("comment", %{"comments" => [comment]}))

    file = :crypto.hash(:sha, "src/cart.ts") |> Base.encode16(case: :lower)
    assert [%{position: at} | _] = FakeGitLab.state().notes
    assert at["new_line"] == 14

    # `git diff` stands at old 11, new 11 at the removed line, and at old 13, new 14 at
    # the added one.
    assert at["line_range"] == %{
             "start" => %{"line_code" => "#{file}_11_11", "type" => "old", "old_line" => 11},
             "end" => %{"line_code" => "#{file}_13_14", "type" => "new", "new_line" => 14}
           }
  end

  for {version, verdicts} <- [
        {"18.9.0-ee", ["comment", "approve", "request-changes"]},
        {"19.1.2", ["comment", "approve", "request-changes"]},
        {"18.8.4-ee", ["comment", "approve"]},
        {"9.18.0", ["comment", "approve"]},
        {"unknown", ["comment", "approve"]}
      ] do
    @tag version: version
    test "a GitLab #{version} merge request can be reviewed with #{Enum.join(verdicts, ", ")}",
         %{project: project} do
      assert {:ok, detail, _mr} = GitLab.detail(project, 7)
      assert detail["viewerPermissions"]["verdicts"] == unquote(verdicts)
      assert %{"additions" => 3, "deletions" => 1} = detail
      assert GitLab.capabilities(unquote(verdicts))["review"]["verdicts"] == unquote(verdicts)
    end
  end
end

defmodule HalC2.PullRequests.ForgejoActionsTest do
  @moduledoc """
  The MC refuses on Forgejo what the account may not do, whatever a client offered:
  each change reads the repository and the account's standing fresh, against a fake
  Forgejo server signed in as "octocat" with fj's token.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests
  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir
  @api "/api/v1/repos/acme/forge"
  @ref %{"projectId" => "fj", "repository" => "acme/forge", "number" => 7}

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)

    keys = Path.join(dir, "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{"codeberg.org" => %{"type" => "Application", "token" => "t0ken"}}
      })
    )

    fj = Path.join(dir, "fj-cli")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)

    for {key, value} <- [fj_keys_paths: [keys], fj_command: fj] do
      previous = Application.get_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, value)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, key, previous),
          else: Application.delete_env(:hal_c2, key)
      end)
    end

    on_exit(fn -> System.delete_env("HAL_C2_FORGEJO_API_BASE_URL") end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.PullRequests.Refreshes)
    {:ok, nil} = PullRequests.invalidate(%{})
    :ok = HalC2.Shell.subscribe(self())

    repo = Path.join(dir, "forge")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: repo)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://codeberg.org/acme/forge.git), cd: repo)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "fj",
        "title" => "acme/forge",
        "workspaceRoot" => repo
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"fj", _}]}}, HalC2.Test.Wait.ms()
    :ok
  end

  # Serves the repository `repo` (merged over one octocat may push to, or failing when
  # `:unreadable`) and pull request 7 (`pull` merged over one hubot opened), answering every change with success.
  # `routes` adds to them.
  defp serve(repo \\ %{}, pull \\ %{}, routes \\ %{}) do
    {base, log} =
      %{
        "/api/v1/user" => {200, %{"login" => "octocat"}},
        @api =>
          if(repo == :unreadable,
            do: {500, %{"message" => "no"}},
            else: {200, Map.merge(%{"permissions" => %{"pull" => true, "push" => true}}, repo)}
          ),
        "#{@api}/pulls/7" =>
          {200,
           Map.merge(
             %{
               "number" => 7,
               "state" => "open",
               "merged" => false,
               "user" => %{"login" => "hubot"},
               "head" => %{"ref" => "feature", "sha" => "abc"},
               "base" => %{"ref" => "main", "sha" => "def"}
             },
             pull
           )},
        "#{@api}/pulls/7/merge" => {500, %{"message" => "no"}},
        "#{@api}/pulls/7/update" => {200, %{}},
        "#{@api}/issues/7/comments" => {201, %{"id" => 1}},
        "#{@api}/pulls/7/requested_reviewers" => {201, []}
      }
      |> Map.merge(routes)
      |> FakeHttp.start()

    System.put_env("HAL_C2_FORGEJO_API_BASE_URL", base)
    log
  end

  defp reader, do: %{"permissions" => %{"pull" => true, "push" => false}}

  defp changes(log),
    do: for(%{"method" => m} = r <- FakeHttp.requests(log), m != "GET", do: {m, r["path"]})

  defp refused(reply) do
    assert {:error, %{"_tag" => "PullRequestOperationError", "detail" => detail}} = reply
    detail
  end

  test "a merge or branch update by an account that cannot push is refused before Forgejo hears of it" do
    log = serve(reader())

    assert refused(PullRequests.run_action(Map.put(@ref, "action", "merge"))) =~ "merge"

    assert refused(PullRequests.run_action(Map.put(@ref, "action", "update-branch"))) =~
             "write access"

    assert changes(log) == []
  end

  test "a branch is not deleted on a host that does not offer it" do
    log = serve()
    said = refused(PullRequests.run_action(Map.put(@ref, "action", "delete-branch")))
    assert said == "This host cannot delete-branch a change request."
    assert changes(log) == []
  end

  test "a merge method the repository does not allow is refused" do
    log = serve(%{"allow_squash_merge" => false})

    assert refused(
             PullRequests.run_action(
               Map.merge(@ref, %{"action" => "merge", "mergeMethod" => "squash"})
             )
           ) =~ "squash"

    assert changes(log) == []
  end

  test "an archived repository refuses every change" do
    log = serve(%{"archived" => true})

    for reply <- [
          PullRequests.run_action(Map.put(@ref, "action", "close")),
          PullRequests.comment(Map.put(@ref, "body", "Hi")),
          PullRequests.request_reviewers(
            Map.merge(@ref, %{"reviewers" => [%{"kind" => "user", "id" => "x"}]})
          )
        ],
        do: assert(refused(reply) =~ "archived")

    assert changes(log) == []
  end

  test "a locked conversation refuses a comment from an account that cannot push" do
    log = serve(reader(), %{"is_locked" => true})
    assert refused(PullRequests.comment(Map.put(@ref, "body", "Hi"))) =~ "locked"
    assert changes(log) == []
  end

  test "a rebase update is refused where the repository allows only merging the target in" do
    log = serve()

    assert refused(
             PullRequests.run_action(
               Map.merge(@ref, %{"action" => "update-branch", "updateMethod" => "rebase"})
             )
           ) =~ "rebase"

    assert {:ok, nil} =
             PullRequests.run_action(
               Map.merge(@ref, %{"action" => "update-branch", "updateMethod" => "merge"})
             )

    assert [%{"query" => "style=merge"}] =
             for(%{"method" => "POST"} = r <- FakeHttp.requests(log), do: r)
  end

  test "the author who cannot push may take back a review request, but not approve their own" do
    log = serve(reader(), %{"user" => %{"login" => "octocat"}})

    assert {:ok, nil} =
             PullRequests.request_reviewers(
               Map.merge(@ref, %{
                 "reviewers" => [%{"kind" => "user", "id" => "ann"}],
                 "requested" => false
               })
             )

    assert [%{"body" => body}] =
             for(%{"method" => "DELETE"} = r <- FakeHttp.requests(log), do: r)

    assert JSON.decode!(body) == %{"reviewers" => ["ann"], "team_reviewers" => []}

    assert refused(PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "approve"}))) =~
             "own"
  end

  test "a pull request whose repository cannot be read is shown offering nothing" do
    log = serve(:unreadable)

    assert {:ok, detail} = PullRequests.detail(@ref)
    assert detail["viewerPermissions"]["actions"] == []
    refute detail["viewerPermissions"]["comment"]
    assert Enum.all?(Map.values(detail["mergeCapabilities"]), &(&1 == false))

    assert {:error, %{"_tag" => "PullRequestOperationError"}} =
             PullRequests.run_action(Map.put(@ref, "action", "close"))

    assert changes(log) == []
  end

  test "a merge Forgejo refuses, with no branch to delete, is an error and is not re-read" do
    log = serve()
    assert {:error, _} = PullRequests.run_action(Map.put(@ref, "action", "merge"))
    assert changes(log) == [{"POST", "#{@api}/pulls/7/merge"}]

    reads =
      for %{"method" => "GET", "path" => "#{@api}/pulls/7"} = r <- FakeHttp.requests(log), do: r

    assert length(reads) == 1
  end

  test "reviewers are suggested once each, those asked first, never the author" do
    user = &%{"login" => &1, "full_name" => &2}

    log =
      serve(
        %{},
        %{
          "requested_reviewers" => [user.("gone", ""), user.("mona", "Mona L")],
          "requested_reviewers_teams" => [%{"id" => 3, "name" => "core"}]
        },
        %{
          "#{@api}/assignees" =>
            {200, [user.("hubot", ""), user.("mona", "Mona L"), user.("octo", "Octavia")]}
        }
      )

    ids = fn {:ok, list} ->
      refute list["truncated"]
      for c <- list["candidates"], do: {c["kind"], c["id"], c["isRequested"]}
    end

    assert ids.(PullRequests.reviewer_candidates(@ref)) == [
             {"user", "gone", true},
             {"user", "mona", true},
             {"team", "core", true},
             {"user", "octo", false}
           ]

    # The assignees are one unpaged answer, asked for once.
    assert [_] = for(%{"path" => @api <> "/assignees"} = r <- FakeHttp.requests(log), do: r)

    assert ids.(PullRequests.reviewer_candidates(Map.put(@ref, "query", "OCTAV"))) ==
             [{"user", "octo", false}]
  end

  describe "labels" do
    @tax %{"id" => 1, "name" => "tax", "color" => "ff0000", "description" => ""}
    @odd %{"id" => 2, "name" => "../a%2F", "color" => "00ff00", "description" => "Odd"}
    @shared %{"id" => 9, "name" => "org-wide", "color" => "0000ff", "description" => ""}
    @old %{"id" => 5, "name" => "legacy", "color" => "", "description" => ""}
    @labels %{
      (@api <> "/labels") => {200, [@tax, @odd]},
      "/api/v1/orgs/acme/labels" => {200, [@shared]},
      (@api <> "/issues/7/labels") => {200, []}
    }

    defp set(labels, applied),
      do: PullRequests.set_labels(Map.merge(@ref, %{"labels" => labels, "applied" => applied}))

    test "are the repository's and the organization's, after an applied one neither has" do
      serve(%{}, %{"labels" => [@old, @tax]}, @labels)
      assert {:ok, list} = PullRequests.label_candidates(@ref)

      assert for(l <- list["candidates"], do: {l["name"], l["isApplied"]}) ==
               [{"legacy", true}, {"tax", true}, {"../a%2F", false}, {"org-wide", false}]

      refute list["truncated"]
    end

    test "are still listed for an owner that is a person, who has no organization" do
      serve(%{}, %{}, Map.delete(@labels, "/api/v1/orgs/acme/labels"))
      assert {:ok, list} = PullRequests.label_candidates(@ref)
      assert for(l <- list["candidates"], do: l["name"]) == ["tax", "../a%2F"]
    end

    test "of the same name in both lists are one entry, taken off whichever is worn" do
      twin = %{@shared | "name" => "tax"}
      labels = %{@labels | "/api/v1/orgs/acme/labels" => {200, [@shared, twin]}}
      off = %{(@api <> "/issues/7/labels/9") => {200, %{}}}
      log = serve(%{}, %{"labels" => [twin]}, Map.merge(labels, off))

      assert {:ok, list} = PullRequests.label_candidates(@ref)

      assert for(l <- list["candidates"], do: {l["name"], l["color"], l["isApplied"]}) ==
               [
                 {"tax", "ff0000", true},
                 {"../a%2F", "00ff00", false},
                 {"org-wide", "0000ff", false}
               ]

      assert {:ok, nil} = set(["tax"], false)
      assert changes(log) == [{"DELETE", "#{@api}/issues/7/labels/9"}]
    end

    test "are read of the owner where the server is mounted at a path", %{tmp_dir: dir} do
      login = [%{"name" => "f", "url" => "https://git.example/forgejo", "user" => "octocat"}]
      log = Path.join(dir, "tea.log")
      tea = Path.join(dir, "tea")

      File.write!(tea, """
      #!/bin/sh
      if [ "$1 $2" = "login list" ]; then echo '#{JSON.encode!(login)}'; exit 0; fi
      for url; do :; done
      echo "$url" >> '#{log}'
      echo 'HTTP/1.1 200 OK' >&2
      case "$url" in
        */pulls/7) echo '{"number":7,"labels":[]}' ;;
        */orgs/acme/labels*) echo '#{JSON.encode!([@shared])}' ;;
        */labels*) echo '#{JSON.encode!([@tax])}' ;;
      esac
      """)

      File.chmod!(tea, 0o755)
      previous = Application.get_env(:hal_c2, :tea_command)
      Application.put_env(:hal_c2, :tea_command, tea)
      on_exit(fn -> Application.put_env(:hal_c2, :tea_command, previous) end)

      ctx = %{
        cwd: dir,
        remote_url: "https://git.example/forgejo/acme/forge.git",
        repository: "forgejo/acme/forge",
        number: 7
      }

      assert {:ok, list} = PullRequests.Forgejo.label_candidates(ctx)
      assert for(l <- list["candidates"], do: l["name"]) == ["tax", "org-wide"]
      refute File.read!(log) =~ "orgs/forgejo/"
    end

    test "are added to those there, by id" do
      log = serve(%{}, %{"labels" => [@old]}, @labels)
      assert {:ok, nil} = set(["../a%2F", "org-wide"], true)
      assert changes(log) == [{"POST", "#{@api}/issues/7/labels"}]
      assert [body] = for(%{"method" => "POST", "body" => b} <- FakeHttp.requests(log), do: b)
      assert JSON.decode!(body) == %{"labels" => [2, 9]}
    end

    test "change nothing when one of them does not exist" do
      log = serve(%{}, %{}, @labels)
      assert refused(set(["tax", "nope"], true)) =~ "could not be found"
      assert changes(log) == []
    end

    test "come off by id, one already gone being nothing to do" do
      log =
        serve(
          %{},
          %{"labels" => [@tax, @odd, @old]},
          Map.merge(@labels, %{
            # Somebody took it off since the read.
            (@api <> "/issues/7/labels/1") => {404, %{"message" => "gone"}},
            (@api <> "/issues/7/labels/2") => {200, %{}}
          })
        )

      assert {:ok, nil} = set(["tax", "../a%2F", "never-there"], false)

      assert changes(log) ==
               for(id <- [1, 2], do: {"DELETE", "#{@api}/issues/7/labels/#{id}"})
    end

    test "are refused to an account that cannot push" do
      log = serve(reader(), %{"labels" => [@tax]}, @labels)
      assert refused(PullRequests.label_candidates(@ref)) =~ "change its labels"
      assert refused(set(["tax"], true)) =~ "change its labels"
      assert refused(set(["tax"], false)) =~ "change its labels"
      assert changes(log) == []
    end
  end
end

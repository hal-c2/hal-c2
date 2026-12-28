defmodule HalC2.SourceControl.MergeRequestsTest do
  @moduledoc """
  Where a checkout's branch opens its GitLab merge request, and which open one it already
  has. `glab` is the fake CLI (`test/support/fake_gh.py`), answering as
  https://docs.gitlab.com/api/projects/ and https://docs.gitlab.com/api/merge_requests/
  have it.
  """
  use ExUnit.Case, async: false

  alias HalC2.GitActions
  alias HalC2.Test.Env

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)
  @writer Path.expand("../../support/fake_text_cli.py", __DIR__)
  @upstream %{"id" => 10, "path_with_namespace" => "acme/shop"}
  @fork %{
    "id" => 20,
    "path_with_namespace" => "sam/shop",
    "mr_default_target_self" => false,
    "forked_from_project" => @upstream
  }

  setup %{tmp_dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake, glab)
    Env.put_app(:glab_command, glab)
    Env.put_app(:text_claude_command, @writer)
    Env.put_system("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    Env.put_system("FAKE_GH_LOG", Path.join(dir, "calls.jsonl"))
    Env.put_system("FAKE_TEXT_LOG", Path.join(dir, "writer.jsonl"))
    Env.put_system("GLAB_CONFIG_DIR", dir)

    repo = Path.join(dir, "repo")
    git!(dir, ["init", "-q", "-b", "main", repo])
    git!(repo, ~w(config user.name t))
    git!(repo, ~w(config user.email t@t))
    commit!(repo, "a.txt")
    %{repo: repo}
  end

  test "a fork's branch opens its merge request in the project of the upstream remote", context do
    remotes!(context, origin: "sam/shop", upstream: "acme/shop")
    # What the fork itself says of its merge requests is not asked: the remote does.
    fork = %{@fork | "mr_default_target_self" => true}
    glab!(context, project("sam/shop", fork) ++ project("acme/shop", @upstream) ++ mrs([]))

    assert %{"status" => "created", "number" => 43} = open!(context)
    assert {"projects/20/merge_requests", %{"target_project_id" => 10}} = posted(context)
  end

  test "a branch of the project itself opens one there", context do
    remotes!(context, origin: "acme/shop")
    glab!(context, project("acme/shop", @upstream) ++ mrs([]))

    assert %{"status" => "created", "number" => 43} = open!(context)

    assert {"projects/10/merge_requests",
            %{
              "target_project_id" => 10,
              "source_branch" => "feature/tax",
              "target_branch" => "main"
            }} = posted(context)
  end

  test "a fork set to take its own merge requests takes them", context do
    remotes!(context, origin: "sam/shop")
    fork = %{@fork | "mr_default_target_self" => true}
    glab!(context, project("sam/shop", fork) ++ mrs([], 20))

    assert %{"status" => "created"} = open!(context)
    assert {"projects/20/merge_requests", %{"target_project_id" => 20}} = posted(context)
  end

  test "the fork's own open merge request is taken, not another fork's of the same branch",
       context do
    remotes!(context, origin: "sam/shop")
    glab!(context, project("sam/shop", @fork) ++ mrs([mr(41, 30), mr(42, 20)]))

    assert %{"status" => "opened_existing", "number" => 42, "baseBranch" => "main"} =
             open!(context)

    assert posted(context) == nil
  end

  test "nothing is opened while GitLab cannot say where or whether there is one", context do
    remotes!(context, origin: "sam/shop")

    glab!(context, [
      rule(["projects/sam%2Fshop"], %{"stderr" => "glab: 500 (HTTP 500)", "exit" => 1})
    ])

    assert {:error, "GitLab could not create the MR" <> _} = create(context)

    glab!(
      context,
      project("sam/shop", @fork) ++
        [rule(["state=opened"], %{"stderr" => "glab: 500 (HTTP 500)", "exit" => 1})]
    )

    assert {:error, "GitLab could not create the MR" <> _} = create(context)
    assert posted(context) == nil
  end

  test "one GitLab opened without saying where is reported as opened", context do
    remotes!(context, origin: "sam/shop")
    answer = rule(["--method POST"], %{"stdout" => %{}})
    glab!(context, [answer] ++ project("sam/shop", @fork) ++ mrs([]))

    assert %{"status" => "created", "headBranch" => "feature/tax"} = pr = open!(context)
    refute Map.has_key?(pr, "url")
  end

  test "GitLab's own reason is given when it refuses the merge request", context do
    remotes!(context, origin: "sam/shop")
    refusal = "glab: Another open merge request already exists (HTTP 409)"

    glab!(
      context,
      [rule(["--method POST"], %{"stderr" => refusal, "exit" => 1})] ++
        project("sam/shop", @fork) ++ mrs([])
    )

    assert {:error, message} = create(context)
    assert message =~ "Another open merge request already exists"
  end

  test "the base branch of a project is not pushed for a merge request into itself", context do
    remotes!(context, origin: "acme/shop")
    git!(context.repo, ~w(checkout -q main))
    commit!(context.repo, "b.txt")
    glab!(context, project("acme/shop", @upstream) ++ mrs([]))

    assert {:error, "main is the base branch" <> _} = create(context)
    assert posted(context) == nil
  end

  # --- helpers ---------------------------------------------------------------------

  defp open!(context) do
    assert {:ok, %{"pr" => pr}} = create(context)
    pr
  end

  defp create(%{repo: repo}) do
    GitActions.run(%{"actionId" => "a1", "cwd" => repo, "action" => "create_pr"}, fn _ -> :ok end)
  end

  # Bare repositories on gitlab.com, in the test's own folder, and a branch with one
  # commit to send.
  defp remotes!(%{repo: repo, tmp_dir: dir}, remotes) do
    for {name, path} <- remotes do
      bare = Path.join(dir, "#{name}.git")
      url = "https://gitlab.com/#{path}.git"
      git!(dir, ["clone", "-q", "--bare", repo, bare])
      git!(repo, ["config", "url.#{bare}.insteadOf", url])
      git!(repo, ["remote", "add", to_string(name), url])
      git!(repo, ["fetch", "-q", to_string(name)])
    end

    git!(repo, ~w(branch -q --set-upstream-to=origin/main main))
    git!(repo, ~w(checkout -q --no-track -b feature/tax))
    commit!(repo, "tax.txt")
  end

  defp glab!(%{tmp_dir: dir}, rules) do
    posts =
      for id <- [10, 20],
          do: rule(["--method POST", "projects/#{id}/merge_requests"], %{"stdout" => mr(43, id)})

    File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules ++ posts))
  end

  defp project(path, answer),
    do: [rule(["projects/#{String.replace(path, "/", "%2F")}"], %{"stdout" => answer})]

  # The open merge requests into the project `target`.
  defp mrs(found, target \\ 10),
    do: [rule(["projects/#{target}/merge_requests?state=opened"], %{"stdout" => found})]

  defp rule(args, answer), do: Map.merge(%{"cmd" => "glab", "args" => args}, answer)

  defp mr(number, source) do
    %{
      "iid" => number,
      "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/#{number}",
      "title" => "Charge tax",
      "source_branch" => "feature/tax",
      "target_branch" => "main",
      "source_project_id" => source
    }
  end

  # The one merge request posted, as its path and body, or nil.
  defp posted(%{tmp_dir: dir}) do
    calls =
      for line <-
            dir |> Path.join("calls.jsonl") |> File.read!() |> String.split("\n", trim: true),
          %{"args" => args} = call = JSON.decode!(line),
          "POST" in args,
          do: {Enum.at(args, 1), JSON.decode!(call["stdin"])}

    case calls do
      [] -> nil
      [one] -> one
    end
  end

  defp commit!(repo, name) do
    File.write!(Path.join(repo, name), "#{name}\n")
    git!(repo, ["add", name])
    git!(repo, ["commit", "-q", "-m", "Add #{name}"])
  end

  defp git!(cwd, args) do
    {out, status} =
      System.cmd("git", args,
        cd: cwd,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    assert status == 0, out
    out
  end
end

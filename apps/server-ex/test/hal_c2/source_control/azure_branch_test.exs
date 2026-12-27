defmodule HalC2.SourceControl.AzureBranchTest do
  @moduledoc """
  A branch's Azure DevOps pull request (`HalC2.SourceControl.ChangeRequests.for_branch/4`)
  is the one from the repository the branch is in, however its remote spells it. `az` is
  the fake CLI (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.SourceControl.ChangeRequests
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)

  setup %{tmp_dir: dir} do
    az = Path.join(dir, "az")
    File.ln_s!(@fake, az)
    World.put_app_env(:az_command, az)

    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), do: {name, System.get_env(name)}

    on_exit(fn ->
      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))

    forks = [
      pr(9, %{"repository" => %{"name" => "web-eve"}}),
      pr(8, %{"repository" => %{"name" => "Web-Kim", "project" => %{"name" => "Shop"}}}),
      pr(7, %{"name" => "refs/heads/tax"}),
      pr(5, nil)
    ]

    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([%{"args" => ["repos pr list", "--source-branch tax"], "stdout" => forks}])
    )
  end

  defp pr(number, fork) do
    %{
      "pullRequestId" => number,
      "title" => "Tax",
      "status" => "active",
      "sourceRefName" => "refs/heads/tax",
      "targetRefName" => "refs/heads/main",
      "repository" => %{"webUrl" => "https://dev.azure.com/acme/shop/_git/web"},
      "forkSource" => fork
    }
  end

  @shop %{kind: "azure-devops", host: "dev.azure.com", repository: "acme/shop/_git/web"}

  defp number(dir, head, remote \\ @shop) do
    with %{"number" => number} <- ChangeRequests.for_branch(dir, remote, "tax", head: head),
         do: number
  end

  test "the repository's own branch has the one from no fork", %{tmp_dir: dir} do
    assert number(dir, nil) == 5
    assert number(dir, %{cross?: false, repository: "acme/shop/_git/web"}) == 5
    # The same repository over SSH, which reads as another path.
    assert number(dir, %{cross?: true, repository: "v3/acme/shop/web"}) == 5
  end

  # CodeRabbit on #4256: the branch's path was read by the listed remote's host, where
  # `acme` is no organization but the project.
  test "the repository's own branch on Azure's other host has the one from no fork",
       %{tmp_dir: dir} do
    git = &HalC2.Test.Mc.World.git!(dir, &1)
    legacy = "https://acme.visualstudio.com/web/_git/web"
    git.(~w(init -q -b main))
    git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
    git.(["remote", "add", "origin", legacy])
    git.(["remote", "add", "modern", "https://dev.azure.com/acme/_git/web"])
    git.(~w(update-ref refs/remotes/modern/tax HEAD))
    git.(~w(branch -q --track tax modern/tax))

    remote = HalC2.PullRequests.parse_remote(legacy)
    head = HalC2.PullRequests.Head.context(dir, "tax")
    assert %{cross?: true, host: "dev.azure.com", repository: "acme/_git/web"} = head
    assert number(dir, head, remote) == 5

    assert number(dir, %{head | repository: "acme/web/_git/web"}, remote) == 5
    assert number(dir, %{head | repository: "acme/shop/_git/web"}, remote) == nil
  end

  test "a fork's branch has the one that names the fork", %{tmp_dir: dir} do
    assert number(dir, %{cross?: true, repository: "acme/shop/_git/web-kim"}) == 8
    assert number(dir, %{cross?: true, repository: "v3/acme/shop/web-kim"}) == 8
    assert number(dir, %{cross?: true, repository: "acme/shop/_git/web-eve"}) == 9
    assert number(dir, %{cross?: true, repository: "acme/other/_git/web-kim"}) == nil
    assert number(dir, %{cross?: true, repository: "acme/shop/_git/web-lee"}) == nil
  end
end

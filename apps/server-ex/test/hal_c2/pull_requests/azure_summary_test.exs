defmodule HalC2.PullRequests.AzureSummaryTest do
  @moduledoc """
  What a watch of an Azure DevOps pull request is told when `az` cannot read it: a
  repository or project Azure keeps from this account is a refusal that names Azure and
  what it said, and anything else, a missing pull request included, is a failed read.
  `az` is the fake CLI (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Azure

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@fake, Path.join(bin, "az"))
    previous = Application.get_env(:hal_c2, :az_command)
    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), into: %{}, do: {name, System.get_env(name)}

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :az_command, previous),
        else: Application.delete_env(:hal_c2, :az_command)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Application.put_env(:hal_c2, :az_command, Path.join(bin, "az"))
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))
    %{project: %{host: "dev.azure.com", repository: "acme/shop/_git/web", root: dir}}
  end

  defp az_fails(dir, stderr) do
    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([
        %{"cmd" => "az", "args" => ["repos pr show", "--id 42"], "stderr" => stderr, "exit" => 1}
      ])
    )
  end

  test "a repository or project Azure keeps from this account is refused",
       %{tmp_dir: dir, project: project} do
    for said <- [
          "TF401019: The Git repository with name or identifier web does not exist or you do not have permissions for the operation you are attempting.",
          "VS800075: The project with id 'vstfs:///Classification/TeamProject/1' does not exist, or you do not have permission to access it.",
          "TF401027: You need the Git 'GenericRead' permission to perform this action."
        ] do
      az_fails(dir, "ERROR: " <> said)
      assert {:error, {:forbidden, message}} = Azure.summary(project, 42)
      assert message =~ "Azure DevOps refused access to pull request 42"
      assert message =~ said
    end
  end

  test "a pull request Azure does not have, or the sign-in refused, is a failed read",
       %{tmp_dir: dir, project: project} do
    az_fails(dir, "ERROR: TF401180: The requested pull request was not found.")
    assert {:error, reason} = Azure.summary(project, 42)
    refute reason == :forbidden

    az_fails(dir, "ERROR: Please run az login to setup account.")
    assert Azure.summary(project, 42) == {:error, :unauthenticated}
  end
end

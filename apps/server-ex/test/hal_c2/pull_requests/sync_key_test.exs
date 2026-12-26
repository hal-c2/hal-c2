defmodule HalC2.PullRequests.SyncKeyTest do
  @moduledoc """
  `HalC2.PullRequests.sync_key/2` over a given checkout: the examples of
  `features/mc/orchestration/pull-request-links.feature` (a reference tied to
  a checkout), without an MC running.
  """

  use ExUnit.Case, async: true

  alias HalC2.PullRequests

  # The missing-table branch itself is covered where the table can be taken
  # away (`HalC2.ShellRestartTest`); here, an unknown project is not identified.
  test "a reference whose project is not known is not identified" do
    assert PullRequests.sync_key(%{
             "projectId" => "no-such-project",
             "repository" => "acme/web",
             "number" => 7
           }) == nil
  end

  @github %{host: "github.com", repository: "acme/app", kind: "github"}
  @azure %{host: "dev.azure.com", repository: "org/project/_git/web", kind: "azure-devops"}

  test "a GitHub checkout lends its host, and a named host wins" do
    assert PullRequests.sync_key(%{"repository" => "acme/web", "number" => 7}, @github) ==
             %{"host" => "github.com", "repository" => "acme/web", "number" => 7}

    assert PullRequests.sync_key(
             %{"repository" => "acme/web", "number" => 7, "host" => "gitlab.com"},
             @github
           ) == %{"host" => "gitlab.com", "repository" => "acme/web", "number" => 7}
  end

  test "an Azure DevOps bare name keys the checkout's own repository, and nothing else" do
    assert PullRequests.sync_key(%{"repository" => "web", "number" => 7}, @azure) ==
             %{"host" => "dev.azure.com", "repository" => "org/project/_git/web", "number" => 7}

    assert PullRequests.sync_key(%{"repository" => "other", "number" => 7}, @azure) == nil

    assert PullRequests.sync_key(
             %{"repository" => "web", "number" => 7, "host" => "unrelated.test"},
             @azure
           ) == nil

    for host <- ["org.visualstudio.com", "ssh.dev.azure.com", "vs-ssh.visualstudio.com"] do
      assert PullRequests.sync_key(
               %{"repository" => "web", "number" => 7, "host" => host},
               @azure
             ) ==
               %{"host" => "dev.azure.com", "repository" => "org/project/_git/web", "number" => 7},
             "host: #{host}"
    end
  end

  test "an Azure DevOps bare name with a space keys its repository" do
    identity = PullRequests.parse_remote("https://dev.azure.com/org/project/_git/My%20Repo")

    assert %{"repository" => "org/project/_git/my%20repo"} =
             PullRequests.sync_key(%{"repository" => "My Repo", "number" => 7}, identity)
  end

  test "every spelling of an Azure DevOps remote names the same pull request" do
    for remote <- [
          "https://dev.azure.com/org/project/_git/web",
          "git@ssh.dev.azure.com:v3/org/project/web",
          "org@vs-ssh.visualstudio.com:v3/org/project/web",
          "https://org.visualstudio.com/defaultcollection/project/_git/web"
        ] do
      identity = PullRequests.parse_remote(remote)

      assert PullRequests.sync_key(%{"repository" => "web", "number" => 7}, identity) ==
               %{
                 "host" => "dev.azure.com",
                 "repository" => "org/project/_git/web",
                 "number" => 7
               },
             "remote: #{remote}"
    end
  end

  test "an Azure DevOps Server bare name keys its checkout's repository on the server's port" do
    remote = "https://devops.acme.test:8443/tfs/acme/shop/_git/web"
    identity = remote |> PullRequests.parse_remote() |> Map.put(:remote_url, remote)

    assert PullRequests.sync_key(%{"repository" => "web", "number" => 7}, identity) ==
             %{
               "host" => "devops.acme.test:8443",
               "repository" => "tfs/acme/shop/_git/web",
               "number" => 7
             }

    assert PullRequests.sync_key(%{"repository" => "other", "number" => 7}, identity) == nil
  end
end

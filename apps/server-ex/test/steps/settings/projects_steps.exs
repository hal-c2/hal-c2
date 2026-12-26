defmodule HalC2.Steps.Settings.Projects do
  @moduledoc """
  The background of `features/settings/projects.feature` on the MC: this VM is "laptop",
  and "server" is a peer running the whole MC in the same cluster. Starting a project from
  a name is in `HalC2.Steps.Files.NewProjects`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step "the user has the project {string} with checkouts on {string} and {string}",
       %{args: [title, _laptop, _server]} = context do
    {mc, peer} = Mc.cluster(context.mc)
    context = Map.merge(context, %{mc: mc, peer: peer, clients: %{}})

    {:ok, _} =
      :erpc.call(peer.name, HalC2.Projects, :mutate, [
        %{
          "type" => "project.create",
          "projectId" => World.slug(title) <> "-on-server",
          "title" => title,
          "workspaceRoot" => World.git_repo(context, "server-checkout")
        }
      ])

    World.create_project(context, title)
  end

  step "both environments are connected", context do
    for environment <- [context.mc.environment, context.peer.environment], reduce: context do
      context ->
        there = put_in(context.mc.environment, environment)
        {reply, there} = World.call(there, "server.getSettings")
        assert {:ok, _} = reply
        put_in(there.mc.environment, context.mc.environment)
    end
  end
end

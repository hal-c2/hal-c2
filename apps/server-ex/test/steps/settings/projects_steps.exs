defmodule HalC2.Steps.Settings.Projects do
  @moduledoc """
  The background of `features/settings/projects.feature` on the MC: this VM is "laptop",
  and "server" is a peer running the whole MC in the same cluster. Starting a project from
  a name is in `HalC2.Steps.Files.NewProjects`.

  Pins and archives of the panel's projects: what a picker or Settings shows is the
  client's, drawn from the rows checked here.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @model %{"instanceId" => "codex", "model" => "gpt-5.4"}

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

    context |> Map.put(:projects_panel, true) |> World.create_project(title)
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

  step "the user archives {string} in Settings > Projects", %{args: [title]} = context do
    context = World.create_project(context, title)
    %{id: id, root: root} = World.project(context, title)
    File.write!(Path.join(root, "notes.txt"), "keep me")
    context = context |> World.create_thread("Fix login", title) |> watch()

    {_, context} =
      update(context, title, %{"title" => title, "defaultModelSelection" => @model})

    before = World.await_row(id, &(&1["defaultModelSelection"] == @model))
    {_, context} = update(context, title, %{"archived" => true})
    Map.merge(context, %{panel_project: title, before: before})
  end

  step "{string} is no longer offered in the project pickers", %{args: [title]} = context do
    # A picker leaves out the rows that say they are archived.
    id = World.project(context, title).id
    {_row, context} = await_project(context, id, &is_binary(&1["archivedAt"]))
    context
  end

  step "its threads, settings and files are kept", context do
    %{id: id, root: root} = World.project(context, context.panel_project)
    row = World.await_row(id, &(&1["archivedAt"] != nil))
    assert Map.delete(row, "archivedAt") == context.before

    thread = World.thread(context, "Fix login")
    assert thread["projectId"] == id
    assert thread["archivedAt"] == nil and thread["deletedAt"] == nil
    assert World.row(context, "Fix login")["projectId"] == id
    assert File.read!(Path.join(root, "notes.txt")) == "keep me"
    context
  end

  step "Settings lists {string} marked {string}, with {string} on its page",
       %{args: [title, "Archived", "Unarchive"]} = context do
    id = World.project(context, title).id

    # A client that connects now is sent the archived project too, and can bring it back.
    {row, context} = context |> watch() |> await_project(id, & &1)
    assert is_binary(row["archivedAt"])
    {_, context} = update(context, title, %{"archived" => false})
    {row, context} = await_project(context, id, &(&1["archivedAt"] == nil))
    assert row == context.before
    context
  end

  step "the user adds the folder of {string} as a project from the command palette, the phone or the desktop",
       %{args: [title]} = context do
    %{id: id, root: root} = World.project(context, title)

    # Each of them sends the same request.
    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.create",
        "projectId" => "another-id",
        "title" => "Another name",
        "workspaceRoot" => root
      })

    # It opens the project that has the folder, instead of adding it twice.
    assert {:error, _, %{"projectId" => ^id}} = reply
    context
  end

  step "{string} is no longer archived", %{args: [title]} = context do
    %{id: id} = World.project(context, title)
    row = World.await_row(id, &(&1["archivedAt"] == nil))
    assert %{"title" => ^title, "deletedAt" => nil} = Map.put_new(row, "deletedAt", nil)
    assert HalC2.Shell.row(node(), "another-id") == nil
    context
  end

  step "an agent updates {string} through the HAL-C2 project tool with pinned and archived set",
       %{args: [title]} = context do
    # The project tools take calls from a running turn.
    context =
      context
      |> World.create_project(title)
      |> World.create_thread("Tidy up", title)
      |> World.working_thread("Tidy up")

    assert {:ok, _} =
             World.mcp_tool(context, "Tidy up", "hal_c2_project_update", %{
               "projectId" => World.project(context, title).id,
               "pinned" => true,
               "archived" => true
             })

    context
  end

  step "{string} is pinned and archived", %{args: [title]} = context do
    id = World.project(context, title).id
    World.await_row(id, &(is_binary(&1["pinnedAt"]) and is_binary(&1["archivedAt"])))
    context
  end

  @doc "`\"api\" is archived` of the panel's scenarios, where the name is a project's."
  def archived(context, title) do
    context = World.create_project(context, title)
    {_, context} = update(context, title, %{"archived" => true})
    World.await_row(World.project(context, title).id, &is_binary(&1["archivedAt"]))
    context
  end

  defp update(context, title, change) do
    World.call!(
      context,
      "projects.mutate",
      Map.merge(change, %{
        "type" => "project.update",
        "projectId" => World.project(context, title).id
      })
    )
  end

  # A client that holds the projects it was sent (`watched`) as the sidebar does.
  defp watch(context) do
    client = Mc.connect(context.mc) |> Mc.sub(91, %{"type" => "shell"})
    {snapshot, client} = Mc.await(client, &(&1["t"] == "shell" and &1["id"] == 91))
    rows = for [_mc, id, "project", row] <- snapshot["rows"], into: %{}, do: {id, row}
    Map.merge(context, %{watcher: client, watched: rows})
  end

  defp await_project(context, id, fun) do
    row = context.watched[id]

    if row && fun.(row) do
      {row, context}
    else
      {frame, client} = Mc.await(context.watcher, &(&1["t"] == "shell.rows"), 10_000)
      rows = for [id, "project", row] <- frame["rows"], into: %{}, do: {id, row}

      await_project(
        %{context | watcher: client, watched: Map.merge(context.watched, rows)},
        id,
        fun
      )
    end
  end
end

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

  # --- pins and archives as a client draws its pickers and folders from them -----------

  step "the projects {string}, {string} and {string}", %{args: titles} = context do
    # The Background has made "shop".
    context =
      for title <- titles, context[:projects][title] == nil, reduce: context do
        context -> World.create_project(context, title)
      end

    {_, context} = context |> watch() |> await_project("shop-on-server", & &1)
    Map.put(context, :sent, as_ordered(context.watched))
  end

  # threads/settle.feature pins the thread "Ship checkout" with the same words.
  step ~r/^the user pins "(?<title>web)"$/, %{args: [title]} = context do
    {_, context} = update(context, title, %{"pinned" => true})
    context
  end

  step "{string} is listed first in the sidebar's project filter, the new thread's project choice, the command palette and scheduled tasks",
       %{args: [title]} = context do
    # Each of them puts first the rows that say they are pinned: this one, and no other.
    id = World.project(context, title).id
    {_row, context} = await_project(context, id, &is_binary(&1["pinnedAt"]))
    assert pinned(context.watched) == [id]

    # So does a client that connects now.
    context = watch(context)
    assert pinned(context.watched) == [id]
    Map.put(context, :panel_project, title)
  end

  step "the other projects keep the user's project order", context do
    # A client orders them by its own list, or by the times and titles in these rows. The
    # pin changes nothing it goes by, in the others' or in the pinned one's.
    id = World.project(context, context.panel_project).id
    now = as_ordered(context.watched)
    assert Enum.sort(Map.keys(now)) == ["api", "shop", "shop-on-server", "web"]
    assert is_binary(now[id]["pinnedAt"])
    assert Map.put(now, id, Map.delete(now[id], "pinnedAt")) == context.sent
    context
  end

  step "{string} is pinned and has no active threads", %{args: [title]} = context do
    context = World.create_project(context, title)
    id = World.project(context, title).id
    assert HalC2.Shell.query(mc: :local, kind: "thread") == []
    {_, context} = update(context, title, %{"pinned" => true})
    World.await_row(id, &is_binary(&1["pinnedAt"]))
    Map.put(context, :panel_project, title)
  end

  step "{string} is archived and has an active thread", %{args: [title]} = context do
    context = context |> World.create_project(title) |> World.create_thread("Fix login", title)
    context |> archived(title) |> Map.put(:panel_project, title)
  end

  # What a client that connects now draws its sidebar from.
  step "the user looks at the sidebar", context do
    {_, context} = context |> watch() |> await_project("shop-on-server", & &1)
    context
  end

  step "{string} has a folder above the other projects, with its new-thread button",
       %{args: [title]} = context do
    id = World.project(context, title).id
    assert pinned(context.watched) == [id]
    assert archived(context.watched) == []
    refute Enum.any?(context.watched_threads, fn {_, thread} -> thread["projectId"] == id end)

    # The button starts a thread in it.
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.create",
        "threadId" => "from-the-folder",
        "projectId" => id,
        "title" => "New thread",
        "modelSelection" => @model
      })

    assert World.await_row("from-the-folder", & &1)["projectId"] == id
    context
  end

  step "the user can pin or unpin a folder from its menu", context do
    id = World.project(context, context.panel_project).id
    {_, context} = update(context, context.panel_project, %{"pinned" => false})
    {_, context} = await_project(context, id, &(&1["pinnedAt"] == nil))
    {_, context} = update(context, context.panel_project, %{"pinned" => true})
    {_, context} = await_project(context, id, &is_binary(&1["pinnedAt"]))
    context
  end

  step "{string} has a folder below the open projects", %{args: [title]} = context do
    # The folder is there for the thread, and below for the project's archive.
    id = World.project(context, title).id
    assert archived(context.watched) == [id]
    assert map_size(context.watched) == 3

    assert [thread] = for({_, %{"projectId" => ^id} = row} <- context.watched_threads, do: row)
    assert %{"title" => "Fix login"} = thread
    assert thread["archivedAt"] == nil and thread["settledAt"] == nil
    context
  end

  # Every place asks for it the same way.
  step ~r/^the user pins "(?<title>[^"]+)" from (?<where>its row in a new thread's project choice|the new-thread project list, with mod\+shift\+p on the highlighted row|the command palette|the sidebar's project filter|Settings > Projects)$/,
       %{args: [title, _where]} = context do
    context = World.create_project(context, title)
    {_, context} = context |> watch() |> await_project("shop-on-server", & &1)
    context = Map.merge(context, %{panel_project: title, sent: as_ordered(context.watched)})
    {_, context} = update(context, title, %{"pinned" => true})
    context
  end

  step "the same place unpins it", context do
    id = World.project(context, context.panel_project).id
    {_, context} = update(context, context.panel_project, %{"pinned" => false})
    {_, context} = await_project(context, id, &(&1["pinnedAt"] == nil))
    assert as_ordered(context.watched) == context.sent
    context
  end

  step "{string} has checkouts on {string} and {string}",
       %{args: [title, "laptop", "server"]} = context do
    # One repository: the clients group the checkouts of a project by its remote.
    remote = "https://github.com/acme/#{World.slug(title)}.git"
    %{id: id, root: root} = World.project(context, title)
    there = World.slug(title) <> "-on-server"
    {%{"workspaceRoot" => root_there}, context} = context |> watch() |> await_project(there, & &1)
    for root <- [root, root_there], do: World.git!(root, ["remote", "add", "origin", remote])
    :ok = HalC2.Projects.identify_repository(id)
    :ok = :erpc.call(context.peer.name, HalC2.Projects, :identify_repository, [there])
    Map.merge(context, %{panel_project: title, checkouts: [id, there]})
  end

  step "{string} has {string} pinned and archived but {string} has neither",
       %{args: ["laptop", title, "server"]} = context do
    {_, context} = update(context, title, %{"pinned" => true, "archived" => true})
    context
  end

  step "the user looks at the project pickers", context do
    # The rows as this client has them once both checkouts name their repository.
    [here, there] = context.checkouts
    context = watch(context)
    {_, context} = await_project(context, here, &(&1["archivedAt"] && identity(&1)))
    {_, context} = await_project(context, there, &identity/1)
    context
  end

  step "{string} is listed, pinned", %{args: [title]} = context do
    rows = for {_, %{"title" => ^title} = row} <- context.watched, do: row
    assert [%{"title" => ^title}, _] = rows
    assert [_same_project] = rows |> Enum.map(&identity/1) |> Enum.uniq()

    # One checkout says it is pinned, which pins it; one is not archived, which lists it.
    [here, there] = Enum.map(context.checkouts, &context.watched[&1])
    assert is_binary(here["pinnedAt"]) and is_binary(here["archivedAt"])
    assert there["pinnedAt"] == nil and there["archivedAt"] == nil
    context
  end

  step "an environment whose MC does not keep project pins and archives", context do
    # "server" runs the code from before projects had them, which did not say that it could.
    {module, beam} = without_organization()
    args = [module, ~c"environment.beam", beam]
    {:module, ^module} = :erpc.call(context.peer.name, :code, :load_binary, args)
    context
  end

  step "the user looks at its projects", context do
    context = watch(context)
    {_, context} = await_project(context, "shop-on-server", & &1)
    Map.put(context, :there, environment(context, context.peer.name))
  end

  step "no pin or archive control is offered for them", context do
    # A client offers them where the environment says it keeps them.
    assert context.there["environmentId"] == context.peer.environment
    assert context.there["capabilities"]["threadPinning"] == true
    refute Map.has_key?(context.there["capabilities"], "projectOrganization")

    # "laptop" does, for its own.
    here = environment(context, node())
    assert here["environmentId"] == context.mc.environment
    assert here["capabilities"]["projectOrganization"] == true
    context
  end

  @doc "`\"web\" is pinned` of the panel's scenarios, where the name is a project's."
  def pinned(context, title) do
    id = World.project(context, title).id
    {_row, context} = await_project(context, id, &is_binary(&1["pinnedAt"]))
    assert pinned(context.watched) == [id]
    context
  end

  defp pinned(rows), do: for({id, %{"pinnedAt" => at}} when is_binary(at) <- rows, do: id)
  defp archived(rows), do: for({id, %{"archivedAt" => at}} when is_binary(at) <- rows, do: id)

  # The rows without the model a new thread gets, which follows the providers' models as
  # they are read; no list of projects is ordered by it.
  defp as_ordered(rows),
    do: Map.new(rows, fn {id, row} -> {id, Map.delete(row, "newThreadModelSelection")} end)

  # What the environment of `mc` tells a client about itself.
  defp environment(context, mc) do
    shape = %{"type" => "config", "mc" => Atom.to_string(mc)}
    client = Mc.connect(context.mc) |> Mc.sub(92, shape)
    {frame, _} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == 92))
    frame["config"]["environment"]
  end

  defp identity(row), do: row["repositoryIdentity"]["canonicalKey"]

  # `HalC2.Environment` as an MC that says nothing of `projectOrganization` has it.
  defp without_organization do
    {module, beam, _file} = :code.get_object_code(HalC2.Environment)
    chunks = :beam_lib.chunks(beam, [:debug_info])
    {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} = chunks
    {:ok, forms} = backend.debug_info(:erlang_v1, module, data, [])
    {:ok, ^module, beam} = :compile.forms(without(forms), [:binary])
    {module, beam}
  end

  defp without([{:map_field_assoc, _, {:bin, _, [name]}, _} = field | rest]) do
    if match?({:bin_element, _, {:string, _, ~c"projectOrganization"}, _, _}, name),
      do: without(rest),
      else: [without(field) | without(rest)]
  end

  defp without([form | rest]), do: [without(form) | without(rest)]
  defp without(form) when is_tuple(form), do: List.to_tuple(without(Tuple.to_list(form)))
  defp without(form), do: form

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
    threads = for [_mc, id, "thread", row] <- snapshot["rows"], into: %{}, do: {id, row}
    Map.merge(context, %{watcher: client, watched: rows, watched_threads: threads})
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

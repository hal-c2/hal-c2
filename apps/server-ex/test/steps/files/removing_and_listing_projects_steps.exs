defmodule HalC2.Steps.Files.RemovingAndListingProjects do
  @moduledoc """
  Steps for `features/files/removing-and-listing-projects.feature`: project updates
  and deletes over `projects.mutate`, the automatic pull an MC runs at boot, and the
  project commands of the command line (`HalC2.ProjectCommand`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  @sonnet %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-5"}

  step "a connected environment {string} with the project {string} at {string}",
       %{args: [label, title, path]} = context do
    root = Host.path(context, path)
    File.mkdir_p!(root)
    World.git!(root, ~w(init -q -b main))
    World.git!(root, ~w(config user.email hal-c2@example.com))
    World.git!(root, ~w(config user.name HAL-C2))
    File.write!(Path.join(root, "README.md"), "# #{title}\n")
    World.git!(root, ~w(add README.md))
    World.git!(root, ~w(commit -q -m init))

    context
    |> Map.put(:environment_label, label)
    |> World.create_project(title, %{"workspaceRoot" => root})
    |> then(&World.put_client(&1, World.client(&1)))
  end

  step "{string} has the default model \"Sonnet\"", %{args: [project]} = context do
    {:ok, _} = mutate(context, project, %{"defaultModelSelection" => @sonnet})
    context
  end

  step "a client renames {string} to {string}", %{args: [project, title]} = context do
    {reply, context} =
      call(context, %{
        "type" => "project.update",
        "projectId" => World.project(context, project).id,
        "title" => title
      })

    Map.put(context, :reply, reply)
  end

  step "its default model is still \"Sonnet\"", context do
    assert {:ok, %{"defaultModelSelection" => @sonnet, "title" => title}} = context.reply
    row = World.await_row(World.project(context).id, &(&1["title"] == title))
    assert row["defaultModelSelection"] == @sonnet
    context
  end

  step "a client deletes the project {string}", %{args: [project]} = context do
    {reply, context} =
      call(context, %{
        "type" => "project.delete",
        "projectId" => World.project(context, project).id
      })

    assert {:ok, _} = reply
    Map.put(context, :reply, reply)
  end

  step "{string} is no longer listed for {string}", %{args: [project, _environment]} = context do
    id = World.project(context, project).id
    World.await_row(id, &(&1["deletedAt"] != nil))

    refute Enum.any?(HalC2.Shell.rows(), fn
             {{_mc, ^id}, {"project", row}} -> row["deletedAt"] == nil
             _ -> false
           end)

    context
  end

  step "{string} still exists on disk", %{args: [path]} = context do
    assert File.exists?(Path.join(Host.path(context, path), "README.md"))
    context
  end

  step "a client renames an unknown project", context do
    {reply, context} =
      call(context, %{"type" => "project.update", "projectId" => "missing", "title" => "Missing"})

    Map.put(context, :reply, reply)
  end

  # --- automatic pull ----------------------------------------------------------------

  step "{string} has automatic pull on", %{args: [project]} = context do
    auto_pull(context, project, true)
  end

  step "automatic pull was never turned on for {string}", %{args: [project]} = context do
    Mc.ensure(HalC2.Settings)
    refute HalC2.Settings.for_project(World.project(context, project).id)["defaultAutoPull"]
    context
  end

  step "{string} is a clean checkout of its default branch that is behind its upstream",
       %{args: [project]} = context do
    behind(context, project)
  end

  step "{string} is a clean checkout behind its upstream", %{args: [project]} = context do
    behind(context, project)
  end

  step "{string} has uncommitted changes", %{args: [project]} = context do
    context = behind(context, project)
    File.write!(Path.join(World.project(context, project).root, "README.md"), "edited\n")
    context
  end

  step "{string} is on a branch other than its default", %{args: [project]} = context do
    context = behind(context, project)

    World.git!(
      World.project(context, project).root,
      ~w(checkout -q -b feature --track origin/main)
    )

    context
  end

  step "{string} has no upstream", %{args: [project]} = context do
    context = behind(context, project)
    World.git!(World.project(context, project).root, ~w(branch --unset-upstream))
    context
  end

  step "{string} has commits its upstream does not have", %{args: [project]} = context do
    context = behind(context, project)
    commit(World.project(context, project).root, "local")
    context
  end

  step "{string} is fast-forwarded to its upstream", %{args: [project]} = context do
    assert head(World.project(context, project).root) == context.upstream_head
    context
  end

  step "{string} is not pulled", %{args: [project]} = context do
    root = World.project(context, project).root
    refute head(root) == context.upstream_head
    # 1 when HEAD does not contain it, 128 when the commit was never even fetched.
    {out, status} =
      System.cmd("git", ["merge-base", "--is-ancestor", context.upstream_head, "HEAD"],
        cd: root,
        stderr_to_stdout: true
      )

    assert status in [1, 128], "git merge-base exited #{status}: #{out}"
    context
  end

  step "the MC starts normally", context do
    client = World.client(context)
    client = HalC2.Test.WsClient.send_json(client, %{"t" => "ping"})
    {%{"t" => "pong"}, client} = HalC2.Test.WsClient.recv(client, 1_000)
    assert World.await_row(World.project(context).id, & &1)
    World.put_client(context, client)
  end

  # --- the command line ----------------------------------------------------------

  # The line as the operator types it, in `~` (`/home/sam`) unless they moved: the
  # scenario's absolute paths are where that machine's are, and "its project id" is
  # the project's id. An added folder exists, as the operator's would.
  # `hal-c2 triage` lines are the triage scenarios' (diagnostics_steps.exs).
  step "the operator runs {string}", %{args: [line]} = context do
    if String.starts_with?(line, "hal-c2 triage"),
      do: HalC2.Steps.Platform.Diagnostics.run_triage(context, line),
      else: project_command(context, line)
  end

  defp project_command(context, line) do
    home = Host.path(context, "/home/sam")

    ["hal-c2", "project" | argv] =
      line
      |> String.replace("its project id", fn _ -> World.project(context).id end)
      |> OptionParser.split()
      |> Enum.map(&if(String.starts_with?(&1, "/"), do: Host.path(context, &1), else: &1))

    case argv do
      ["add", folder | _] -> File.mkdir_p!(String.replace(folder, ~r{^~}, home))
      _ -> :ok
    end

    # With the MC stopped there is no store to read before; the command opens it itself.
    before = if Process.whereis(HalC2.Store), do: HalC2.Projects.stored()
    reply = HalC2.ProjectCommand.run(argv, context[:operator_cwd] || home, home)
    context = Map.merge(context, %{command: reply, projects_before: before})

    # A project it added is the scenario's under its title.
    case {argv, reply} do
      {["add" | _], {:ok, ["Added " <> line]}} ->
        [id, title, root] = String.split(line, "\t")
        put_in(context, [:projects, title], %{id: id, root: root})

      _ ->
        context
    end
  end

  step "the operator is in {string}", %{args: [path]} = context do
    Map.put(context, :operator_cwd, Host.path(context, path))
  end

  step "the folder {string} no longer exists", %{args: [path]} = context do
    File.rm_rf!(Host.path(context, path))
    context
  end

  step "the command prints the new project's id, title and folder", context do
    assert {:ok, [line]} = context.command
    %{id: id} = World.project(context, "api")
    assert line == "Added #{id}\tapi\t#{Host.path(context, "/home/sam/code/api")}"
    context
  end

  step "the command fails saying an active project already exists for {string}",
       %{args: [path]} = context do
    message = "An active project already exists for #{Host.path(context, path)}."
    assert context.command == {:error, message}
    context
  end

  step "{string} is still the only project at that folder", %{args: [project]} = context do
    root = World.project(context, project).root
    assert [_] = Enum.filter(HalC2.Projects.stored(), &(&1["workspaceRoot"] == root))
    context
  end

  step "the project at {string} is titled {string}", %{args: [path, title]} = context do
    root = Host.path(context, path)
    assert %{"id" => id} = Enum.find(HalC2.Projects.stored(), &(&1["workspaceRoot"] == root))
    World.await_row(id, &(&1["title"] == title))
    context
  end

  step "the command fails saying no active project was found for {string}",
       %{args: [path]} = context do
    assert context.command ==
             {:error, "No active project was found for #{Host.path(context, path)}."}

    context
  end

  step "the command fails saying the project title cannot be empty", context do
    assert context.command == {:error, "The project title cannot be empty."}
    context
  end

  step "the command says {string} is already named that", %{args: [project]} = context do
    assert context.command == {:ok, ["#{project} is already named #{project}."]}
    context
  end

  step "no project changes", context do
    assert HalC2.Projects.stored() == context.projects_before
    context
  end

  step "no change is made", context do
    assert HalC2.Projects.stored() == context.projects_before
    context
  end

  step "{string} has threads", %{args: [project]} = context do
    context
    |> World.create_thread("first", project)
    |> World.create_thread("second", project)
  end

  step "the command fails and {string} keeps its threads", %{args: [project]} = context do
    %{id: id} = World.project(context, project)

    assert context.command ==
             {:error, "Project #{id} is not empty. Pass --force to remove its threads too."}

    assert Enum.any?(HalC2.Projects.stored(), &(&1["id"] == id))
    for title <- ["first", "second"], do: assert(World.thread(context, title)["deletedAt"] == nil)
    context
  end

  step "{string} and its threads are removed", %{args: [project]} = context do
    %{id: id} = World.project(context, project)
    assert {:ok, ["Removed " <> _]} = context.command
    refute Enum.any?(HalC2.Projects.stored(), &(&1["id"] == id))

    for title <- ["first", "second"],
        do: assert(is_binary(World.thread(context, title)["deletedAt"]))

    context
  end

  step "the files in {string} are untouched", %{args: [path]} = context do
    assert File.read!(Path.join(Host.path(context, path), "README.md")) =~ "# "
    context
  end

  step "a client is watching the project list", context do
    World.watch_shell(context)
  end

  step "the client sees {string} appear without reloading", %{args: [title]} = context do
    {_frame, client} =
      Mc.await(World.client(context), fn frame ->
        frame["t"] == "shell.rows" and
          Enum.any?(frame["rows"], &match?([_, "project", %{"title" => ^title}], &1))
      end)

    World.put_client(context, client)
  end

  step "{string} is listed once the MC starts", %{args: [title]} = context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    World.await_row(World.project(context, title).id, &(&1["deletedAt"] == nil))
    context
  end

  step "the MC is started again", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "{string} has no settings overrides", %{args: [project]} = context do
    Mc.ensure(HalC2.Settings)
    id = World.project(context, project).id
    refute Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"] || %{}, id)
    context
  end

  defp auto_pull(context, project, on) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    {settings, version} = HalC2.Settings.get()
    id = World.project(context, project).id

    overrides =
      Map.put(settings["projectSettingsOverrides"] || %{}, id, %{"defaultAutoPull" => on})

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    context
  end

  # The checkout becomes a clone of a new origin (`bare`) that someone else pushed to since.
  defp behind(context, project) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    root = World.project(context, project).root
    origin = Mc.tmp_dir(context.mc, "origin.git")
    other = Mc.tmp_dir(context.mc, "other")
    File.rm_rf!(origin)
    World.git!(Path.dirname(origin), ["clone", "-q", "--bare", root, origin])
    File.rm_rf!(root)
    World.git!(Path.dirname(root), ["clone", "-q", origin, root])
    File.rm_rf!(other)
    World.git!(Path.dirname(other), ["clone", "-q", origin, other])
    commit(other, "upstream")
    World.git!(other, ~w(push -q origin main))
    Map.merge(context, %{bare: origin, upstream_head: head(other)})
  end

  defp commit(root, message) do
    File.write!(Path.join(root, "#{message}.txt"), message)
    World.git!(root, ~w(add .))

    World.git!(root, [
      "-c",
      "user.name=HAL-C2",
      "-c",
      "user.email=hal-c2@example.com",
      "commit",
      "-q",
      "-m",
      message
    ])
  end

  defp head(root), do: World.git!(root, ~w(rev-parse HEAD))

  defp mutate(context, project, fields) do
    HalC2.Projects.mutate(
      Map.merge(
        %{"type" => "project.update", "projectId" => World.project(context, project).id},
        fields
      )
    )
  end

  defp call(context, mutation), do: World.call(context, "projects.mutate", mutation)
end

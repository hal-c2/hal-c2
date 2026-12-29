defmodule HalC2.Steps.Orchestration.Projects do
  @moduledoc """
  Steps for `features/mc/orchestration/projects.feature`. Clients change projects
  over the socket (`projects.mutate`) and the reply is `context.reply`. Folders under
  `~` live in a scenario home: `$HOME` points at a temporary folder for the scenario,
  as the MC expands `~` from it, and is restored afterwards.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.HeldCommand

  @old "2020-01-01T00:00:00.000Z"

  # --- creating -------------------------------------------------------------------

  step "the folder {string} does not exist", %{args: [folder]} = context do
    context = home(context)
    refute File.exists?(path(context, folder))
    context
  end

  step "a client creates project {string} for {string}", %{args: [id, folder]} = context do
    mutate(context, %{"type" => "project.create", "projectId" => id, "workspaceRoot" => folder})
  end

  step "a client creates project {string} for {string} asking to create the folder",
       %{args: [id, folder]} = context do
    context
    |> Map.put(:folder, folder)
    |> mutate(%{
      "type" => "project.create",
      "projectId" => id,
      "workspaceRoot" => folder,
      "createWorkspaceRootIfMissing" => true
    })
  end

  step "a client creates project {string} titled {string} with a default model and a test script",
       %{args: [id, title]} = context do
    context
    |> Map.put(:expected, %{
      "title" => title,
      "defaultModelSelection" => model(),
      "scripts" => [script()]
    })
    |> mutate(%{
      "type" => "project.create",
      "projectId" => id,
      "title" => title,
      "workspaceRoot" => World.git_repo(context, id),
      "defaultModelSelection" => model(),
      "scripts" => [script()]
    })
  end

  step "a client creates a project with no folder", context do
    mutate(context, %{"type" => "project.create", "projectId" => "p1", "title" => "App"})
  end

  step "a client creates a project for missing folder /missing without asking to create it",
       context do
    mutate(context, %{
      "type" => "project.create",
      "projectId" => "p1",
      "workspaceRoot" => "/missing"
    })
  end

  step "project {string} exists with title {string} and the folder expanded to a full path",
       %{args: [id, title]} = context do
    assert {:ok, %{"id" => ^id, "title" => ^title, "workspaceRoot" => root}} = context.reply
    assert root == Path.join(Mc.Host.home(context), "code/app")
    assert stored(id)["workspaceRoot"] == root
    context
  end

  step "it has no scripts and is not deleted", context do
    assert {:ok, %{"scripts" => [], "deletedAt" => nil}} = context.reply
    context
  end

  step "project {string} is untrusted", %{args: [id]} = context do
    assert stored(id)["trusted"] == false
    assert shell_row(context, id)["trusted"] == false
    context
  end

  # A project with no record would read as trusted (`HalC2.Projects.trusted?(nil)`).
  step "project {string} is trusted", %{args: [id]} = context do
    assert %{} = project = stored(id)
    assert HalC2.Projects.trusted?(project)
    context
  end

  step "the user trusts {string}", %{args: [id]} = context do
    mutate(context, %{"type" => "project.update", "projectId" => id, "trusted" => true})
  end

  step "the user marks {string} untrusted", %{args: [id]} = context do
    mutate(context, %{"type" => "project.update", "projectId" => id, "trusted" => false})
  end

  step "{string} is marked untrusted", %{args: [title]} = context do
    %{id: id} = World.project(context, title)
    mutate(context, %{"type" => "project.update", "projectId" => id, "trusted" => false})
  end

  step "{string} is marked trusted", %{args: [title]} = context do
    %{id: id} = World.project(context, title)
    mutate(context, %{"type" => "project.update", "projectId" => id, "trusted" => true})
  end

  step "project {string} existed before workspace trust", %{args: [id]} = context do
    context = World.create_project(context, id)

    :ok =
      HalC2.Streams.transact(id, :project, fn state ->
        current = HalC2.StreamState.get(state, "project")[id]
        next = Map.delete(current, "trusted")
        {[{"project", id, HalC2.Patch.diff(current, next)}], :ok}
      end)

    HalC2.Streams.flush_shell(id)
    context
  end

  step "project {string} has that title, default model and script", %{args: [id]} = context do
    assert {:ok, project} = context.reply
    assert Map.take(project, Map.keys(context.expected)) == context.expected
    assert Map.take(stored(id), Map.keys(context.expected)) == context.expected
    context
  end

  step "the folder exists and project {string} points at it", %{args: [id]} = context do
    root = path(context, context.folder)
    assert File.dir?(root)
    assert {:ok, %{"id" => ^id, "workspaceRoot" => ^root}} = context.reply
    context
  end

  # --- updating ---------------------------------------------------------------------

  step "project {string} exists", %{args: [id]} = context do
    context = World.create_project(context, id)
    # Backdated, so an update's time is later even within the same millisecond.
    {:ok, _} =
      HalC2.Streams.commit(id, :project, [{"project", id, %{"s" => %{"updatedAt" => @old}}}])

    context
  end

  step "a client updates the {word} of {string}", %{args: [field, id]} = context do
    update(context, id, field)
  end

  step "a client updates the {word} {word} of {string}", %{args: [a, b, id]} = context do
    update(context, id, "#{a} #{b}")
  end

  step "a client updates the {word} {word} {word} of {string}",
       %{args: [a, b, c, id]} = context do
    update(context, id, "#{a} #{b} #{c}")
  end

  step "a client updates the {word} {word} {word} {word} of {string}",
       %{args: [a, b, c, d, id]} = context do
    update(context, id, "#{a} #{b} #{c} #{d}")
  end

  step "{string} has the new {word} and a later update time", %{args: [id, _]} = context do
    changed(context, id)
  end

  step "{string} has the new {word} {word} and a later update time",
       %{args: [id, _, _]} = context do
    changed(context, id)
  end

  step "{string} has the new {word} {word} {word} and a later update time",
       %{args: [id, _, _, _]} = context do
    changed(context, id)
  end

  step "{string} has the new {word} {word} {word} {word} and a later update time",
       %{args: [id, _, _, _, _]} = context do
    changed(context, id)
  end

  step "project {string} is titled {string}", %{args: [id, title]} = context do
    context = World.create_project(context, title, %{"projectId" => id})
    Map.merge(context, %{project_id: id, seq: seq(id)})
  end

  step "a client sets its title to {string}", %{args: [title]} = context do
    mutate(context, %{
      "type" => "project.update",
      "projectId" => context.project_id,
      "title" => title
    })
  end

  step "no change is recorded for {string}", %{args: [id]} = context do
    assert {:ok, %{"title" => _}} = context.reply
    assert seq(id) == context.seq
    context
  end

  # --- deleting ---------------------------------------------------------------------

  # "a client deletes {string}" is in threads_steps.exs, shared with threads.feature.

  step "{string} is marked deleted and no longer listed for clients", %{args: [id]} = context do
    assert {:ok, %{"deletedAt" => deleted}} = context.reply
    assert is_binary(deleted)
    assert stored(id)["deletedAt"] == deleted
    # Clients hide rows that carry `deletedAt`.
    assert %{"deletedAt" => ^deleted} = shell_row(context, id)
    context
  end

  step "a client updates project {string}", %{args: [id]} = context do
    mutate(context, %{"type" => "project.update", "projectId" => id, "title" => "Renamed"})
  end

  step "a client deletes project {string}", %{args: [id]} = context do
    mutate(context, %{"type" => "project.delete", "projectId" => id})
  end

  step "a client sends a project change of type {string}", %{args: [type]} = context do
    mutate(context, %{"type" => type, "projectId" => "p1"})
  end

  step "project {string} has threads", %{args: [id]} = context do
    context =
      context
      |> World.create_project(id)
      |> World.create_thread("first", id)
      |> World.create_thread("second", id)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.archive",
        "threadId" => World.thread_id(context, "second"),
        "commandId" => "archive-second"
      })

    World.await_row(World.thread_id(context, "second"), &is_binary(&1["archivedAt"]))
    context
  end

  step "a client deletes {string} without force", %{args: [id]} = context do
    mutate(context, %{"type" => "project.delete", "projectId" => id})
  end

  step "it fails because the project is not empty", context do
    assert {:error, "Project p1 is not empty.", _} = context.reply
    assert stored("p1")["deletedAt"] == nil
    for title <- ["first", "second"], do: assert(thread_deleted(context, title) == nil)
    context
  end

  step "a client deletes {string} with force", %{args: [id]} = context do
    mutate(context, %{"type" => "project.delete", "projectId" => id, "force" => true})
  end

  step "its threads are deleted and then the project", context do
    assert {:ok, %{"deletedAt" => project_deleted}} = context.reply

    for title <- ["first", "second"] do
      deleted = thread_deleted(context, title)
      assert is_binary(deleted), "#{title} was not deleted"
      assert deleted <= project_deleted
    end

    context
  end

  step "a client deleted {string} with force and the MC stopped after deleting some of its threads",
       %{args: [id]} = context do
    context =
      context
      |> World.create_project(id)
      |> World.create_thread("first", id)
      |> World.create_thread("second", id)

    # A forced delete deletes the threads one by one, then the project; the MC stopping
    # between them leaves exactly this. The retry skips threads already deleted, so the
    # first thread's deletedAt must survive it.
    first = World.thread_id(context, "first")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "threadId" => first,
        "commandId" => "interrupted-delete-#{first}"
      })

    World.await_row(first, &is_binary(&1["deletedAt"]))
    Map.put(context, :first_deleted, thread_deleted(context, "first"))
  end

  step "a client deletes {string} with force again", %{args: [id]} = context do
    mutate(context, %{"type" => "project.delete", "projectId" => id, "force" => true})
  end

  step "the remaining threads are deleted without repeating the cleanup of the deleted ones",
       context do
    assert thread_deleted(context, "first") == context.first_deleted
    assert is_binary(thread_deleted(context, "second"))
    context
  end

  step "then the project is deleted", context do
    assert {:ok, %{"deletedAt" => deleted}} = context.reply
    assert is_binary(deleted)
    assert stored("p1")["deletedAt"] == deleted
    context
  end

  step "project {string} had the folder {string} and was deleted",
       %{args: [id, folder]} = context do
    context =
      World.create_project(context, id, %{
        "workspaceRoot" => path(home(context), folder),
        "createWorkspaceRootIfMissing" => true
      })

    {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id})
    context
  end

  step "project {string} exists with that folder", %{args: [id]} = context do
    assert {:ok, %{"id" => ^id, "workspaceRoot" => root}} = context.reply
    assert root == path(context, "~/code/app")
    context
  end

  step "a client updates the title of {string} and names the same folder",
       %{args: [id]} = context do
    mutate(context, %{
      "type" => "project.update",
      "projectId" => id,
      "title" => "Renamed",
      "workspaceRoot" => "~/code/app"
    })
  end

  step "the update is accepted", context do
    assert {:ok, %{"title" => "Renamed"}} = context.reply
    context
  end

  step "project {string} was deleted", %{args: [id]} = context do
    context = World.create_project(context, id)
    {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id})
    Map.put(context, :project_id, id)
  end

  step "a client updates or deletes {string}", %{args: [id]} = context do
    {updated, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "projectId" => id,
        "title" => "Renamed",
        "commandId" => "update-again"
      })

    {deleted, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.delete",
        "projectId" => id,
        "commandId" => "delete-again"
      })

    # The shared "it fails with" reads one reply: both must be the same refusal.
    reply =
      case {updated, deleted} do
        {{:error, message, _} = reply, {:error, message, _}} -> reply
        {updated, deleted} -> {:error, "unlike replies: #{inspect({updated, deleted})}", nil}
      end

    Map.put(context, :reply, reply)
  end

  # --- which project owns a folder --------------------------------------------------

  step "thread {string} of project {string} works in a worktree outside the project folder",
       %{args: [thread, project]} = context do
    worktree = Mc.tmp_dir(context.mc, "worktree")

    context =
      if context.projects[project], do: context, else: World.create_project(context, project)

    root = World.project(context, project).root
    refute String.starts_with?(worktree, root)

    # A git project gets a real worktree (with a change in it) so its review
    # can be read; a plain folder keeps the empty folder.
    if File.dir?(Path.join(root, ".git")) do
      World.git!(root, ["worktree", "add", "-q", "-b", "hal-c2/#{thread}", worktree])
      File.mkdir_p!(Path.join(worktree, "src"))
      File.write!(Path.join(worktree, "src/worktree-change.ts"), "export const w = 1\n")
    end

    context
    |> World.create_thread(thread, project, %{
      "worktreePath" => worktree,
      "branch" => "hal-c2/#{thread}"
    })
    |> Map.put(:worktree, worktree)
  end

  step "a path inside that worktree belongs to project {string}", %{args: [project]} = context do
    assert HalC2.Projects.at(Path.join(context.worktree, "src/app.ts")) == project
    context
  end

  step "project {string} has {string} and project {string} has {string}",
       %{args: [outer, outer_folder, inner, inner_folder]} = context do
    context = home(context)

    context
    |> World.create_project(outer, %{
      "workspaceRoot" => outer_folder,
      "createWorkspaceRootIfMissing" => true
    })
    |> World.create_project(inner, %{
      "workspaceRoot" => inner_folder,
      "createWorkspaceRootIfMissing" => true
    })
  end

  step "{string} belongs to project {string}", %{args: [folder, project]} = context do
    assert HalC2.Projects.at(path(context, folder)) == project
    context
  end

  # --- imported projects ------------------------------------------------------------

  step "a project was imported from a Node server's history", context do
    root = World.git_repo(context, "imported")

    # The `project.created` payload an earlier install wrote: the id is `projectId`. The
    # model it names there is the install's own pick; the user's comes in an update.
    payload = %{
      "projectId" => "imported",
      "title" => "Imported",
      "workspaceRoot" => root,
      "defaultModelSelection" => %{"instanceId" => "codex", "model" => "gpt-6-astra"},
      "scripts" => [script()],
      "createdAt" => @old,
      "updatedAt" => @old
    }

    chosen = %{
      "projectId" => "imported",
      "defaultModelSelection" => model(),
      "updatedAt" => @old
    }

    source = Path.join(Mc.tmp_dir(context.mc, "mc-log"), "state.sqlite")

    World.node_log(source, [
      {"project", "imported", "project.created", payload, 1_577_836_800_000},
      {"project", "imported", "project.meta-updated", chosen, 1_577_836_800_000}
    ])

    {:ok, _} = HalC2.Import.V2.run(source)

    # Imports run before an MC serves anyone.
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "a client reads it", context do
    Map.put(context, :read, shell_row(context, "imported"))
  end

  step "it has the same shape as a project created on the MC", context do
    context =
      World.create_project(context, "Native", %{
        "projectId" => "native",
        "defaultModelSelection" => model(),
        "scripts" => [script()]
      })

    native = shell_row(context, "native")
    assert context.read["id"] == "imported"
    assert Map.keys(context.read) == Map.keys(native)

    assert Map.drop(context.read, ~w(id title workspaceRoot createdAt updatedAt)) ==
             Map.drop(native, ~w(id title workspaceRoot createdAt updatedAt))

    {:ok, updated} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "imported",
        "title" => "Renamed"
      })

    assert updated["id"] == "imported"

    assert Map.keys(updated) ==
             Map.keys(
               HalC2.Projects.mutate(%{
                 "type" => "project.update",
                 "projectId" => "native",
                 "title" => "Renamed"
               })
               |> elem(1)
             )

    context
  end

  # --- icon and scripts ------------------------------------------------------------

  step "a client sets the icon of {string} to the monogram {string}",
       %{args: [id, text]} = context do
    mutate(context, %{
      "type" => "project.update",
      "projectId" => id,
      "projectIcon" => %{"kind" => "monogram", "text" => text, "color" => "violet"}
    })
  end

  step "a client adds a script to {string} with the id {string}",
       %{args: [id, script_id]} = context do
    scripts = (stored(id)["scripts"] || []) ++ [Map.put(script(), "id", script_id)]
    mutate(context, %{"type" => "project.update", "projectId" => id, "scripts" => scripts})
  end

  # --- shared folders ---------------------------------------------------------------

  step "a client creates another project for {string}", %{args: [folder]} = context do
    context = World.create_project(context, "p2")
    mapped = Mc.Host.path(context, folder)

    {created, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.create",
        "projectId" => "p3",
        "workspaceRoot" => mapped,
        "commandId" => "create-p3"
      })

    Map.merge(context, %{replies: [created], folder: Path.expand(mapped)})
  end

  step "a client creates or moves another project to {string}", %{args: [folder]} = context do
    context = World.create_project(context, "p2")

    {created, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.create",
        "projectId" => "p3",
        "workspaceRoot" => folder,
        "commandId" => "create-p3"
      })

    {moved, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "projectId" => "p2",
        "workspaceRoot" => folder,
        "commandId" => "move-p2"
      })

    Map.merge(context, %{replies: [created, moved], folder: folder})
  end

  step "the refusal names project {string}", %{args: [id]} = context do
    for reply <- context.replies do
      assert {:error, _message, %{"projectId" => ^id}} = reply
    end

    context
  end

  step "it fails because the folder already belongs to a project", context do
    root = path(context, context.folder)

    for reply <- context.replies do
      assert {:error, message, _} = reply
      assert message == "Workspace #{root} already belongs to project p1."
    end

    assert stored("p2")["workspaceRoot"] == World.project(context, "p2").root
    assert stored("p3") == nil
    context
  end

  # --- repository identity ----------------------------------------------------------

  step "the folder {string} is a checkout whose origin is {string}",
       %{args: [folder, url]} = context do
    context = home(context)
    File.mkdir_p!(path(context, folder))
    checkout(path(context, folder), url)
    context
  end

  step "project {string} is a checkout of {string}", %{args: [id, url]} = context do
    root = context |> World.git_repo(id) |> checkout(url)
    World.create_project(context, id, %{"projectId" => id, "workspaceRoot" => root})
  end

  step "a client moves {string} to a checkout of {string}", %{args: [id, url]} = context do
    root = context |> World.git_repo("#{id}-moved") |> checkout(url)
    mutate(context, %{"type" => "project.update", "projectId" => id, "workspaceRoot" => root})
  end

  step "project {string} was added before its checkout had the origin {string}",
       %{args: [id, url]} = context do
    context = World.create_project(context, id, %{"projectId" => id})
    assert stored(id)["repositoryIdentity"] == nil
    checkout(World.project(context, id).root, url)
    context
  end

  # What a release upgrade does to a process whose module changed.
  step "the MC loads new code in place", context do
    :ok = :sys.suspend(HalC2.Shell)
    :ok = :sys.change_code(HalC2.Shell, HalC2.Shell, nil, :hot)
    :ok = :sys.resume(HalC2.Shell)
    context
  end

  step "project {string} is a checkout of {string} named {string} owned by {string}",
       %{args: [id, key, name, owner]} = context do
    # Filled in by a task when the shell starts or loads new code.
    World.await_row(id, &(&1["repositoryIdentity"]["canonicalKey"] == key))
    identity = shell_row(context, id)["repositoryIdentity"]

    assert %{"canonicalKey" => ^key, "name" => ^name, "owner" => ^owner} = identity
    assert identity["locator"]["remoteName"] == "origin"
    Map.put(context, :identity, identity)
  end

  step "its remote is {string}", %{args: [url]} = context do
    assert context.identity["locator"]["remoteUrl"] == url
    context
  end

  step "project {string} is not a checkout of any repository", %{args: [id]} = context do
    assert {:ok, project} = context.reply
    refute Map.has_key?(project, "repositoryIdentity")
    refute Map.has_key?(shell_row(context, id), "repositoryIdentity")
    context
  end

  # --- scripts saved before the id rules ---------------------------------------------

  step "project {string} has a script whose id {string} predates the id rules",
       %{args: [id, script_id]} = context do
    context = World.create_project(context, id, %{"projectId" => id})
    old = Map.put(script(), "id", script_id)

    :ok =
      HalC2.Streams.transact(id, :project, fn state ->
        current = HalC2.StreamState.get(state, "project")[id]
        {[{"project", id, HalC2.Patch.diff(current, Map.put(current, "scripts", [old]))}], :ok}
      end)

    context |> Map.put(:old_script, old) |> Map.put(:project_id, id)
  end

  step "a client edits that script's command", context do
    edited = Map.put(context.old_script, "command", "make build")

    context =
      mutate(context, %{
        "type" => "project.update",
        "projectId" => context.project_id,
        "scripts" => [edited]
      })

    Map.put(context, :edit_reply, context.reply)
  end

  step "a client removes that script", context do
    context =
      mutate(context, %{
        "type" => "project.update",
        "projectId" => context.project_id,
        "scripts" => []
      })

    Map.put(context, :remove_reply, context.reply)
  end

  step "both updates are accepted", context do
    assert {:ok, %{"scripts" => [%{"command" => "make build"}]}} = context.edit_reply
    assert {:ok, %{"scripts" => []}} = context.remove_reply
    assert stored(context.project_id)["scripts"] == []
    context
  end

  # Several remotes: each is `<name> "<path>"` or `"<name>" "<path>"`, on github.com.
  step ~r/^the folder "(?<folder>[^"]+)" is a checkout whose remotes are (?<remotes>.+)$/,
       %{args: [folder, remotes]} = context do
    context = home(context)
    root = path(context, folder)
    File.mkdir_p!(root)
    System.cmd("git", ~w(init -q), cd: root)

    for part <- String.split(remotes, " and "), {name, repo} <- [named_remote(part)] do
      {_, 0} = System.cmd("git", ["remote", "add", name, hosted(repo)], cd: root)
    end

    context
  end

  step ~r/^project "(?<id>[^"]+)" is a checkout of the repository at (?<chosen>.+)$/,
       %{args: [id, chosen]} = context do
    {name, repo} = named_remote(chosen)
    key = HalC2.AgentSessions.remote_key(hosted(repo))
    identity = shell_row(context, id)["repositoryIdentity"]
    assert identity["canonicalKey"] == key
    assert identity["locator"]["remoteName"] == name
    context
  end

  step "project {string} and project {string} each have only the origin {string}",
       %{args: [a, b, remote]} = context do
    context
    |> project_with_remotes(a, [{"origin", remote}])
    |> project_with_remotes(b, [{"origin", remote}])
  end

  step "project {string} has the remote {string} at {string} and the origin {string}",
       %{args: [id, name, folder, url]} = context do
    project_with_remotes(context, id, [{name, folder}, {"origin", url}])
  end

  step "project {string} has the origin {string}", %{args: [id, url]} = context do
    project_with_remotes(context, id, [{"origin", url}])
  end

  step "project {string} has the origin {string} and the upstream {string}",
       %{args: [id, origin, upstream]} = context do
    project_with_remotes(context, id, [{"origin", origin}, {"upstream", upstream}])
  end

  # What an MC before the corrections stored: lowercase names, the origin as the remote.
  step "project {string} is stored with the lowercase identity of its origin",
       %{args: [id]} = context do
    old = stored(id)["repositoryIdentity"]
    key = old["canonicalKey"]
    path = key |> String.split("/") |> Enum.drop(1) |> Enum.join("/")

    old =
      old
      |> put_in(["locator", "remoteName"], "origin")
      |> Map.merge(%{"displayName" => path, "owner" => "acme", "name" => "shop"})

    :ok =
      HalC2.Streams.transact(id, :project, fn state ->
        current = HalC2.StreamState.get(state, "project")[id]
        next = Map.put(current, "repositoryIdentity", old)
        {[{"project", id, HalC2.Patch.diff(current, next)}], :ok}
      end)

    HalC2.Streams.flush_shell(id)
    context
  end

  step "the MC identifies the repositories of its projects", context do
    ids = for %{id: id} <- Map.values(context.projects), do: id
    for id <- ids, do: HalC2.Streams.flush_shell(id)
    seqs = Map.new(ids, &{&1, seq(&1)})
    :ok = HalC2.Projects.identify_repositories()
    for id <- ids, do: HalC2.Streams.flush_shell(id)
    Map.put(context, :seq_before, seqs)
  end

  step "project {string} is not written to", %{args: [id]} = context do
    assert seq(id) == context.seq_before[id]
    context
  end

  step "project {string} is a checkout of a repository named {string} owned by {string} through its remote {string}",
       %{args: [id, name, owner, remote]} = context do
    identity = shell_row(context, id)["repositoryIdentity"]
    assert %{"name" => ^name, "owner" => ^owner} = identity
    assert identity["displayName"] == "#{owner}/#{name}"
    assert identity["locator"]["remoteName"] == remote
    context
  end

  step "a client reads the projects", context do
    rows =
      for %{id: id} <- Map.values(context.projects), into: %{}, do: {id, shell_row(context, id)}

    Map.put(context, :rows, rows)
  end

  step "neither project is a checkout of a known repository", context do
    for {_id, row} <- context.rows, do: refute(Map.has_key?(row, "repositoryIdentity"))
    context
  end

  step "they are not grouped together", context do
    keys = for {_id, row} <- context.rows, do: get_in(row, ["repositoryIdentity", "canonicalKey"])
    assert Enum.all?(keys, &is_nil/1)
    context
  end

  step "project {string} is a checkout of a repository named {string} owned by {string}",
       %{args: [id, name, owner]} = context do
    assert %{"name" => ^name, "owner" => ^owner} = context.rows[id]["repositoryIdentity"]
    context
  end

  step "projects {string} and {string} are grouped as checkouts of one repository",
       %{args: [a, b]} = context do
    assert [key] =
             Enum.uniq(
               for id <- [a, b], do: context.rows[id]["repositoryIdentity"]["canonicalKey"]
             )

    assert is_binary(key)
    context
  end

  step "the folder {string} is inside a checkout rooted at {string} with an origin",
       %{args: [folder, top]} = context do
    context = home(context)
    File.mkdir_p!(path(context, folder))
    checkout(path(context, top), "git@github.com:acme/shop.git")
    context
  end

  step "project {string} is a checkout of that repository rooted at {string}",
       %{args: [id, top]} = context do
    identity = shell_row(context, id)["repositoryIdentity"]
    assert identity["canonicalKey"] == "github.com/acme/shop"
    assert identity["rootPath"] == real(path(context, top))
    context
  end

  step "a project whose folder is a bare repository with the origin {string}",
       %{args: [url]} = context do
    root = Mc.tmp_dir(context.mc, "bare")
    {_, 0} = System.cmd("git", ~w(init -q --bare), cd: root)
    {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: root)

    context =
      World.create_project(context, "bare", %{"projectId" => "bare", "workspaceRoot" => root})

    Map.put(context, :bare_url, url)
  end

  step "a client reads the project", context do
    Map.put(context, :row, shell_row(context, "bare"))
  end

  step "the project carries the repository {string}", %{args: [repo]} = context do
    assert context.row["repositoryIdentity"]["displayName"] == repo
    context
  end

  step "it is grouped with the other checkouts of {string}", %{args: [repo]} = context do
    other = context |> World.git_repo("other") |> checkout("https://github.com/#{repo}.git")

    context =
      World.create_project(context, "other", %{"projectId" => "other", "workspaceRoot" => other})

    assert shell_row(context, "other")["repositoryIdentity"]["canonicalKey"] ==
             context.row["repositoryIdentity"]["canonicalKey"]

    context
  end

  # `origin "acme/fork"` or `"zeta" "acme/z"`: the remote's name and its repository.
  defp named_remote(text) do
    case Regex.scan(~r/"([^"]*)"/, text) do
      [[_, name], [_, repo]] -> {name, repo}
      [[_, repo]] -> {text |> String.split(" ") |> hd(), repo}
    end
  end

  defp hosted(repo), do: "https://github.com/#{repo}.git"

  defp project_with_remotes(context, id, remotes) do
    root = World.git_repo(context, id)

    for {name, url} <- remotes do
      {_, 0} = System.cmd("git", ["remote", "add", name, url], cd: root)
    end

    World.create_project(context, id, %{"projectId" => id, "workspaceRoot" => root})
  end

  defp real(path) do
    {top, 0} = System.cmd("realpath", [path])
    String.trim(top)
  end

  defp checkout(root, url) do
    System.cmd("git", ~w(init -q), cd: root)
    {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: root)
    root
  end

  # --- slow lookups, gh's default repository, addresses with spaces ---------------------

  step "many projects were added whose checkouts are slow to inspect", context do
    ids = for n <- 1..6, do: "slow-#{n}"

    roots =
      for id <- ids do
        root = context |> World.git_repo(id) |> checkout(hosted("acme/#{id}"))
        File.write!(Path.join(root, "favicon.svg"), "<svg id='#{id}'/>")
        root
      end

    World.put_app_env(:repository_lookup_ms, 50)

    context =
      Map.put(
        context,
        :git_gate,
        HeldCommand.hold(Mc.tmp_dir(context.mc, "slow-git"), :git_command, "git", "--get-regexp")
      )

    Enum.zip_reduce(ids, roots, context, fn id, root, context ->
      World.create_project(context, id, %{"projectId" => id, "workspaceRoot" => root})
    end)
  end

  step "a client reads the project list", context do
    client = Mc.sub(World.client(context), 900, %{"type" => "shell"})
    {frame, client} = Mc.await(client, &(&1["t"] == "shell"))
    Mc.unsub(client, 900)
    Map.put(context, :listed, for([_mc, id, "project", row] <- frame["rows"], do: {id, row}))
  end

  step "every project is listed at once with whatever is known so far", context do
    listed = Map.new(context.listed)

    for {id, %{root: root}} <- context.projects do
      assert %{"title" => ^id, "workspaceRoot" => ^root} = listed[id]
      refute Map.has_key?(listed[id], "repositoryIdentity")
    end

    context
  end

  # The icon has a request of its own, which the git still held does not keep waiting.
  step "the repository and icon of each follow as the lookups finish", context do
    context =
      for {id, %{root: root}} <- context.projects, reduce: context do
        context ->
          resource = %{"_tag" => "project-favicon", "cwd" => root}
          {reply, context} = World.call(context, "assets.createUrl", %{"resource" => resource})
          assert {:ok, %{"relativeUrl" => url}} = reply
          assert {200, "<svg id='" <> rest} = http_get(context, url)
          assert String.starts_with?(rest, id)
          refute Map.has_key?(shell_row(context, id), "repositoryIdentity")
          context
      end

    HeldCommand.release(context.git_gate)

    for id <- Map.keys(context.projects) do
      key = "github.com/acme/#{id}"
      World.await_row(id, &(&1["repositoryIdentity"]["canonicalKey"] == key))
      assert shell_row(context, id)["repositoryIdentity"]["canonicalKey"] == key
    end

    context
  end

  # What the MC does as it starts and as it loads new code.
  step "the MC is checking the repository again", context do
    gate =
      HeldCommand.hold(Mc.tmp_dir(context.mc, "slow-git"), :git_command, "git", "--get-regexp")

    checking = Task.async(&HalC2.Projects.identify_repositories/0)
    Map.merge(context, %{git_held: HeldCommand.await_held(gate), checking: checking})
  end

  step "project {string} is still a checkout of {string}", %{args: [id, key]} = context do
    known = fn -> shell_row(context, id)["repositoryIdentity"]["canonicalKey"] end
    assert Task.yield(context.checking, 0) == nil
    assert known.() == key

    # Nor does a check that finds no answer take it away.
    File.rename!(
      Path.join(World.project(context, id).root, ".git"),
      Mc.tmp_dir(context.mc, "git")
    )

    HeldCommand.let_go(context.git_held)
    Task.await(context.checking, HalC2.Test.Wait.ms())
    assert known.() == key
    context
  end

  step "a project repository has both an \"origin\" fork remote and a single remote configured as the gh default base",
       context do
    remotes = [{"origin", "me/shop"}, {"upstream", "acme/shop"}, {"theirs", "octocat/shop"}]
    root = with_remotes(context, "shop", remotes)
    World.git!(root, ~w(config remote.theirs.gh-resolved base))
    Map.put(context, :checkout, root)
  end

  step "a project repository has a Git remote URL whose path contains a space", context do
    root = World.git_repo(context, "spaces")
    World.git!(root, ["remote", "add", "origin", "https://dev.azure.com/acme/My Web/_git/Shop"])
    Map.put(context, :checkout, root)
  end

  step "a fork checkout with remotes {string} and {string} has remote.origin.gh-resolved set to {string}",
       %{args: [fork, source, chosen]} = context do
    remotes = [{fork, "me/shop"}, {source, "acme/shop"}, {"theirs", String.capitalize(chosen)}]
    root = with_remotes(context, "fork", remotes)
    World.git!(root, ["config", "remote.origin.gh-resolved", chosen])
    Map.put(context, :checkout, root)
  end

  step("the MC resolves the project's repository identity", context, do: resolve(context))
  step("the MC resolves the project repository identity", context, do: resolve(context))

  step "it uses the gh default remote ahead of {string} and {string}", context do
    assert %{"canonicalKey" => "github.com/octocat/shop"} = context.identity
    assert context.identity["locator"]["remoteName"] == "theirs"
    context
  end

  step "it parses the remote URL and resolves the project's repository identity instead of leaving it blank",
       context do
    assert %{"canonicalKey" => "dev.azure.com/acme/my%20web/_git/shop"} = context.identity
    context
  end

  step "the project identity uses the fetch remote matching {string} with its real remote name and URL",
       %{args: [chosen]} = context do
    assert context.identity["canonicalKey"] == "github.com/#{chosen}"
    url = hosted(String.capitalize(chosen))
    assert %{"remoteName" => "theirs", "remoteUrl" => ^url} = context.identity["locator"]
    context
  end

  step "when gh-resolved marks are ambiguous or match no fetch remote the MC falls back to upstream, then origin, then alphabetical order",
       context do
    chosen = fn name, remotes, marks ->
      root = with_remotes(context, name, for(remote <- remotes, do: {remote, "#{remote}/shop"}))

      for {remote, mark} <- marks,
          do: World.git!(root, ["config", "remote.#{remote}.gh-resolved", mark])

      resolve(%{context | checkout: root}).identity["locator"]["remoteName"]
    end

    ambiguous = [{"origin", "base"}, {"theirs", "base"}]
    assert chosen.("ambiguous", ~w(theirs origin upstream), ambiguous) == "upstream"
    assert chosen.("unmatched", ~w(theirs origin), [{"theirs", "octocat/other"}]) == "origin"
    assert chosen.("neither", ~w(theirs mine), [{"theirs", "octocat/other"}]) == "mine"
    context
  end

  defp with_remotes(context, name, remotes) do
    root = World.git_repo(context, name)
    for {remote, repo} <- remotes, do: World.git!(root, ["remote", "add", remote, hosted(repo)])
    root
  end

  # The identity of the project added for `context.checkout`, as clients read it.
  defp resolve(context) do
    id = Path.basename(context.checkout)
    fields = %{"projectId" => id, "workspaceRoot" => context.checkout}
    context = World.create_project(context, id, fields)
    Map.put(context, :identity, shell_row(context, id)["repositoryIdentity"])
  end

  defp http_get(context, url) do
    :inets.start()
    request = {~c"http://127.0.0.1:#{context.mc.port}#{url}", []}
    {:ok, {{_, status, _}, _, body}} = :httpc.request(:get, request, [], body_format: :binary)
    {status, body}
  end

  # --- helpers ----------------------------------------------------------------------

  @updates %{
    "title" => {"title", "Renamed"},
    "default model" =>
      {"defaultModelSelection", %{"instanceId" => "claude", "model" => "claude-opus-4-6"}},
    "scripts" =>
      {"scripts",
       [
         %{
           "id" => "lint",
           "name" => "Lint",
           "command" => "npm run lint",
           "icon" => "lint",
           "runOnWorktreeCreate" => false
         }
       ]},
    "automatic pull choice" => {"autoPull", true},
    "icon" => {"projectIcon", %{"kind" => "emoji", "emoji" => "🚀"}},
    "favicon path" => {"faviconPath", "public/favicon.svg"},
    "default thread workspace mode" => {"defaultThreadEnvMode", "worktree"}
  }

  defp update(context, id, "folder") do
    root = Mc.tmp_dir(context.mc, "moved")
    do_update(context, id, "workspaceRoot", root)
  end

  defp update(context, id, field) do
    {key, value} = Map.fetch!(@updates, field)
    do_update(context, id, key, value)
  end

  defp do_update(context, id, key, value) do
    context
    |> Map.put(:change, {key, value})
    |> mutate(%{"type" => "project.update", "projectId" => id, key => value})
  end

  defp changed(context, id) do
    {key, value} = context.change
    assert {:ok, %{^key => ^value, "updatedAt" => at}} = context.reply
    assert at > @old
    assert %{^key => ^value, "updatedAt" => ^at} = stored(id)
    context
  end

  defp mutate(context, mutation) do
    mutation = Map.put_new(mutation, "commandId", "cmd-#{System.unique_integer([:positive])}")
    {reply, context} = World.call(context, "projects.mutate", mutation)
    Map.put(context, :reply, reply)
  end

  defp model, do: %{"instanceId" => "codex", "model" => "gpt-5.4"}

  defp script,
    do: %{
      "id" => "test",
      "name" => "Test",
      "command" => "npm test",
      "icon" => "test",
      "runOnWorktreeCreate" => false
    }

  # The project as stored on the MC, or nil.
  defp stored(id) do
    HalC2.StreamState.get(HalC2.StreamState.load(HalC2.Store.path(), id), "project")[id]
  end

  defp seq(id) do
    Enum.find_value(HalC2.Store.list_streams(HalC2.Store.path()), &(&1.id == id && &1.seq))
  end

  defp thread_deleted(context, title) do
    id = World.thread_id(context, title)

    HalC2.StreamState.get(HalC2.StreamState.load(HalC2.Store.path(), id), "thread")[id][
      "deletedAt"
    ]
  end

  # The project's row as a client subscribed to the shell first sees it.
  defp shell_row(context, id) do
    HalC2.Streams.flush_shell(id)
    :sys.get_state(HalC2.Shell)
    client = Mc.sub(World.client(context), 900, %{"type" => "shell"})
    {frame, client} = Mc.await(client, &(&1["t"] == "shell"))
    Mc.unsub(client, 900)
    assert [row] = for([_mc, ^id, "project", row] <- frame["rows"], do: row)
    row
  end

  # `~` is the scenario's `$HOME` (`HalC2.Test.Mc.Host`), set once for the scenario, as
  # the MC expands it.
  defp home(context), do: tap(context, &Mc.Host.home/1)

  defp path(context, "~/" <> _ = path), do: Mc.Host.path(context, path)
  defp path(_context, path), do: path
end

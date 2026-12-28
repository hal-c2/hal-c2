defmodule HalC2.Steps.Files.RemovingAndListingProjects do
  @moduledoc """
  Steps for `features/files/removing-and-listing-projects.feature`: project updates
  and deletes over `projects.mutate`, the automatic pull an MC runs at boot, and the
  project commands of the command line (`HalC2.ProjectCommand`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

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

  step "{string} and {string} have automatic pull on", %{args: [first, second]} = context do
    root = Host.path(context, "/home/sam/#{second}")
    File.mkdir_p!(root)
    World.git!(root, ~w(init -q -b main))
    commit(root, "init")
    context = World.create_project(context, second, %{"workspaceRoot" => root})

    Enum.reduce([first, second], context, &(&2 |> auto_pull(&1, true) |> behind(&1)))
  end

  # The pull stops in its checkout until the scenario lets it go on to fail, so what the
  # MC does meanwhile does not wait for it. "the MC starts" then boots a whole MC.
  step "pulling {string} fails", %{args: [project]} = context do
    gate = Path.join(Mc.tmp_dir(context.mc, "pull"), "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    # Opened both ways, so it waits for no reader: a pull still held ends with the test.
    ExUnit.Callbacks.on_exit(fn -> System.cmd("sh", ["-c", ~s(echo go 1<>"$1"), "sh", gate]) end)

    context
    |> refused_part_way(project, "read x < #{sh(gate)}; false")
    |> Map.put(:pull_gate, gate)
  end

  @doc """
  "the MC starts" for a scenario whose automatic pull is held: the whole application,
  booted in a VM of its own on the scenario's home, since the test's own MC runs its
  boot tasks one after the other. The boot returns only once the application is up.
  """
  def boot_app(context) do
    Mc.stop(context.mc)
    peer = Mc.start_peer(context.mc, env: [home: context.mc.home])
    mc = %{context.mc | port: :erpc.call(peer, HalC2.Web, :port, [])}

    log = Path.join(Mc.tmp_dir(mc, "log"), "mc.log")
    handler = %{config: %{file: String.to_charlist(log)}}
    :ok = :erpc.call(peer, :logger, :add_handler, [:pull_log, :logger_std_h, handler])

    Map.merge(context, %{mc: mc, clients: %{}, booted: %{node: peer, log: log}})
  end

  step "clients are served as soon as the MC is ready", context do
    # The pull of "shop" is still held: a client gets its projects all the same.
    pulling = boot_task(context, :auto_pull)
    assert is_pid(pulling)

    client = context |> World.client() |> Mc.sub(910, %{"type" => "shell"})
    {frame, client} = Mc.await(client, &(&1["t"] == "shell" and &1["id"] == 910))
    titles = for [_mc, _id, "project", row] <- frame["rows"], do: row["title"]
    assert Enum.sort(titles) == ["api", "shop"]

    assert boot_task(context, :auto_pull) == pulling
    context |> World.put_client(client) |> Map.put(:pulling, Process.monitor(pulling))
  end

  step "{string} is still pulled once in the background", %{args: [project]} = context do
    %{pulling: ref, pull_gate: gate} = context
    # Returns once the pull has come to the gate and is let through.
    {_, 0} = System.cmd("sh", ["-c", ~s(echo go > "$1"), "sh", gate])
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, HalC2.Test.Wait.ms()

    root = World.project(context, project).root
    assert head(root) == context.upstream_heads[project]
    moves = root |> World.git!(~w(reflog --format=%gs)) |> String.split("\n", trim: true)
    assert Enum.count(moves, &String.starts_with?(&1, "pull")) == 1
    context
  end

  step "the failure to pull {string} is logged", %{args: [project]} = context do
    root = World.project(context, project).root
    refute head(root) == context.upstream_heads[project]
    :ok = :erpc.call(context.booted.node, :logger_std_h, :filesync, [:pull_log])
    log = File.read!(context.booted.log)
    assert [_, _] = String.split(log, "automatic pull of #{root} failed")
    context
  end

  step "a project that pulls automatically", context do
    context = context |> auto_pull("shop", true) |> behind("shop")
    # No timed fetch: it would read the checkout whether or not the pull asked.
    context =
      World.put_settings(context, %{"backgroundActivity" => %{"profile" => "battery-saver"}})

    # What a client's status subscription starts its watcher under.
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    context
  end

  step "an automatic pull fails part-way", context do
    %{root: root} = World.project(context, "shop")
    context = context |> refused_part_way("shop", "false") |> World.watch_vcs(root)
    refute context.vcs.local["hasWorkingTreeChanges"]
    # The watcher's own first reads end here, so what follows is what the pull asked for.
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, root)
    HalC2.Test.VcsWatch.settle(watch)

    context = World.capture_log(context)
    :ok = HalC2.Projects.auto_pull()
    assert World.logged(context) =~ "automatic pull of #{root} failed"
    refute head(root) == context.upstream_head
    context
  end

  step "the project's changes are read again and show what is on disk", context do
    %{root: root} = World.project(context, "shop")
    on_disk = changed_on_disk(root)
    # What the pull wrote before the file it could not: the failure left something to show.
    assert "upstream.txt" in on_disk

    {_event, context} =
      World.await_vcs(context, fn event ->
        files = get_in(event, ["local", "workingTree", "files"]) || []
        Enum.sort(Enum.map(files, & &1["path"])) == on_disk
      end)

    context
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
    if busy = context[:busy_ms], do: hold_store(busy)
    asked = System.monotonic_time(:millisecond)
    reply = HalC2.ProjectCommand.run(argv, context[:operator_cwd] || home, home)
    took = System.monotonic_time(:millisecond) - asked
    context = Map.merge(context, %{command: reply, command_ms: took, projects_before: before})

    # A project it added is the scenario's under its title.
    case {argv, reply} do
      {["add" | _], {:ok, ["Added " <> line]}} ->
        [id, title, root] = String.split(line, "\t")
        put_in(context, [:projects, title], %{id: id, root: root})

      _ ->
        context
    end
  end

  step "the folder belongs to an archived project", context do
    script = %{
      "id" => "test",
      "name" => "Test",
      "command" => "make test",
      "icon" => "test",
      "runOnWorktreeCreate" => false
    }

    context =
      context
      |> World.create_project("shop", %{"scripts" => [script]})
      |> World.create_thread("kept", "shop")

    %{id: id} = World.project(context)
    archive = %{"type" => "project.update", "projectId" => id, "archived" => true}
    {:ok, before} = HalC2.Projects.mutate(archive)
    assert is_binary(before["archivedAt"])
    Map.put(context, :archived, before)
  end

  step "the user adds that folder again from the command line", context do
    home = Host.path(context, "/home/sam")
    argv = ["add", World.project(context).root]
    Map.put(context, :command, HalC2.ProjectCommand.run(argv, home, home))
  end

  step "the same project becomes active and the command reports its restoration", context do
    %{id: id, root: root} = World.project(context)
    assert context.command == {:ok, ["Unarchived #{id}\tshop\t#{root}"]}
    row = World.await_row(id, &(not Map.has_key?(&1, "archivedAt")))
    kept = ~w(id title workspaceRoot scripts defaultModelSelection trusted)
    assert Map.take(row, kept) == Map.take(context.archived, kept)
    assert [_script] = row["scripts"]
    assert [%{"id" => ^id}] = HalC2.Projects.stored()
    assert World.await_row(World.thread_id(context, "kept"), & &1)["projectId"] == id
    context
  end

  # The MC answers its probe meanwhile, but writes nothing until the store goes on.
  defp hold_store(ms) do
    store = Process.whereis(HalC2.Store)
    :ok = :sys.suspend(store)
    {:ok, _} = :timer.apply_after(ms, :sys, :resume, [store])
  end

  step "the MC is running but takes a few seconds to apply a change", context do
    assert {:ok, _url, _token} = HalC2.Web.local_mc()
    Map.put(context, :busy_ms, 3_000)
  end

  step "the command waits for the MC's reply and reports {string} added",
       %{args: [title]} = context do
    assert context.command_ms >= context.busy_ms
    assert {:ok, ["Added " <> line]} = context.command
    assert [_id, ^title, _root] = String.split(line, "\t")
    context
  end

  step "it does not report a failure for a project that was added", context do
    refute match?({:error, _}, context.command)
    %{id: id, root: root} = World.project(context, "api")
    World.await_row(id, &(&1["workspaceRoot"] == root and &1["deletedAt"] == nil))
    context
  end

  step "the command skips the dead server and lists the stored projects offline", context do
    # No MC of this home is up, so the lines can only come from the store on disk.
    refute Process.whereis(HalC2.Store)
    %{id: id, root: root} = World.project(context, "shop")
    assert context.command == {:ok, ["#{id}\tshop\t#{root}"]}
    context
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
    head = head(other)

    context
    |> Map.merge(%{bare: origin, upstream_head: head})
    |> Map.update(:upstream_heads, %{project => head}, &Map.put(&1, project, head))
    |> Map.update(:upstream_clones, %{project => other}, &Map.put(&1, project, other))
  end

  # `behind/2`'s upstream gains a file the checkout's git must filter and cannot: the
  # pull writes the files before it, runs `filter`, and fails with HEAD where it was.
  defp refused_part_way(context, project, filter) do
    %{root: root} = World.project(context, project)
    other = context.upstream_clones[project]
    File.write!(Path.join(other, ".gitattributes"), "z.txt filter=refused\n")
    File.write!(Path.join(other, "z.txt"), "z")
    commit(other, "refused")
    World.git!(other, ~w(push -q origin main))

    for {key, value} <- [smudge: filter, clean: "cat", required: "true"],
        do: World.git!(root, ["config", "filter.refused.#{key}", value])

    head = head(other)

    context
    |> put_in([:upstream_heads, project], head)
    |> Map.put(:upstream_head, head)
  end

  # The pid of a task the booted MC started last, `:undefined` or nil once it is done.
  defp boot_task(context, id) do
    children = :erpc.call(context.booted.node, Supervisor, :which_children, [HalC2.Supervisor])
    with {^id, pid, _type, _modules} <- List.keyfind(children, id, 0), do: pid
  end

  defp changed_on_disk(root) do
    root
    |> World.git!(~w(status --porcelain --untracked-files=all))
    |> String.split("\n", trim: true)
    |> Enum.map(&(&1 |> String.trim_leading() |> String.split(" ", parts: 2) |> List.last()))
    |> Enum.map(&String.trim/1)
    |> Enum.sort()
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

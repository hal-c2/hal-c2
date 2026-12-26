defmodule HalC2.Steps.Files.ProjectFile do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/files/project-file.feature`: how deep `vcs.createWorktree`
  fills submodules (the checkout's hal-c2.json against the project's settings), which
  setup script a thread's new worktree runs (`HalC2.WorktreeSetup`, each script writing
  its name to `ran.txt` in the worktree), and the icon hal-c2.json names. The checkout gets a submodule "middle" that has its own
  submodule "inner", each holding a README.md.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{CloneGate, Mc}
  alias HalC2.Test.Mc.World

  step "the checkout's hal-c2.json asks for {string} submodules", %{args: [mode]} = context do
    context |> submodules() |> commit_hal_c2_json(JSON.encode!(%{"worktreeSubmodules" => mode}))
  end

  step "the checkout's hal-c2.json has comments and asks for {string} submodules and names {string} as its icon",
       %{args: [mode, icon]} = context do
    text = """
    // shared defaults /* not a block */
    {
      /* how deep submodules go, http://example.com/*/
      "worktreeSubmodules": #{JSON.encode!(mode)},
      "iconPath": #{JSON.encode!(icon)}, // the mark
    }
    """

    context = context |> submodules() |> commit_hal_c2_json(text)
    write(World.project(context).root, icon, ~s(<svg xmlns="http://www.w3.org/2000/svg"/>\n))
    context
  end

  step "the checkout's hal-c2.json is not valid JSON", context do
    context |> submodules() |> commit_hal_c2_json("{\"worktreeSubmodules\": ")
  end

  step "the project's settings asks for {string} submodules", %{args: [mode]} = context do
    context |> submodules() |> project_setting(mode)
  end

  step "the project's settings ask for {string} submodules", %{args: [mode]} = context do
    context |> submodules() |> project_setting(mode)
  end

  step "{string} has no hal-c2.json and no submodule setting", %{args: [project]} = context do
    context = submodules(context)
    refute File.exists?(Path.join(World.project(context, project).root, "hal-c2.json"))
    refute HalC2.Settings.for_project(World.project(context, project).id)["worktreeSubmodules"]
    context
  end

  step "a new worktree is created for {string}", %{args: [project]} = context do
    root = World.project(context, project).root
    branch = "hal-c2/worktree-#{System.unique_integer([:positive])}"

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "main",
        "newRefName" => branch
      })

    assert {:ok, %{"worktree" => %{"path" => path}}} = reply
    Map.put(context, :worktree, path)
  end

  step "its submodules are filled one level deep", context do
    assert filled?(context, "middle")
    refute filled?(context, "middle/inner")
    context
  end

  step "its submodules are filled not at all", context do
    refute filled?(context, "middle")
    context
  end

  step "its submodules are filled at every level", context do
    assert filled?(context, "middle")
    assert filled?(context, "middle/inner")
    context
  end

  # --- submodules that are slow or fail --------------------------------------------------

  # Two minutes no test waits for: see `two_minutes/1`.
  step "a submodule of {string} takes two minutes to clone", %{args: [project]} = context do
    context = submodules(context)
    root = World.project(context, project).root
    test = self()
    HalC2.Test.Env.put_app(:worktree_timeout, HalC2.Vcs.worktree_timeout())

    # The listener lives as long as the process it was started for.
    clock = spawn(fn -> receive do: (:tick -> two_minutes(test)) end)
    port = CloneGate.listen(clock)
    send(clock, :tick)

    World.git!(root, ["config", "filter.held.smudge", CloneGate.smudge(port, "checkout")])
    write(root, ".gitattributes", "held.txt filter=held\n")
    write(root, "held.txt", "held\n")
    World.git!(root, ~w(add .gitattributes held.txt))
    World.git!(root, ~w(commit -q -m held))

    submodule_url(root, "middle", &CloneGate.transport_url(port, "clone", &1))
    pin(context, root)
  end

  step "the submodule is filled in full before the worktree is ready", context do
    # The clone went on past every limit, and the worktree was answered with after it.
    assert_received :two_minutes_passed
    assert_pinned(context)
    context
  end

  step "a new worktree needs two submodules", context do
    context = submodules(context)
    root = World.project(context).root
    add_submodule(root, World.git_repo(context, "lost"), "lost")
    pin(context, root)
  end

  step "one clones successfully and the other fails", context do
    root = World.project(context).root
    submodule_url(root, "lost", &(&1 <> "-gone"))
    # The remote has moved on from what the project uses.
    middle = World.git!(root, ~w(config submodule.middle.url))
    World.git!(middle, ~w(commit -q --allow-empty -m newer))

    {{:ok, %{"worktree" => %{"path" => path}}}, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "main",
        "newRefName" => "hal-c2/two-submodules"
      })

    assert File.ls!(Path.join(path, "lost")) == []
    Map.put(context, :worktree, path)
  end

  step "the successful submodule is checked out at the pinned commit", context do
    assert_pinned(context)
    context
  end

  # --- no project file ------------------------------------------------------------------

  step "the project has neither hal-c2.json nor t3.json", context do
    context = context |> submodules() |> World.capture_log()
    root = World.project(context).root
    for file <- ~w(hal-c2.json t3.json), do: refute(File.exists?(Path.join(root, file)))
    context
  end

  # Everything the MC reads of the file: its actions, Space files, submodule depth and icon.
  step "the MC reads the project's settings", context do
    project = World.project(context)
    Mc.ensure(HalC2.Space.Files)

    {spaces, context} =
      World.call!(context, "space.files.list", %{"projectId" => project.id})

    {%{"worktree" => %{"path" => path}}, context} =
      World.call!(context, "vcs.createWorktree", %{
        "cwd" => project.root,
        "refName" => "main",
        "newRefName" => "hal-c2/defaults"
      })

    Map.merge(context, %{
      offered: HalC2.ProjectFile.scripts(project.root),
      space_files: spaces,
      worktree: path,
      favicon: HalC2.ProjectFavicon.resolve(project.root)
    })
  end

  step "the project uses the defaults", context do
    assert context.offered == []
    assert context.space_files["config"] == "default"
    assert "README.md" in Enum.map(context.space_files["files"], & &1["relativePath"])
    assert filled?(context, "middle/inner")
    assert context.favicon == nil
    context
  end

  step "no read failure is reported or logged", context do
    refute World.logged(context) =~ ~r/project file|hal-c2\.json|t3\.json|enoent|no such file/i
    context
  end

  # --- the setup script -----------------------------------------------------------------

  step "the checkout's hal-c2.json marks {string} to run on new worktrees",
       %{args: [name]} = context do
    commit_hal_c2_json(context, project_file([setup(name)]))
  end

  step "the checkout's hal-c2.json marks {string} and then {string} to run on new worktrees",
       %{args: [first, second]} = context do
    windows = %{
      setup(second)
      | "command" => "New-Item -ItemType File -Path ran.txt -Value '#{second}'"
    }

    commit_hal_c2_json(context, project_file([setup(first), Map.delete(windows, "async")]))
  end

  step "the checkout's hal-c2.json marks {string} to run on new worktrees with an unknown icon",
       %{args: [name]} = context do
    context
    |> World.capture_log()
    |> commit_hal_c2_json(project_file([Map.put(setup(name), "icon", "rocket")]))
  end

  step "the project folder of {string} has an uncommitted hal-c2.json marking {string} to run on new worktrees",
       %{args: [project, name]} = context do
    File.write!(
      Path.join(World.project(context, project).root, "hal-c2.json"),
      project_file([setup(name)])
    )

    context
  end

  step "{string} has no saved actions", %{args: [project]} = context do
    World.await_row(World.project(context, project).id, &(&1["scripts"] in [nil, []]))
    context
  end

  step "{string} has the saved action {string} marked to run on new worktrees",
       %{args: [project, name]} = context do
    id = World.project(context, project).id
    scripts = [Map.put(setup(name), "id", World.slug(name))]

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "scripts" => scripts
      })

    World.await_row(id, &(&1["scripts"] == scripts))
    context
  end

  step "{string} imports its setup actions from hal-c2.json", %{args: [project]} = context do
    id = World.project(context, project).id
    root = World.project(context, project).root

    scripts =
      Enum.map(HalC2.ProjectFile.scripts(root), &Map.put(&1, "id", World.slug(&1["name"])))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "scripts" => scripts
      })

    World.await_row(id, &(&1["scripts"] == scripts))
    context
  end

  step "the branch {string} changes the command of {string}", %{args: [branch, name]} = context do
    changed = %{setup(name) | "command" => "echo 'changed' > ran.txt"}
    commit_on_branch(context, branch, project_file([changed]))
  end

  step "the branch {string} adds a hal-c2.json marking {string} to run on new worktrees",
       %{args: [branch, name]} = context do
    commit_on_branch(context, branch, project_file([setup(name)]))
  end

  step "a thread starts in a new worktree of {string}", %{args: [project]} = context do
    context |> World.agents() |> World.launch_in_worktree(project)
  end

  step "a thread starts in a new worktree of {string} from {string}",
       %{args: [project, branch]} = context do
    context
    |> World.agents()
    |> World.launch_in_worktree(project, "list the files", %{"baseRef" => branch})
  end

  step "the new worktree skips the setup script until it is imported", context do
    {snapshot, context} = setup_done(context)

    assert %{
             "status" => "skipped",
             "detail" =>
               "the checkout's setup script was not run; import or save the setup action under Settings › Project › Actions first"
           } = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    assert World.setup_stage(snapshot, "agent") == "done"
    refute File.exists?(Path.join(snapshot["worktreePath"], "ran.txt"))
    context
  end

  step "the new worktree skips the setup script because the project is untrusted", context do
    {snapshot, context} = setup_done(context)

    assert %{"status" => "skipped", "detail" => detail} =
             Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    assert detail =~ "project is not trusted"
    assert World.setup_stage(snapshot, "agent") == "done"
    refute File.exists?(Path.join(snapshot["worktreePath"], "ran.txt"))
    context
  end

  step "{string} runs in the new worktree", %{args: [name]} = context do
    {snapshot, context} = setup_done(context)
    assert World.setup_stage(snapshot, "setup-script") == "done"
    assert %{"name" => ^name} = snapshot["setupScript"]
    assert File.read!(Path.join(snapshot["worktreePath"], "ran.txt")) == name <> "\n"
    context
  end

  step "the new worktree runs no setup script", context do
    {snapshot, context} = setup_done(context)
    assert World.setup_stage(snapshot, "setup-script") == "skipped"
    assert World.setup_stage(snapshot, "agent") == "done"
    refute File.exists?(Path.join(snapshot["worktreePath"], "ran.txt"))
    context
  end

  step "a warning is logged that the project file was ignored", context do
    assert World.logged(context) =~ "ignoring the project file in"
    context
  end

  # --- the file from before the rename --------------------------------------------------

  step "the checkout has a {string} declaring the action {string} and no hal-c2.json",
       %{args: [file, name]} = context do
    root = World.project(context).root
    refute File.exists?(Path.join(root, "hal-c2.json"))
    File.write!(Path.join(root, file), project_file([action(name)]))
    context
  end

  step "the checkout has a {string} declaring the action {string} and a hal-c2.json that cannot be read",
       %{args: [file, name]} = context do
    root = World.project(context).root
    # A directory: there, and unreadable even to root.
    File.mkdir!(Path.join(root, "hal-c2.json"))
    File.write!(Path.join(root, file), project_file([action(name)]))
    World.capture_log(context)
  end

  # What the MC reads of the checkout's actions: what a worktree's setup runs or asks to
  # be imported.
  step "the user looks at the actions of {string}", %{args: [project]} = context do
    root = World.project(context, project).root
    Map.put(context, :offered, HalC2.ProjectFile.scripts(root))
  end

  step "{string} is offered to import from the project file", %{args: [name]} = context do
    project = World.project(context)
    command = action(name)["command"]
    assert [%{"name" => ^name, "command" => ^command}] = context.offered
    # Offered, not taken: the project has saved nothing of it.
    World.await_row(project.id, &(&1["scripts"] in [nil, []]))
    context
  end

  step "no actions are offered from either file", context do
    assert context.offered == []
    context
  end

  step "a warning is logged that the project file could not be read", context do
    assert World.logged(context) =~ "ignoring the project file in"
    assert World.logged(context) =~ "illegal operation on a directory"
    context
  end

  # --- the icon ------------------------------------------------------------------------

  step "the checkout's hal-c2.json names {string} as its icon", %{args: [icon]} = context do
    root = World.project(context).root
    File.write!(Path.join(root, "hal-c2.json"), JSON.encode!(%{"iconPath" => icon}))

    write(
      root,
      icon,
      ~s(<svg xmlns="http://www.w3.org/2000/svg"><rect width="4" height="4"/></svg>\n)
    )

    context
  end

  step "the checkout also has {string}", %{args: [file]} = context do
    write(World.project(context).root, file, <<0, 0, 1, 0, 1, 0>>)
    context
  end

  step "{string} is served", %{args: [file]} = context do
    assert {200, body} = context.icon
    assert body == File.read!(Path.join(World.project(context).root, file))
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp submodules(%{submodules: true} = context), do: context

  defp submodules(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    allow_file_submodules()
    inner = World.git_repo(context, "inner")
    middle = World.git_repo(context, "middle")
    add_submodule(middle, inner, "inner")
    add_submodule(World.project(context).root, middle, "middle")
    Map.put(context, :submodules, true)
  end

  # Has the submodule `name` cloned from `url` of its address, in every worktree of `root`.
  defp submodule_url(root, name, url) do
    key = "submodule.#{name}.url"
    World.git!(root, ["config", key, url.(World.git!(root, ["config", key]))])
  end

  # Stands in for the time a clone takes. It holds the worktree's own checkout until every
  # limit the MC gives one from there on is a millisecond, then has the clone outlast that.
  defp two_minutes(test) do
    checkout = CloneGate.await("checkout")
    Application.put_env(:hal_c2, :worktree_timeout, 1)
    CloneGate.release(checkout, "ok")
    clone = CloneGate.await("clone")
    send(test, :two_minutes_passed)
    CloneGate.release(clone, "ok")
  end

  # Remembers the commit `root` uses of the submodule "middle".
  defp pin(context, root),
    do: Map.put(context, :pinned, World.git!(root, ~w(rev-parse HEAD:middle)))

  # "middle" has every file of the commit the project uses, and so has its own submodule.
  defp assert_pinned(context) do
    middle = Path.join(context.worktree, "middle")
    assert World.git!(middle, ~w(rev-parse HEAD)) == context.pinned
    assert World.git!(middle, ~w(status --porcelain)) == ""
    assert World.git!(context.worktree, ~w(status --porcelain)) == ""
    assert filled?(context, "middle")
    assert filled?(context, "middle/inner")
  end

  # Local submodules need the file protocol, for the MC's git as much as ours, and the ones
  # a test holds `ext`.
  defp allow_file_submodules do
    previous =
      for key <-
            ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1),
          do: {key, System.get_env(key)}

    System.put_env(%{
      "GIT_CONFIG_COUNT" => "2",
      "GIT_CONFIG_KEY_0" => "protocol.file.allow",
      "GIT_CONFIG_VALUE_0" => "always",
      "GIT_CONFIG_KEY_1" => "protocol.ext.allow",
      "GIT_CONFIG_VALUE_1" => "always"
    })

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- previous,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))
    end)
  end

  defp add_submodule(root, url, path) do
    World.git!(root, ["submodule", "add", "-q", url, path])
    World.git!(root, ["commit", "-q", "-m", "add #{path}"])
  end

  defp commit_hal_c2_json(context, text) do
    root = World.project(context).root
    File.write!(Path.join(root, "hal-c2.json"), text)
    World.git!(root, ~w(add hal-c2.json))
    World.git!(root, ~w(commit -q -m hal-c2.json))
    context
  end

  # Commits hal-c2.json on a new `branch`, leaving the checkout where it was.
  defp commit_on_branch(context, branch, text) do
    root = World.project(context).root
    World.git!(root, ["checkout", "-q", "-b", branch])
    commit_hal_c2_json(context, text)
    World.git!(root, ["checkout", "-q", "-"])
    context
  end

  defp action(name), do: %{"name" => name, "command" => "bun dev", "icon" => "play"}

  defp project_file(scripts), do: JSON.encode!(%{"scripts" => scripts})

  # A script that blocks the agent until it has written its name to ran.txt.
  defp setup(name),
    do: %{
      "name" => name,
      "command" => "echo #{sh(name)} > ran.txt",
      "icon" => "configure",
      "runOnWorktreeCreate" => true,
      "async" => false
    }

  defp setup_done(context), do: World.await_setup(context, &(&1["phase"] != "running"))

  defp project_setting(context, mode) do
    {settings, version} = HalC2.Settings.get()
    id = World.project(context).id

    overrides =
      Map.put(settings["projectSettingsOverrides"] || %{}, id, %{"worktreeSubmodules" => mode})

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    context
  end

  defp filled?(context, path), do: File.exists?(Path.join([context.worktree, path, "README.md"]))

  defp write(root, file, contents) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end
end

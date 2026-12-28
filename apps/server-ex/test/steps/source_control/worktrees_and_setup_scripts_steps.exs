defmodule HalC2.Steps.SourceControl.WorktreesAndSetupScripts do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/source-control/worktrees-and-setup-scripts.feature`: new
  threads prepared in their own worktree (`HalC2.WorktreeSetup`, launched with
  `World.launch_in_worktree/4`), worktrees made and removed over `vcs.*`, and the
  agent's worktree tools (`HalC2.Mcp`). Setup progress arrives as snapshots, kept in
  order under `context.setup_snapshots`; the agent is the fake Codex app server.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{Fifo, Mc}
  alias HalC2.Test.Mc.World

  @stages %{
    "Fetch base branch" => "fetch",
    "Check out files" => "checkout",
    "Init submodules" => "submodules",
    "Run setup script" => "setup-script",
    "Start agent" => "agent"
  }

  step "a connected environment with the git project {string} whose default branch is {string}",
       %{args: [title, branch]} = context do
    context = World.create_project(context, title)
    assert World.git!(World.project(context, title).root, ~w(branch --show-current)) == branch
    World.put_client(context, World.client(context))
  end

  # --- making worktrees ------------------------------------------------------------

  step "a worktree is created for the branch {string} with no path given",
       %{args: [branch]} = context do
    create_worktree(context, branch)
  end

  # Every 50th character is a slash, so no part of the ref passes the filesystem's limit.
  step "two branches of {int} characters that share their first {int}",
       %{args: [length, shared]} = context do
    branch = fn letter ->
      for i <- 0..(length - 1), into: "" do
        cond do
          rem(i, 50) == 49 and i < length - 1 -> "/"
          i < shared -> "a"
          true -> letter
        end
      end
    end

    Map.put(context, :branches_to_make, [{nil, branch.("b")}, {nil, branch.("c")}])
  end

  step "a worktree is created for each with no path given", context do
    {worktrees, context} =
      Enum.map_reduce(context.branches_to_make, context, fn {title, branch}, context ->
        context = create_worktree(context, branch, title)
        {context.worktree, context}
      end)

    Map.put(context, :worktrees, worktrees)
  end

  step "each folder name is {int} characters: the start of the branch and a hash of the whole name",
       %{args: [length]} = context do
    for %{path: path, branch: branch} <- context.worktrees do
      assert_short_folder(path, branch, length)
    end

    context
  end

  step "the two folders differ", context do
    [first, second] = Enum.map(context.worktrees, &Path.basename(&1.path))
    refute first == second
    context
  end

  step "each branch keeps its full name", context do
    for %{path: path, branch: branch} <- context.worktrees,
        do: assert(World.git!(path, ~w(branch --show-current)) == branch)

    context
  end

  # A repository other than the scenario's project is made at the folder it is named by.
  # Folder names are compared whatever their case on every system, as macOS does.
  step ~r/^the branch "(?<first>[^"]+)" of "(?<project>[^"]+)"(?: on macOS)? and the branch "(?<second>[^"]+)" of "(?<other>[^"]+)"(?: on macOS)?$/,
       %{args: [first, project, second, other]} = context do
    context =
      for "~/" <> _ = folder <- [project, other], reduce: context do
        context ->
          root = Mc.Host.path(context, folder)
          File.mkdir_p!(Path.dirname(root))
          File.cp_r!(World.git_repo(context, "app"), root)
          id = String.replace(folder, ["~/", "/"], "-") |> String.trim("-")
          World.create_project(context, folder, %{"projectId" => id, "workspaceRoot" => root})
      end

    Map.put(context, :branches_to_make, [{project, first}, {other, second}])
  end

  step "the two worktrees are made in different folders", context do
    for %{path: path, root: root, branch: branch} <- context.worktrees do
      assert path in World.worktrees(root)
      assert World.git!(path, ~w(branch --show-current)) == branch
    end

    [first, second] = Enum.map(context.worktrees, &String.downcase(&1.path))
    refute first == second
    context
  end

  # Every character but the first is a four-byte emoji, so the cut falls among them.
  step "a worktree is created with no path given for a long branch whose 40th character is an emoji",
       context do
    branch = "a" <> String.duplicate("😀", 60)
    assert String.at(branch, 39) == "😀"
    create_worktree(context, branch)
  end

  step "its folder name holds whole characters only", context do
    %{path: path, branch: branch} = context.worktree
    assert String.valid?(Path.basename(path))
    assert_short_folder(path, branch, 40)
    context
  end

  step "it is made in the HAL-C2 home's worktrees folder under the repository and branch names",
       context do
    %{path: path, root: root, branch: branch} = context.worktree
    name = String.replace(branch, "/", "-")
    assert path == Path.join([context.mc.home, "worktrees", Path.basename(root), name])
    assert File.dir?(path)
    assert path in World.worktrees(root)
    assert World.git!(path, ~w(branch --show-current)) == branch
    context
  end

  step ~r/^"(?<project>[^"]+)" has nested submodules and the worktree submodules setting is (?<setting>recursive|top level only|skip)$/,
       %{args: [title, setting]} = context do
    context = with_submodules(context, title, nested: true)
    mode = %{"recursive" => "recursive", "top level only" => "top-level", "skip" => "none"}

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{
        World.project(context, title).id => %{"worktreeSubmodules" => mode[setting]}
      }
    })
  end

  step "a worktree is created", context do
    create_worktree(context, "feature/modules")
  end

  # --- the worktree location (`HalC2.WorktreeLocation`) -------------------------------

  # A worktree made at the default first, then the location set to a folder outside the
  # HAL-C2 home that does not exist yet, as a mounted drive's would.
  step "the worktree location setting holds an absolute path, including on another drive",
       context do
    context = create_worktree(context, "feature/before")
    before = context.worktree
    location = Path.join(Mc.tmp_dir(context.mc, "other-drive"), "worktrees")
    refute File.exists?(location)

    context
    |> World.put_settings(%{"worktreesDirectory" => location})
    |> Map.merge(%{location: location, before: before})
  end

  step "it is at {string} and existing worktrees stay put",
       %{args: ["<location>/<repo>/<branch>"]} = context do
    %{path: path, root: root, branch: branch} = context.worktree
    name = String.replace(branch, "/", "-")
    assert path == Path.join([context.location, Path.basename(root), name])
    assert World.git!(path, ~w(branch --show-current)) == branch

    before = context.before

    assert before.path ==
             Path.join([context.mc.home, "worktrees", Path.basename(root), "feature-before"])

    assert File.dir?(before.path)
    assert Enum.sort([path, before.path]) -- World.worktrees(root) == []
    context
  end

  # A Windows drive path synced to this (Linux or macOS) MC is not absolute here.
  step "a path that is not absolute on the MC fails the creation, pointing to the setting",
       context do
    context = World.put_settings(context, %{"worktreesDirectory" => "D:\\worktrees"})
    root = World.project(context).root

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "main",
        "newRefName" => "feature/nowhere"
      })

    assert {:error, _message, %{"detail" => detail}} = reply
    assert detail =~ ~s(The worktree location "D:\\worktrees")
    assert detail =~ "Settings › Storage"
    refute World.git!(root, ~w(branch --list feature/nowhere)) =~ "feature/nowhere"
    context
  end

  # The location has moved on (to the unusable path above), so the custom folder is one
  # the MC remembers rather than the current one: both are swept.
  step "storage cleanup accepts both the default and the custom folder", context do
    old = World.iso_from_now(-World.days(9))

    context =
      for {title, worktree} <- [
            {"At the default", context.before},
            {"At the location", context.worktree}
          ],
          reduce: context do
        context ->
          fields = %{"worktreePath" => worktree.path, "branch" => worktree.branch}

          context
          |> World.worktree_thread(title, nil, fields)
          |> World.patch_thread(title, %{"createdAt" => old})
      end

    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
      |> World.start_storage_cleanup()

    paths = [context.before.path, context.worktree.path]
    spellings = for path <- paths, {:ok, real} <- [HalC2.Paths.real(path)], do: {path, real}
    HalC2.StorageCleanup.sweep()
    report = HalC2.StorageCleanup.report()
    removed = for %{"outcome" => "removed", "path" => path} <- report, do: path

    for {path, real} <- spellings do
      assert path in removed or real in removed, "#{path} was not removed: #{inspect(report)}"
      refute File.exists?(path)
    end

    context
  end

  # The project's own setting, with no hal-c2.json to fall back on.
  step "the submodule setting is {string} and the project has no worktree script of its own",
       %{args: ["skip"]} = context do
    context = with_submodules(context, "shop", nested: false)
    project = World.project(context, "shop")
    refute File.exists?(Path.join(project.root, "hal-c2.json"))
    refute File.exists?(Path.join(project.root, "t3.json"))

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{project.id => %{"worktreeSubmodules" => "none"}}
    })
  end

  step "submodules are not initialized", context do
    path = context.worktree.path
    assert File.exists?(Path.join(path, ".gitmodules"))
    refute File.exists?(Path.join(path, "tools/README.md"))
    context
  end

  # --- the temporary branch's prefix (`WorktreeSetup.temporary_branch/2`) -------------

  step "no branch named after the prefix", context do
    root = World.project(context).root
    assert {_, 1} = System.cmd("git", ~w(show-ref --verify --quiet refs/heads/hal-c2), cd: root)
    context
  end

  step "a local branch named exactly <prefix>", context do
    World.git!(World.project(context).root, ~w(branch hal-c2))
    context
  end

  step "a worktree thread is provisioned", context do
    context = context |> Shared.answering_writer() |> launch("Add tax to the cart")
    {snapshot, context} = World.await_setup(context, & &1["worktreePath"])
    Map.put(context, :worktree, %{path: snapshot["worktreePath"], branch: snapshot["branch"]})
  end

  step "its temporary branch is {string}", %{args: [form]} = context do
    pattern =
      form
      |> Regex.escape()
      |> String.replace("<prefix>", "hal-c2")
      |> String.replace("<hex>", "[0-9a-f]{8}")

    assert context.worktree.branch =~ Regex.compile!("^#{pattern}$")
    context
  end

  step "the background rename to a generated name still runs for it", context do
    %{path: path, branch: temporary} = context.worktree
    thread = await_thread(context.setup_thread, &(&1["branch"] not in [nil, temporary]))
    assert thread["branch"] =~ "claude-branch"
    assert World.git!(path, ~w(branch --show-current)) == thread["branch"]
    context
  end

  step "every submodule is initialized, nested ones included", context do
    path = context.worktree.path
    assert File.exists?(Path.join(path, "tools/README.md"))
    assert File.exists?(Path.join(path, "tools/vendor/README.md"))
    context
  end

  step "only the top level submodules are initialized", context do
    path = context.worktree.path
    assert File.exists?(Path.join(path, "tools/README.md"))
    refute File.exists?(Path.join(path, "tools/vendor/README.md"))
    context
  end

  step "no submodule is initialized", context do
    path = context.worktree.path
    assert File.exists?(Path.join(path, ".gitmodules"))
    refute File.exists?(Path.join(path, "tools/README.md"))
    context
  end

  # --- launching into a new worktree -------------------------------------------------

  step "the project starts worktrees from origin and {string} has the remote {string}",
       %{args: [title, remote]} = context do
    root = World.project(context, title).root
    origin = World.git_remote(context, root, remote)

    # Origin moves ahead of the local branch, so the worktree shows which one it
    # started from.
    other = Path.join(Mc.tmp_dir(context.mc, "other"), "shop")
    World.git!(Path.dirname(other), ["clone", "-q", origin, other])

    World.git!(
      other,
      ~w(-c user.email=hal-c2@example.com -c user.name=HAL-C2 commit -q --allow-empty -m ahead)
    )

    World.git!(other, ~w(push -q origin main))

    context
    |> World.put_settings(%{
      "projectSettingsOverrides" => %{
        World.project(context, title).id => %{"newWorktreesStartFromOrigin" => true}
      }
    })
    |> Map.put(:origin_head, World.git!(other, ~w(rev-parse HEAD)))
  end

  # A project from `thread_in_git_project` has an origin: this takes it away.
  step "{string} has no remote", %{args: [title]} = context do
    root = World.project(context, title).root

    for remote <- String.split(World.git!(root, ["remote"]), "\n", trim: true),
        do: World.git!(root, ["remote", "remove", remote])

    assert World.git!(root, ["remote"]) == ""
    context
  end

  step "the user sends the first message of a thread in a new worktree", context do
    launch(context, "list the files")
  end

  step "the user sends {string} as the first message of a thread in a new worktree",
       %{args: [text]} = context do
    context |> Shared.answering_writer() |> launch(text) |> Map.put(:first_message, text)
  end

  step "the fetch stage runs before the files are checked out", context do
    {checkout, context} =
      World.await_setup(context, &(World.setup_stage(&1, "checkout") != "pending"))

    assert World.setup_stage(checkout, "fetch") == "done"
    assert Enum.any?(context.setup_snapshots, &(World.setup_stage(&1, "fetch") == "running"))

    {done, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert done["phase"] == "done"
    assert World.git!(done["worktreePath"], ~w(rev-parse HEAD)) == context.origin_head
    context
  end

  step "the fetch stage is reported as skipped", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert World.setup_stage(snapshot, "fetch") == "skipped"
    assert snapshot["phase"] == "done"
    context
  end

  step "the worktree first sits on a temporary branch", context do
    {snapshot, context} = World.await_setup(context, & &1["worktreePath"])
    assert snapshot["branch"] =~ ~r/^hal-c2\/[0-9a-f]{8}$/
    Map.put(context, :worktree, %{path: snapshot["worktreePath"], branch: snapshot["branch"]})
  end

  step "the client names the new worktree's temporary branch {string}",
       %{args: [branch]} = context do
    Map.update(context, :strategy, %{"branch" => branch}, &Map.put(&1, "branch", branch))
  end

  step "the worktree first sits on the temporary branch {string}", %{args: [branch]} = context do
    {snapshot, context} = World.await_setup(context, & &1["worktreePath"])
    assert snapshot["branch"] == branch
    Map.put(context, :worktree, %{path: snapshot["worktreePath"], branch: branch})
  end

  step "{string} has a branch named {string}", %{args: [title, branch]} = context do
    World.git!(World.project(context, title).root, ["branch", branch])
    context
  end

  # Branches are files under refs/heads, so none can be made under a branch's own name.
  step "the worktree is made on a temporary branch beside {string}", %{args: [taken]} = context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    assert snapshot["branch"] =~ ~r/^hal-c2-[0-9a-f]{8}$/
    assert World.git!(snapshot["worktreePath"], ~w(branch --show-current)) == snapshot["branch"]
    assert World.git!(World.project(context).root, ["rev-parse", "--verify", taken]) != ""
    context
  end

  step "the branch is renamed to a name the writer model derives from the message", context do
    %{path: path, branch: temporary} = context.worktree
    thread = await_thread(context.setup_thread, &(&1["branch"] not in [nil, temporary]))

    # The fake writer answers "claude branch" to the prompt carrying the message.
    assert thread["branch"] =~ "claude-branch"
    assert World.git!(path, ~w(branch --show-current)) == thread["branch"]
    assert Enum.any?(Shared.writer_prompts(context), &String.contains?(&1, context.first_message))
    context
  end

  # Or several: "hal-c2 and hal-c2-fix-login".
  step "the branch {string} already exists", %{args: [branches]} = context do
    for branch <- String.split(branches, " and "),
        do: World.git!(World.project(context).root, ["branch", branch])

    context
  end

  step "{string} and the hundred numbered names after it already exist",
       %{args: [branch]} = context do
    root = World.project(context).root

    for name <- [branch | Enum.map(1..100, &"#{branch}-#{&1}")],
        do: World.git!(root, ["branch", name])

    context
  end

  step "the temporary branch of a new worktree is renamed to {string}",
       %{args: [name]} = context do
    context = Shared.answering_writer(context)
    Shared.put_env("FAKE_TEXT_ANSWER", JSON.encode!(%{"branch" => name}))
    context = launch(context, "Add tax to the cart")
    {snapshot, context} = World.await_setup(context, & &1["worktreePath"])
    Map.put(context, :worktree, %{path: snapshot["worktreePath"], branch: snapshot["branch"]})
  end

  step "the worktree's branch is {string}", %{args: [branch]} = context do
    thread = await_thread(context.setup_thread, &(&1["branch"] == branch))
    assert World.git!(thread["worktreePath"], ~w(branch --show-current)) == branch
    context
  end

  step "the user is told no available branch name could be found for {string}",
       %{args: [name]} = context do
    item = await_error_item(context.setup_thread)
    assert item["failure"]["message"] == "Could not find an available branch name for '#{name}'."
    context
  end

  step "the worktree stays on its temporary branch", context do
    %{path: path, branch: temporary} = context.worktree
    assert temporary =~ ~r/^hal-c2\/[0-9a-f]{8}$/
    assert World.git!(path, ~w(branch --show-current)) == temporary
    assert await_thread(context.setup_thread, & &1)["branch"] == temporary
    context
  end

  # --- checkout progress and time limits ---------------------------------------------

  # A filter that takes its time on each file, so git reports between them.
  step "{string} is large enough that checking out its files takes a while",
       %{args: [title]} = context do
    root = World.project(context, title).root
    World.git!(root, ["config", "filter.slow.smudge", "sleep 0.05; cat"])
    World.git!(root, ["config", "filter.slow.clean", "cat"])

    files =
      Map.new(1..20, &{"file-#{&1}.slow", "#{&1}\n"})
      |> Map.put(".gitattributes", "*.slow filter=slow\n")

    World.commit!(root, files, "Many files")
    context
  end

  step "the \"Check out files\" stage reports the share of files checked out as it grows",
       context do
    {_, context} = World.await_setup(context, &(&1["phase"] != "running"))

    shares =
      context.setup_snapshots
      |> Enum.map(&Enum.find(&1["stages"], fn stage -> stage["id"] == "checkout" end))
      |> Enum.filter(&(&1["status"] == "running" and &1["percent"]))
      |> Enum.map(& &1["percent"])

    assert length(Enum.uniq(shares)) >= 2, inspect(shares)
    assert shares == Enum.sort(shares)
    context
  end

  step "the stage ends at its full share when the checkout finishes", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    checkout = Enum.find(snapshot["stages"], &(&1["id"] == "checkout"))
    assert %{"status" => "done", "percent" => 100} = checkout
    context
  end

  # Git that hangs on the one command: the scenario's time limit is cut to a moment, and
  # what it would be otherwise is read once that limit has been seen to stop git.
  step ~r/^"(?<project>[^"]+)" is so large that (?<action>checking out files|removing the worktree) takes 2 minutes$/,
       %{args: [_title, action]} = context do
    command = if action == "removing the worktree", do: "worktree remove", else: "worktree add"

    context =
      if action == "removing the worktree",
        do: add_worktree(context, "feature/big"),
        else: context

    git = Path.join(Mc.tmp_dir(context.mc, "git"), "git-hangs")

    File.write!(
      git,
      "#!/bin/sh\ncase \"$*\" in *#{sh(command)}*) exec sleep 120;; esac\nexec git \"$@\"\n"
    )

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    World.put_app_env(:worktree_timeout, 300)
    context
  end

  # A checkout filter that writes 100 KB for each of twenty files, and a post-checkout
  # hook that writes 1.2 MB more and ends in a line of its own.
  step "a repository has a git hook or checkout filter that emits more than 1 MiB of output",
       context do
    root = World.project(context).root
    noise = "head -c 100000 /dev/zero | tr '\\0' x >&2; echo >&2; cat"
    World.git!(root, ["config", "filter.noisy.smudge", noise])
    World.git!(root, ["config", "filter.noisy.clean", "cat"])

    files =
      Map.new(1..20, &{"file-#{&1}.noisy", "#{&1}\n"})
      |> Map.put(".gitattributes", "*.noisy filter=noisy\n")

    World.commit!(root, files, "Noisy files")
    hook = Path.join(root, ".git/hooks/post-checkout")

    File.write!(hook, """
    #!/bin/sh
    i=0
    while [ $i -lt 12 ]; do head -c 100000 /dev/zero | tr '\\0' x >&2; echo >&2; i=$((i + 1)); done
    echo "the hook is done"
    """)

    File.chmod!(hook, 0o755)
    Map.put(context, :noisy_files, files)
  end

  step "the MC creates a new worktree", context do
    context = launch(context, "list the files")
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"), 30_000)
    Map.put(context, :settled, snapshot)
  end

  # The setup keeps none of git's output, so the cut is seen on the same git run by itself.
  step "the command streams progress lines and truncates buffered output instead of failing with a buffer-limit error",
       context do
    assert context.settled["phase"] == "done", inspect(context.settled)

    shares =
      for snapshot <- context.setup_snapshots,
          %{"id" => "checkout", "status" => "running", "percent" => share} when share != nil <-
            snapshot["stages"],
          uniq: true,
          do: share

    assert length(shares) >= 2, inspect(shares)
    assert shares == Enum.sort(shares)

    path = Path.join(Mc.tmp_dir(context.mc, "noisy"), "wt")
    add = ["worktree", "add", "-b", "noisy", path, "main"]
    max = 1024 * 1024
    test = self()

    assert {:ok, %{status: 0, err: err}} =
             HalC2.Git.run(World.project(context).root, add,
               max_bytes: max,
               on_stderr: &send(test, {:streamed, byte_size(&1)})
             )

    assert streamed() > 3 * max
    assert byte_size(err) <= max
    assert String.ends_with?(err, "the hook is done\n")
    context
  end

  step "the worktree is created cleanly", context do
    %{"worktreePath" => path, "branch" => branch} = context.settled
    assert path in World.worktrees(World.project(context).root)
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert World.git!(path, ~w(status --porcelain)) == ""
    for {name, text} <- context.noisy_files, do: assert(File.read!(Path.join(path, name)) == text)
    context
  end

  # The remote answers after a second, past the short limit the MC gives its quick gits,
  # cut to less than that here. The limit the fetch itself gets is read off its run.
  step "creating a worktree needs to fetch its remote base branch over a slow network",
       context do
    root = World.project(context).root
    origin = World.git_remote(context, root)
    git = Path.join(Mc.tmp_dir(context.mc, "git"), "git-slow")

    File.write!(git, """
    #!/bin/sh
    case " $* " in *" fetch "*) sleep 1;; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    World.put_app_env(:vcs_status_limits, timeout: 500)

    context
    |> Map.put(:strategy, %{"startFromOrigin" => true})
    |> Map.put(:origin_head, ahead(context, origin, "main"))
  end

  step "the fetch takes longer than a minute but finishes within five minutes", context do
    World.worktree_services()
    run = {HalC2.Git, :run_git, 3}
    1 = :erlang.trace_pattern(run, true, [:local])
    ExUnit.Callbacks.on_exit(fn -> :erlang.trace_pattern(run, false, [:local]) end)
    :erlang.trace(Process.whereis(HalC2.WorktreeSetup), true, [:call, :set_on_spawn])
    launch(context, "list the files")
  end

  step "the base-branch fetch completes and the worktree is created instead of timing out prematurely",
       context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    assert World.setup_stage(snapshot, "fetch") == "done"
    assert World.git!(snapshot["worktreePath"], ~w(rev-parse HEAD)) == context.origin_head

    assert_received {:trace, _, :call, {HalC2.Git, :run_git, [_, ["fetch" | _], opts]}}
    assert Keyword.get(opts, :timeout, :infinity) >= 300_000, inspect(opts)
    context
  end

  # Each git ignores the stop signal and leaves a program running that does too and holds
  # git's output open, so something of all eight is still there after the limit.
  step "eight git commands on {string} ignore being stopped after their time limit",
       %{args: [title]} = context do
    root = World.project(context, title).root
    dir = Mc.tmp_dir(context.mc, "stuck")
    git = Path.join(dir, "git-stuck")

    File.write!(git, """
    #!/bin/sh
    case " $* " in
      *" --batch-check=stuck "*)
        trap '' TERM INT HUP
        sleep 600 &
        echo $! > #{sh(dir)}/$!.pid
        while :; do wait; done;;
    esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)

    ExUnit.Callbacks.on_exit(fn ->
      for pid <- stuck_pids(dir), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
    end)

    1..8
    |> Enum.map(fn _ ->
      Task.async(fn ->
        HalC2.Git.run(root, ~w(cat-file --batch-check=stuck), timeout: 2_000)
      end)
    end)
    |> Task.await_many(30_000)
    |> Enum.each(&assert({:error, "git cat-file timed out after 2000 ms"} = &1))

    Map.put(context, :stuck, dir)
  end

  step "the worktree is set up without waiting for the stuck commands", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    assert snapshot["worktreePath"] in World.worktrees(World.project(context).root)

    pids = stuck_pids(context.stuck)
    assert length(pids) == 8
    for pid <- pids, do: assert({_, 0} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
    context
  end

  step "git hangs on {string} once its new worktree is made", context do
    git = Path.join(Mc.tmp_dir(context.mc, "git"), "git-hangs")

    File.write!(
      git,
      "#!/bin/sh\ncase \"$*\" in *\"worktree add\"*) git \"$@\"; exec sleep 120;; esac\nexec git \"$@\"\n"
    )

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    World.put_app_env(:worktree_timeout, 300)
    context
  end

  # What `git worktree add` starts to fill the worktree goes on after git itself is
  # stopped, and puts back what is removed around it.
  step "git is stopped on {string} while it is still filling its new worktree", context do
    dir = Mc.tmp_dir(context.mc, "git")
    git = Path.join(dir, "git-fills")
    writer = Path.join(dir, "writer")

    File.write!(git, """
    #!/bin/sh
    case "$*" in
    *"worktree add"*)
      git "$@"
      while [ "$1" != "-b" ]; do shift; done
      path=$3
      echo "$path" > #{sh(writer <> ".path")}
      (i=0; while [ $i -lt 600 ]; do mkdir -p "$path"; : > "$path/late"; sleep 0.05; i=$((i + 1)); done) &
      echo $! > #{sh(writer <> ".pid")}
      exec sleep 120;;
    esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    World.put_app_env(:worktree_timeout, 300)
    Map.put(context, :writer, writer)
  end

  step "nothing is still writing where the worktree was", context do
    pid = String.trim(File.read!(context.writer <> ".pid"))
    assert {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0, "the checkout's writer #{pid} is still running"
    refute File.exists?(String.trim(File.read!(context.writer <> ".path")))
    context
  end

  step "a thread's worktree setup is running its script while its branch is being named",
       context do
    context = context |> Shared.answering_writer() |> put_setup(nil, "read _", false)
    writer = Path.join(Mc.tmp_dir(context.mc, "writer"), "held")
    File.write!(writer, "#!/bin/sh\nexec sleep 600\n")
    File.chmod!(writer, 0o755)
    Application.put_env(:hal_c2, :text_claude_command, writer)

    context = launch(context, "list the files")

    {snapshot, context} =
      World.await_setup(context, &(World.setup_stage(&1, "setup-script") == "running"))

    naming = :sys.get_state(HalC2.WorktreeSetup).setups[context.setup_thread].naming
    assert Process.alive?(naming)

    Map.merge(context, %{
      naming: naming,
      worktree: %{path: snapshot["worktreePath"], root: World.project(context).root}
    })
  end

  step "a thread's worktree setup is running its script after its branch was named", context do
    context = context |> Shared.answering_writer() |> put_setup(nil, "read _", false)
    context = launch(context, "list the files")

    {_, context} =
      World.await_setup(context, &(World.setup_stage(&1, "setup-script") == "running"))

    await_thread(context.setup_thread, &(&1["branch"] =~ "claude-branch"))
    context
  end

  step "a thread's worktree setup has renamed its branch and not yet said so", context do
    dir = Mc.tmp_dir(context.mc, "git")
    renamed = Path.join(dir, "renamed")
    {_, 0} = System.cmd("mkfifo", [renamed])
    git = Path.join(dir, "git-renames")

    File.write!(git, """
    #!/bin/sh
    case "$*" in *"branch -m"*) git "$@"; echo > #{sh(renamed)}; exec sleep 600;; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)

    context = context |> Shared.answering_writer() |> put_setup(nil, "read _", false)
    context = launch(context, "list the files")

    {_, context} =
      World.await_setup(context, &(World.setup_stage(&1, "setup-script") == "running"))

    # Opening the pipe waits for git to have taken the name.
    Fifo.read!(renamed)
    context
  end

  step "a thread's setup script has switched its worktree to the branch {string}",
       %{args: [branch]} = context do
    World.git!(World.project(context).root, ["branch", branch])
    switched = Path.join(Mc.tmp_dir(context.mc, "script"), "switched")
    {_, 0} = System.cmd("mkfifo", [switched])
    context = put_setup(context, nil, "git switch #{branch}; echo > #{switched}; read _", false)
    context = launch(context, "list the files")

    # Opening the pipe waits for the script to have switched.
    Fifo.read!(switched)
    context
  end

  step "the branch {string} is still in {string}", %{args: [branch, title]} = context do
    assert World.git!(World.project(context, title).root, ~w(branch --list) ++ [branch]) =~ branch
    context
  end

  step "the branch {string} is not left in {string}", %{args: [branch, title]} = context do
    refute World.git!(World.project(context, title).root, ~w(branch --list)) =~ branch
    context
  end

  # The worktree's branch is named up front, so its folder is known before the launch.
  step "the folder for the new worktree of {string} already exists", %{args: [title]} = context do
    root = World.project(context, title).root
    branch = "feature/again"
    path = elem(HalC2.Vcs.worktree_path(root, branch), 1)
    File.mkdir_p!(path)
    File.write!(Path.join(path, "notes.txt"), "mine\n")

    context
    |> Map.put(:strategy, Map.put(context[:strategy] || %{}, "branch", branch))
    |> Map.merge(%{taken_folder: path, retry_branch: branch})
  end

  step "the setup fails with git's own error", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "failed", inspect(snapshot)
    assert snapshot["error"] =~ "already exists", snapshot["error"]
    assert File.read!(Path.join(context.taken_folder, "notes.txt")) == "mine\n"
    context
  end

  step "the new branch is not left in {string}", %{args: [title]} = context do
    root = World.project(context, title).root
    assert World.git!(root, ["branch", "--list", context.retry_branch]) == ""
    context
  end

  step "trying again with the same branch name is not refused for the branch", context do
    File.rm_rf!(context.taken_folder)
    context = launch(context, "list the files")

    {_, context} =
      World.await_setup(
        context,
        &(World.setup_stage(&1, "checkout") == "done" or &1["phase"] != "running")
      )

    root = World.project(context).root
    assert World.git!(root, ["branch", "--list", context.retry_branch]) != ""
    assert File.dir?(context.taken_folder)
    context
  end

  # --- the user's locale ---------------------------------------------------------------------

  step "{string} has a post-checkout hook that fails unless the locale is UTF-8",
       %{args: [title]} = context do
    ran = Path.join(Mc.tmp_dir(context.mc, "locale"), "charmap")
    hook = Path.join(World.project(context, title).root, ".git/hooks/post-checkout")

    File.write!(hook, """
    #!/bin/sh
    charmap=$(locale charmap)
    echo "$charmap" > #{sh(ran)}
    [ "$charmap" = UTF-8 ] || { echo "this hook needs UTF-8, not $charmap" >&2; exit 1; }
    """)

    File.chmod!(hook, 0o755)
    Map.put(context, :hook_charmap, ran)
  end

  # A locale of a language when the machine has one, and a language that is not English:
  # git must still word its errors in English for the MC.
  step "the user's locale is UTF-8", context do
    {listed, 0} = System.cmd("locale", ["-a"])
    utf8 = listed |> String.split("\n", trim: true) |> Enum.filter(&(&1 =~ ~r/utf-?8$/i))
    locale = Enum.find(utf8, hd(utf8), &(not String.starts_with?(&1, "C.")))
    for name <- ~w(LC_ALL LC_CTYPE), do: World.put_env(name, "")
    World.put_env("LANG", locale)
    World.put_env("LANGUAGE", "de")
    context
  end

  step "the hook passes and the worktree is ready", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    assert snapshot["worktreePath"] in World.worktrees(World.project(context).root)
    assert File.read!(context.hook_charmap) == "UTF-8\n"
    context
  end

  step "an existing branch of the same name is still reported as already existing", context do
    World.git!(World.project(context).root, ~w(branch feature/tax))
    context = context |> Map.put(:strategy, %{"branch" => "feature/tax"}) |> launch("list them")
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "failed", inspect(snapshot)
    assert snapshot["error"] =~ "a branch named 'feature/tax' already exists", snapshot["error"]
    context
  end

  # --- long paths on Windows ---------------------------------------------------------------

  # Git for Windows as far as worktrees go: adding or removing one that holds a path past
  # 260 characters fails with git's "Filename too long" unless the command itself turns
  # `core.longpaths` on. The user's own setting is left unset or recorded off.
  step ~r/^the MC runs on Windows and Git's long-path setting is (?<setting>not set|set to false)$/,
       %{args: [setting]} = context do
    root = World.project(context).root
    if setting == "set to false", do: World.git!(root, ~w(config core.longpaths false))
    script = Path.join(Mc.tmp_dir(context.mc, "windows-git"), "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in
      *" worktree add "*|*" worktree remove "*)
        case " $* " in
          *" core.longpaths=true "*) ;;
          *) echo "error: unable to create file: Filename too long" >&2; exit 128 ;;
        esac ;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.put(context, :git_config, git_config(root))
  end

  # Committed on main, with a worktree of it to remove (made outside the MC).
  step "{string} tracks a file whose path in the worktree is longer than 260 characters",
       %{args: [title]} = context do
    root = World.project(context, title).root

    long =
      Enum.map_join(1..10, "/", fn i -> "directory-number-#{i}-with-a-long-name" end) <>
        "/a-file-with-a-rather-long-name.txt"

    assert String.length(long) > 260
    World.commit!(root, %{long => "long\n"}, "Add a long path")
    context |> add_worktree("feature/long") |> Map.put(:long_path, long)
  end

  step "it succeeds", context do
    if context[:setup_thread] do
      {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
      assert snapshot["phase"] == "done", inspect(snapshot)
      assert File.read!(Path.join(snapshot["worktreePath"], context.long_path)) == "long\n"
      context
    else
      assert {:ok, _} = context.reply
      refute File.exists?(context.worktree.path)
      context
    end
  end

  step "the user's Git configuration is unchanged", context do
    assert git_config(World.project(context).root) == context.git_config
    context
  end

  step "the checkout of a new worktree in {string} fails partway", %{args: [title]} = context do
    root = World.project(context, title).root
    File.write!(Path.join(root, ".gitattributes"), "* filter=broken\n")
    World.git!(root, ~w(add .gitattributes))
    World.git!(root, ~w(-c user.name=t -c user.email=t@t commit -q -m attributes))
    World.git!(root, ~w(config filter.broken.smudge false))
    World.git!(root, ~w(config filter.broken.required true))
    context
  end

  step "the branch is no longer being named", context do
    refute Process.alive?(context.naming)
    context
  end

  step "what the checkout started is no longer running", context do
    {_, status} = System.cmd("kill", ["-0", context.hook_pid], stderr_to_stdout: true)
    assert status != 0, "the checkout's hook #{context.hook_pid} is still running"
    context
  end

  step "it fails when the limit stops git", context do
    assert {:error, _message, %{"detail" => detail}} = context.reply
    assert detail =~ "timed out after 300 ms"
    context
  end

  step "neither the worktree nor its new branch is left in {string}",
       %{args: [title]} = context do
    root = World.project(context, title).root
    assert [_root_only] = String.split(World.git!(root, ~w(worktree list)), "\n")
    branches = World.git!(root, ~w(branch --list))
    # A launched thread's branch, or the one the user named by hand.
    refute branches =~ "hal-c2"
    refute branches =~ "feature/big"
    context
  end

  step "the user removes the worktree", context do
    remove_worktree(context, false)
  end

  step "the user creates a worktree for a new branch", context do
    root = World.project(context).root

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "main",
        "newRefName" => "feature/big"
      })

    Map.put(context, :reply, reply)
  end

  step "the git command is not stopped by the usual 30 second limit", context do
    assert elem(context.reply, 0) == :error
    assert inspect(context.reply) =~ "timed out after 300 ms"

    Application.delete_env(:hal_c2, :worktree_timeout)
    assert HalC2.Vcs.worktree_timeout() > 30_000
    context
  end

  step "it is stopped only after 5 minutes", context do
    assert HalC2.Vcs.worktree_timeout() == 5 * 60_000
    context
  end

  # --- what a worktree's branch and folder are ---------------------------------------

  step "a worktree is created for the new branch {string} based on {string}",
       %{args: [branch, "origin/" <> base]} = context do
    context = Shared.thread_in_git_project(context, "store")
    root = World.project(context, "store").root
    World.git!(root, ["branch", base])
    World.git!(root, ["push", "-q", "origin", base])
    World.git!(root, ["fetch", "-q", "origin"])

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "origin/#{base}",
        "newRefName" => branch
      })

    assert {:ok, %{"worktree" => %{"path" => path}}} = reply
    World.commit!(path, %{"tax.txt" => "10%\n"}, "Charge tax")
    Map.put(context, :worktree, %{path: path, root: root, branch: branch})
  end

  step "the pull request for {string} is created", %{args: [branch]} = context do
    context = World.create_thread(context, "Tax", "store", %{"branch" => branch})

    {events, context} =
      World.git_action(context, context.worktree.path, "create_pr", %{
        "threadId" => World.thread_id(context, "Tax")
      })

    last = List.last(events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    context
  end

  step "it targets {string}", %{args: [base]} = context do
    assert [%{"args" => args}] = World.cli_calls(context, "pr create")
    assert Enum.at(args, Enum.find_index(args, &(&1 == "--base")) + 1) == base
    context
  end

  step "its folder under the repository's name is {string}", %{args: [folder]} = context do
    %{path: path, root: root} = context.worktree
    assert Path.basename(path) == folder
    assert Path.basename(Path.dirname(path)) == Path.basename(root)
    assert File.dir?(path)
    context
  end

  step "the setup reports the stage {string} with its status", %{args: [label]} = context do
    id = Map.fetch!(@stages, label)
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    stage = Enum.find(snapshot["stages"], &(&1["id"] == id))
    assert stage, "the setup has no #{id} stage: #{inspect(snapshot["stages"])}"
    assert stage["status"] in ~w(done skipped)
    assert stage["endedAt"]
    context
  end

  step "{string} has submodules", %{args: [title]} = context do
    with_submodules(context, title, nested: false)
  end

  # --- setup scripts ------------------------------------------------------------------

  step "{string} has a setup script set to run when a worktree is created",
       %{args: [title]} = context do
    log = Path.join(Mc.tmp_dir(context.mc, "setup"), "cwd")
    # What the script's terminal tells the tools in it comes back beside its folder.
    command =
      ~s(pwd -P > #{sh(log)}; printf '%s|%s|%s' "$NO_COLOR" "$FORCE_COLOR" "$COLORTERM" > #{sh(log <> ".env")})

    context |> put_setup(title, command, false) |> Map.put(:setup_log, log)
  end

  step "the script runs in the thread's {string} terminal inside the new worktree",
       %{args: [terminal]} = context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert %{"phase" => "done", "worktreePath" => path} = snapshot
    assert %{"terminalId" => ^terminal} = snapshot["setupScript"]
    assert World.setup_stage(snapshot, "setup-script") == "done"
    # The script succeeded, so its idle terminal is closed by now (upstream #13673).
    assert World.logical(String.trim(File.read!(context.setup_log))) == path
    context
  end

  step "{string} has a setup script that prints many lines", %{args: [title]} = context do
    put_setup(context, title, "for i in $(seq 1 12); do echo line $i; done; read _", false)
  end

  step "the setup script stage shows the last 5 lines of its output as it runs", context do
    tail = for i <- 8..12, do: "line #{i}"

    {snapshot, context} =
      World.await_setup(context, fn snapshot ->
        stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
        stage["status"] == "running" and Enum.map(stage["tail"], &String.trim/1) == tail
      end)

    assert snapshot["phase"] == "running"

    # The script waits for a line; give it one and it finishes.
    type(context, "\r")
    {done, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert done["phase"] == "done"
    context
  end

  step "{string} has a setup script that prints colored text and cursor movements",
       %{args: [title]} = context do
    command = ~S"printf '\033[1;31mred\033[0m \033[2K\033[1Gplain\033[?25l\n'"
    context |> put_setup(title, command, false) |> Map.put(:expected_tail, ["red plain"])
  end

  step "{string} has a setup script that prints a progress bar that redraws one line with carriage returns",
       %{args: [title]} = context do
    command = ~S"printf 'bar 10%%\rbar 50%%\rbar 100%%\n'"

    context
    |> put_setup(title, command, false)
    |> Map.put(:expected_tail, ["bar 10%", "bar 50%", "bar 100%"])
  end

  step "{string} has a setup script that prints a single line of 1,000 characters",
       %{args: [title]} = context do
    command = ~S"printf 'x%.0s' $(seq 1 1000); echo"

    context
    |> put_setup(title, command, false)
    |> Map.put(:expected_tail, [String.duplicate("x", 400)])
  end

  step "{string} has a setup script that prints output that never ends a line",
       %{args: [title]} = context do
    command = ~S"printf 'x%.0s' $(seq 1 20000)"

    context
    |> put_setup(title, command, false)
    |> Map.put(:expected_tail, [String.duplicate("x", 400)])
  end

  # DEC's and xterm's cursor save and restore, a curly underline in a colour of its own
  # (colon parameters), a private parameter, and a sequence with an intermediate byte.
  step "a setup script uses cursor save and restore and curly underline formatting", context do
    command =
      ~S"printf '\0337step 1 of 2\0338\033[s\033[u\n\033[4:3m\033[58:2::255:0:0mstep 2 of 2\033[59m\033[4:0m\n\033[>4;2m\033#8done\n'"

    context
    |> put_setup("shop", command, false)
    |> Map.put(:expected_tail, ["step 1 of 2", "step 2 of 2", "done"])
    |> launch("list the files")
  end

  step "the user reads its output", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    Map.put(context, :read_tail, tail(snapshot))
  end

  step "only the progress text appears without stray digits or formatting codes", context do
    assert context.read_tail == context.expected_tail
    context
  end

  step "the setup script stage shows the same text without the colors and movement", context do
    shows_expected_tail(context)
  end

  step "the setup script stage shows each redraw as a line of its own", context do
    shows_expected_tail(context)
  end

  step "the setup script stage shows the first 400 characters of it", context do
    shows_expected_tail(context)
  end

  step "the setup script stage shows no more than the last few thousand characters kept in memory",
       context do
    {lines, partial} = HalC2.WorktreeSetup.script_lines("", String.duplicate("x", 20_000))
    assert lines == []
    assert String.length(partial) == 4_096
    shows_expected_tail(context)
  end

  step "{string} has a setup script that ends with a comment line", %{args: [title]} = context do
    ending_script(context, title, "(exit 4)\n# all done", 4)
  end

  step "{string} has a setup script that reads from its input until it is closed",
       %{args: [title]} = context do
    context
    |> ending_script(title, "echo waiting; cat > /dev/null; exit 5", 5)
    |> Map.put(:script_reads, true)
  end

  step "{string} has a setup script that prints a line that looks like a completion mark",
       %{args: [title]} = context do
    command = "echo __hal_c2_setup_000000000000_0; exit 6"

    context
    |> ending_script(title, command, 6)
    |> Map.put(:script_prints, "__hal_c2_setup_000000000000_0")
  end

  step "{string} has a setup script that is a few lines long with a here-document",
       %{args: [title]} = context do
    ending_script(context, title, "cat <<EOF\nhello from here\nEOF\n(exit 7)", 7)
  end

  step "{string} has a setup script that has a syntax error on its last line",
       %{args: [title]} = context do
    ending_script(context, title, "echo a\nif true; then echo b; fi; fi", 2)
  end

  # --- the shell that starts ------------------------------------------------------------

  # The setup script is one whose end the wrong shell's wrapper would miss or misread.
  step "the environment's shell setting is a shell that is not there", context do
    Shared.put_env("SHELL", Path.join(Mc.tmp_dir(context.mc, "no-shell"), "fish"))
    ending_script(context, nil, "echo ran; (exit 3)", 3)
  end

  step "the shell that starts is the system's fallback shell", context do
    assert [program | _] = HalC2.Terminal.shell()
    refute program == System.get_env("SHELL")
    assert File.exists?(program)
    context
  end

  # The MC on Windows with cmd.exe and no PowerShell: a PATH that holds a `cmd` and the
  # programs the MC and the stand-in agent need, whatever else this machine has.
  step "the only shell that starts on the Windows environment is cmd.exe", context do
    context = put_setup(context, nil, "echo ran > setup-ran.txt", false)
    bin = Mc.tmp_dir(context.mc, "windows-path")

    for name <- ~w(git sh python3 env mv rm cat ps tr), path = System.find_executable(name) do
      File.ln_s!(path, Path.join(bin, name))
    end

    ran = Path.join(bin, "cmd-ran")
    File.write!(Path.join(bin, "cmd"), "#!/bin/sh\n: > #{sh(ran)}\nexec sh\n")
    File.chmod!(Path.join(bin, "cmd"), 0o755)
    World.put_env("PATH", bin)
    World.put_app_env(:os_type, {:win32, :nt})
    assert HalC2.Terminal.shell() == [Path.join(bin, "cmd")]
    Map.put(context, :cmd_ran, ran)
  end

  step "the setup script stage fails saying the shell is not supported", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    said = "cmd.exe is not supported for setup scripts. Install PowerShell and try again."
    assert %{"phase" => "failed", "error" => ^said} = snapshot

    assert %{"status" => "failed", "detail" => ^said} =
             Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    assert World.setup_stage(snapshot, "agent") == "pending"
    refute File.exists?(Path.join(snapshot["worktreePath"], "setup-ran.txt"))
    refute File.exists?(context.cmd_ran)
    context
  end

  step "the idle setup terminal is closed", context do
    refute "setup" in HalC2.Terminal.running(context.setup_thread)
    context
  end

  # The runners have no Nushell. This one reads the MC's line as Nushell would as far as a
  # stand-in can: only `-l -c` starts it (`-i` beside `-c` never ends there), it runs the
  # quoted script, and prints the two lines the MC looks for with the script's status.
  step ~r/^the user's setup terminal shell is Nushell \("(?<name>[^"]+)"\)$/,
       %{args: [name]} = context do
    dir = Mc.tmp_dir(context.mc, "nushell")
    shell = Path.join(dir, name)
    line = Path.join(dir, "line")

    File.write!(
      shell,
      ~S"""
      #!/bin/sh
      [ $# = 0 ] && exec cat
      [ "$1 $2" = "-l -c" ] || exec cat
      printf '%s' "$3" > @line@
      sentinel=$(sed -n 's/^print "\\n\(__hal_c2_setup_[0-9a-f]*_\)start".*/\1/p' @line@)
      script=$(sed -n 's/.*--login --commands "\([^"]*\)".*/\1/p' @line@)
      printf '\n%sstart\n' "$sentinel"
      sh -c "$script"
      printf '\n%s%s\n' "$sentinel" "$?"
      exec cat
      """
      |> String.replace("@line@", sh(line))
    )

    File.chmod!(shell, 0o755)
    World.put_env("SHELL", shell)
    Map.put(context, :nu_line, line)
  end

  step "a worktree setup script runs", context do
    context |> ending_script(nil, "echo ran; (exit 3)", 3) |> launch("list the files")
  end

  step "the MC runs the script with Nushell-compatible exit-code reporting", context do
    {_, context} = World.await_setup(context, &(&1["phase"] != "running"))
    line = File.read!(context.nu_line)
    assert line =~ ~S|^$nu.current-exe --login --commands "echo ran; (exit 3)"|
    assert line =~ "$env.LAST_EXIT_CODE"
    # What Nushell has not: `$?`, `eval` and `printf`.
    refute line =~ ~r/\$\?|\beval\b|\bprintf\b/
    context
  end

  step "the setup stage completes and reports the script's real exit code instead of hanging",
       context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    assert %{"status" => "failed", "detail" => "exited with 3", "tail" => ["ran"]} = stage
    context
  end

  step "the setup script stage ends with the script's own exit status", context do
    context =
      if context[:script_reads] do
        {_, context} = World.await_setup(context, &(tail(&1) == ["waiting"]))
        type(context, "\x04")
        context
      else
        context
      end

    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    assert stage["status"] == "failed"
    assert stage["detail"] == "exited with #{context.script_exit}", inspect(stage)
    context
  end

  step "nothing the script printed is taken for its end", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["error"] == "Setup script exited with #{context.script_exit}."
    if text = context[:script_prints], do: assert(text in tail(snapshot))
    context
  end

  step "a setup script that must finish before the agent starts", context do
    put_setup(context, nil, "echo started; read _", false)
  end

  step "its terminal is closed while it is still running", context do
    context = launch(context, "list the files")
    {_, context} = World.await_setup(context, &(tail(&1) == ["started"]))

    {:ok, _} =
      HalC2.Terminal.close(%{"threadId" => context.setup_thread, "terminalId" => "setup"})

    context
  end

  step "the setup stops waiting for it", context do
    context
  end

  # --- a script that cannot depend on the shell's startup --------------------------------

  step "a blocking setup script that writes a file", context do
    put_setup(context, nil, "echo ran > setup-ran.txt", false)
  end

  step "a background setup script that writes a file", context do
    put_setup(context, nil, "echo ran > setup-ran.txt", true)
  end

  # A real Bash whose Enter key starts another line of the command, as multiline editors
  # have it: a script typed into it would sit in the editor and never run. Its startup
  # file gives the script a name to print, so the output says the editor's Bash ran it.
  step "the worktree uses Bash with a multiline command editor enabled", context do
    bash = System.find_executable("bash") || flunk("Bash is not installed here")
    dir = Mc.tmp_dir(context.mc, "bash")
    rc = Path.join(dir, "bashrc")
    shell = Path.join(dir, "bash")

    File.write!(rc, ~S"""
    set -o emacs
    bind '"\C-m": "\C-v\C-j"' 2> /dev/null
    editor=multiline
    """)

    File.write!(shell, "#!/bin/sh\nexec #{sh(bash)} --rcfile #{sh(rc)} \"$@\"\n")
    File.chmod!(shell, 0o755)
    World.put_env("SHELL", shell)
    context
  end

  step "its multiline setup script succeeds", context do
    script = """
    for part in deps assets
    do
      echo "installing $part"
    done
    echo "$editor ${BASH_VERSION:+bash}"
    """

    context
    |> put_setup(nil, script, false)
    |> Map.put(:expected_tail, ["installing deps", "installing assets", "multiline bash"])
    |> launch("list the files")
  end

  step "setup reports success and the waiting agent starts", context do
    context = shows_expected_tail(context)
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    script = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    assert %{"status" => "done", "detail" => "exited with 0"} = script

    # The agent waited for the script, then its turn ran.
    for shown <- context.setup_snapshots, World.setup_stage(shown, "setup-script") != "done" do
      assert World.setup_stage(shown, "agent") == "pending"
    end

    assert World.setup_stage(snapshot, "agent") == "done"
    assert await_run(context.setup_thread, "completed")
    context
  end

  # `sh -i` reads `$ENV` as it starts. The terminal gives what it holds a moment to arrive.
  step "the shell's startup reads whatever is waiting on its input", context do
    shell_startup(context, "stty -icanon min 0 time 3; cat > /dev/null; stty icanon\n")
  end

  step "the shell's startup never finishes", context do
    World.put_app_env(:worktree_setup_start_timeout, 500)
    shell_startup(context, "read _\n")
  end

  step "the thread's worktree is prepared", context do
    launch(context, "list the files")
  end

  step "the setup finishes and the script wrote its file", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    assert File.read!(Path.join(snapshot["worktreePath"], "setup-ran.txt")) == "ran\n"
    context
  end

  step "the setup script stage says it did not start", context do
    script = fn snapshot -> Enum.find(snapshot["stages"], &(&1["id"] == "setup-script")) end
    {snapshot, context} = World.await_setup(context, &(script.(&1)["status"] == "failed"))
    stage = script.(snapshot)
    assert %{"status" => "failed", "detail" => "did not start"} = stage
    Map.put(context, :settled, snapshot)
  end

  step "the setup can no longer begin behind the failure", context do
    refute "setup" in HalC2.Terminal.running(context.setup_thread)
    context
  end

  step "a setup script has {int} seconds to begin", %{args: [seconds]} = context do
    World.put_app_env(:worktree_setup_start_timeout, seconds * 1_000)
    Map.put(context, :start_seconds, seconds)
  end

  step "the script is still running after those {int} seconds", %{args: [seconds]} = context do
    {_, context} = World.await_setup(context, &(tail(&1) == ["started"]))
    # This one wait is the behaviour: the time to begin has to go by.
    Process.sleep(seconds * 1_000 + 200)
    context
  end

  step "the setup is still running", context do
    assert %{"phase" => "running"} = HalC2.WorktreeSetup.subscribe(context.setup_thread, self())
    type(context, "\r")
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    context
  end

  # --- retrying --------------------------------------------------------------------------

  step "a blocking setup script that fails until a file exists", context do
    put_setup(context, nil, ~S(test -e "$HAL_C2_PROJECT_ROOT/.setup-may-pass"), false)
  end

  step "the thread's setup failed on that script", context do
    context = launch(context, "list the files")
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "failed"
    Map.put(context, :settled, snapshot)
  end

  step "the file exists and the user retries the setup", context do
    File.write!(Path.join(World.project(context).root, ".setup-may-pass"), "")

    {reply, context} =
      World.call(context, "worktreeSetup.retry", %{"threadId" => context.setup_thread})

    assert {:ok, %{"retried" => true}} = reply
    context
  end

  step "the setup finishes in the same worktree", context do
    {snapshot, context} =
      World.await_setup(context, &(&1["phase"] == "done"))

    assert snapshot["worktreePath"] == context.settled["worktreePath"]
    assert World.setup_stage(snapshot, "setup-script") == "done"
    assert World.setup_stage(snapshot, "agent") == "done"
    Map.put(context, :settled, snapshot)
  end

  step "the conversation no longer shows the failure", context do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.setup_thread))
    ids = state |> HalC2.StreamState.get("turn-item") |> Map.keys()
    refute Enum.any?(ids, &String.starts_with?(&1, "turn-item:workspace-preparation-failure:"))
    context
  end

  step "the agent starts on the first message", context do
    assert %{"status" => "completed"} = await_run(context.setup_thread, "completed")
    context
  end

  step "the user sends another message in that thread", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "follow-up",
        "threadId" => context.setup_thread,
        "messageId" => "follow-up",
        "text" => "go on without it",
        "attachments" => []
      })

    context
  end

  step "the setup is no longer tracked", context do
    thread_id = context.setup_thread
    assert_receive {:hal_c2_worktree_setup, ^thread_id, nil}, 15_000
    context
  end

  step "retrying the setup is refused", context do
    {reply, context} =
      World.call(context, "worktreeSetup.retry", %{"threadId" => context.setup_thread})

    assert {:ok, %{"retried" => false}} = reply
    context
  end

  step "the script's terminal asks tools for plain output without colour", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    assert [no_color, force_color, _] = String.split(File.read!(context.setup_log <> ".env"), "|")
    assert {no_color, force_color} == {"1", "0"}
    context
  end

  step "a tool that probes the terminal for truecolour does not wait for an answer", context do
    assert [_, _, ""] = String.split(File.read!(context.setup_log <> ".env"), "|")
    context
  end

  step ~r/^a setup stage reports a (?<kind>detail|error) of 5,000 characters$/,
       %{args: [kind]} = context do
    context = hold_checkout(context)
    long = String.duplicate("x", 5_000)

    update =
      if kind == "detail",
        do: &HalC2.WorktreeSetup.set_stage(&1, "checkout", "running", %{"detail" => long}),
        else: &HalC2.WorktreeSetup.finish(&1, "failed", long)

    :ok = GenServer.call(HalC2.WorktreeSetup, {:update, context.setup_thread, update})
    Map.put(context, :long_kind, kind)
  end

  step "a client reads the setup", context do
    Map.put(context, :read_setup, HalC2.WorktreeSetup.subscribe(context.setup_thread, self()))
  end

  step ~r/^the (?<kind>detail|error) is cut to (?<limit>200|1,000) characters and ends with an ellipsis$/,
       %{args: [kind, limit]} = context do
    text =
      if kind == "detail",
        do: Enum.find(context.read_setup["stages"], &(&1["id"] == "checkout"))["detail"],
        else: context.read_setup["error"]

    assert String.length(text) == String.to_integer(String.replace(limit, ",", ""))
    assert String.ends_with?(text, "…")
    context
  end

  step "the setup script must finish before the agent starts and it exits with {int}",
       %{args: [code]} = context do
    put_setup(context, nil, "(exit #{code})", false)
  end

  step "the setup script runs in the background and it exits with {int}",
       %{args: [code]} = context do
    context |> put_setup(nil, "(exit #{code})", true) |> Map.put(:script_exit, code)
  end

  step "the setup script stage is reported as failed", context do
    {snapshot, context} =
      World.await_setup(context, &(World.setup_stage(&1, "setup-script") == "failed"))

    stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    assert stage["detail"] == "exited with #{context.script_exit}"
    context
  end

  step "the agent still starts", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert %{"phase" => "done", "error" => nil} = snapshot
    assert World.setup_stage(snapshot, "agent") == "done"
    assert %{"status" => "completed"} = await_run(context.setup_thread, "completed")
    context
  end

  # --- failures and cancelling ---------------------------------------------------------

  step "the branch cannot be checked out into a new worktree", context do
    # The branch the thread asks for exists already, so `git worktree add -b` refuses.
    World.git!(World.project(context).root, ~w(branch feature/tax))
    Map.put(context, :strategy, %{"branch" => "feature/tax"})
  end

  step "a thread's worktree setup is still checking out files", context do
    hold_checkout(context)
  end

  step "a thread's worktree setup is running a stage", context do
    hold_checkout(context)
  end

  step "the setup finishes", context do
    {snapshot, context} =
      World.await_setup(context, &(World.setup_stage(&1, "checkout") == "running"))

    Map.put(context, :settled, HalC2.WorktreeSetup.finish(snapshot, "done", nil))
  end

  # Git fails when its post-checkout hook is killed under it.
  step "the setup fails", context do
    {_, 0} = System.cmd("kill", ["-9", context.hook_pid])
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "failed", inspect(snapshot)
    Map.put(context, :settled, snapshot)
  end

  step "the setup is cancelled", context do
    {reply, context} =
      World.call(context, "worktreeSetup.cancel", %{"threadId" => context.setup_thread})

    assert {:ok, %{"cancelled" => true}} = reply
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    Map.put(context, :settled, snapshot)
  end

  # Git is still in the setup's post-checkout hook, so the setup has not recorded its
  # worktree; another process has a worktree of its own, locked with its own reason.
  step "a new worktree setup is running a slow post-checkout hook before the caller claims the worktree",
       context do
    context = hold_checkout(context)
    root = context.worktree.root
    path = Path.join(Mc.tmp_dir(context.mc, "competitor"), "wt")

    World.git!(
      root,
      ~w(-c core.hooksPath=/dev/null worktree add --lock --reason) ++
        ["another process", "-b", "competitor", path, "HEAD"]
    )

    File.write!(Path.join(path, "theirs.txt"), "theirs")
    Map.put(context, :competitor, path)
  end

  # The setup's claim of its folder reaches the server after the setup found the folder
  # free and before its `git worktree add`; the server holds it there (a `:sys` debug
  # function runs before the call is handled) while the other process adds its worktree.
  step "another process registers a worktree in the folder a new worktree setup has just found free, on the branch the setup is about to make",
       context do
    root = World.project(context).root
    test = self()

    competitor = fn _, event, _ ->
      case event do
        {:in, {:"$gen_call", _, {:claim, _, %{fresh: true, claimed: path, new_branch: branch}}}} ->
          World.git!(
            root,
            ~w(-c core.hooksPath=/dev/null worktree add -b) ++ [branch, path, "HEAD"]
          )

          File.write!(Path.join(path, "theirs.txt"), "theirs")
          send(test, {:competed, self(), path, branch})
          receive(do: (:go -> :done), after: (30_000 -> :done))

        _ ->
          :keep
      end
    end

    World.worktree_services()
    server = Process.whereis(HalC2.WorktreeSetup)
    :sys.install(server, {competitor, :keep})
    context = launch(context, "list the files")
    assert_receive {:competed, ^server, path, branch}, 20_000
    Map.merge(context, %{held: server, worktree: %{path: path, root: root}, branch: branch})
  end

  step "the user cancels the worktree setup", context do
    context =
      if server = context[:held],
        do: cancel_behind_claim(context, server),
        else: cancel_setup(context)

    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "cancelled", inspect(snapshot)
    context
  end

  step "the MC removes that invocation's unclaimed worktree registration and deletes its newly created branch without disturbing a competing process",
       context do
    root = context.worktree.root

    assert World.worktrees(root) |> Enum.map(&World.logical/1) |> Enum.sort() ==
             Enum.sort([World.logical(root), context.competitor])

    refute File.exists?(context.worktree.path)
    branches = World.git!(root, ["for-each-ref", "--format=%(refname:short)", "refs/heads"])
    assert Enum.sort(String.split(branches, "\n")) == ["competitor", "main"]

    assert World.git!(root, ~w(worktree list --porcelain)) =~ "locked another process"
    assert File.read!(Path.join(context.competitor, "theirs.txt")) == "theirs"
    context
  end

  step "that process's worktree, its files and its branch are left as they were", context do
    %{path: path, root: root} = context.worktree
    assert World.logical(path) in World.worktrees(root)
    assert File.read!(Path.join(path, "theirs.txt")) == "theirs"

    assert World.git!(root, ~w(worktree list --porcelain)) =~
             "branch refs/heads/#{context.branch}"

    context
  end

  step "that stage is reported as {string}", %{args: [status]} = context do
    stage = Enum.find(context.settled["stages"], &(&1["id"] == "checkout"))
    assert stage["status"] == status
    assert stage["endedAt"]
    context
  end

  step "stages that never started are left as they were", context do
    agent = Enum.find(context.settled["stages"], &(&1["id"] == "agent"))
    assert %{"status" => "pending", "endedAt" => nil} = agent
    context
  end

  step "the thread no longer points at a worktree", context do
    thread = await_thread(context.setup_thread, & &1)
    assert thread["worktreePath"] == nil
    context
  end

  step "the setup is reported as cancelled", context do
    assert context.setup_cancelled == true
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "cancelled"
    assert %{"status" => "cancelled"} = await_run(context.setup_thread, "cancelled")
    context
  end

  step "a thread's worktree setup has reached the agent stage", context do
    context = launch(context, "list the files")

    {snapshot, context} =
      World.await_setup(context, &(World.setup_stage(&1, "agent") != "pending"))

    Map.put(context, :worktree, %{
      path: snapshot["worktreePath"],
      root: World.project(context).root
    })
  end

  step "the worktree stays", context do
    %{path: path, root: root} = context.worktree
    assert File.dir?(path)
    assert path in World.worktrees(root)
    context
  end

  step "a thread's worktree is ready and its setup script finished", context do
    # The script has done its work and waits for a line before it exits.
    context = context |> put_setup(nil, "echo ready; read _", false) |> launch("list the files")

    {_, context} =
      World.await_setup(context, fn snapshot ->
        stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
        Enum.any?(stage["tail"], &(String.trim(&1) == "ready"))
      end)

    context
  end

  step "the thread's run cannot be released to the agent", context do
    # The run stops waiting for its workspace (it ended elsewhere) before the
    # setup hands it over.
    run = await_run(context.setup_thread, "preparing")
    HalC2.Orchestration.fail_prepared(context.setup_thread, run["id"], "cancelled")
    assert %{"status" => "cancelled"} = await_run(context.setup_thread, "cancelled")
    context
  end

  step "the setup reaches the agent stage", context do
    type(context, "\r")
    {_, context} = World.await_setup(context, &(World.setup_stage(&1, "agent") != "pending"))
    context
  end

  # --- reconnecting and restarting -------------------------------------------------------

  step "a thread's worktree setup is running the setup script", context do
    context =
      context |> put_setup(nil, "echo one; echo two; read _", false) |> launch("list the files")

    {_, context} =
      World.await_setup(context, fn snapshot ->
        stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
        Enum.any?(stage["tail"], &(String.trim(&1) == "two"))
      end)

    watch_setup(context)
  end

  step "the user's client drops and reconnects", context do
    conn = World.client(context).conn
    socket = Mint.HTTP.get_socket(conn)
    Mint.HTTP.close(conn)
    # What the old socket had already received is gone with it.
    flush_socket(socket)
    context = World.put_client(context, Mc.connect(context.mc))
    watch_setup(context)
  end

  step "it receives the setup's current stages, not a replay", context do
    current = HalC2.WorktreeSetup.subscribe(context.setup_thread, self())
    assert context.watched == current
    assert current["sequence"] > 1
    assert World.setup_stage(current, "checkout") == "done"
    assert World.setup_stage(current, "setup-script") == "running"
    context
  end

  step "a thread's worktree setup finished", context do
    context = launch(context, "list the files")
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    await_run(context.setup_thread, "completed")
    context
  end

  step "no setup progress is shown for that thread", context do
    assert HalC2.WorktreeSetup.subscribe(context.setup_thread, self()) == nil
    context = World.put_client(context, World.client(context))
    context = watch_setup(context)
    assert context.watched == nil
    context
  end

  # The half minute is the server's timer: the client reads the setup now, with more
  # than the scenario's 20 seconds of it still to run.
  step "a client reads the setup 20 seconds later", context do
    %{setups: setups} = :sys.get_state(HalC2.WorktreeSetup)
    %{expiry: {timer, _}} = setups[context.setup_thread]
    assert Process.read_timer(timer) > 20_000
    assert Process.read_timer(timer) <= 30_000
    watch_setup(context)
  end

  step "it sees the finished setup with its outcome", context do
    assert %{"phase" => "done", "error" => nil} = context.watched
    assert World.setup_stage(context.watched, "agent") == "done"
    context
  end

  step "the thread starts another worktree setup", context do
    root = World.project(context).root
    {reader, _pipe} = checkout_hook(context, root)
    finished = context.watched

    :ok =
      HalC2.WorktreeSetup.start(
        context.setup_thread,
        "run-again",
        %{"workspaceRoot" => root, "scripts" => []},
        %{"type" => "worktree", "baseRef" => "main", "startFromOrigin" => false},
        "again"
      )

    out = Task.await(reader, 20_000)
    [pid, _] = String.split(String.trim(out), " ", parts: 2)
    ExUnit.Callbacks.on_exit(fn -> System.cmd("kill", [pid], stderr_to_stdout: true) end)
    Map.put(context, :replaced, finished)
  end

  step "clients see only the new setup from its first stage on", context do
    current = HalC2.WorktreeSetup.subscribe(context.setup_thread, self())
    assert current["sequence"] > context.replaced["sequence"]
    assert %{"phase" => "running", "error" => nil, "endedAt" => nil} = current
    assert World.setup_stage(current, "checkout") == "running"
    assert World.setup_stage(current, "agent") == "pending"
    %{setups: setups} = :sys.get_state(HalC2.WorktreeSetup)
    refute Map.has_key?(setups[context.setup_thread], :expiry)
    context
  end

  # --- removing worktrees ------------------------------------------------------------------

  step "{string} has a worktree with no changes", %{args: [branch]} = context do
    add_worktree(context, branch)
  end

  step "the folder of the {string} worktree was deleted by hand", %{args: [branch]} = context do
    context = add_worktree(context, branch)
    File.rm_rf!(context.worktree.path)
    context
  end

  step "the {string} worktree has uncommitted changes", %{args: [branch]} = context do
    context = add_worktree(context, branch)
    File.write!(Path.join(context.worktree.path, "README.md"), "changed\n")
    assert World.git!(context.worktree.path, ~w(status --porcelain)) != ""
    context
  end

  step "the user removes that worktree", context do
    remove_worktree(context, false)
  end

  step "the user removes that worktree with force", context do
    remove_worktree(context, true)
  end

  step "its folder is gone and git no longer lists it", context do
    assert {:ok, _} = context.reply
    refute File.exists?(context.worktree.path)
    refute context.worktree.path in World.worktrees(context.worktree.root)
    context
  end

  step "git forgets it without an error", context do
    assert {:ok, _} = context.reply
    refute context.worktree.path in World.worktrees(context.worktree.root)
    context
  end

  step "its folder is gone", context do
    assert {:ok, _} = context.reply
    refute File.exists?(context.worktree.path)
    context
  end

  # --- the watch of a removed worktree ----------------------------------------------------------

  # Two worktrees, each shown by a thread: one is removed as on Linux and macOS, the other
  # as on Windows. Each is watched on a socket of its own, as waiting for a call's reply
  # drops the events before it.
  step "a client is viewing a thread in a worktree whose git HEAD directory is being watched",
       context do
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})

    {watched, context} =
      Enum.map_reduce(~w(watched/here watched/windows), context, fn branch, context ->
        context = add_worktree(context, branch)
        path = context.worktree.path

        context =
          context
          |> World.create_thread(branch, nil, %{"worktreePath" => path, "branch" => branch})
          |> World.watch_vcs(path, branch)

        assert %{"isRepo" => true, "refName" => ^branch} = context.vcs.local
        assert %{git_dir: git_dir, closed: false} = :sys.get_state(watcher(path))
        assert World.git!(path, ~w(rev-parse --absolute-git-dir)) == git_dir
        {%{worktree: context.worktree, vcs: context.vcs, git_dir: git_dir}, context}
      end)

    Map.put(context, :watched, watched)
  end

  step "that worktree is removed on Windows or another platform", context do
    [here, windows] = context.watched
    context = remove_worktree(%{context | worktree: here.worktree}, false)
    assert {:ok, _} = context.reply
    context = context |> windows_git(:leaves_links) |> Map.put(:worktree, windows.worktree)
    context = remove_worktree(context, false)
    assert {:ok, _} = context.reply
    context
  end

  # Closed: the client is told there is no repository, nothing is timed or read any more,
  # and what still asks the watch to look runs no git.
  step "the HEAD watch checks whether its git directory still exists and closes once it is gone",
       context do
    ran = Path.join(Mc.tmp_dir(context.mc, "counted"), "ran")
    git = ran <> "-git"
    File.write!(git, "#!/bin/sh\necho \"$*\" >> #{sh(ran)}\nexec git \"$@\"\n")
    File.chmod!(git, 0o755)

    context =
      for %{worktree: %{path: path}, vcs: vcs, git_dir: git_dir} <- context.watched,
          reduce: context do
        context ->
          refute File.exists?(git_dir)
          gone? = &match?(%{"_tag" => "localUpdated", "local" => %{"isRepo" => false}}, &1)
          {_, context} = World.await_vcs(%{context | vcs: vcs}, gone?)
          assert %{closed: true, timer: nil, reading: nil} = HalC2.Test.VcsWatch.settle_cwd(path)
          context
      end

    before = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, git)

    for %{worktree: %{path: path}} <- context.watched do
      send(watcher(path), :fetch)
      :ok = HalC2.Vcs.Watch.switched(path)
      assert %{closed: true, timer: nil, reading: nil} = :sys.get_state(watcher(path))
    end

    refute File.exists?(ran)
    Application.put_env(:hal_c2, :git_command, before)
    context
  end

  # Made again with git, so nothing but the subscription tells the watch.
  step "recreating a worktree at the same path starts a fresh watch on the next subscription",
       context do
    for %{worktree: %{path: path, root: root, branch: branch}, vcs: vcs} <- context.watched,
        reduce: context do
      context ->
        World.git!(root, ["worktree", "add", "-q", "-b", branch <> "-again", path, "main"])
        assert %{closed: true} = :sys.get_state(watcher(path))
        context = World.watch_vcs(context, path, "second")
        fresh = branch <> "-again"
        assert %{"isRepo" => true, "refName" => ^fresh} = context.vcs.local
        assert %{closed: false, timer: {_, _}} = :sys.get_state(watcher(path))

        # The client that was there all along hears of it too.
        back? = &match?(%{"_tag" => "localUpdated", "local" => %{"refName" => ^fresh}}, &1)
        {_, context} = World.await_vcs(%{context | vcs: vcs}, back?)
        context
    end
  end

  # --- removing worktrees on Windows ---------------------------------------------------------

  # A later Git for Windows (2.54 on) skips a worktree's junctions: the removal succeeds
  # and leaves them, with the folders that hold them.
  step ~r/^the MC runs on Windows and "(?<branch>[^"]+)" has a worktree$/,
       %{args: [branch]} = context do
    context |> windows_git(:leaves_links) |> add_worktree(branch) |> with_junction()
  end

  # An earlier Git for Windows follows a worktree's junctions as it removes it.
  step ~r/^the MC runs on Windows and the "(?<branch>[^"]+)" worktree holds a junction to a folder outside it$/,
       %{args: [branch]} = context do
    context |> windows_git(:follows_links) |> add_worktree(branch) |> with_junction()
  end

  step ~r/^the MC runs on Windows and the "(?<branch>[^"]+)" worktree (?<state>is locked|has uncommitted changes|has a populated submodule)$/,
       %{args: [branch, state]} = context do
    context =
      if state =~ "submodule", do: with_submodules(context, "shop", nested: false), else: context

    context = context |> windows_git(:follows_links) |> add_worktree(branch) |> with_junction()
    %{path: path, root: root} = context.worktree

    case state do
      "is locked" -> World.git!(root, ["worktree", "lock", "--reason", "on a USB drive", path])
      "has uncommitted changes" -> File.write!(Path.join(path, "README.md"), "changed\n")
      "has a populated submodule" -> World.git!(path, ~w(submodule update --init -q))
    end

    context
  end

  step "the user removes that worktree without force", context do
    remove_worktree(context, false)
  end

  step "no leftover links or empty folders remain where it was", context do
    assert {:ok, _} = context.reply
    assert File.lstat(context.worktree.path) == {:error, :enoent}
    refute context.worktree.path in World.worktrees(context.worktree.root)
    context
  end

  step "a new worktree for {string} can be made in the same place", %{args: [branch]} = context do
    %{path: path, root: root} = context.worktree

    assert {{:ok, %{"worktree" => %{"path" => ^path}}}, context} =
             World.call(context, "vcs.createWorktree", %{
               "cwd" => root,
               "refName" => branch,
               "path" => path
             })

    assert File.regular?(Path.join(path, "README.md"))
    context
  end

  step "files found there are kept", context do
    assert_outside_kept(context)
  end

  step "the folder the junction pointed to and its files are untouched", context do
    assert {:ok, _} = context.reply
    refute File.exists?(context.worktree.path)
    assert_outside_kept(context)
  end

  step "the removal is refused and the worktree's files are kept", context do
    %{path: path, root: root} = context.worktree
    assert {:error, _message, %{"_tag" => "GitCommandError"}} = context.reply
    assert File.regular?(Path.join(path, "README.md"))
    assert {:ok, %{type: :symlink}} = File.lstat(Path.join(path, "node_modules/left-pad"))
    assert path in World.worktrees(root)
    assert_outside_kept(context)
  end

  # --- the agent's worktree tools -------------------------------------------------------------

  step "the agent works in {string} without a worktree", %{args: [title]} = context do
    World.worktree_services()
    log = Path.join(Mc.tmp_dir(context.mc, "setup"), "cwd")

    context
    |> put_setup(title, "pwd -P > #{sh(log)}; echo \"setup done $((6*7))\"", false)
    |> World.create_thread("Work", title)
    |> agent_running()
    |> Map.put(:setup_log, log)
  end

  step "the agent works in {string} without a worktree, and its hal-c2.json marks the setup script",
       %{args: [title]} = context do
    World.worktree_services()
    log = Path.join(Mc.tmp_dir(context.mc, "setup"), "cwd")
    root = World.project(context, title).root
    commit_setup_file(root, "pwd -P > #{sh(log)}; echo \"setup done $((6*7))\"")

    context
    |> World.create_thread("Work", title)
    |> agent_running()
    |> Map.put(:setup_log, log)
  end

  step "the branch {string} changes the setup script's command", %{args: [branch]} = context do
    root = World.project(context).root
    World.git!(root, ["checkout", "-q", "-b", branch])
    commit_setup_file(root, "echo changed")
    World.git!(root, ["checkout", "-q", "-"])
    context
  end

  step "the agent hands the thread off to a new worktree of {string}",
       %{args: [base]} = context do
    handoff(context, %{"branch" => "feature/pay", "baseRef" => base, "startFromOrigin" => false})
  end

  step "the handoff skips the setup script until it is imported", context do
    assert {:ok, %{"setupScript" => script}} = context.handoff

    assert script == %{
             "status" => "skipped",
             "detail" =>
               "the checkout's setup script was not run; import or save the setup action under Settings › Project › Actions first"
           }

    context
  end

  step "the agent hands the thread off to a new worktree on {string} with a continuation prompt",
       %{args: [branch]} = context do
    # The project has no origin, so the agent branches from the local base.
    prompt = "write continued.txt"

    handoff(context, %{
      "branch" => branch,
      "continuationPrompt" => prompt,
      "startFromOrigin" => false
    })
    |> Map.merge(%{handoff_branch: branch, continuation: prompt})
  end

  step "the worktree is created and the thread points at it", context do
    assert {:ok, %{"worktreePath" => path, "branch" => branch}} = context.handoff
    assert branch == context.handoff_branch
    assert path in World.worktrees(World.project(context).root)
    assert World.git!(path, ~w(branch --show-current)) == branch
    thread = await_thread(World.thread_id(context, "Work"), &(&1["worktreePath"] == path))
    assert thread["branch"] == branch
    context
  end

  step "the setup script is started", context do
    {:ok, %{"worktreePath" => path, "setupScript" => script}} = context.handoff
    assert %{"status" => "started", "terminalId" => "setup"} = script

    key = %{"threadId" => World.thread_id(context, "Work"), "terminalId" => "setup"}
    {:ok, terminal} = HalC2.Terminal.attach(key, self())
    assert terminal["cwd"] == path
    # Only the shell running the line prints "setup done 42": the terminal's echo of it
    # has `$((6*7))`, and the log's path, which it also echoes, holds no space.
    await_output({key["threadId"], "setup"}, "setup done 42", terminal["history"] || "")
    assert World.logical(String.trim(File.read!(context.setup_log))) == path
    context
  end

  step "the agent continues in the worktree with the prompt", context do
    {:ok, %{"worktreePath" => path, "continuation" => continuation}} = context.handoff
    assert %{"status" => "scheduled", "delivery" => "queue_after_active"} = continuation

    # The continuation waits for the turn that handed off to end, as the agent's does.
    context =
      World.dispatch_message(context, "Work", "say handed off", %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.running}
      })

    assert {:ok, _} = context.reply
    id = World.thread_id(context, "Work")
    await_run(id, "completed", 2)
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

    assert Enum.any?(
             HalC2.StreamState.list(state, "message"),
             &(&1["role"] == "user" and &1["text"] == context.continuation)
           )

    # The fake agent writes the file into the checkout its turn runs in.
    assert File.exists?(Path.join(path, "continued.txt"))
    context
  end

  step "the thread already works in a worktree", context do
    context |> in_worktree("feature/tax") |> agent_running()
  end

  step "the thread works in the worktree on {string}", %{args: [branch]} = context do
    in_worktree(context, branch)
  end

  step "the agent hands the thread off to a new worktree", context do
    handoff(context, %{"branch" => "feature/again", "startFromOrigin" => false})
  end

  step "the handoff is refused as already in a worktree", context do
    assert {:error, %{"code" => "already_in_worktree", "message" => message}} = context.handoff
    assert message =~ context.worktree.path
    branches = World.git!(context.worktree.root, ["branch", "--format=%(refname:short)"])
    refute "feature/again" in String.split(branches)
    context
  end

  step "the agent asks for its worktree status", context do
    Map.put(context, :handoff, tool(context, "hal_c2_worktree_status", %{}))
  end

  step "it learns it is attached, with the worktree path, branch and project root", context do
    %{path: path, root: root, branch: branch} = context.worktree

    assert {:ok,
            %{
              "attached" => true,
              "worktreePath" => ^path,
              "branch" => ^branch,
              "projectWorkspaceRoot" => ^root
            }} = context.handoff

    context
  end

  # --- many worktrees of one repository at once ------------------------------------

  step "the project starts worktrees from origin", context do
    project = World.project(context)
    origin = World.git_remote(context, project.root)

    context
    |> World.put_settings(%{
      "projectSettingsOverrides" => %{project.id => %{"newWorktreesStartFromOrigin" => true}}
    })
    |> Map.put(:remotes, %{"origin" => origin})
  end

  # --- the remote a base tracks -----------------------------------------------------

  step "the project starts worktrees from origin and {string} has the remotes {string} and {string}",
       %{args: [title, first, second]} = context do
    project = World.project(context, title)
    remotes = Map.new([first, second], &{&1, World.git_remote(context, project.root, &1)})

    context
    |> World.put_settings(%{
      "projectSettingsOverrides" => %{project.id => %{"newWorktreesStartFromOrigin" => true}}
    })
    |> Map.put(:remotes, remotes)
  end

  # The tracked remote moves ahead, so the worktree shows it was fetched from there.
  step "the base branch {string} tracks {string}", %{args: [branch, tracked]} = context do
    [remote, _] = String.split(tracked, "/", parts: 2)
    World.git!(World.project(context).root, ["branch", "--set-upstream-to=#{tracked}", branch])
    Map.put(context, :ahead, ahead(context, context.remotes[remote], branch))
  end

  step "the user sends the first message of a thread in a new worktree from {string}",
       %{args: [base]} = context do
    context
    |> Map.update(:strategy, %{"baseRef" => base}, &Map.put(&1, "baseRef", base))
    |> launch("list the files")
  end

  step "{string} is fetched and the worktree starts from it", %{args: [ref]} = context do
    {done, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert done["phase"] == "done"
    assert World.setup_stage(done, "fetch") == "done"
    assert World.git!(World.project(context).root, ["rev-parse", ref]) == context.ahead
    assert World.git!(done["worktreePath"], ~w(rev-parse HEAD)) == context.ahead
    context
  end

  # Its remote-tracking ref stays behind, at an older commit than the local branch.
  step "the base branch {string} tracks a remote branch that was deleted",
       %{args: [branch]} = context do
    root = World.project(context).root
    World.git!(root, ["branch", branch, "main"])
    World.git!(root, ["push", "-q", "-u", "origin", branch])
    World.git!(context.remotes["origin"], ["branch", "-D", branch])
    tree = World.git!(root, ["rev-parse", "#{branch}^{tree}"])

    commit =
      World.git!(root, [
        "-c",
        "user.email=hal-c2@example.com",
        "-c",
        "user.name=HAL-C2",
        "commit-tree",
        "-p",
        branch,
        "-m",
        "local",
        tree
      ])

    World.git!(root, ["update-ref", "refs/heads/#{branch}", commit])
    Map.put(context, :stale, World.git!(root, ["rev-parse", "origin/#{branch}"]))
  end

  step "no stale remote-tracking ref is used", context do
    {done, context} = World.await_setup(context, &(&1["phase"] != "running"))
    refute World.git!(done["worktreePath"], ~w(rev-parse HEAD)) == context.stale
    context
  end

  # --- a fetch that loses a ref's lock ----------------------------------------------

  # Origin moves ahead so the fetch must update the ref, whose lock is held as another
  # fetch would hold it. Origin's upload-pack lets go of it as the second fetch starts.
  step "a background fetch of {string} holds {string} while the worktree's fetch runs",
       %{args: [remote, ref]} = context do
    root = World.project(context).root
    [_, branch] = String.split(ref, "/", parts: 2)
    ahead = ahead(context, context.remotes[remote], branch)
    lock = hold_ref(root, "refs/remotes/#{ref}")
    dir = Mc.tmp_dir(context.mc, "upload-pack")
    count = Path.join(dir, "fetches")
    script = Path.join(dir, "upload-pack.sh")

    File.write!(script, """
    #!/bin/sh
    echo fetch >> #{sh(count)}
    [ "$(wc -l < #{sh(count)})" -ge 2 ] && rm -f #{sh(lock)}
    exec git-upload-pack "$@"
    """)

    File.chmod!(script, 0o755)
    World.git!(root, ["config", "remote.#{remote}.uploadpack", script])
    Map.merge(context, %{ahead: ahead, fetches: count, locked: {remote, ref}})
  end

  step "git reports it could not update {string}", %{args: [ref]} = context do
    {_, locked} = context.locked
    assert ref == "refs/remotes/#{locked}"
    launch(context, "list the files")
  end

  step "the worktree's fetch is tried once more and the worktree is made", context do
    {done, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert done["phase"] == "done"
    assert File.read!(context.fetches) == "fetch\nfetch\n"
    assert World.git!(done["worktreePath"], ~w(rev-parse HEAD)) == context.ahead
    context
  end

  step "a lock failure that persists tells the user a local reference could not be updated",
       context do
    root = World.project(context).root
    {remote, ref} = context.locked
    [_, branch] = String.split(ref, "/", parts: 2)
    World.git!(root, ["config", "--unset", "remote.#{remote}.uploadpack"])
    ahead(context, context.remotes[remote], branch)
    hold_ref(root, "refs/remotes/#{ref}")
    context = launch(context, "list the files again")
    {failed, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert failed["phase"] == "failed"
    assert failed["error"] =~ "a local reference could not be updated", inspect(failed)
    assert failed["worktreePath"] == nil
    context
  end

  # Every launch is accepted before any setup has gone far, so the checkouts, the base
  # records and the renames of all of them overlap.
  step "{int} threads are launched in new worktrees of the project at the same moment",
       %{args: [count]} = context do
    context = Shared.answering_writer(context)

    {ids, context} =
      Enum.map_reduce(1..count, context, fn n, context ->
        context = launch(context, "fix the cart total #{n}")
        {context.setup_thread, context}
      end)

    Map.put(context, :many_threads, ids)
  end

  # Each writer model waits, once asked, until it is told the name to answer with, so the
  # names come only when all the worktrees are made and all at once.
  step "three new worktrees in one repository start together", context do
    context = Shared.answering_writer(context)
    answer = Application.get_env(:hal_c2, :text_claude_command)
    dir = Mc.tmp_dir(context.mc, "held-writer")
    writer = Path.join(dir, "writer")

    for n <- 1..3,
        pipe <- ~w(asked name),
        do: {_, 0} = System.cmd("mkfifo", ["#{dir}/#{pipe}-#{n}"])

    File.write!(writer, """
    #!/bin/sh
    dir=#{sh(dir)}
    n=1
    while ! mkdir "$dir/writer-$n" 2>/dev/null; do n=$((n + 1)); [ $n -le 3 ] || exit 1; done
    echo asked > "$dir/asked-$n"
    read -r name < "$dir/name-$n"
    FAKE_TEXT_ANSWER="{\\"branch\\": \\"$name\\"}" exec #{sh(answer)} "$@"
    """)

    File.chmod!(writer, 0o755)
    World.put_app_env(:text_claude_command, writer)

    {threads, context} =
      Enum.map_reduce(1..3, context, fn n, context ->
        context = launch(context, "Add search #{n}")
        {context.setup_thread, context}
      end)

    Map.merge(context, %{named_threads: threads, held_writer: dir})
  end

  step "all three generate the available name {string}", %{args: [name]} = context do
    root = World.project(context).root
    assert World.git!(root, ["branch", "--list", name <> "*"]) == ""
    for n <- 1..3, do: assert(Fifo.read!("#{context.held_writer}/asked-#{n}") == "asked\n")
    for n <- 1..3, do: File.write!("#{context.held_writer}/name-#{n}", name <> "\n")
    context
  end

  step "the branches become {string}, {string} and {string} in some order",
       %{args: names} = context do
    threads =
      for id <- context.named_threads,
          do: await_thread(id, &(&1["branch"] != nil and not (&1["branch"] =~ ~r{^hal-c2/})))

    assert threads |> Enum.map(& &1["branch"]) |> Enum.sort() == Enum.sort(names)

    for %{"worktreePath" => path, "branch" => branch} <- threads,
        do: assert(World.git!(path, ~w(branch --show-current)) == branch)

    context
  end

  step "each thread has its own worktree on its own branch", context do
    root = World.project(context).root

    threads =
      for id <- context.many_threads,
          do: await_thread(id, &(is_binary(&1["branch"]) and &1["branch"] =~ "claude-branch"))

    paths = Enum.map(threads, & &1["worktreePath"])
    branches = Enum.map(threads, & &1["branch"])
    assert length(Enum.uniq(paths)) == length(threads)
    assert length(Enum.uniq(branches)) == length(threads)

    for %{"worktreePath" => path, "branch" => branch} <- threads do
      assert path in World.worktrees(root)
      assert World.git!(path, ~w(branch --show-current)) == branch
    end

    Map.put(context, :many_branches, branches)
  end

  # A new branch has no upstream of its own: one started from `origin/main` must not
  # push to `main` (`HalC2.Vcs.create_worktree/2`).
  step "each branch records the base it started from", context do
    root = World.project(context).root

    for branch <- context.many_branches do
      assert World.git!(root, ["config", "--get", "branch.#{branch}.gh-merge-base"]) == "main"
    end

    context
  end

  step "each temporary branch is renamed from its thread's first message", context do
    root = World.project(context).root
    left = World.git!(root, ~w(branch --list hal-c2/*))
    assert left == "", "temporary branches left: #{left}"
    prompts = Shared.writer_prompts(context)

    for n <- 1..length(context.many_threads),
        do: assert(Enum.any?(prompts, &(&1 =~ "fix the cart total #{n}")))

    context
  end

  # --- a locked git config ------------------------------------------------------------

  step "another program holds the lock on the git config of {string}",
       %{args: [title]} = context do
    root = World.project(context, title).root

    lock =
      Path.join(
        World.git!(root, ~w(rev-parse --path-format=absolute --git-common-dir)),
        "config.lock"
      )

    File.write!(lock, "")
    ExUnit.Callbacks.on_exit(fn -> File.rm(lock) end)
    context |> Shared.answering_writer() |> Map.put(:config_lock, lock)
  end

  step "the thread starts in the new worktree", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    path = snapshot["worktreePath"]
    assert File.dir?(path)
    run = await_run(context.setup_thread, "completed")
    assert run
    Map.put(context, :worktree, %{path: path, branch: snapshot["branch"]})
  end

  step "the branch's base is taken from the default branch when it is needed", context do
    root = World.project(context).root
    thread = await_thread(context.setup_thread, &(&1["branch"] =~ "claude-branch"))
    branch = thread["branch"]
    assert World.git!(context.worktree.path, ~w(branch --show-current)) == branch
    File.rm!(context.config_lock)

    assert {_, 1} =
             System.cmd("git", ["-C", root, "config", "--get", "branch.#{branch}.gh-merge-base"])

    assert HalC2.Git.base_branch(root, branch) == "main"
    context
  end

  # --- listing the branches of a thread whose worktree is out of reach ---------------

  step "the thread {string} in {string} worked in a worktree on {string}",
       %{args: [title, project, branch]} = context do
    assert World.project(context).root == World.project(context, project).root
    context |> worked_in_worktree(title, branch) |> agent_running(title)
  end

  step "its worktree folder was removed by storage cleanup", context do
    %{path: path, root: root} = context.lost
    World.git!(root, ["worktree", "remove", "--force", path])
    refute File.exists?(path)
    context
  end

  step "its worktree folder cannot be looked at for lack of access", context do
    %{path: path} = context.lost
    ExUnit.Callbacks.on_exit(fn -> File.chmod(path, 0o755) end)
    File.chmod!(path, 0o000)
    context
  end

  step "the agent lists the branches and worktrees of {string}", %{args: [title]} = context do
    Map.put(context, :listed, tool(context, "hal_c2_worktree_list", %{}, title))
  end

  step "the branches of {string} are listed from the project root",
       %{args: [project]} = context do
    root = World.project(context, project).root
    assert {:ok, %{"isRepo" => true, "refs" => refs}} = context.listed
    assert %{"current" => true} = main = Enum.find(refs, &(&1["name"] == "main"))
    assert World.logical(main["worktreePath"]) == World.logical(root)
    assert Enum.any?(refs, &(&1["name"] == context.lost.branch))
    context
  end

  step "the listing fails saying why, rather than listing from the project root", context do
    assert {:error, error} = context.listed

    assert error["message"] ==
             "Could not look at the thread's worktree folder: permission denied."

    refute Map.has_key?(error, "refs")
    context
  end

  # --- a thread whose worktree was deleted ------------------------------------------

  # A real worktree of the project on its own branch, with a commit of its own, whose
  # thread the user goes back to.
  step "the thread {string} worked in its own worktree on {string}",
       %{args: [title, branch]} = context do
    worked_in_worktree(context, title, branch)
  end

  step ~r/^the worktree was deleted and "(?<branch>[^"]+)" (?<state>still exists|was deleted but "origin\/[^"]+" was fetched|was deleted too|was deleted too and the project checkout is detached)$/,
       %{args: [branch, state]} = context do
    %{path: path, root: root} = context.lost
    assert branch == context.lost.branch

    if state =~ ~r/origin|detached/ do
      World.git_remote(context, root)
      World.git!(path, ["push", "-q", "origin", branch])
    end

    File.rm_rf!(path)

    if state != "still exists" do
      World.git!(root, ~w(worktree prune))
      World.git!(root, ["branch", "-D", branch])
      # The origin copy goes with the remote-tracking branch unless it was fetched.
      unless state =~ "origin",
        do: World.git!(root, ["update-ref", "-d", "refs/remotes/origin/#{branch}"])
    end

    # The project's own checkout has moved on, so the start of the remade branch says
    # which one it came from.
    start =
      case state do
        "was deleted too" ->
          World.git!(root, ~w(switch -q -c develop))
          World.commit!(root, %{"develop.txt" => "develop\n"}, "develop")
          World.git!(root, ~w(rev-parse HEAD))

        "was deleted too and the project checkout is detached" ->
          World.git!(root, ~w(switch -q --detach))
          World.commit!(root, %{"detached.txt" => "detached\n"}, "detached")
          World.git!(root, ~w(rev-parse origin/main))

        _ ->
          nil
      end

    put_in(context.lost[:start], start)
  end

  # The branch's own commit is only on the remote, and the project's checkout has moved on.
  step "a thread's worktree and branch are gone and its only remote is {string}",
       %{args: [remote]} = context do
    context = worked_in_worktree(context, "Recover the cart", "feature/cart")
    %{path: path, root: root, branch: branch} = context.lost
    World.git_remote(context, root, remote)
    World.git!(path, ["push", "-q", remote, branch])
    File.rm_rf!(path)
    World.git!(root, ~w(worktree prune))
    World.git!(root, ["branch", "-D", branch])
    World.git!(root, ~w(switch -q -c develop))
    World.commit!(root, %{"develop.txt" => "develop\n"}, "develop")
    assert World.git!(root, ~w(remote)) == remote
    context
  end

  # A message to its thread makes a deleted worktree again.
  step "the user restores the worktree", context do
    context = send_next(context, "carry on")
    World.await_latest_run(context, context.thread, "completed", 15_000)
    context
  end

  step "the branch starts at its pushed tip on {string}", %{args: [remote]} = context do
    %{path: path, root: root, branch: branch} = context.lost
    assert World.git!(path, ~w(branch --show-current)) == branch
    tip = World.git!(root, ["ls-remote", remote, "refs/heads/#{branch}"])
    assert [sha, _ref] = String.split(tip)
    assert World.git!(path, ~w(rev-parse HEAD)) == sha
    assert File.read!(Path.join(path, "cart.txt")) == "cart\n"
    assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "#{remote}/#{branch}"
    context
  end

  # Git still lists the worktree (its folder is gone), and the project's own checkout
  # has its branch, so it cannot be made again until the user frees it.
  step "the thread {string} lost its worktree and making it again fails",
       %{args: [title]} = context do
    context = worked_in_worktree(context, title, "feature/cart")

    %{path: path, root: root, branch: branch} = context.lost
    File.rm_rf!(path)
    World.git!(root, ~w(worktree prune))
    World.git!(root, ["switch", "-q", branch])
    context
  end

  step "the user sends the next message in {string}", %{args: [title]} = context do
    assert title == context.thread
    send_next(context, "carry on")
  end

  step ~r/^the worktree is made again (?<from>.+)$/, %{args: [from]} = context do
    World.await_latest_run(context, context.thread, "completed", 15_000)
    %{path: path, branch: branch, root: root} = context.lost
    assert File.dir?(path)
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert %{"worktreePath" => ^path, "branch" => ^branch} = World.thread(context, context.thread)
    head = World.git!(path, ~w(rev-parse HEAD))

    cond do
      from == ~s(on "#{branch}") ->
        assert File.exists?(Path.join(path, "cart.txt"))

      from =~ "origin/" ->
        assert head == World.git!(root, ["rev-parse", "origin/#{branch}"])
        assert File.exists?(Path.join(path, "cart.txt"))
        assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/#{branch}"

      true ->
        assert head == context.lost.start
        refute File.exists?(Path.join(path, "cart.txt"))
    end

    context
  end

  step "the turn runs in it", context do
    assert [%{"cwd" => cwd}] = World.codex_requests(context, "turn/start")
    assert cwd == context.lost.path
    context
  end

  step "the agent is not started", context do
    World.await_latest_run(context, context.thread, "failed", 15_000)
    assert World.codex_requests(context, "turn/start") == []
    refute File.exists?(context.lost.path)
    context
  end

  step "the thread says it could not make the worktree again, naming the branch and the path and how to retry, without raw git output",
       context do
    %{path: path, branch: branch} = context.lost
    item = await_error_item(World.thread_id(context, context.thread))
    message = item["failure"]["message"]
    assert item["title"] == "Worktree could not be made"
    assert message =~ ~s("#{branch}")
    assert message =~ path
    assert message =~ "Send the message again to retry."
    refute message =~ ~r/fatal|already|git worktree/i
    context
  end

  step "the user can send again to retry", context do
    %{path: path, root: root} = context.lost
    World.git!(root, ~w(switch -q main))
    context = send_next(context, "try again")
    World.await_latest_run(context, context.thread, "completed", 15_000)
    assert File.dir?(path)
    assert [%{"cwd" => ^path}] = World.codex_requests(context, "turn/start")
    context
  end

  step "the agent is working in the worktree of {string} with two messages queued behind it",
       %{args: [title]} = context do
    context = worked_in_worktree(context, title, "feature/cart")
    context = send_next(context, "wait for the cart")
    World.await_running(context, title)

    context
    |> World.queue_message(title, "carry on")
    |> World.queue_message(title, "and then the totals")
  end

  step "the worktree was deleted and making it again fails", context do
    %{path: path, root: root, branch: branch} = context.lost
    File.rm_rf!(path)
    World.git!(root, ~w(worktree prune))
    World.git!(root, ["switch", "-q", branch])
    context
  end

  # A turn the scenario only recorded, with no provider behind it
  # (`threads/settle.feature`), ends as its provider would end it; a live one is stopped.
  step "the agent's turn ends", context do
    if run = context[:recorded_turn],
      do: World.end_run(context, context.thread, run),
      else: stop_turn(context)
  end

  defp stop_turn(context) do
    title = context.thread
    running = Enum.find(World.runs(context, title), &(&1["status"] == "running"))

    # The turn ends, it is not the user's Stop: a Stop holds the queue behind it.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, title),
        "runId" => running["id"],
        "holdQueue" => false
      })

    context
  end

  step "the first queued message fails, saying the worktree could not be made and to resume the queue",
       context do
    [first, _] = context.queued
    state = World.await_thread(context, context.thread, &(run_status(&1, first) == "failed"))
    run = HalC2.StreamState.get(state, "run")[first]
    assert run["startedAt"] == nil
    item = await_error_item(World.thread_id(context, context.thread))
    assert item["title"] == "Worktree could not be made"
    assert item["failure"]["message"] =~ "Resume the queue to retry."
    refute item["failure"]["message"] =~ "Send the message again"
    context
  end

  step "the other one waits in the queue instead of starting", context do
    [_, second] = context.queued
    run = HalC2.StreamState.get(World.stream(context, context.thread), "run")[second]
    assert %{"status" => "queued", "queueHeld" => true} = run
    # Only the turn that was working ever reached the agent.
    assert length(World.codex_requests(context, "turn/start")) == 1
    context
  end

  step "it starts once the worktree can be made and the user resumes the queue", context do
    %{path: path, root: root} = context.lost
    [_, second] = context.queued
    World.git!(root, ~w(switch -q main))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queue.resume",
        "threadId" => World.thread_id(context, context.thread)
      })

    World.await_thread(context, context.thread, &(run_status(&1, second) == "completed"), 15_000)
    assert File.dir?(path)
    assert %{"cwd" => ^path} = List.last(World.codex_requests(context, "turn/start"))
    context
  end

  # --- helpers --------------------------------------------------------------------------------

  defp run_status(state, run_id), do: HalC2.StreamState.get(state, "run")[run_id]["status"]

  # A setup held in its checkout: a post-checkout hook keeps `git worktree add` open once
  # the files are on disk. `context.hook_pid` is the hook's.
  # A real worktree of the project on its own branch, with a commit of its own, whose
  # thread the user goes back to; `context.lost` names them.
  defp worked_in_worktree(context, title, branch) do
    root = World.project(context).root
    context = World.providers(context)

    context =
      World.create_thread(context, title, nil, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: HalC2.Vcs.Registry
      )
    )

    {:ok, %{"worktree" => %{"path" => path}}} =
      HalC2.Vcs.create_worktree(%{"cwd" => root, "refName" => "main", "newRefName" => branch})

    World.commit!(path, %{"cart.txt" => "cart\n"}, "cart totals")
    context = World.patch_thread(context, title, %{"worktreePath" => path, "branch" => branch})
    Map.merge(context, %{thread: title, lost: %{path: path, branch: branch, root: root}})
  end

  defp send_next(context, text) do
    selection = World.thread(context, context.thread)["modelSelection"]

    context
    |> World.command(
      World.message_command(context, context.thread, text, %{"modelSelection" => selection})
    )
    |> tap(&assert({:ok, _} = &1.reply, "message.dispatch failed: #{inspect(&1.reply)}"))
  end

  # The cancel is queued behind the claim the server holds, then the server goes on.
  defp cancel_behind_claim(context, server) do
    :erlang.trace(server, true, [:receive])
    thread_id = context.setup_thread
    cancel = Task.async(fn -> HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id}) end)

    assert_receive {:trace, ^server, :receive, {:"$gen_call", _, {:cancel, ^thread_id}}},
                   20_000

    :erlang.trace(server, false, [:receive])
    send(server, :go)
    assert {:ok, %{"cancelled" => true}} = Task.await(cancel, 20_000)
    context
  end

  defp cancel_setup(context) do
    {reply, context} =
      World.call(context, "worktreeSetup.cancel", %{"threadId" => context.setup_thread})

    assert {:ok, %{"cancelled" => true}} = reply
    context
  end

  defp hold_checkout(context) do
    root = World.project(context).root
    {reader, _pipe} = checkout_hook(context, root)
    context = launch(context, "list the files")
    out = Task.await(reader, 20_000)
    [pid, path] = String.split(String.trim(out), " ", parts: 2)
    ExUnit.Callbacks.on_exit(fn -> System.cmd("kill", [pid], stderr_to_stdout: true) end)

    {snapshot, context} =
      World.await_setup(context, &(World.setup_stage(&1, "checkout") == "running"))

    assert snapshot["phase"] == "running"
    assert File.dir?(path)
    Map.merge(context, %{worktree: %{path: path, root: root}, hook_pid: pid})
  end

  # The hook reports its pid and folder through a pipe; the task reads them.
  defp checkout_hook(context, root) do
    pipe = Path.join(Mc.tmp_dir(context.mc, "hook"), "checkout")
    {_, 0} = System.cmd("mkfifo", [pipe])
    hook = Path.join(root, ".git/hooks/post-checkout")
    File.write!(hook, "#!/bin/sh\necho \"$$ $(pwd)\" > #{sh(pipe)}\nexec sleep 600\n")
    File.chmod!(hook, 0o755)
    {Task.async(fn -> Fifo.read!(pipe, 15_000) end), pipe}
  end

  defp ending_script(context, title, command, code) do
    context |> put_setup(title, command, false) |> Map.put(:script_exit, code)
  end

  defp shows_expected_tail(context) do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done", inspect(snapshot)
    assert tail(snapshot) == context.expected_tail
    context
  end

  defp tail(snapshot), do: Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))["tail"]

  # The thread's error item once it has one, following its stream.
  defp await_error_item(id) do
    :ok = HalC2.Streams.subscribe(id, self(), nil)
    follow_error_item(id)
  end

  defp follow_error_item(id) do
    items =
      HalC2.StreamState.list(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "turn-item")

    case Enum.find(items, & &1["failure"]) do
      nil ->
        receive do
          {:hal_c2_stream, ^id, _} -> follow_error_item(id)
        after
          15_000 -> flunk("no error item: #{inspect(items)}")
        end

      item ->
        item
    end
  end

  # A worktree folder `length` characters long: the start of `branch`, then a hash.
  defp assert_short_folder(path, branch, length) do
    name = Path.basename(path)
    assert String.length(name) == length
    assert [_, start, _hash] = Regex.run(~r/^(.+)-([0-9a-f]{8})$/u, name)
    assert String.starts_with?(String.replace(branch, "/", "-"), start)
    assert File.dir?(path)
  end

  # Pushes a new commit to `branch` of the bare repository `remote`; returns it.
  defp ahead(context, remote, branch) do
    clone = Path.join(Mc.tmp_dir(context.mc, "ahead"), "clone")
    World.git!(Path.dirname(clone), ["clone", "-q", "-b", branch, remote, clone])

    World.git!(
      clone,
      ~w(-c user.email=hal-c2@example.com -c user.name=HAL-C2 commit -q --allow-empty -m ahead)
    )

    World.git!(clone, ["push", "-q", "origin", branch])
    World.git!(clone, ~w(rev-parse HEAD))
  end

  # The programs `git-stuck` left running.
  defp stuck_pids(dir),
    do: for(file <- Path.wildcard(Path.join(dir, "*.pid")), do: Path.basename(file, ".pid"))

  # The bytes `{:streamed, bytes}` messages have told of so far.
  defp streamed do
    receive do
      {:streamed, bytes} -> bytes + streamed()
    after
      0 -> 0
    end
  end

  # Takes `ref`'s lock in the repository at `root`, as a git command updating it does.
  defp hold_ref(root, ref) do
    git_dir = World.git!(root, ~w(rev-parse --path-format=absolute --git-common-dir))
    lock = Path.join(git_dir, ref <> ".lock")
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "")
    ExUnit.Callbacks.on_exit(fn -> File.rm(lock) end)
    lock
  end

  defp launch(context, text) do
    project = World.project(context)
    settings = HalC2.Settings.for_project(project.id)

    strategy =
      Map.merge(
        %{"startFromOrigin" => Map.get(settings, "newWorktreesStartFromOrigin", true)},
        context[:strategy] || %{}
      )

    World.launch_in_worktree(context, nil, text, strategy)
  end

  # `title` names the project when the scenario has more than one.
  defp create_worktree(context, branch, title \\ nil) do
    root = World.project(context, title).root

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => "main",
        "newRefName" => branch
      })

    assert {:ok, %{"worktree" => %{"path" => path, "refName" => ^branch}}} = reply
    Map.put(context, :worktree, %{path: path, root: root, branch: branch})
  end

  # The long-path setting in every file git reads for the checkout, the user's included.
  defp git_config(root) do
    {out, _} = System.cmd("git", ~w(config --show-origin --get-all core.longpaths), cd: root)
    out
  end

  defp add_worktree(context, branch) do
    root = World.project(context).root
    path = Path.join(Mc.tmp_dir(context.mc, "worktree"), String.replace(branch, "/", "-"))
    World.git!(root, ["worktree", "add", "-q", "-b", branch, path, "main"])
    Map.put(context, :worktree, %{path: path, root: root, branch: branch})
  end

  # The MC on Windows, with Git for Windows as it removes a worktree that holds junctions
  # (directory links, a symlink here): `:follows_links` (before 2.54) deletes what they
  # point to, `:leaves_links` (2.54 on) skips them and leaves them in place. Either only
  # once git has decided to remove it; a refusal deletes nothing.
  defp windows_git(context, links) do
    World.put_app_env(:os_type, {:win32, :nt})
    script = Path.join(Mc.tmp_dir(context.mc, "windows-git"), "git")

    File.write!(script, """
    #!/bin/sh
    git=#{sh(System.find_executable("git"))}
    mode=#{sh(Atom.to_string(links))}
    case " $* " in *" worktree remove "*) ;; *) exec "$git" "$@" ;; esac
    for folder; do :; done
    [ -d "$folder" ] || exec "$git" "$@"
    links=$(mktemp)
    find "$folder" -type l -printf '%p\\t%l\\n' > "$links"
    "$git" "$@" || { status=$?; rm -f "$links"; exit $status; }
    tab=$(printf '\\t')
    while IFS="$tab" read -r link target; do
      case $mode in
        follows_links) [ -d "$target" ] && find "$target" -mindepth 1 -delete ;;
        leaves_links) mkdir -p "$(dirname "$link")" && ln -s "$target" "$link" ;;
      esac
    done < "$links"
    rm -f "$links"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    context
  end

  # A junction as pnpm makes them, to a folder outside the worktree that holds a file;
  # `node_modules` is ignored, as a project ignores it.
  defp with_junction(context) do
    %{path: path, root: root} = context.worktree
    outside = Mc.tmp_dir(context.mc, "store")
    File.write!(Path.join(outside, "index.js"), "module.exports = 1\n")
    File.mkdir_p!(Path.join(path, "node_modules"))
    File.ln_s!(outside, Path.join(path, "node_modules/left-pad"))
    File.write!(Path.join([root, ".git", "info", "exclude"]), "node_modules\n", [:append])
    Map.put(context, :outside, outside)
  end

  defp assert_outside_kept(context) do
    assert File.read!(Path.join(context.outside, "index.js")) == "module.exports = 1\n"
    context
  end

  # The status watch of the checkout at `path`.
  defp watcher(path) do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, path)
    pid
  end

  defp remove_worktree(context, force) do
    %{path: path, root: root} = context.worktree

    {reply, context} =
      World.call(context, "vcs.removeWorktree", %{"cwd" => root, "path" => path, "force" => force})

    Map.put(context, :reply, reply)
  end

  # The project's one script, run when a worktree is created (`async` alongside the agent).
  # Commits a hal-c2.json in `root` whose "Setup" runs `command` on new worktrees.
  defp commit_setup_file(root, command) do
    script = %{"name" => "Setup", "command" => command, "runOnWorktreeCreate" => true}
    File.write!(Path.join(root, "hal-c2.json"), JSON.encode!(%{"scripts" => [script]}))
    World.git!(root, ~w(add hal-c2.json))
    World.git!(root, ~w(commit -q -m hal-c2.json))
  end

  defp put_setup(context, title, command, async) do
    project = World.project(context, title)

    scripts = [
      %{
        "id" => "setup",
        "name" => "Setup",
        "command" => command,
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => async
      }
    ]

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "scripts" => scripts
      })

    World.await_row(project.id, &(&1["scripts"] == scripts))
    context
  end

  # Makes `title`'s repository hold the submodule `tools` (which holds `vendor` when
  # `nested`), all from local repositories git may clone over `file://`.
  defp with_submodules(context, title, nested: nested) do
    Shared.put_env("GIT_CONFIG_COUNT", "1")
    Shared.put_env("GIT_CONFIG_KEY_0", "protocol.file.allow")
    Shared.put_env("GIT_CONFIG_VALUE_0", "always")

    tools = World.git_repo(context, "tools")

    if nested do
      vendor = World.git_repo(context, "vendor")
      World.git!(tools, ["submodule", "add", "-q", vendor, "vendor"])
      World.git!(tools, ~w(commit -q -m vendor))
    end

    root = World.project(context, title).root
    World.git!(root, ["submodule", "add", "-q", tools, "tools"])
    World.git!(root, ~w(commit -q -m tools))
    context
  end

  # Subscribes the user's client to the setup of `context.setup_thread` and keeps
  # the first event it gets as `context.watched`.
  defp watch_setup(context) do
    id = System.unique_integer([:positive])

    shape = %{
      "type" => "worktreeSetup",
      "mc" => Atom.to_string(node()),
      "threadId" => context.setup_thread
    }

    client = Mc.sub(World.client(context), id, shape)
    {frame, client} = Mc.await(client, &(&1["t"] == "worktreeSetup" and &1["id"] == id), 5_000)
    context |> World.put_client(client) |> Map.put(:watched, frame["event"])
  end

  defp flush_socket(socket) do
    receive do
      {tag, ^socket, _} when tag in [:tcp, :ssl] -> flush_socket(socket)
      {tag, ^socket} when tag in [:tcp_closed, :ssl_closed] -> flush_socket(socket)
    after
      0 -> :ok
    end
  end

  defp shell_startup(context, script) do
    path = Path.join(System.tmp_dir!(), "hal-c2-startup-#{System.unique_integer([:positive])}")
    File.write!(path, script)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    World.put_env("SHELL", "/bin/sh")
    World.put_env("ENV", path)
    context
  end

  defp type(context, data) do
    {:ok, _} =
      HalC2.Terminal.write(%{
        "threadId" => context.setup_thread,
        "terminalId" => "setup",
        "data" => data
      })
  end

  # A thread in the project, attached to a worktree of it on `branch`.
  defp in_worktree(context, branch) do
    World.worktree_services()
    context = context |> add_worktree(branch) |> World.create_thread("Work")
    %{path: path} = context.worktree

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, "Work"),
        "worktreePath" => path,
        "branch" => branch
      })

    await_thread(World.thread_id(context, "Work"), &(&1["worktreePath"] == path))
    context
  end

  # The handoff is the agent's own call, made from a turn it is running.
  defp agent_running(context, title \\ "Work"), do: World.running_turn(context, title)

  defp handoff(context, args),
    do: Map.put(context, :handoff, tool(context, "hal_c2_worktree_handoff", args))

  # Calls one of the agent's tools as the agent of the thread `title`.
  defp tool(context, name, arguments, title \\ "Work") do
    Mc.ensure(HalC2.Mcp)
    %{authorization: auth} = HalC2.Mcp.server(World.thread_id(context, title), "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      })

    case HalC2.Mcp.handle(auth, body) do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} ->
        {:error, JSON.decode!(text)}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}
    end
  end

  # The thread's entity once it satisfies `fun`, following its stream.
  defp await_thread(id, fun) do
    :ok = HalC2.Streams.subscribe(id, self(), nil)
    follow_thread(id, fun)
  end

  defp follow_thread(id, fun) do
    thread =
      HalC2.StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "thread")[id]

    if thread && fun.(thread) do
      thread
    else
      receive do
        {:hal_c2_stream, ^id, _} -> follow_thread(id, fun)
      after
        10_000 ->
          state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

          flunk("""
          the thread never got there: #{inspect(thread)}
          its runs: #{inspect(HalC2.StreamState.list(state, "run"))}
          its setup: #{inspect(HalC2.WorktreeSetup.subscribe(id, self()))}
          """)
      end
    end
  end

  # The thread's newest run once it has `status`.
  # The `count`th run of thread `id` with `status`, once there is one.
  defp await_run(id, status, count \\ 1) do
    :ok = HalC2.Streams.subscribe(id, self(), nil)
    follow_run(id, status, count)
  end

  defp follow_run(id, status, count) do
    runs = HalC2.StreamState.list(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "run")

    case Enum.filter(runs, &(&1["status"] == status)) do
      found when length(found) >= count ->
        Enum.at(found, count - 1)

      _ ->
        receive do
          {:hal_c2_stream, ^id, _} -> follow_run(id, status, count)
        after
          15_000 -> flunk("no #{status} run: #{inspect(runs)}")
        end
    end
  end

  defp await_output(key, text, buffer) do
    unless String.contains?(buffer, text) do
      receive do
        {:hal_c2_terminal, ^key, %{"type" => "output", "data" => data}} ->
          await_output(key, text, buffer <> data)
      after
        10_000 -> flunk("the terminal never printed #{text}: #{inspect(buffer)}")
      end
    end
  end
end

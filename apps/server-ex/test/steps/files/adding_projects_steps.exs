defmodule HalC2.Steps.Files.AddingProjects do
  @moduledoc """
  Steps for `features/files/adding-projects.feature`. Clones run real `git` against
  a `git://` server on loopback that either holds the connection open (a clone in
  flight) or refuses the repository (`git_server/2`), or through gates the scenario
  holds and releases at the fetch and at the checkout of the last file
  (`HalC2.Test.CloneGate`, `gated_clone/3`); hosts are looked up through fake CLIs
  and a fake Bitbucket API.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias HalC2.Test.{CallTrace, CloneGate, Mc, SshHost}
  alias HalC2.Test.Mc.{Host, World}

  @fake_cli Path.expand("../../support/fake_gh.py", __DIR__)
  @clones_sub 7_001
  # What a gated clone checks out: its last file waits at the checkout gate.
  @gated_files %{
    ".gitattributes" => "zz.txt filter=gate\n",
    "README.md" => "shop\n",
    "src/app.txt" => "app\n",
    "zz.txt" => "last\n"
  }

  # --- local folders ---------------------------------------------------------------

  step "a client creates a project at {string} without a title", %{args: [path]} = context do
    if Path.type(Host.path(context, path)) == :absolute do
      File.mkdir_p!(Path.expand(Host.path(context, path)))
    end

    create(context, path, %{})
  end

  step "the project is titled {string}", %{args: [title]} = context do
    assert {:ok, project} = context.reply
    # A project started from just a name answers with its id alone.
    row = if project["title"], do: project, else: World.await_row(project["projectId"], & &1)
    assert row["title"] == title
    context
  end

  step "its workspace folder is the expanded home path ending in {string}",
       %{args: [suffix]} = context do
    assert {:ok, %{"workspaceRoot" => root}} = context.reply
    assert root == Path.join(Host.home(context), suffix)
    context
  end

  step "{string} holds the folders {string} and {string}", %{args: [dir | names]} = context do
    for name <- names, do: File.mkdir_p!(Path.join(Host.path(context, dir), name))
    context
  end

  step "the MC's user is {string} with the home folder {string}",
       %{args: [_user, home]} = context do
    # `Host.home/1` makes the scenario's `/home/sam` the MC's `$HOME`.
    assert home == "/home/sam"
    Host.home(context)
    context
  end

  step "the current project's folder is {string} and holds the folder {string}",
       %{args: [dir, name]} = context do
    real = Host.path(context, dir)
    File.mkdir_p!(Path.join(real, name))
    Map.put(context, :current_project_folder, real)
  end

  step "{string} holds the folders {string}, {string} and {string} and the file {string}",
       %{args: [dir, a, b, c, file]} = context do
    real = Host.path(context, dir)
    for name <- [a, b, c], do: File.mkdir_p!(Path.join(real, name))
    File.write!(Path.join(real, file), "")
    context
  end

  step "a client browses {string} with no current project", %{args: [partial]} = context do
    browse(context, partial, nil)
  end

  step "a client browses {string} with the current project", %{args: [partial]} = context do
    browse(context, partial, context.current_project_folder)
  end

  step "the MC answers that the folder {string} could not be read", %{args: [dir]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ "The folder '#{Host.path(context, dir)}' could not be read"
    context
  end

  step "the folders {string} and {string} are offered", %{args: names} = context do
    assert context.listing == names
    context
  end

  step "the folders {string}, {string} and {string} are offered", %{args: names} = context do
    assert context.listing == names
    context
  end

  step "the folders {string} are offered", %{args: names} = context do
    assert context.listing == names
    context
  end

  step "{string}, {string} and {string} are offered in that order", %{args: names} = context do
    assert context.listing == names
    context
  end

  step "{string} cannot be read by the MC", %{args: [dir]} = context do
    real = Host.path(context, dir)
    File.mkdir_p!(Path.join(real, "secret"))
    File.chmod!(real, 0o000)
    on_exit(fn -> File.chmod(real, 0o755) end)
    context
  end

  step "an empty list is returned without an error", context do
    assert {:ok, %{"entries" => []}} = context.reply
    context
  end

  step "a client creates a project at {string} without asking to create the folder",
       %{args: [path]} = context do
    create(context, path, %{})
  end

  step "a client creates a project at {string} and asks to create the folder",
       %{args: [path]} = context do
    create(context, path, %{"createWorkspaceRootIfMissing" => true})
  end

  step "the repositories {string} and {string} side by side", %{args: paths} = context do
    repositories =
      for path <- paths, into: %{} do
        root = Host.path(context, path)
        File.mkdir_p!(root)
        World.git!(root, ~w(init -q -b main))
        World.git!(root, ~w(config user.email hal-c2@example.com))
        World.git!(root, ~w(config user.name HAL-C2))
        World.commit!(root, %{"README.md" => "# #{inspect(path)}\n"}, "init")
        {path, files_in(root)}
      end

    Map.put(context, :repositories, repositories)
  end

  step "the project's folder is exactly {string}", %{args: [path]} = context do
    root = Host.path(context, path)
    assert {:ok, %{"id" => id, "workspaceRoot" => ^root}} = context.reply
    World.await_row(id, &(&1["workspaceRoot"] == root))
    assert Enum.map(projects(), & &1["workspaceRoot"]) == [root]
    context
  end

  step "the agent writes {string} in a thread of that project", %{args: [file]} = context do
    context
    |> World.create_thread("Notes")
    |> World.run_turn("Notes", "write #{file}")
  end

  step "the changes of {string} are {string}", %{args: [path, file]} = context do
    root = Host.path(context, path)
    {review, context} = World.call!(context, "review.getDiffPreview", %{"cwd" => root})
    assert [%{"kind" => "working-tree", "files" => files} | _] = review["sources"]
    assert Enum.map(files, & &1["path"]) == [file]

    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    context = World.watch_vcs(context, root)
    assert Enum.map(context.vcs.local["workingTree"]["files"], & &1["path"]) == [file]
    context
  end

  step "the user commits the changes of {string}", %{args: [path]} = context do
    {events, context} =
      World.git_action(context, Host.path(context, path), "commit", %{"commitMessage" => "Today"})

    assert List.last(events)["kind"] == "action_finished"
    context
  end

  step "the last commit of {string} holds {string}", %{args: [path, file]} = context do
    root = Host.path(context, path)
    assert World.git!(root, ~w(log -1 --format=%s)) == "Today"
    assert World.git!(root, ~w(show --name-only --format= HEAD)) == file
    context
  end

  step "{string} is as it was", %{args: [path]} = context do
    assert files_in(Host.path(context, path)) == Map.fetch!(context.repositories, path)
    context
  end

  step "the MC answers that {string} does not exist on this machine",
       %{args: [path]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ "#{Host.path(context, path)} does not exist on this machine"
    context
  end

  step "the MC answers that {string} is not an absolute path", %{args: [path]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ "Workspace #{path} is not an absolute path"
    context
  end

  step "no project is created", context do
    assert projects() == []
    context
  end

  step "the project {string} is listed for {string}", %{args: [title, _env]} = context do
    listed(context, title)
  end

  step "a folder holds a bare repository and its worktrees but has no checkout of its own",
       context do
    source = World.git_repo(context, "source")
    container = Host.path(context, "/home/sam/shop")
    File.mkdir_p!(container)
    World.git!(container, ["clone", "-q", "--bare", source, Path.join(container, ".bare")])
    File.write!(Path.join(container, ".git"), "gitdir: ./.bare\n")
    World.git!(container, ["worktree", "add", "-q", Path.join(container, "main"), "main"])
    World.git!(container, ["worktree", "add", "-q", "-b", "topic", Path.join(container, "topic")])
    Map.put(context, :container, container)
  end

  step "the user adds the containing folder as a project", context do
    create(context, "/home/sam/shop", %{})
  end

  step "the folder is refused and an actual worktree can be added", context do
    assert {:error, error, _} = context.reply

    assert error =~
             "#{context.container} holds a repository's worktrees but is not a checkout itself. " <>
               "Add one of its worktrees as the project instead."

    assert projects() == []
    assert Enum.sort(File.ls!(context.container)) == [".bare", ".git", "main", "topic"]

    context = create(context, "/home/sam/shop/topic", %{})
    assert {:ok, _} = context.reply
    listed(context, "topic")
  end

  step "the checkout of {string} has the ignored files {string} and {string} and the ignored folder {string}",
       %{args: [title, first, second, folder]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    File.write!(Path.join(root, ".gitignore"), Enum.join([first, second, folder <> "/"], "\n"))
    File.write!(Path.join(root, "notes.txt"), "not ignored\n")
    for file <- [first, second], do: File.write!(Path.join(root, file), "KEY=1\n")
    # A file of the folder that a rule names too stays out with its folder.
    File.mkdir_p!(Path.join(root, folder <> "/pkg"))
    for file <- ["index.js", first], do: File.write!(Path.join([root, folder, "pkg", file]), "")
    context
  end

  step "a client asks for the checkout's ignored files", context do
    {reply, context} =
      World.call(context, "projects.listIgnoredFiles", %{"cwd" => World.project(context).root})

    assert {:ok, %{"files" => files, "truncated" => false}} = reply
    assert Enum.all?(files, &(&1["byteLength"] == byte_size("KEY=1\n")))
    Map.put(context, :listing, Enum.map(files, & &1["path"]))
  end

  # The one folder by name: a bare `"<name>" is not` would claim other domains' lines.
  step ~r/^"(?<folder>node_modules)" is not$/, %{args: [folder]} = context do
    refute Enum.any?(context.listing, &String.starts_with?(&1, folder))
    context
  end

  step "the checkout of {string} on {string} has more than 200 ignored files including {string}",
       %{args: [title, _laptop, file]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    File.write!(Path.join(root, ".gitignore"), "*.log\n.env*\n")
    names = for i <- 100..350, do: "build-#{i}.log"

    for name <- [file | names] do
      path = Path.join(root, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "KEY=#{name}\n")
    end

    Mc.ensure(HalC2.ProjectClones)
    context
  end

  step "the user opens \"Add to another machine\" and searches ignored files for {string}",
       %{args: [query]} = context do
    input = %{"cwd" => World.project(context).root}
    {opened, context} = World.call(context, "projects.listIgnoredFiles", input)

    {searched, context} =
      World.call(context, "projects.listIgnoredFiles", Map.put(input, "query", query))

    assert {:ok, opened} = opened
    assert {:ok, searched} = searched
    Map.merge(context, %{opened: opened, searched: searched})
  end

  # What the MC gives a client to copy a selection: each file's text, listed on opening or
  # found by the search.
  step "{string} is returned and can be selected alongside previously selected files",
       %{args: [file]} = context do
    assert context.opened["truncated"]
    listed = Enum.map(context.opened["files"], & &1["path"])
    assert length(listed) == 200
    refute file in listed
    assert %{"files" => [%{"path" => ^file}], "truncated" => false} = context.searched

    for path <- [hd(listed), file], reduce: context do
      context ->
        {reply, context} =
          World.call(context, "projects.readFile", %{
            "cwd" => World.project(context).root,
            "relativePath" => path
          })

        text = "KEY=#{path}\n"
        assert {:ok, %{"contents" => ^text}} = reply
        context
    end
  end

  # The key itself is the desktop's. The MC's part is that a search starts no clone.
  step "pressing Enter in the ignored-files search field does not submit the clone", context do
    client = Mc.sub(World.client(context), @clones_sub, clones_shape())
    {%{"clones" => clones}, client} = Mc.await(client, &(&1["t"] == "projectClones"))
    assert clones == []
    World.put_client(context, client)
  end

  # --- checkouts on two machines -----------------------------------------------------

  step "{string} on {string} has no Git remote yet and {string} is connected",
       %{args: [title, _laptop, _server]} = context do
    context |> server() |> World.create_project(title)
  end

  step "an agent turn adds a Git remote to {string} and finishes", %{args: [title]} = context do
    context = watch_projects(context)
    id = World.project(context, title).id
    assert row = context.watched[{node_name(), id}]
    refute row["repositoryIdentity"]

    run = %{"command" => "git remote add origin https://example.com/acme/shop.git", "run" => true}

    context
    |> World.create_thread("Publish", title)
    |> World.run_turn("Publish", "run command " <> JSON.encode!(run))
  end

  step "the MC refreshes {string}'s repository identity in the background and publishes it to connected clients",
       %{args: [title]} = context do
    id = World.project(context, title).id
    # Nothing is asked of the MC from here on: the row comes by itself.
    context = await_projects(context, &(&1[{node_name(), id}]["repositoryIdentity"] != nil))
    identity = context.watched[{node_name(), id}]["repositoryIdentity"]
    assert identity["canonicalKey"] == "example.com/acme/shop"
    Map.put(context, :identity, identity)
  end

  # What the MC gives a client to offer it by: a remote another machine can clone, and a
  # connected machine that takes clones and has no checkout of that repository.
  step "\"Run on\" offers \"Add to another machine\" right away without waiting for caches to expire",
       context do
    assert context.identity["locator"]["remoteUrl"] == "https://example.com/acme/shop.git"
    server = Atom.to_string(context.peer.name)
    assert %{"online" => true, "environment" => environment} = context.watched_mcs[server]
    assert environment["environmentId"] == context.peer.environment
    assert environment["capabilities"]["projectCloneTracking"] == true
    refute Enum.any?(context.watched, fn {{mc, _id}, _row} -> mc == server end)
    context
  end

  step "{string} has a checkout on {string}", %{args: [title, _laptop]} = context do
    bare =
      CloneGate.repo(
        Mc.tmp_dir(context.mc, "repos"),
        %{"README.md" => "shop\n"},
        Path.join(Mc.tmp_dir(context.mc, "hosted"), "shop.git")
      )

    # The host's address leads to `bare`, on the second MC too: it starts with this
    # environment.
    git_env(%{"url.#{Path.dirname(bare)}/.insteadOf" => "https://example.com/acme/"})
    context = context |> server() |> World.create_project(title)
    root = World.project(context, title).root
    World.git!(root, ~w(remote add origin git@example.com:acme/shop.git))
    :ok = HalC2.Projects.identify_repository(World.project(context, title).id)

    context
    |> watch_projects()
    |> await_projects(&(&1[{node_name(), "shop"}]["repositoryIdentity"] != nil))
  end

  step "a clone of the same repository finishes on {string}", %{args: [_server]} = context do
    dest = Path.join(context.peer.home <> "-fs", "shop")

    {clone, context} =
      clone_on_peer(context, "shop", dest, %{"remoteUrl" => "https://example.com/acme/shop.git"})

    assert clone["phase"] == "done"
    assert File.read!(Path.join(dest, "README.md")) == "shop\n"
    context
  end

  step "the checkout of {string} on {string} has the remote {string}",
       %{args: [title, _laptop, remote]} = context do
    Map.merge(context, %{checkout: title, checkout_remote: remote})
  end

  step ~r/^the user adds "(?<title>[^"]+)" to "[^"]+" and chooses (?<protocol>SSH|HTTPS)$/,
       %{args: [title, protocol]} = context do
    assert title == context.checkout
    Map.put(context, :chosen_protocol, String.downcase(protocol))
  end

  # The client sends the checkout's address as the MC published it, and the protocol.
  step "{string} clones from {string}", %{args: [_server, address]} = context do
    title = context.checkout

    bare =
      CloneGate.repo(
        Mc.tmp_dir(context.mc, "repos"),
        %{"README.md" => "shop\n"},
        Path.join(Mc.tmp_dir(context.mc, "hosted"), "shop.git")
      )

    # Only `address` leads anywhere: git is let connect to no host, whatever it is given.
    git_env(%{
      "url.#{bare}.insteadOf" => address,
      "protocol.allow" => "never",
      "protocol.file.allow" => "always"
    })

    context = context |> server() |> World.create_project(title)
    laptop = World.project(context, title)
    World.git!(laptop.root, ["remote", "add", "origin", context.checkout_remote])
    :ok = HalC2.Projects.identify_repository(laptop.id)

    context =
      context
      |> watch_projects()
      |> await_projects(&(&1[{node_name(), laptop.id}]["repositoryIdentity"] != nil))

    identity = context.watched[{node_name(), laptop.id}]["repositoryIdentity"]
    dest = Path.join(context.peer.home <> "-fs", title)

    {clone, context} =
      clone_on_peer(context, title, dest, %{
        "remoteUrl" => identity["locator"]["remoteUrl"],
        "protocol" => context.chosen_protocol
      })

    assert %{"phase" => "done", "remoteUrl" => ^address} = clone
    assert File.read!(Path.join(dest, "README.md")) == "shop\n"

    assert {address <> "\n", 0} == System.cmd("git", ~w(config remote.origin.url), cd: dest)
    context
  end

  step "the new checkout is grouped with {string} straight away", %{args: [title]} = context do
    server = {Atom.to_string(context.peer.name), "shop-on-server"}
    # Nothing is asked of either MC from here on: the row comes by itself.
    context = await_projects(context, &(&1[server]["repositoryIdentity"] != nil))
    laptop = {node_name(), World.project(context, title).id}

    # Clients group the checkouts whose key is the same.
    assert context.watched[server]["repositoryIdentity"]["canonicalKey"] ==
             context.watched[laptop]["repositoryIdentity"]["canonicalKey"]

    context
  end

  step "the repository {string} has a favicon", %{args: [_repository]} = context do
    icon = ~s(<svg xmlns="http://www.w3.org/2000/svg"><title>shop</title></svg>)
    Map.put(context, :favicon, icon)
  end

  step "a clone of {string} finishes into an empty folder", %{args: [repository]} = context do
    context |> clone_with_favicon(repository) |> finish_clone()
  end

  step "a repository with a favicon is being cloned as a project", context do
    icon = ~s(<svg xmlns="http://www.w3.org/2000/svg"><title>storefront</title></svg>)
    # The client the user has open, which stays connected throughout.
    context = context |> Map.put(:favicon, icon) |> clone_with_favicon("storefront")
    Map.put(context, :open_socket, Mint.HTTP.get_socket(World.client(context).conn))
  end

  step "the clone finishes", context do
    finish_clone(context)
  end

  step "the project's icon is the repository's favicon, not a letter", context do
    {icon, context} = icon(context, "shop")
    assert icon == {200, context.favicon}
    # Nor was a letter set for it.
    refute World.await_row(context.clone.id, & &1)["icon"]
    context
  end

  step "the project shows the repository's favicon instead of a generated monogram", context do
    {icon, context} = icon(context, "storefront")
    assert icon == {200, context.favicon}
    refute World.await_row(context.clone.id, & &1)["icon"]
    context
  end

  step "no reload is needed", context do
    # The client that had the project open before the clone is told it finished, on the
    # connection it has: what it needs to ask for the icon again.
    assert %{"phase" => "done"} = context.clone_snapshot
    assert World.client(context).conn |> Mint.HTTP.get_socket() == context.open_socket
    context
  end

  step "the user starts a new worktree draft while a repository is cloning", context do
    context = gates(context)
    bare = CloneGate.repo(Mc.tmp_dir(context.mc, "repos"), %{"README.md" => "cart"})
    World.git!(bare, ~w(branch -m main staging))
    World.git!(bare, ~w(symbolic-ref HEAD refs/heads/staging))
    git_env(gate_config(context, %{}))
    url = CloneGate.transport_url(context.gate_port, "fetch-cart", bare)
    context = start_clone(context, url, "/home/sam/cart")
    assert {:ok, _} = context.reply
    context = Map.put(context, :gate, CloneGate.await("fetch-cart"))
    # A draft is opened from the project's row in the sidebar.
    World.await_row(context.clone.id, & &1["workspaceRoot"])

    for spec <- [
          {Registry, keys: :unique, name: HalC2.Vcs.Registry},
          {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one}
        ],
        do: Mc.ensure(Supervisor.child_spec(spec, id: elem(spec, 1)[:name]))

    # The draft follows the folder's git status, which has no base to offer yet.
    %{"local" => local} = HalC2.Vcs.Watch.subscribe(context.clone.dest, self())
    refute local["refName"] == "staging"
    context
  end

  step "the clone finishes with staging as its default branch and the user sends", context do
    CloneGate.release(context.gate, "ok")
    dest = context.clone.dest

    # The status the draft follows names the base; the user picks nothing again.
    assert_receive {:hal_c2_vcs, ^dest, %{"local" => %{"refName" => base}}}
                   when base == "staging",
                   10_000

    id = "thread-draft-cart"

    {reply, context} =
      call(context, "orchestration.launchThread", %{
        "commandId" => "launch-#{id}",
        "threadId" => id,
        "projectId" => context.clone.id,
        "title" => "Draft",
        "initialMessage" => %{"text" => "Add a cart", "attachments" => []},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => base}
      })

    assert {:ok, _} = reply
    Map.put(context, :draft_thread, id)
  end

  step "the worktree starts from staging without asking for a base again", context do
    thread = World.await_row(context.draft_thread, & &1["worktreePath"])
    worktree = thread["worktreePath"]
    staging = World.git!(context.clone.dest, ~w(rev-parse refs/heads/staging))
    assert World.git!(worktree, ~w(rev-parse HEAD)) == staging
    context
  end

  # --- clones ----------------------------------------------------------------------

  step "a client starts cloning {string} into {string}", %{args: [url, dest]} = context do
    url = if url =~ "://", do: url, else: "https://example.com/#{url}.git"

    if context[:clone] do
      # Refused before git runs.
      start_clone(context, url, dest)
    else
      # The host's address leads to the repository behind a gate that holds the fetch.
      [origin, path] = Regex.run(~r{^(https?://[^/]+/)(.*)$}, url, capture: :all_but_first)
      context = gates(context)
      dir = Mc.tmp_dir(context.mc, "hosted")
      CloneGate.repo(dir, @gated_files, Path.join(dir, path))
      token = "fetch-#{World.slug(Path.basename(dest))}"
      transport = "ext::python3 #{gate_script()} #{context.gate_port} #{token} %S #{dir}/"
      git_env(gate_config(context, %{"url.#{transport}.insteadOf" => origin}))
      context = start_clone(context, url, dest)

      if match?({:ok, _}, context.reply),
        do: Map.put(context, :gate, CloneGate.await(token)),
        else: context
    end
  end

  step "a client starts cloning {string} into a blank destination", %{args: [url]} = context do
    Mc.ensure(HalC2.ProjectClones)

    {reply, context} =
      World.call(context, "projectClone.start", %{
        "projectId" => "shop",
        "title" => "shop",
        "createdAt" => World.iso_from_now(0),
        "remoteUrl" => url,
        "destinationPath" => "   "
      })

    Map.put(context, :reply, reply)
  end

  step "{string} does not exist", %{args: [path]} = context do
    Host.home(context)
    refute File.exists?(Host.path(context, path))
    context
  end

  step "the clone goes into {string}", %{args: [path]} = context do
    real = host_path(context, path)
    assert {:ok, %{"cwd" => ^real}} = context.reply
    assert File.dir?(real)
    assert current_clone(context)["destinationPath"] == real

    if drive(context, path) do
      CallTrace.delivered()
      refute_received {:trace, _, :call, {:file, :make_dir, _}}, "the MC tried to make the drive"
    end

    context
  end

  step "a clone of {string} into {string} is running", %{args: [repository, dest]} = context do
    gated_clone(context, repository, dest)
  end

  step "no second project is created", context do
    assert HalC2.Projects.stored_roots() == [context.clone.dest]
    context
  end

  step "the repository {string} needs credentials the MC does not have",
       %{args: [repository]} = context do
    # A host that asks every request for a password, and an askpass program git
    # must never run: the MC's own environment points git at it.
    {:ok, {_ip, port}} =
      ThousandIsland.listener_info(
        start_supervised!({Bandit, plug: __MODULE__.Private, port: 0, ip: :loopback})
      )

    Host.home(context)
    marker = Path.join(Mc.tmp_dir(context.mc, "askpass"), "asked")
    askpass = Path.join(Path.dirname(marker), "askpass.sh")
    File.write!(askpass, "#!/bin/sh\ntouch #{sh(marker)}\necho hunter2\n")
    File.chmod!(askpass, 0o755)
    env = [{"GIT_ASKPASS", askpass}, {"SSH_ASKPASS", askpass}, {"SSH_ASKPASS_REQUIRE", "force"}]
    previous = for {name, _} <- env, do: {name, System.get_env(name)}
    System.put_env(env)

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    git_env(%{
      "url.http://127.0.0.1:#{port}/.insteadOf" => "https://example.com/",
      "credential.helper" => "",
      "core.askPass" => askpass
    })

    context
    |> Map.put(:askpass_marker, marker)
    |> Map.put(:private, "https://example.com/#{repository}.git")
  end

  step "a client starts cloning it", context do
    start_clone(context, context.private, "/home/sam/private")
  end

  step "git does not wait for a prompt", context do
    context = await_clone(context, &(&1["phase"] == "failed"), 15_000)
    refute File.exists?(context.askpass_marker), "git asked for a password"
    context
  end

  step "the clone is reported as failed with the last lines git printed", context do
    assert context.clone_snapshot["error"] =~ "terminal prompts disabled"
    context
  end

  step "a clone of {string} is running and has written part of the files",
       %{args: [repository]} = context do
    context =
      context
      |> gated_clone(repository, "/home/sam/#{Path.basename(repository)}")
      |> to_checkout()

    assert File.exists?(Path.join(context.clone.dest, "README.md"))
    refute File.exists?(Path.join(context.clone.dest, "zz.txt"))
    context
  end

  step "a helper git started goes on writing once git is gone", context do
    helper = CloneGate.leave_helper(context.gate, context.clone.dest)
    Map.merge(context, %{helper: helper, wrote: File.ls!(context.clone.dest)})
  end

  step "the files git and the helper wrote are still there", context do
    # git's gate ends with git, closing its connection; the helper still answers.
    assert :gen_tcp.recv(context.gate, 0, 5_000) == {:error, :closed}
    assert "README.md" in context.wrote
    assert File.ls!(context.clone.dest) == context.wrote
    late = Path.join(context.clone.dest, ".git/late")
    CloneGate.order(context.helper, "write #{late}")
    assert File.exists?(late)
    context
  end

  step "the user cannot retry the clone, as the helper may still write", context do
    {reply, context} = call(context, "projectClone.retry", %{"projectId" => context.clone.id})
    assert {:error, error, _} = reply
    assert error =~ "may still be writing to this folder (process #{context.helper.pid})"
    assert current_clone(context)["phase"] == "cancelled"
    assert File.ls!(context.clone.dest) == context.wrote
    assert File.exists?(Path.join(context.clone.dest, ".git/late"))
    context
  end

  step "the helper ends", context do
    CloneGate.end_helper(context.helper)
    context
  end

  step "the folder {string} still exists and is empty", %{args: [path]} = context do
    dir =
      if base = context[:folder_base], do: Path.join(base, path), else: Host.path(context, path)

    assert File.ls!(dir) == []
    context
  end

  step "retrying the clone removes the files and starts again", context do
    retried(context)
  end

  step "retrying the clone starts from that empty folder", context do
    retried(context)
  end

  # git at the fetch has made only its `.git`.
  defp retried(context) do
    {reply, context} = call(context, "projectClone.retry", %{"projectId" => context.clone.id})
    assert reply == {:ok, %{"applied" => true}}
    context = Map.put(context, :gate, CloneGate.await("fetch-#{context.clone.id}"))
    context = await_clone(context, &(&1["phase"] == "running"))
    assert File.ls!(context.clone.dest) == [".git"]
    context
  end

  step "a clone of {string} finishes while the user's cancel is being applied",
       %{args: [repository]} = context do
    context =
      context
      |> gated_clone(repository, "/home/sam/#{Path.basename(repository)}")
      |> to_checkout()

    server = Process.whereis(HalC2.ProjectClones)
    id = context.clone.id

    # The cancel waits in the MC's queue while git finishes; each step is seen
    # arriving there (a trace), not waited for.
    :ok = :sys.suspend(server)
    :erlang.trace(server, true, [:receive])
    cancel = Task.async(fn -> HalC2.ProjectClones.cancel(%{"projectId" => id}) end)
    assert_receive {:trace, ^server, :receive, {:"$gen_call", _, {:cancel, ^id}}}, 5_000
    CloneGate.release(context.gate, "ok")
    assert_receive {:trace, ^server, :receive, {:clone_finished, _, ^id, :ok}}, 15_000
    :erlang.trace(server, false, [:receive])
    :ok = :sys.resume(server)

    Map.put(context, :reply, Task.await(cancel, 20_000))
  end

  step "the clone is reported done", context do
    assert context.reply == {:ok, %{"applied" => false}}
    assert current_clone(context)["phase"] == "done"
    context
  end

  step "the checkout is kept", context do
    assert Enum.sort(File.ls!(context.clone.dest)) ==
             [".git", ".gitattributes", "README.md", "src", "zz.txt"]

    context
  end

  step "git reports a transfer detail or an error far longer than a notice can show", context do
    context = gated_clone(context, "acme/shop", "/home/sam/shop")
    detail = String.duplicate("1.20 MiB | 2.00 MiB/s ", 30)

    send(
      HalC2.ProjectClones,
      {:clone_progress, context.clone.id,
       HalC2.ProjectClones.progress("Receiving objects:  45% (45/100), " <> detail)}
    )

    context = await_clone(context, &(&1["stage"] == "receiving"))
    detail = context.clone_snapshot["detail"]

    CloneGate.release(
      context.gate,
      "remote said: " <> String.duplicate("no such repository ", 100)
    )

    context = await_clone(context, &(&1["phase"] == "failed"), 15_000)
    Map.put(context, :long, %{detail: detail, error: context.clone_snapshot["error"]})
  end

  step "the reported detail and error are cut with an ellipsis within the contract's limit",
       context do
    for {text, max} <- [{context.long.detail, 200}, {context.long.error, 1000}] do
      assert String.length(text) == max
      assert String.ends_with?(text, "…")
    end

    context
  end

  step "the project {string} is listed for {string} immediately",
       %{args: [title, _env]} = context do
    context = listed(context, title)
    assert current_clone(context)["phase"] == "running"
    context
  end

  step "the clone is reported as running at the {string} stage", %{args: [stage]} = context do
    await_clone(context, &(&1["phase"] == "running" and &1["stage"] == stage))
  end

  step "the clone is reported as running", context do
    await_clone(context, &(&1["phase"] == "running"))
  end

  # The deadline stands in for two minutes at a fraction of a second; the one-shot
  # clone's answer is the receipt that it passed.
  step "a clone is still transferring after two minutes", context do
    previous = Application.get_env(:hal_c2, :clone_timeout)
    Application.put_env(:hal_c2, :clone_timeout, 500)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :clone_timeout, previous),
        else: Application.delete_env(:hal_c2, :clone_timeout)
    end)

    context = running_clone(context, "acme/shop")
    port = git_server(context, :hang)

    {reply, context} =
      call(context, "sourceControl.cloneRepository", %{
        "remoteUrl" => "git://127.0.0.1:#{port}/acme/slow.git",
        "destinationPath" => Host.path(context, "/home/sam/slow")
      })

    Map.put(context, :one_shot, reply)
  end

  step "a clone started in the background keeps running", context do
    assert [{_, "running"}] = :ets.lookup(HalC2.ProjectClones, context.clone.id)
    context
  end

  step "a clone that waits for its answer fails as timed out", context do
    assert {:error, message, _} = context.one_shot
    assert message =~ "timed out"
    refute File.exists?(Host.path(context, "/home/sam/slow"))
    context
  end

  step "a clone of {string} is running", %{args: [repository]} = context do
    running_clone(context, repository)
  end

  step "git reports {string}", %{args: [line]} = context do
    send(
      HalC2.ProjectClones,
      {:clone_progress, context.clone.id, HalC2.ProjectClones.progress(line)}
    )

    context
  end

  step "a clone of {string} is receiving objects at {int} percent",
       %{args: [repository, percent]} = context do
    context = running_clone(context, repository)
    line = "Receiving objects:  #{percent}% (#{percent}/100), 1.20 MiB | 20.69 MiB/s"

    send(
      HalC2.ProjectClones,
      {:clone_progress, context.clone.id, HalC2.ProjectClones.progress(line)}
    )

    context = await_clone(context, &(&1["percent"] == percent))
    assert %{"stage" => "receiving", "stalled" => false} = context.clone_snapshot
    context
  end

  # Its timer is due within that time, and says so now.
  step "git reports no progress for {int} seconds", %{args: [seconds]} = context do
    id = context.clone.id
    timer = :sys.get_state(HalC2.ProjectClones).runs[id].stall
    # Set since the last progress, for exactly that long.
    assert :erlang.read_timer(timer) in (seconds * 1000 - 10_000)..(seconds * 1000)
    send(HalC2.ProjectClones, {:timeout, timer, {:stalled, id}})
    context
  end

  step "the clone is reported as stalled", context do
    context = await_clone(context, &(&1["stalled"] == true))
    assert %{"phase" => "running", "percent" => 24} = context.clone_snapshot
    assert current_clone(context)["stalled"]
    context
  end

  step "the clone is no longer reported as stalled", context do
    context = await_clone(context, &(&1["stalled"] == false))
    assert %{"phase" => "running", "percent" => 25} = context.clone_snapshot
    refute current_clone(context)["stalled"]
    context
  end

  step "the clone is at the {string} stage with {int} percent done",
       %{args: [stage, percent]} = context do
    await_clone(context, &(&1["stage"] == stage and &1["percent"] == percent))
  end

  step "a clone of {string} finished", %{args: [repository]} = context do
    origin = World.git_repo(context, "origin")

    context
    |> start_clone(origin, "/home/sam/#{Path.basename(repository)}")
    |> await_clone(&(&1["phase"] == "done"), 15_000)
  end

  step "half a minute passes", context do
    send(HalC2.ProjectClones, {:forget, context.clone.id})
    context
  end

  step "the clone is no longer reported", context do
    id = context.clone.id

    {_, client} =
      Mc.await(World.client(context), fn frame ->
        frame["t"] == "projectClones" and not Enum.any?(frame["clones"], &(&1["projectId"] == id))
      end)

    World.put_client(context, client)
  end

  step "the project {string} stays with its files", %{args: [title]} = context do
    context = listed(context, title)
    assert File.exists?(Path.join(context.clone.dest, "README.md"))
    context
  end

  step "a clone of {string} failed with {string}", %{args: [repository, message]} = context do
    failed_clone(context, repository, message)
  end

  step "a clone of {string} failed", %{args: [repository]} = context do
    failed_clone(context, repository, "Repository not found.")
  end

  step "the clone is reported as failed with {string}", %{args: [message]} = context do
    assert %{"phase" => "failed", "error" => error} = current_clone(context)
    assert error =~ message
    context
  end

  step "the project {string} stays, pointing at its empty folder", %{args: [title]} = context do
    context = listed(context, title)
    assert World.await_row(context.clone.id, & &1)["workspaceRoot"] == context.clone.dest
    assert File.ls!(context.clone.dest) == []
    context
  end

  step "the user retries the clone", context do
    {reply, context} = call(context, "projectClone.retry", %{"projectId" => context.clone.id})
    Map.put(context, :reply, reply)
  end

  step "the host refuses this machine's SSH key but its HTTPS credentials work", context do
    hosting_shop(context)
  end

  step "the user clones {string} from GitLab without choosing SSH",
       %{args: [repository]} = context do
    clone_hosted(context, repository, %{})
  end

  step "the clone succeeds over HTTPS", context do
    context = await_clone(context, &(&1["phase"] in ["done", "failed"]), 15_000)
    https = SshHost.https_url("acme/shop")
    assert %{"phase" => "done", "remoteUrl" => ^https} = context.clone_snapshot
    # SSH was tried first, once.
    assert SshHost.connections(context.ssh_host) == 1
    assert File.read!(Path.join(context.clone.dest, "README.md")) == "shop\n"
    context
  end

  step "the project's remote is the HTTPS address", context do
    https = SshHost.https_url("acme/shop")

    assert {https <> "\n", 0} ==
             System.cmd("git", ~w(config remote.origin.url), cd: context.clone.dest)

    project = {node_name(), context.clone.id}

    context =
      context |> watch_projects() |> await_projects(&(&1[project]["repositoryIdentity"] != nil))

    assert context.watched[project]["repositoryIdentity"]["locator"]["remoteUrl"] == https
    context
  end

  step "the user asked to clone over SSH", context do
    context |> hosting_shop() |> Map.put(:clone_input, %{"protocol" => "ssh"})
  end

  step "the clone failed for a reason other than its SSH key", context do
    said = "ssh: connect to host #{SshHost.host()} port 22: Connection refused"
    context |> hosting_shop(said) |> Map.put(:clone_input, %{})
  end

  step "the pasted SSH address names a custom port", context do
    address = "ssh://git@#{SshHost.host()}:2222/acme/shop.git"
    context |> hosting_shop() |> Map.put(:clone_input, %{"remoteUrl" => address})
  end

  step "the clone fails", context do
    context =
      case context.clone_input do
        %{"remoteUrl" => _} = pasted -> start_clone(context, pasted, "/home/sam/shop")
        input -> clone_hosted(context, "acme/shop", input)
      end

    context = await_clone(context, &(&1["phase"] in ["done", "failed"]), 15_000)
    assert %{"phase" => "failed", "error" => error} = context.clone_snapshot
    assert error =~ context.ssh_said
    assert SshHost.connections(context.ssh_host) == 1
    context
  end

  step "the host refuses this machine's SSH key and its HTTPS credentials", context do
    {:ok, {_ip, port}} =
      ThousandIsland.listener_info(
        start_supervised!({Bandit, plug: __MODULE__.Private, port: 0, ip: :loopback})
      )

    # No credential helper of the machine is asked, or told that these were refused.
    refusing_host(context, "http://sam:wrong@127.0.0.1:#{port}", nil, %{"credential.helper" => ""})
  end

  step "the user clones {string} from GitLab", %{args: [repository]} = context do
    clone_hosted(context, repository, %{})
  end

  step "the failure gives the SSH refusal followed by why HTTPS failed", context do
    context = await_clone(context, &(&1["phase"] in ["done", "failed"]), 15_000)
    assert %{"phase" => "failed", "error" => error} = context.clone_snapshot

    assert [ssh, https] = String.split(error, "Cloning over HTTPS instead also failed: ")
    assert ssh =~ context.ssh_said
    assert https =~ "Authentication failed for"
    refute error =~ "wrong"
    assert SshHost.connections(context.ssh_host) == 1
    context
  end

  step "the user cloned {string} over SSH and the host refused this machine's SSH key",
       %{args: [repository]} = context do
    # Over HTTPS it would succeed.
    hosted = Mc.tmp_dir(context.mc, "hosted")
    File.mkdir_p!(Path.join(hosted, Path.dirname(repository)))
    CloneGate.repo(hosted, %{"README.md" => "shop\n"}, Path.join(hosted, repository <> ".git"))

    context =
      context
      |> refusing_host(hosted)
      |> clone_hosted(repository, %{"protocol" => "ssh"})
      |> await_clone(&(&1["phase"] in ["done", "failed"]), 15_000)

    assert %{"phase" => "failed", "error" => error} = context.clone_snapshot
    assert error =~ "Permission denied (publickey)"
    assert SshHost.connections(context.ssh_host) == 1
    context
  end

  step "it is tried over SSH again", context do
    assert context.reply == {:ok, %{"applied" => true}}
    context = await_clone(context, &(&1["phase"] in ["done", "failed"]), 15_000)
    assert SshHost.connections(context.ssh_host) == 2
    context
  end

  step "it is not tried over HTTPS", context do
    # Over HTTPS it would have succeeded, and its address would now be the HTTPS one.
    ssh =
      HalC2.ProjectClones.redact(
        context[:clone_input]["remoteUrl"] || SshHost.ssh_url("acme/shop")
      )

    assert %{"phase" => "failed", "error" => error, "remoteUrl" => ^ssh} = context.clone_snapshot
    refute error =~ "HTTPS"
    assert File.ls!(context.clone.dest) == []
    context
  end

  step "it clones into the same folder", context do
    assert %{"destinationPath" => dest, "remoteUrl" => url} = context.clone_snapshot
    assert {dest, url} == {context.clone.dest, context.clone.url}
    context
  end

  step "the MC answers that nothing was applied", context do
    assert context.reply == {:ok, %{"applied" => false}}
    assert current_clone(context)["phase"] == "running"
    context
  end

  step "the user cancels the clone", context do
    {reply, context} =
      call(context, "projectClone.cancel", %{"projectId" => context.clone.id})

    assert reply == {:ok, %{"applied" => true}}
    context
  end

  step "the clone is reported as cancelled", context do
    await_clone(context, &(&1["phase"] == "cancelled"))
  end

  step "git stops cloning", context do
    assert_receive {:git_closed, _}, 5_000
    context
  end

  step "a clone of {string} was cancelled", %{args: [repository]} = context do
    context = running_clone(context, repository)

    {{:ok, %{"applied" => true}}, context} =
      call(context, "projectClone.cancel", %{"projectId" => context.clone.id})

    await_clone(context, &(&1["phase"] == "cancelled"))
  end

  step "no clone is reported", context do
    client = Mc.sub(World.client(context), @clones_sub, clones_shape())
    {%{"clones" => clones}, client} = Mc.await(client, &(&1["t"] == "projectClones"))
    assert clones == []
    World.put_client(context, client)
  end

  step "the project {string} is still listed with its folder", %{args: [title]} = context do
    context = listed(context, title)
    assert File.dir?(context.clone.dest)
    context
  end

  # --- clones that must not start, and what happens to their folders -------------------

  step "a clone of {string} is still running", %{args: [repository]} = context do
    running_clone(context, repository)
  end

  step "a clone of {string} is failed or cancelled", %{args: [repository]} = context do
    failed_clone(context, repository, "Repository not found.")
  end

  step "a client starts a thread in the project {string}", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "orchestration.dispatchCommand", %{
        "type" => "thread.create",
        "commandId" => "cmd-thread-#{System.unique_integer([:positive])}",
        "threadId" => "thread-#{System.unique_integer([:positive])}",
        "projectId" => World.project(context, title).id,
        "title" => "Work"
      })

    Map.put(context, :reply, reply)
  end

  # No thread beyond those the scenario had (`:all_threads_before`) when it took note.
  step "no thread is created", context do
    threads = for {{_, id}, {"thread", _}} <- HalC2.Shell.rows(), do: id
    assert Enum.sort(threads) == Enum.sort(Map.get(context, :all_threads_before, []))
    context
  end

  step "the folder {string} already holds files", %{args: [path]} = context do
    real = Host.path(context, path)
    File.mkdir_p!(real)
    File.write!(Path.join(real, "notes.txt"), "mine")
    context
  end

  step "the user has since put files of their own in {string}", %{args: [_path]} = context do
    File.write!(Path.join(context.clone.dest, "mine.txt"), "mine")
    context
  end

  step "the retry fails with {string}", %{args: [message]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ message
    context
  end

  step "the user's files are untouched", context do
    assert File.read!(Path.join(context.clone.dest, "mine.txt")) == "mine"
    context
  end

  step "git is given the address as pasted", context do
    assert :sys.get_state(HalC2.ProjectClones).runs[context.clone.id].url == context.clone.url
    context
  end

  step "the clone reported to every client carries {string}", %{args: [url]} = context do
    assert {:ok, %{"remoteUrl" => ^url}} = context.reply
    assert current_clone(context)["remoteUrl"] == url
    context
  end

  step "once the clone is done, the project's repository is shown as {string}",
       %{args: [url]} = context do
    context = to_checkout(context)
    CloneGate.release(context.gate, "ok")
    context = await_clone(context, &(&1["phase"] == "done"), 15_000)

    project = {node_name(), context.clone.id}

    context =
      context |> watch_projects() |> await_projects(&(&1[project]["repositoryIdentity"] != nil))

    row = context.watched[project]

    assert %{"canonicalKey" => "example.com/acme/shop", "locator" => %{"remoteUrl" => ^url}} =
             row["repositoryIdentity"]

    refute inspect(context.watched) =~ "s3cret"
    context
  end

  step "the checkout's remote keeps the token, so git can fetch", context do
    assert {"#{context.clone.url}\n", 0} ==
             System.cmd("git", ~w(config remote.origin.url), cd: context.clone.dest)

    context
  end

  step "a failure's message has the credentials removed", context do
    # As git words a host refusing it.
    CloneGate.release(
      context.gate,
      "unable to access '#{context.clone.url}/': The requested URL returned error: 403"
    )

    context = await_clone(context, &(&1["phase"] == "failed"), 15_000)
    refute context.clone_snapshot["error"] =~ "s3cret"
    assert context.clone_snapshot["error"] =~ "https://example.com/acme/shop.git"
    context
  end

  step "git fails, repeating the address in its error", context do
    # As git words a host refusing it.
    CloneGate.release(
      context.gate,
      "unable to access '#{context.clone.url}': The requested URL returned error: 403"
    )

    await_clone(context, &(&1["phase"] == "failed"), 15_000)
  end

  step "the failure every client sees names {string} without its query",
       %{args: [url]} = context do
    error = context.clone_snapshot["error"]
    assert error =~ "'#{url}'"
    refute error =~ "s3cret"
    refute error =~ "access_token"
    context
  end

  step "the rest of git's message is kept", context do
    error = context.clone_snapshot["error"]
    assert error =~ "unable to access '"
    assert error =~ "': The requested URL returned error: 403"

    context
  end

  step "a clone of {string} is running for the project {string}",
       %{args: [repository, _title]} = context do
    context =
      context
      |> gated_clone(repository, "/home/sam/#{Path.basename(repository)}")
      |> to_checkout()

    assert File.exists?(Path.join(context.clone.dest, "README.md"))
    context
  end

  step "the clone is stopped and no longer reported", context do
    # The gate ends with git, closing its connection.
    assert :gen_tcp.recv(context.gate, 0, 5_000) == {:error, :closed}
    client = Mc.sub(Mc.connect(context.mc), 1, clones_shape())
    {%{"clones" => clones}, _client} = Mc.await(client, &(&1["t"] == "projectClones"))
    refute Enum.any?(clones, &(&1["projectId"] == context.clone.id))
    context
  end

  step "the partial files are removed", context do
    assert File.ls!(context.clone.dest) == []
    context
  end

  step "a clone that had already finished keeps its files", context do
    origin = World.git_repo(context, "origin")

    done =
      context
      |> start_clone(origin, "/home/sam/finished")
      |> await_clone(&(&1["phase"] == "done"), 15_000)

    {{:ok, _}, done} =
      call(done, "projects.mutate", %{
        "type" => "project.delete",
        "projectId" => done.clone.id
      })

    assert File.exists?(Path.join(done.clone.dest, "README.md"))
    context
  end

  # --- a removal the client does not see through ----------------------------------------

  step "a clone of {string} into {string} failed", %{args: [repository, dest]} = context do
    # `~` is the scenario's home, `/home/sam`.
    Host.home(context)
    dest = String.replace_prefix(dest, "~", "/home/sam")
    failed_clone(context, repository, "Repository not found.", dest)
  end

  # The removal is seen reaching the MC's projects (a trace of the request's own
  # process) before the socket goes, so the MC has it and the client never reads
  # its answer.
  step "the client disconnects while the user removes the project", context do
    id = context.clone.id
    CallTrace.calls({HalC2.Projects, :mutate_for_client, 1}, [[:_]])

    client =
      Mc.rpc(
        World.client(context),
        context.mc.environment,
        System.unique_integer([:positive]),
        "projects.mutate",
        %{"type" => "project.delete", "projectId" => id}
      )

    assert_receive {:trace, _, :call,
                    {HalC2.Projects, :mutate_for_client,
                     [%{"type" => "project.delete", "projectId" => ^id}]}},
                   5_000

    context |> World.put_client(client) |> World.disconnect()
  end

  # Once the MC has removed the project (its row, the receipt), as the reconnected
  # client loads it.
  step "the user reconnects", context do
    World.await_row(context.clone.id, &(&1["deletedAt"] != nil))
    World.put_client(context, Mc.connect(context.mc))
  end

  step "no notice says the clone failed", context do
    client = Mc.sub(World.client(context), @clones_sub, clones_shape())
    {%{"clones" => clones}, client} = Mc.await(client, &(&1["t"] == "projectClones"))
    refute Enum.any?(clones, &(&1["projectId"] == context.clone.id))
    World.put_client(context, client)
  end

  step "{string} can be cloned into {string} again", %{args: [_repository, dest]} = context do
    # A new project, as a client starts one; `~` as typed, for the MC to expand.
    {reply, context} =
      call(context, "projectClone.start", %{
        "projectId" => "#{context.clone.id}-again",
        "title" => Path.basename(dest),
        "createdAt" => World.iso_from_now(0),
        "remoteUrl" => context.clone.url,
        "destinationPath" => dest
      })

    assert {:ok, %{"cwd" => cwd}} = reply
    assert cwd == context.clone.dest
    context
  end

  # --- looking up repositories -------------------------------------------------------

  step ~r/^the user is signed in to (?<host>Forgejo \/ Gitea|Bitbucket|Azure DevOps) on "[^"]+"$/,
       %{args: [host]} = context do
    signed_in(context, host)
  end

  step ~r/^the user looks up the repository "(?<repository>[^"]+)" on (?<host>Forgejo \/ Gitea|Bitbucket|Azure DevOps)$/,
       %{args: [repository, host]} = context do
    lookup(context, provider(host), repository)
  end

  step "the repository's clone address is returned", context do
    assert {:ok, %{"url" => url, "nameWithOwner" => "acme/shop"}} = context.reply
    assert url == context.clone_address
    context
  end

  # On an Enterprise host of the user's own, which gh keeps to for a bare name.
  step "the user is signed in to GitHub as {string}", %{args: [login]} = context do
    Map.put(context, :github, %{
      "args" => ["repo view notes --json"],
      "stdout" =>
        JSON.encode!(%{
          "nameWithOwner" => "#{login}/notes",
          "url" => "https://github.acme.example/#{login}/notes",
          "sshUrl" => "git@github.acme.example:#{login}/notes.git"
        })
    })
  end

  step "the repository {string} is found on the host the user is signed in to",
       %{args: [name]} = context do
    assert {:ok, found} = context.reply

    assert %{
             "nameWithOwner" => ^name,
             "url" => "https://github.acme.example/" <> ^name,
             "sshUrl" => "git@github.acme.example:" <> _
           } = found

    context
  end

  step "the repository {string} exists in the Azure DevOps project {string}",
       %{args: [name, project]} = context do
    checkout = Mc.tmp_dir(context.mc, "checkout")
    url = "https://dev.azure.com/contoso/#{project}/_git/#{name}"

    found = %{
      "name" => name,
      "project" => %{"name" => project},
      "remoteUrl" => url,
      "sshUrl" => "git@ssh.dev.azure.com:v3/contoso/#{project}/#{name}",
      "webUrl" => url
    }

    asked = "repos show --detect true --repository #{name}"

    # As `az` does: without a project it takes the one of the checkout it runs in.
    fake_cli(context, "az", [
      %{"args" => ["#{asked} --project #{project} "], "stdout" => found},
      %{"args" => ["#{asked} --only-show-errors"], "cwd" => checkout, "stdout" => found}
    ])

    Map.merge(context, %{azure: found, azure_checkout: checkout})
  end

  step "the user enters {string} as an Azure DevOps repository",
       %{args: [repository]} = context do
    lookup(context, "azure-devops", repository)
  end

  # What a client asks it with: the repository's name and the addresses to clone.
  step "the user is asked where to clone {string}", %{args: [repository]} = context do
    assert_azure(context, repository)
  end

  step "a bare {string} is looked up in the project of the current checkout",
       %{args: [name]} = context do
    context = lookup(context, "azure-devops", name, %{"cwd" => context.azure_checkout})
    assert_azure(context, context.azure["project"]["name"] <> "/" <> name)
  end

  step "the user looks up the GitHub repository {string}", %{args: [repository]} = context do
    fake_cli(
      context,
      "gh",
      List.wrap(context[:github]) ++
        [
          %{
            "args" => ["repo view #{repository}"],
            "stderr" =>
              "GraphQL: Could not resolve to a Repository with the name '#{repository}'. (repository)\n",
            "exit" => 1
          }
        ]
    )

    lookup(context, "github", repository)
  end

  step "the lookup is refused without asking GitHub", context do
    assert {:error, error, _} = context.reply
    assert inspect(error) =~ "invalid repository name"
    assert cli_calls() == []
    context
  end

  step "the lookup fails with the host's message", context do
    assert {:error, _, _} = context.reply

    assert inspect(context.reply) =~
             "Could not resolve to a Repository with the name 'acme/missing'"

    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp browse(context, partial, cwd) do
    input = %{"partialPath" => partial}
    input = if cwd, do: Map.put(input, "cwd", cwd), else: input
    {reply, context} = World.call(context, "filesystem.browse", input)

    listing =
      case reply do
        {:ok, %{"entries" => entries}} -> Enum.map(entries, & &1["name"])
        _ -> []
      end

    Map.merge(context, %{reply: reply, listing: listing})
  end

  defp create(context, path, fields) do
    # `~` paths go to the MC as typed; it expands them itself.
    root = if String.starts_with?(path, "~"), do: path, else: Host.path(context, path)
    id = World.slug(Path.basename(path))

    {reply, context} =
      World.call(
        context,
        "projects.mutate",
        Map.merge(
          %{"type" => "project.create", "projectId" => id, "workspaceRoot" => root},
          fields
        )
      )

    context = Map.put(context, :reply, reply)

    case reply do
      {:ok, project} ->
        put_in(context, [:projects, project["title"]], %{id: id, root: project["workspaceRoot"]})

      _ ->
        context
    end
  end

  # Every file under `root` with its contents, its repository's own included.
  defp files_in(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  defp projects do
    for {{mc, _}, {"project", row}} <- HalC2.Shell.rows(),
        mc == node(),
        row["deletedAt"] == nil,
        do: row
  end

  defp listed(context, title) do
    %{id: id, root: root} = World.project(context, title)
    row = World.await_row(id, &(&1["deletedAt"] == nil))
    assert row["title"] == title and row["workspaceRoot"] == root
    context
  end

  # A second MC, "server", in the cluster of the scenario's own.
  defp server(context) do
    {mc, peer} = Mc.cluster(context.mc)
    Map.merge(context, %{mc: mc, peer: peer, clients: %{}})
  end

  # Clones onto the second MC, as a client of the first asks it to, and follows the clone
  # there to its end: its last snapshot.
  defp clone_on_peer(context, title, dest, input) do
    File.mkdir_p!(Path.dirname(dest))
    peer = Atom.to_string(context.peer.name)
    followed = Mc.sub(Mc.connect(context.mc), 1, %{"type" => "projectClones", "mc" => peer})
    {_, followed} = Mc.await(followed, &(&1["t"] == "projectClones"))

    {reply, client} =
      Mc.call(
        World.client(context),
        context.peer.environment,
        "projectClone.start",
        Map.merge(input, %{
          "projectId" => title <> "-on-server",
          "title" => title,
          "createdAt" => World.iso_from_now(0),
          "destinationPath" => dest
        })
      )

    assert {:ok, _} = reply

    {%{"clones" => [clone]}, _} =
      Mc.await(followed, fn frame ->
        frame["t"] == "projectClones" and
          match?([%{"phase" => phase}] when phase in ["done", "failed"], frame["clones"])
      end)

    {clone, World.put_client(context, client)}
  end

  defp node_name, do: Atom.to_string(node())

  # A client following the shell: the project rows it has, by MC and id
  # (`context.watched`), and the MCs it was told of (`context.watched_mcs`).
  defp watch_projects(context) do
    client = Mc.connect(context.mc) |> Mc.sub(92, %{"type" => "shell"})
    {snapshot, client} = Mc.await(client, &(&1["t"] == "shell" and &1["id"] == 92))
    rows = for [mc, id, "project", row] <- snapshot["rows"], into: %{}, do: {{mc, id}, row}
    mcs = Map.new(snapshot["mcs"], &{&1["mc"], &1})
    Map.merge(context, %{watcher: client, watched: rows, watched_mcs: mcs})
  end

  # Follows it until its rows satisfy `fun`.
  defp await_projects(context, fun) do
    if fun.(context.watched) do
      context
    else
      {frame, client} = Mc.await(context.watcher, &(&1["t"] == "shell.rows"), 10_000)
      rows = for [id, "project", row] <- frame["rows"], into: %{}, do: {{frame["mc"], id}, row}

      await_projects(
        %{context | watcher: client, watched: Map.merge(context.watched, rows)},
        fun
      )
    end
  end

  # A clone of `repository`, whose favicon is `context.favicon`, held before its files.
  defp clone_with_favicon(context, repository) do
    dest = "/home/sam/" <> World.slug(repository)
    File.mkdir_p!(Host.path(context, dest))
    files = Map.put(@gated_files, "favicon.svg", context.favicon)
    context = gated_clone(context, repository, dest, files)

    # A client that shows the project meanwhile finds no icon in it.
    {{404, _}, context} = icon(context, repository)
    context
  end

  defp finish_clone(context) do
    context = to_checkout(context)
    CloneGate.release(context.gate, "ok")
    await_clone(context, &(&1["phase"] == "done"), 15_000)
  end

  # What the client of a project's icon is served, as `{status, body}`.
  defp icon(context, title) do
    resource = %{"_tag" => "project-favicon", "cwd" => World.project(context, title).root}

    {{:ok, %{"relativeUrl" => url}}, context} =
      call(context, "assets.createUrl", %{"resource" => resource})

    {status, _headers, body} = Mc.request(context.mc, :get, url)
    {{status, body}, context}
  end

  # An RPC whose reply races the `projectClones` frames it causes: those stay
  # queued on the socket for `await_clone/3`.
  defp call(context, method, payload) do
    id = System.unique_integer([:positive])
    client = Mc.rpc(World.client(context), context.mc.environment, id, method, payload)
    {frame, skipped, client} = HalC2.Test.WsClient.recv_until(client, Mc.reply?(id), 5_000)
    context = World.put_client(context, %{client | inbox: skipped ++ client.inbox})

    case frame do
      %{"t" => "rpc.result", "result" => result} -> {{:ok, result}, context}
      %{"t" => "rpc.error", "error" => error} -> {{:error, error, frame["detail"]}, context}
    end
  end

  defp clones_shape, do: %{"type" => "projectClones", "mc" => Atom.to_string(node())}

  # A Windows drive (`D:\shop`) stands in as a folder of the scenario's machine.
  defp host_path(context, <<letter, ":\\", rest::binary>>) when letter in ?A..?Z,
    do:
      Path.join([
        Host.root(context),
        "drive-" <> <<letter>> | String.split(rest, "\\", trim: true)
      ])

  defp host_path(context, path), do: Host.path(context, path)

  # The folder standing in for the drive a Windows path is on, nil for any other path.
  defp drive(context, <<letter, ":\\", _::binary>>), do: host_path(context, <<letter, ":\\">>)
  defp drive(_context, _path), do: nil

  # `url` is an address, or the fields that name a repository to look up.
  defp start_clone(context, url, dest) do
    Mc.ensure(HalC2.ProjectClones)
    # `~` paths go to the MC as typed, to expand; its parents are the MC's to make.
    real =
      if String.starts_with?(dest, "~") do
        Host.home(context)
        dest
      else
        File.mkdir_p!(Path.dirname(host_path(context, dest)))
        host_path(context, dest)
      end

    # Making the drive is traced from here on: only the clone's own folder is missing.
    if drive = drive(context, dest), do: CallTrace.calls({:file, :make_dir, 1}, [[drive]])

    # A second clone in a scenario is its repository's project.
    id =
      if context[:clone],
        do: World.slug(Path.basename(url, ".git")),
        else: World.slug(Path.basename(dest))

    client = Mc.sub(World.client(context), @clones_sub, clones_shape())
    {_, client} = Mc.await(client, &(&1["t"] == "projectClones"))
    context = World.put_client(context, client)

    {reply, context} =
      call(
        context,
        "projectClone.start",
        Map.merge(
          %{
            "projectId" => id,
            "title" => Path.basename(dest),
            "createdAt" => World.iso_from_now(0),
            "destinationPath" => real
          },
          if(is_map(url), do: url, else: %{"remoteUrl" => url})
        )
      )

    context = Map.put(context, :reply, reply)

    if match?({:ok, _}, reply) do
      context
      |> Map.put(:clone, %{id: id, dest: real, url: url})
      |> put_in([:projects, Path.basename(dest)], %{id: id, root: real})
    else
      context
    end
  end

  defp running_clone(context, repository) do
    port = git_server(context, :hang)

    context =
      context
      |> start_clone(
        "git://127.0.0.1:#{port}/#{repository}.git",
        "/home/sam/#{Path.basename(repository)}"
      )
      |> await_clone(&(&1["phase"] == "running"))

    # git is connected and waiting for the server.
    assert_receive {:git_connected, _}, 5_000
    context
  end

  defp failed_clone(context, repository, message, dest \\ nil) do
    port = git_server(context, {:refuse, message})

    context
    |> start_clone(
      "git://127.0.0.1:#{port}/#{repository}.git",
      dest || "/home/sam/#{Path.basename(repository)}"
    )
    |> await_clone(&(&1["phase"] == "failed"), 10_000)
  end

  # A GitLab that fails this machine's SSH with `said`, or else refuses its key, with
  # "acme/shop" there over HTTPS.
  defp hosting_shop(context, said \\ nil) do
    hosted = Mc.tmp_dir(context.mc, "hosted")
    File.mkdir_p!(Path.join(hosted, "acme"))
    CloneGate.repo(hosted, %{"README.md" => "shop\n"}, Path.join(hosted, "acme/shop.git"))
    refusing_host(context, hosted, said)
  end

  # The same, with its repositories over HTTPS in `hosted`, and `config` for git.
  defp refusing_host(context, hosted, said \\ nil, config \\ %{}) do
    said = said || "git@#{SshHost.host()}: Permission denied (publickey)."
    host = SshHost.write(Mc.tmp_dir(context.mc, "ssh-host"), said, hosted <> "/")
    git_env(Map.merge(host.config, config))

    for {key, command} <- [glab_command: host.glab, gh_command: host.gh] do
      previous = Application.fetch_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, command)

      on_exit(fn ->
        with {:ok, command} <- previous,
             do: Application.put_env(:hal_c2, key, command),
             else: (:error -> Application.delete_env(:hal_c2, key))
      end)
    end

    Map.merge(context, %{ssh_host: host, ssh_said: said})
  end

  defp clone_hosted(context, repository, input) do
    start_clone(
      context,
      Map.merge(%{"provider" => "gitlab", "repository" => repository}, input),
      "/home/sam/#{Path.basename(repository)}"
    )
  end

  # Waits for a `projectClones` frame whose snapshot of the scenario's clone
  # satisfies `fun`; keeps it as `context.clone_snapshot`.
  defp await_clone(context, fun, timeout \\ 5_000) do
    id = context.clone.id

    {frame, client} =
      Mc.await(
        World.client(context),
        fn frame ->
          frame["t"] == "projectClones" and
            Enum.any?(frame["clones"], &(&1["projectId"] == id and fun.(&1)))
        end,
        timeout
      )

    snapshot = Enum.find(frame["clones"], &(&1["projectId"] == id))
    context |> World.put_client(client) |> Map.put(:clone_snapshot, snapshot)
  end

  # The clone as a client subscribing now sees it.
  defp current_clone(context) do
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, clones_shape())
    {%{"clones" => clones}, _client} = Mc.await(client, &(&1["t"] == "projectClones"))

    Enum.find(clones, &(&1["projectId"] == context.clone.id)) ||
      flunk("the clone is not reported")
  end

  # A clone of `repository` into `dest` whose git waits at its fetch gate
  # (`context.gate`), having made the folder's `.git`.
  defp gated_clone(context, repository, dest, files \\ @gated_files) do
    context = gates(context)
    id = World.slug(Path.basename(dest))
    bare = CloneGate.repo(Mc.tmp_dir(context.mc, "repos"), files)
    git_env(gate_config(context, %{}))
    url = CloneGate.transport_url(context.gate_port, "fetch-#{id}", bare)
    context = start_clone(context, url, dest)
    assert {:ok, _} = context.reply, "#{repository} did not start: #{inspect(context.reply)}"
    Map.put(context, :gate, CloneGate.await("fetch-#{id}"))
  end

  # Lets a gated clone fetch, up to where it waits to check out its last file.
  defp to_checkout(context) do
    CloneGate.release(context.gate, "ok")
    Map.put(context, :gate, CloneGate.await(Path.basename(context.clone.dest)))
  end

  defp gates(%{gate_port: _} = context), do: context
  defp gates(context), do: Map.put(context, :gate_port, CloneGate.listen())

  # git configuration for gates, with `extra`.
  defp gate_config(context, extra) do
    Map.merge(
      %{
        "protocol.ext.allow" => "always",
        "filter.gate.smudge" => CloneGate.smudge(context.gate_port, "@cwd"),
        "filter.gate.required" => "true"
      },
      extra
    )
  end

  defp gate_script, do: Path.expand("../../support/clone_gate.py", __DIR__)

  # A `git://` server on loopback. `:hang` reads the request and never answers,
  # telling the test when git connects and when it goes away; `{:refuse, message}`
  # answers with a remote error, as a host does for a repository it does not have.
  defp git_server(_context, mode) do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    acceptor = spawn(fn -> accept(listen, mode, test) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)
    on_exit(fn -> Process.exit(acceptor, :kill) end)
    port
  end

  defp accept(listen, mode, test) do
    {:ok, socket} = :gen_tcp.accept(listen)
    handler = spawn(fn -> receive(do: (:go -> serve(socket, mode, test))) end)
    :ok = :gen_tcp.controlling_process(socket, handler)
    send(handler, :go)
    accept(listen, mode, test)
  end

  defp serve(socket, :hang, test) do
    {:ok, _request} = :gen_tcp.recv(socket, 0)
    send(test, {:git_connected, self()})
    drain(socket)
    send(test, {:git_closed, self()})
  end

  defp serve(socket, {:refuse, message}, _test) do
    {:ok, _request} = :gen_tcp.recv(socket, 0)
    payload = "ERR #{message}\n"
    length = (byte_size(payload) + 4) |> Integer.to_string(16) |> String.pad_leading(4, "0")
    :ok = :gen_tcp.send(socket, String.downcase(length) <> payload)
    :gen_tcp.close(socket)
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _} -> drain(socket)
      {:error, _} -> :ok
    end
  end

  # git configuration for every git the MC runs, for this scenario.
  defp git_env(config) do
    vars =
      config
      |> Enum.with_index()
      |> Enum.flat_map(fn {{key, value}, i} ->
        [{"GIT_CONFIG_KEY_#{i}", key}, {"GIT_CONFIG_VALUE_#{i}", value}]
      end)
      |> Kernel.++([{"GIT_CONFIG_COUNT", Integer.to_string(map_size(config))}])

    System.put_env(vars)
    on_exit(fn -> Enum.each(vars, fn {name, _} -> System.delete_env(name) end) end)
  end

  defp provider("Forgejo / Gitea"), do: "forgejo"
  defp provider("Bitbucket"), do: "bitbucket"
  defp provider("Azure DevOps"), do: "azure-devops"

  defp signed_in(context, "Forgejo / Gitea") do
    fake_cli(context, "tea", [
      %{
        "args" => ["login list"],
        "stdout" => [
          %{
            "name" => "codeberg",
            "url" => "https://codeberg.org",
            "user" => "sam",
            "default" => "true"
          }
        ]
      },
      %{
        "args" => ["api", "--login codeberg", "https://codeberg.org/api/v1/repos/acme/shop"],
        "stdout" => %{
          "full_name" => "acme/shop",
          "clone_url" => "https://codeberg.org/acme/shop.git",
          "ssh_url" => "git@codeberg.org:acme/shop.git"
        },
        "stderr" => "HTTP/2.0 200 OK\ncontent-type: application/json\n"
      }
    ])

    Map.put(context, :clone_address, "https://codeberg.org/acme/shop.git")
  end

  defp signed_in(context, "Azure DevOps") do
    fake_cli(context, "az", [
      %{
        "args" => ["repos show --detect true --repository shop --project acme "],
        "stdout" => %{
          "name" => "shop",
          "project" => %{"name" => "acme"},
          "remoteUrl" => "https://dev.azure.com/contoso/acme/_git/shop",
          "sshUrl" => "git@ssh.dev.azure.com:v3/contoso/acme/shop",
          "webUrl" => "https://dev.azure.com/contoso/acme/_git/shop"
        }
      }
    ])

    Map.put(context, :clone_address, "https://dev.azure.com/contoso/acme/_git/shop")
  end

  defp signed_in(context, "Bitbucket") do
    {:ok, {_ip, port}} =
      ThousandIsland.listener_info(
        start_supervised!({Bandit, plug: __MODULE__.Bitbucket, port: 0, ip: :loopback})
      )

    env = [
      {"HAL_C2_BITBUCKET_API_BASE_URL", "http://127.0.0.1:#{port}/2.0"},
      {"HAL_C2_BITBUCKET_ACCESS_TOKEN", "bb-token"}
    ]

    System.put_env(env)
    on_exit(fn -> Enum.each(env, fn {name, _} -> System.delete_env(name) end) end)
    Map.put(context, :clone_address, "https://bitbucket.org/acme/shop.git")
  end

  # Stands a fake CLI in for `exe`, answering from `rules` (see fake_gh.py).
  defp fake_cli(context, exe, rules) do
    dir = Mc.tmp_dir(context.mc, "fake-#{exe}")
    File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))
    key = :"#{exe}_command"
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, @fake_cli)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, key, previous),
        else: Application.delete_env(:hal_c2, key)

      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)
  end

  defp assert_azure(context, repository) do
    %{"remoteUrl" => url, "sshUrl" => ssh} = context.azure

    assert {:ok, %{"nameWithOwner" => ^repository, "url" => ^url, "sshUrl" => ^ssh}} =
             context.reply

    context
  end

  # What the fake CLI was asked, a list of arguments a call.
  defp cli_calls do
    case File.read(System.fetch_env!("FAKE_GH_LOG")) do
      {:ok, log} ->
        for line <- String.split(log, "\n", trim: true), do: JSON.decode!(line)["args"]

      {:error, :enoent} ->
        []
    end
  end

  defp lookup(context, provider, repository, input \\ %{}) do
    {reply, context} =
      World.call(
        context,
        "sourceControl.lookupRepository",
        Map.merge(%{"provider" => provider, "repository" => repository}, input)
      )

    Map.put(context, :reply, reply)
  end

  defmodule Private do
    @moduledoc false
    # A host that wants a password for everything.
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("www-authenticate", ~s(Basic realm="private"))
      |> send_resp(401, "")
    end
  end

  defmodule Bitbucket do
    @moduledoc false
    # Bitbucket Cloud's repository endpoint, for the signed-in token only.
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/2.0/repositories/acme/shop"} = conn, _opts) do
      if get_req_header(conn, "authorization") == ["Bearer bb-token"] do
        body = %{
          "full_name" => "acme/shop",
          "links" => %{
            "clone" => [
              %{"name" => "https", "href" => "https://bitbucket.org/acme/shop.git"},
              %{"name" => "ssh", "href" => "git@bitbucket.org:acme/shop.git"}
            ],
            "html" => %{"href" => "https://bitbucket.org/acme/shop"}
          }
        }

        conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
      else
        send_resp(conn, 401, "")
      end
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")
  end
end

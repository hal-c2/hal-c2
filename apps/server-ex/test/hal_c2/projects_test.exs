defmodule HalC2.ProjectsTest do
  use ExUnit.Case, async: false

  alias HalC2.Projects
  alias HalC2.Test.HeldCommand

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  test "a project is created, renamed, and deleted, and its sidebar row follows", %{tmp_dir: dir} do
    :ok = HalC2.Shell.subscribe(self())
    root = Path.join(dir, "app")

    assert {:error, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root
             })

    assert {:ok, %{"id" => "p1", "title" => "app", "deletedAt" => nil}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root,
               "createWorkspaceRootIfMissing" => true
             })

    assert File.dir?(root)

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"title" => "app"}}}]}},
                   HalC2.Test.Wait.ms()

    # Results are complete `Project`s, null fields included.
    assert {:ok, %{"title" => "Renamed", "deletedAt" => nil, "scripts" => []}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "title" => "Renamed"
             })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"title" => "Renamed"}}}]}},
                   HalC2.Test.Wait.ms()

    assert {:ok, %{"deletedAt" => deleted}} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    assert deleted

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"deletedAt" => ^deleted}}}]}},
                   HalC2.Test.Wait.ms()
  end

  # A delete that tombstones the project and then drops its settings overrides can
  # stop between the two, leaving the entry behind. A repeated delete is refused as
  # unknown, but it must still drop that leftover entry.
  test "a repeated delete of a deleted project drops its leftover settings overrides", %{
    tmp_dir: dir
  } do
    previous_home = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "mc-home"))

    on_exit(fn ->
      case previous_home do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    start_supervised!(HalC2.Settings)
    root = Path.join(dir, "app")
    File.mkdir_p!(root)

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root
             })

    put_override = fn ->
      {:ok, _} =
        HalC2.Settings.update(fn settings ->
          overrides =
            (settings["projectSettingsOverrides"] || %{})
            |> Map.put("p1", %{"defaultAutoPull" => true})
            |> Map.put("p2", %{"defaultAutoPull" => false})

          Map.put(settings, "projectSettingsOverrides", overrides)
        end)
    end

    put_override.()

    assert {:ok, %{"deletedAt" => deleted}} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    assert deleted
    refute Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"] || %{}, "p1")

    # The crash window: tombstoned, with its overrides entry still present.
    put_override.()
    assert Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"], "p1")

    # An update of the deleted project is still refused and drops nothing.
    assert {:error, "unknown project p1"} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "title" => "Renamed"
             })

    assert Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"], "p1")

    # The repeated delete keeps the same refusal, and the leftover entry goes.
    assert {:error, "unknown project p1"} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    overrides = HalC2.Settings.settings()["projectSettingsOverrides"] || %{}
    refute Map.has_key?(overrides, "p1")
    assert overrides["p2"] == %{"defaultAutoPull" => false}
  end

  test "a monogram over two characters and a new script id that cannot be a shortcut are refused",
       %{tmp_dir: dir} do
    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    update = %{"type" => "project.update", "projectId" => "p1"}

    assert {:error, "Project monograms must contain at most two characters."} =
             Projects.mutate(
               Map.put(update, "projectIcon", %{
                 "kind" => "monogram",
                 "text" => "ABC",
                 "color" => "violet"
               })
             )

    # Two graphemes, one of them with a combining mark, are fine.
    assert {:ok, _} =
             Projects.mutate(
               Map.put(update, "projectIcon", %{
                 "kind" => "monogram",
                 "text" => "e\u0301x",
                 "color" => "violet"
               })
             )

    script = %{
      "name" => "Build",
      "command" => "make",
      "icon" => "build",
      "runOnWorktreeCreate" => false
    }

    for id <- [
          "Build",
          "-build",
          "build_all",
          String.duplicate("a", 25),
          "build\n",
          String.duplicate("a", 24) <> "\n"
        ] do
      assert {:error, message} =
               Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", id)]))

      assert message ==
               "Script ID '#{id}' must be 1-24 lowercase letters, digits or hyphens, " <>
                 "starting with a letter or digit."
    end

    assert {:ok, _} =
             Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", "build-2")]))

    # An id that is not a string at all is not one either.
    assert {:error, message} =
             Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", 42)]))

    assert message ==
             "Script ID '42' must be 1-24 lowercase letters, digits or hyphens, " <>
               "starting with a letter or digit."
  end

  test "a client that makes a second action run on settle takes it from the first",
       %{tmp_dir: dir} do
    action =
      &%{"id" => &1, "name" => &1, "command" => "x", "icon" => "play", "runOnSettle" => &2}

    update = %{"type" => "project.update", "projectId" => "p1"}

    {:ok, _} =
      Projects.mutate(%{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir})

    {:ok, _} = Projects.mutate(Map.put(update, "scripts", [action.("a", true)]))

    assert {:ok, %{"scripts" => [%{"runOnSettle" => false}, %{"runOnSettle" => true}]}} =
             Projects.mutate(Map.put(update, "scripts", [action.("a", true), action.("b", true)]))
  end

  # Scripts saved before an update checked their shape are no shape at all;
  # repairing such a project by clearing its scripts must not crash.
  test "a project whose saved scripts are not maps can still be updated", %{tmp_dir: dir} do
    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir,
               "scripts" => ["build"]
             })

    assert {:ok, _} =
             Projects.mutate(%{"type" => "project.update", "projectId" => "p1", "scripts" => []})
  end

  test "new projects are untrusted and trust can be reversed", %{tmp_dir: dir} do
    assert {:ok, %{"trusted" => false}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    assert {:ok, %{"trusted" => true}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "trusted" => true
             })

    assert Projects.trusted?("p1")

    assert {:ok, %{"trusted" => false}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "trusted" => false
             })

    refute Projects.trusted?("p1")
    # Event-log records from before workspace trust have no flag.
    assert Projects.trusted?(%{"id" => "legacy"})
  end

  # Regression (#1922 review): the gate failed open on a lookup it could not make.
  test "trust fails closed when the project cannot be read or found" do
    # An id naming no project is untrusted; no project at all has nothing to defer.
    refute Projects.trusted?("missing")
    assert Projects.trusted?(nil)

    # A store that cannot be read is untrusted for an id and a record alike, even a
    # record that would be trusted by its own flag.
    stop_supervised!(HalC2.Store)
    refute Projects.trusted?("p1")
    refute Projects.trusted?(%{"id" => "p1", "trusted" => true})
  end

  # Regression (#1922 merge queue): a read that raised, rather than exited, crashed the
  # provider runtime asking mid-turn instead of failing closed.
  test "trust fails closed when the store's file cannot be opened", %{tmp_dir: dir} do
    trusted = %{"id" => "p1", "trusted" => true}
    File.rm!(Path.join(dir, "hal-c2.sqlite"))

    refute Projects.trusted?("p1")
    refute Projects.trusted?(trusted)
  end

  # Regression (#1965): a lookup that fails is unknown, which a live session reads as
  # the trust it launched with and anything starting now reads as untrusted.
  test "a trust lookup that fails is unknown, not untrusted", %{tmp_dir: dir} do
    {:ok, _} =
      Projects.mutate(
        %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir},
        trusted: true
      )

    assert Projects.trust("p1") == true
    assert Projects.trust("missing") == false
    assert Projects.trusted?("p1", false)

    stop_supervised!(HalC2.Store)
    assert Projects.trust("p1") == :unknown
    assert Projects.trust(%{"id" => "p1", "trusted" => true}) == :unknown
    refute Projects.trusted?("p1")
    assert Projects.trusted?("p1", true)
    refute Projects.trusted?("p1", false)
    refute Projects.trusted?("p1", nil)
  end

  test "browse lists matching folders, hiding dot-folders unless asked", %{tmp_dir: dir} do
    for name <- ~w(alpha alps beta .hidden), do: File.mkdir_p!(Path.join(dir, name))
    File.write!(Path.join(dir, "alpine.txt"), "")

    assert {:ok, %{"entries" => entries}} =
             Projects.browse(%{"partialPath" => Path.join(dir, "al")})

    assert Enum.map(entries, & &1["name"]) == ~w(alpha alps)

    assert {:ok, %{"entries" => all}} = Projects.browse(%{"partialPath" => dir <> "/"})
    assert ".hidden" in Enum.map(all, & &1["name"])
  end

  test "no folder is refused, not read as the MC's working directory", %{tmp_dir: dir} do
    assert {:error, "a workspace folder is required"} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "e",
               "workspaceRoot" => ""
             })

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    assert {:error, "a workspace folder is required"} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "workspaceRoot" => ""
             })
  end

  test "a folder another project owns is refused with that project's id for a client", %{
    tmp_dir: dir
  } do
    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir}
    assert {:ok, _} = Projects.mutate_for_client(create)

    typed = Path.join([dir, "x", ".."])

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "p1", "message" => message}} =
             Projects.mutate_for_client(%{create | "projectId" => "p2", "workspaceRoot" => typed})

    assert message =~ "already belongs to project p1"

    assert {:error, ^message} =
             Projects.mutate(%{create | "projectId" => "p3", "workspaceRoot" => typed})
  end

  # Upstream #26154.
  test "a project is pinned and archived, and only the updates that say so change it", %{
    tmp_dir: dir
  } do
    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir}
    {:ok, created} = Projects.mutate_for_client(create)
    refute Map.has_key?(created, "pinnedAt") or Map.has_key?(created, "archivedAt")

    update = fn fields ->
      {:ok, project} =
        Projects.mutate(Map.merge(%{"type" => "project.update", "projectId" => "p1"}, fields))

      HalC2.Streams.flush_shell("p1")
      {"project", row} = HalC2.Shell.row(node(), "p1")
      times = ~w(pinnedAt archivedAt)
      assert Map.take(project, times) == Map.take(row, times)
      {project["pinnedAt"], project["archivedAt"], project["updatedAt"]}
    end

    assert {pinned, nil, _} = update.(%{"pinned" => true})
    assert is_binary(pinned)
    assert {^pinned, archived, _} = update.(%{"archived" => true})
    assert is_binary(archived)

    # An older client's update names neither, and a repeat keeps when it was first asked for
    # (times are to the millisecond, so a later one differs).
    Process.sleep(2)
    assert {^pinned, ^archived, at} = update.(%{"title" => "Renamed"})
    assert {^pinned, ^archived, ^at} = update.(%{"pinned" => true, "archived" => true})
    assert {^pinned, ^archived, ^at} = update.(%{"pinned" => nil})

    assert {nil, ^archived, _} = update.(%{"pinned" => false})
    assert {nil, nil, _} = update.(%{"archived" => false})
  end

  test "adding an archived project's folder unarchives it, an import does not", %{tmp_dir: dir} do
    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir}
    {:ok, _} = Projects.mutate(create)

    archive = %{"type" => "project.update", "projectId" => "p1", "archived" => true}
    {:ok, %{"archivedAt" => archived}} = Projects.mutate(Map.put(archive, "pinned", true))

    again = %{create | "projectId" => "p2"}
    assert {:error, _} = Projects.mutate(again, imported: true)
    assert [%{"id" => "p1", "archivedAt" => ^archived}] = Projects.stored()

    # The client is told whose folder it is, and opens that project.
    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "p1"}} =
             Projects.mutate_for_client(again)

    assert [%{"id" => "p1", "pinnedAt" => _} = project] = Projects.stored()
    refute Map.has_key?(project, "archivedAt")
  end

  test "a project folder is expanded and canonical, and a relative one is refused", %{
    tmp_dir: dir
  } do
    home = System.get_env("HOME")
    messy = Path.join([dir, "a", "..", "b", "."])

    assert {:ok, %{"workspaceRoot" => root}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => messy,
               "createWorkspaceRootIfMissing" => true
             })

    assert root == Path.join(dir, "b")

    for relative <- ["shop", "./shop", "../shop", "~sam/shop"] do
      assert {:error, "Workspace " <> _ = error} =
               Projects.mutate(%{
                 "type" => "project.create",
                 "projectId" => "r",
                 "workspaceRoot" => relative,
                 "createWorkspaceRootIfMissing" => true
               })

      assert error =~ "is not an absolute path"

      assert {:error, ^error} =
               Projects.mutate(%{
                 "type" => "project.update",
                 "projectId" => "p1",
                 "workspaceRoot" => relative
               })
    end

    assert {:ok, %{"workspaceRoot" => expanded}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "workspaceRoot" => "~/../" <> Path.basename(home)
             })

    assert expanded == home
  end

  test "browse refuses Windows paths and relative paths without a project, and names unreadable folders",
       %{tmp_dir: dir} do
    assert {:error, "Windows-style workspace path 'C:\\code' is not supported on" <> _} =
             Projects.browse(%{"partialPath" => "C:\\code"})

    assert {:error, "A current project is required to browse relative workspace path './x'."} =
             Projects.browse(%{"partialPath" => "./x"})

    File.mkdir_p!(Path.join(dir, "proj/shop-api"))

    assert {:ok, %{"entries" => [%{"name" => "shop-api"}]}} =
             Projects.browse(%{"partialPath" => "./sh", "cwd" => Path.join(dir, "proj")})

    missing = Path.join(dir, "nowhere")

    assert {:error, "The folder '" <> _ = message} =
             Projects.browse(%{"partialPath" => missing <> "/"})

    assert message =~ missing
  end

  describe "a folder that holds a repository and its worktrees, but no checkout" do
    setup %{tmp_dir: dir} do
      source = Path.join(dir, "source")
      git!(dir, ["init", "-q", "-b", "main", source])

      git!(
        source,
        ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m first)
      )

      root = Path.join(dir, "shop")
      File.mkdir_p!(root)
      git!(dir, ["clone", "-q", "--bare", source, Path.join(root, ".bare")])
      File.write!(Path.join(root, ".git"), "gitdir: ./.bare\n")
      git!(root, ["worktree", "add", "-q", Path.join(root, "main"), "main"])
      %{root: root, source: source}
    end

    test "is refused as a new project, while its worktree is added", %{root: root} do
      error =
        "#{root} holds a repository's worktrees but is not a checkout itself. " <>
          "Add one of its worktrees as the project instead."

      assert {:error, ^error} = create("p1", root)
      # So is one whose repository does not say it is bare.
      git!(root, ~w(--git-dir=.bare config core.bare false))
      assert {:error, ^error} = create("p1", root)

      worktree = Path.join(root, "main")
      assert {:ok, %{"workspaceRoot" => ^worktree}} = create("p1", worktree)
    end

    test "is refused as a project's new folder, and kept by a project already there",
         %{root: root, source: source} do
      assert {:ok, _} = create("p1", source)
      update = &Projects.mutate(Map.merge(%{"type" => "project.update", "projectId" => &1}, &2))
      assert {:error, error} = update.("p1", %{"workspaceRoot" => root})
      assert error =~ "holds a repository's worktrees"

      # An import brings a project the user had there.
      assert {:ok, %{"workspaceRoot" => ^root}} = create("p2", root, imported: true)

      assert {:ok, %{"title" => "Shop", "workspaceRoot" => ^root}} =
               update.("p2", %{"title" => "Shop", "workspaceRoot" => root})
    end

    test "is not mistaken for a bare repository, a checkout with worktrees, or one with no commit",
         %{tmp_dir: dir, source: source} do
      git!(source, ["worktree", "add", "-q", "-b", "side", Path.join(source, "side")])
      assert {:ok, _} = create("checkout", source)

      bare = Path.join(dir, "bare.git")
      git!(dir, ["clone", "-q", "--bare", source, bare])
      assert {:ok, _} = create("bare", bare)

      unborn = Path.join(dir, "unborn")
      git!(dir, ["init", "-q", unborn])
      assert {:ok, _} = create("unborn", unborn)
    end
  end

  test "a checkout that got its first remote is identified, and keeps that when the remote goes",
       %{tmp_dir: dir} do
    root = Path.join(dir, "shop")
    git!(dir, ["init", "-q", root])
    assert {:ok, _} = create("p1", root)
    assert :ok = Projects.identify_repository("p1")
    assert identity("p1") == nil

    git!(root, ~w(remote add origin https://github.com/Acme/Shop.git))
    assert :ok = Projects.identify_repository("p1")
    assert %{"canonicalKey" => "github.com/acme/shop"} = identity("p1")

    # The remote going away keeps what is known.
    git!(root, ~w(remote remove origin))
    assert :ok = Projects.identify_repository("p1")
    assert %{"canonicalKey" => "github.com/acme/shop"} = identity("p1")

    assert {:ok, _} = Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})
    assert :ok = Projects.identify_repository("p1")
    assert :ok = Projects.identify_repository("nobody")
  end

  # What `gh repo set-default` chose (Upstream #35005, #21574).
  test "the remote gh was told to use is the project's repository", %{tmp_dir: dir} do
    root = Path.join(dir, "shop")
    git!(dir, ["init", "-q", root])

    for {name, url} <- [
          {"origin", "git@github.com:me/shop.git"},
          {"upstream", "https://github.com/Acme/Shop.git"},
          {"theirs", "https://github.com/Octocat/Shop.git"},
          {"mirror", "https://git.example.com/octocat/tools.git"},
          {"local", dir}
        ],
        do: git!(root, ["remote", "add", name, url])

    mark = fn marks ->
      for name <- ~w(origin upstream theirs mirror local),
          do: System.cmd("git", ["config", "--unset-all", "remote.#{name}.gh-resolved"], cd: root)

      for {name, value} <- marks, do: git!(root, ["config", "remote.#{name}.gh-resolved", value])
      Projects.repository_identity(root)["locator"]["remoteName"]
    end

    assert mark.([]) == "upstream"
    assert mark.([{"origin", "base"}]) == "origin"
    assert mark.([{"origin", "octocat/shop"}]) == "theirs"
    assert Projects.repository_identity(root)["displayName"] == "Octocat/Shop"

    # One that says nothing: of no remote here, on another host, on a folder, or several.
    assert mark.([{"origin", "octocat/other"}]) == "upstream"
    assert mark.([{"origin", "octocat/tools"}]) == "upstream"
    assert mark.([{"local", "base"}]) == "upstream"
    assert mark.([{"origin", "base"}, {"theirs", "base"}]) == "upstream"
  end

  test "a remote whose address has spaces names its repository", %{tmp_dir: dir} do
    for {url, n} <-
          Enum.with_index([
            "https://dev.azure.com/acme/My Web/_git/My Shop",
            "https://me:token@dev.azure.com/acme/My Web/_git/My Shop",
            "git@ssh.dev.azure.com:v3/acme/My Web/My Shop",
            "https://dev.azure.com/acme/My%20Web/_git/My%20Shop"
          ]) do
      root = Path.join(dir, "shop-#{n}")
      git!(dir, ["init", "-q", root])
      git!(root, ["remote", "add", "origin", url])
      identity = Projects.repository_identity(root)
      assert identity["canonicalKey"] == "dev.azure.com/acme/my%20web/_git/my%20shop"
      refute identity["locator"]["remoteUrl"] =~ "token"
    end
  end

  test "adding or moving a project does not wait for a checkout that is slow to read", %{
    tmp_dir: dir
  } do
    [shop, tools] =
      for name <- ~w(shop tools) do
        root = Path.join(dir, name)
        git!(dir, ["init", "-q", root])
        git!(root, ["remote", "add", "origin", "https://github.com/acme/#{name}.git"])
        root
      end

    HalC2.Test.Mc.World.put_app_env(:repository_lookup_ms, 100)
    gate = HeldCommand.hold(dir, :git_command, "git", "--get-regexp")
    assert {:ok, project} = create("p1", shop)
    refute Map.has_key?(project, "repositoryIdentity")
    open(gate)
    assert identity("p1")["canonicalKey"] == "github.com/acme/shop"

    # Named its own folder again it keeps what it had; in another, that is not its own.
    gate = HeldCommand.hold(dir, :git_command, "git", "--get-regexp")
    update = %{"type" => "project.update", "projectId" => "p1"}
    assert {:ok, project} = Projects.mutate(Map.put(update, "workspaceRoot", shop))
    assert project["repositoryIdentity"]["canonicalKey"] == "github.com/acme/shop"
    assert {:ok, project} = Projects.mutate(Map.put(update, "workspaceRoot", tools))
    refute Map.has_key?(project, "repositoryIdentity")
    open(gate)
    assert identity("p1")["canonicalKey"] == "github.com/acme/tools"
  end

  # Lets the held gits go on and waits for the lookups they are of.
  defp open(gate) do
    lookups = for pid <- Task.Supervisor.children(HalC2.Streams.Tasks), do: Process.monitor(pid)
    HeldCommand.release(gate)
    for ref <- lookups, do: assert_receive({:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms())
  end

  test "publishing a project gives it the identity of the remote it added", %{tmp_dir: dir} do
    az = Path.join(dir, "az")

    File.write!(az, """
    #!/bin/sh
    echo '{"name":"shop","remoteUrl":"https://dev.azure.com/acme/web/_git/shop","sshUrl":"git@ssh.dev.azure.com:v3/acme/web/shop"}'
    """)

    File.chmod!(az, 0o755)
    Application.put_env(:hal_c2, :az_command, az)
    on_exit(fn -> Application.delete_env(:hal_c2, :az_command) end)

    # On no branch, so there is nothing to push to the host.
    root = Path.join(dir, "shop")
    git!(dir, ["init", "-q", root])
    git!(root, ~w(-c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one))
    git!(root, ~w(checkout -q --detach))
    :ok = HalC2.Shell.subscribe(self())
    assert {:ok, _} = create("p1", root)
    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", _}}]}}, HalC2.Test.Wait.ms()

    assert {:ok, %{"status" => "remote_added"}} =
             HalC2.SourceControl.publish(%{
               "cwd" => root,
               "provider" => "azure-devops",
               "repository" => "web/shop"
             })

    assert %{"canonicalKey" => "dev.azure.com/" <> _} = identity("p1")
  end

  defp create(id, root, opts \\ []) do
    Projects.mutate(
      %{"type" => "project.create", "projectId" => id, "workspaceRoot" => root},
      opts
    )
  end

  defp identity(id) do
    HalC2.Streams.ensure(id)
    |> HalC2.Streams.Server.state()
    |> HalC2.StreamState.get("project")
    |> get_in([id, "repositoryIdentity"])
  end

  defp git!(cwd, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {_, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
  end

  describe "at/1 in a worktree no thread is recorded in" do
    setup %{tmp_dir: dir} do
      :ok = HalC2.Shell.subscribe(self())
      main = Path.join(dir, "shop")
      File.mkdir_p!(Path.join(main, "apps/web/src"))
      File.write!(Path.join(main, "apps/web/src/a.txt"), "a")
      git!(main, ~w(init -q -b main))
      git!(main, ~w(add .))
      git!(main, ~w(-c user.email=a@example.com -c user.name=A commit -q -m first))
      %{main: main, worktree: Path.join(dir, "elsewhere/feature")}
    end

    test "it is the project's of the repository's main checkout", ctx do
      %{main: main, worktree: worktree} = ctx
      git!(main, ["worktree", "add", "-q", worktree])
      assert Projects.at(worktree) == nil
      project("shop", main)

      assert Projects.at(worktree) == "shop"
      assert Projects.at(Path.join(worktree, "apps/web/src")) == "shop"
      # Neither is in that worktree.
      assert Projects.at(Path.dirname(worktree)) == nil
      assert Projects.at(ctx.tmp_dir) == nil
    end

    test "a project in a folder of the checkout has the same folder of the worktree", ctx do
      %{main: main, worktree: worktree} = ctx
      git!(main, ["worktree", "add", "-q", worktree])
      project("web", Path.join(main, "apps/web"))
      assert Projects.at(worktree) == "web"

      project("shop", main)
      assert Projects.at(worktree) == "shop"
      assert Projects.at(Path.join(worktree, "apps")) == "shop"
      assert Projects.at(Path.join(worktree, "apps/web/src")) == "web"
    end

    test "worktrees of a bare repository are each other's", ctx do
      bare = Path.join(ctx.tmp_dir, "shop.git")
      git!(ctx.tmp_dir, ["clone", "-q", "--bare", ctx.main, bare])
      project_worktree = Path.join(ctx.tmp_dir, "main")
      git!(bare, ["worktree", "add", "-q", project_worktree, "main"])
      git!(bare, ["worktree", "add", "-q", "-b", "feature", ctx.worktree])
      project("shop", project_worktree)

      assert Projects.at(ctx.worktree) == "shop"
    end

    # Git names a worktree by its real path, and a project's folder may be a link.
    test "a folder is the project's by any path to it", ctx do
      %{main: main, worktree: worktree} = ctx
      git!(main, ["worktree", "add", "-q", worktree])
      [web, linked, above] = for name <- ~w(web linked above), do: Path.join(ctx.tmp_dir, name)
      File.ln_s!(Path.join(main, "apps/web"), web)
      File.ln_s!(worktree, linked)
      File.ln_s!(ctx.tmp_dir, above)
      project("web", web)

      for folder <- [
            web,
            Path.join(main, "apps/web"),
            Path.join(above, "web"),
            Path.join(above, "shop/apps/web"),
            worktree,
            linked
          ],
          do: assert({folder, Projects.at(Path.join(folder, "src"))} == {folder, "web"})

      assert Projects.at(main) == nil
    end

    test "another repository, and a deleted project, have no say", ctx do
      %{main: main, worktree: worktree} = ctx
      clone = Path.join(ctx.tmp_dir, "clone")
      git!(ctx.tmp_dir, ["clone", "-q", main, clone])
      git!(clone, ["worktree", "add", "-q", "-b", "feature", worktree])
      project("shop", main)
      assert Projects.at(clone) == nil
      assert Projects.at(worktree) == nil

      project("clone", clone)
      assert Projects.at(worktree) == "clone"
      {:ok, _} = Projects.mutate(%{"type" => "project.delete", "projectId" => "clone"})
      row("clone")
      assert Projects.at(worktree) == nil
    end
  end

  defp project(id, root) do
    {:ok, _} =
      Projects.mutate(%{"type" => "project.create", "projectId" => id, "workspaceRoot" => root})

    row(id)
  end

  defp row(id), do: assert_receive({:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms())
end

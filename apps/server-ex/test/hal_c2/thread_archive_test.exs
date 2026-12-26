defmodule HalC2.ThreadArchiveTest do
  # An import that fails takes back what it placed, and only that.
  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 2]

  alias HalC2.{Attachments, Orchestration, ThreadArchive}
  alias HalC2.Checkpoint.OldSecrets
  alias HalC2.Test.{Env, FakeBwrap, Machines, Mc, OpenCodeArchive}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @checkpoints "refs/hal-c2/orchestration-v2/checkpoints/th-cart"

  setup %{tmp_dir: dir} do
    previous = System.get_env("CODEX_HOME")
    codex = Path.join(dir, "codex")
    System.put_env("CODEX_HOME", codex)
    context = %{mc: Mc.start(Path.join(dir, "mc")), clients: %{}, projects: %{}, threads: %{}}
    context = World.create_project(context, "shop")
    root = World.project(context, "shop").root
    World.git!(root, ~w(remote add origin git@github.com:acme/shop.git))

    on_exit(fn ->
      Application.delete_env(:hal_c2, :store_hook)

      if previous,
        do: System.put_env("CODEX_HOME", previous),
        else: System.delete_env("CODEX_HOME")
    end)

    %{context: context, root: root, codex: codex}
  end

  test "a failed import takes back the checkpoints and the session it placed and keeps what was there",
       %{context: context, root: root, codex: codex} do
    # The thread's checkpoints: one new here, one this checkout points elsewhere, and
    # one of another thread the import never names.
    source = World.git_repo(context, "laptop-shop")
    World.git!(source, ~w(commit -q --allow-empty -m run-1))
    run1 = World.git!(source, ~w(rev-parse HEAD))
    World.git!(source, ~w(commit -q --allow-empty -m run-2))
    run2 = World.git!(source, ~w(rev-parse HEAD))
    World.git!(source, ["update-ref", "#{@checkpoints}/1", run1])
    World.git!(source, ["update-ref", "#{@checkpoints}/2", run2])
    bundle = Path.join(context.mc.home, "checkpoints.bundle")

    World.git!(source, [
      "bundle",
      "create",
      "-q",
      bundle,
      "#{@checkpoints}/1",
      "#{@checkpoints}/2"
    ])

    head = World.git!(root, ~w(rev-parse HEAD))
    World.git!(root, ["update-ref", "#{@checkpoints}/2", head])
    World.git!(root, ["update-ref", "refs/hal-c2/orchestration-v2/checkpoints/th-other/1", head])
    refs_before = World.git!(root, ~w(for-each-ref refs/hal-c2))

    # The session: its rollout is new here, the index Codex keeps already is.
    rollout = "sessions/2026/09/26/rollout-2026-09-26T10-00-00-abc.jsonl"
    File.mkdir_p!(codex)
    File.write!(Path.join(codex, "session_index.jsonl"), "mine\n")

    archive =
      archive(root, %{
        "checkpoints" => %{
          "refs" => ["#{@checkpoints}/1", "#{@checkpoints}/2"],
          "bundle" => file("checkpoints.bundle", File.read!(bundle))
        },
        "session" => %{
          "driver" => "codex",
          "instanceId" => "codex",
          "providerThreadId" => "pt-cart",
          "nativeId" => "abc",
          "cwd" => "/home/a/code/shop",
          "files" => [
            file(rollout, ~s({"type":"session_meta","payload":{"id":"abc"}}\n)),
            file("session_index.jsonl", "theirs\n")
          ]
        }
      })

    Application.put_env(:hal_c2, :store_hook, {Machines, :refuse_change, ["th-cart"]})

    assert ThreadArchive.import_archive(archive, project: "shop") ==
             {:error, "The import of Cart failed: the disk is full. Nothing was imported."}

    assert World.git!(root, ~w(for-each-ref refs/hal-c2)) == refs_before
    refute File.exists?(Path.join(codex, "sessions"))
    assert File.read!(Path.join(codex, "session_index.jsonl")) == "mine\n"
    assert ThreadArchive.local_thread("th-cart") == nil
  end

  # The checkpoints of an older version hold the MC's own files (hal-c2#3833).
  test "the next start looks at the checkpoints an import brought", %{
    context: context,
    root: root
  } do
    home = Path.join(root, "mc-home")
    previous = Application.get_env(:hal_c2, :home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)
    Application.put_env(:hal_c2, :home, home)
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "secret\n")
    :ok = OldSecrets.run()

    source = World.git_repo(context, "laptop-shop")
    File.mkdir_p!(Path.join(source, "mc-home"))
    File.write!(Path.join(source, "mc-home/access-token"), "secret\n")
    World.git!(source, ~w(add -A))
    tree = World.git!(source, ~w(write-tree))
    commit = World.git!(source, ["commit-tree", tree, "-m", "hal-c2 checkpoint"])
    World.git!(source, ["update-ref", "#{@checkpoints}/1", commit])
    bundle = Path.join(context.mc.home, "checkpoints.bundle")
    World.git!(source, ["bundle", "create", "-q", bundle, "#{@checkpoints}/1"])

    archive =
      archive(root, %{
        "checkpoints" => %{
          "refs" => ["#{@checkpoints}/1"],
          "bundle" => file("checkpoints.bundle", File.read!(bundle))
        }
      })

    assert {:ok, _} = ThreadArchive.import_archive(archive, project: "shop")
    assert World.git!(root, ["rev-parse", "#{@checkpoints}/1"]) == commit

    ExUnit.CaptureLog.capture_log(fn -> :ok = OldSecrets.run() end)

    files = World.git!(root, ["ls-tree", "-r", "--name-only", "#{@checkpoints}/1"])
    assert files == "README.md"
  end

  # A review thread from before code-review's manifest said its threads stay carries a
  # plugin mark without "stays" (as does its fork, which copies the mark: see the scenario
  # in threads/moving-between-machines.feature). The installed manifest keeps it anyway,
  # with the plugin off, and an export refuses it like a move does.
  test "a thread from before its plugin declared its threads stay is kept by the plugin's manifest",
       %{context: context, tmp_dir: dir} do
    context = World.create_thread(context, "Review")
    mark = %{"id" => "code-review", "kind" => "review", "listed" => false}
    context = World.patch_thread(context, "Review", %{"plugin" => mark})
    review = World.thread(context, "Review")

    # Not installed: ordinary threads.
    assert ThreadArchive.stays(review) == :ok

    manifest = fn extra ->
      package = Path.join(HalC2.Paths.data_dir(), "plugins/code-review")
      File.mkdir_p!(package)

      File.write!(
        Path.join(package, "plugin.json"),
        JSON.encode!(Map.merge(%{"id" => "code-review"}, extra))
      )
    end

    manifest.(%{})
    assert ThreadArchive.stays(review) == :ok

    manifest.(%{"threadsStay" => true})
    refute HalC2.Plugins.running?("code-review")
    kept = {:error, "Review was started by code-review, which keeps it on this machine."}
    assert ThreadArchive.stays(review) == kept

    assert ThreadArchive.export_file("Review", Path.join(dir, "review.hal-c2-thread")) ==
             {:error, "Review was started by code-review, which keeps it on this machine."}

    refute File.exists?(Path.join(dir, "review.hal-c2-thread"))

    # A thread that names a path rather than a plugin reads nothing outside the plugins.
    escape = %{"id" => "../code-review", "kind" => "review"}
    assert ThreadArchive.stays(%{"title" => "X", "plugin" => escape}) == :ok
  end

  # A thread run in a review sandbox (#1412) stays with the sandbox, whatever its
  # plugin's manifest says: no move, export or import takes it off this machine.
  test "a sandboxed thread is kept on its machine", %{context: context, root: root, tmp_dir: dir} do
    context = World.create_thread(context, "Sandboxed")
    mark = %{"id" => "notes", "kind" => "review", "sandboxed" => true}
    context = World.patch_thread(context, "Sandboxed", %{"plugin" => mark})
    kept = {:error, "Sandboxed was started by notes, which keeps it on this machine."}
    assert ThreadArchive.stays(World.thread(context, "Sandboxed")) == kept

    assert ThreadArchive.export_file("Sandboxed", Path.join(dir, "s.hal-c2-thread")) == kept
    refute File.exists?(Path.join(dir, "s.hal-c2-thread"))

    cart = %{"id" => "th-cart", "title" => "Cart", "plugin" => mark}
    file = archive(root, %{"entities" => [["thread", "th-cart", cart]]})

    assert ThreadArchive.import_archive(file, project: "shop") ==
             {:error,
              "Cart was started by notes, which keeps it on the machine it started on. Cart was not imported."}

    assert ThreadArchive.local_thread("th-cart") == nil
  end

  # An MC from before plugins kept their threads sends such a thread on, by a move or a
  # file, so the MC it reaches refuses it: by its mark, or by the plugin's manifest here.
  test "a thread its plugin keeps on its machine is not imported", %{root: root} do
    with_mark = fn mark ->
      archive(root, %{
        "entities" => [
          [
            "thread",
            "th-cart",
            %{
              "id" => "th-cart",
              "title" => "Cart",
              "projectId" => "shop-laptop",
              "plugin" => mark
            }
          ]
        ]
      })
    end

    refused =
      {:error,
       "Cart was started by code-review, which keeps it on the machine it started on. Cart was not imported."}

    stays = %{"id" => "code-review", "kind" => "review", "stays" => true}
    assert ThreadArchive.import_archive(with_mark.(stays), project: "shop") == refused
    assert ThreadArchive.local_thread("th-cart") == nil

    package = Path.join(HalC2.Paths.data_dir(), "plugins/code-review")
    File.mkdir_p!(package)

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{"id" => "code-review", "threadsStay" => true})
    )

    old_mark = %{"id" => "code-review", "kind" => "review"}
    assert ThreadArchive.import_archive(with_mark.(old_mark), project: "shop") == refused
    assert ThreadArchive.local_thread("th-cart") == nil

    other = %{"id" => "notes", "kind" => "note"}

    assert {:ok, %{thread: "th-cart"}} =
             ThreadArchive.import_archive(with_mark.(other), project: "shop")

    assert ThreadArchive.local_thread("th-cart")["plugin"] == nil
  end

  # A version 1 archive carries the thread as events, not entities, and an event's
  # payload can name the plugin: what they fold into is read, so the format's version
  # gets no kept thread past, and a mark no MC writes is taken as damage.
  test "a version 1 archive of a thread its plugin keeps is not imported either",
       %{root: root} do
    with_mark = fn mark -> legacy(root, %{"plugin" => mark}) end

    refused =
      {:error,
       "Legacy was started by code-review, which keeps it on the machine it started on. Legacy was not imported."}

    stays = %{"id" => "code-review", "kind" => "review", "stays" => true}
    assert ThreadArchive.import_archive(with_mark.(stays), project: "shop") == refused
    assert ThreadArchive.local_thread("th-legacy") == nil

    package = Path.join(HalC2.Paths.data_dir(), "plugins/code-review")
    File.mkdir_p!(package)

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{"id" => "code-review", "threadsStay" => true})
    )

    old_mark = %{"id" => "code-review", "kind" => "review"}
    assert ThreadArchive.import_archive(with_mark.(old_mark), project: "shop") == refused
    assert ThreadArchive.local_thread("th-legacy") == nil

    damaged =
      {:error,
       "The file is damaged: Legacy names the plugin that started it in a form HAL-C2 does not write. Nothing was imported."}

    assert ThreadArchive.import_archive(with_mark.("code-review"), project: "shop") == damaged
    assert ThreadArchive.local_thread("th-legacy") == nil

    # The same for a version 2 archive's entities.
    cart = %{"id" => "th-cart", "title" => "Cart", "plugin" => "code-review"}
    cart_archive = archive(root, %{"entities" => [["thread", "th-cart", cart]]})

    assert ThreadArchive.import_archive(cart_archive, project: "shop") ==
             {:error,
              "The file is damaged: Cart names the plugin that started it in a form HAL-C2 does not write. Nothing was imported."}

    # A version 2 archive without its entities has no thread to read: it is not one.
    assert ThreadArchive.import_archive(archive(root, %{"entities" => nil}), project: "shop") ==
             {:error,
              "The file is damaged: it is not a HAL-C2 thread file. Nothing was imported."}

    # Another plugin's thread arrives as an ordinary one, as a version 2 archive's does.
    other = %{"id" => "notes", "kind" => "note"}

    assert {:ok, %{thread: "th-legacy"}} =
             ThreadArchive.import_archive(with_mark.(other), project: "shop")

    assert ThreadArchive.local_thread("th-legacy")["plugin"] == nil
  end

  # The plugin host never loaded a version of this package (it started, or the package
  # was dropped in, with the manifest broken), so only the disk can speak for it: a
  # package that is there with a manifest that says nothing keeps its threads (#1432).
  test "a thread from before its plugin's mark is kept while the plugin's manifest cannot be read",
       %{context: context, tmp_dir: dir} do
    context = World.create_thread(context, "Review")
    mark = %{"id" => "broken-keeper", "kind" => "review", "listed" => false}
    context = World.patch_thread(context, "Review", %{"plugin" => mark})
    review = World.thread(context, "Review")
    kept = {:error, "Review was started by broken-keeper, which keeps it on this machine."}

    # Not installed: an ordinary thread.
    assert ThreadArchive.stays(review) == :ok

    package = Path.join(HalC2.Paths.data_dir(), "plugins/broken-keeper")
    File.mkdir_p!(package)

    # The manifest is missing, not valid JSON, not an object, unreadable (a directory), or
    # fails validation with a `threadsStay` that is no boolean.
    invalid = JSON.encode!(%{"id" => "broken-keeper", "threadsStay" => "yes"})

    for manifest <- [:missing, "{ \"id\": ", "[]", "\"threadsStay\"", :directory, invalid] do
      File.rm_rf!(Path.join(package, "plugin.json"))

      case manifest do
        :missing -> :ok
        :directory -> File.mkdir_p!(Path.join(package, "plugin.json"))
        text -> File.write!(Path.join(package, "plugin.json"), text)
      end

      refute HalC2.Plugins.running?("broken-keeper")
      assert ThreadArchive.stays(review) == kept, "manifest #{inspect(manifest)}"

      assert ThreadArchive.export_file("Review", Path.join(dir, "review.hal-c2-thread")) == kept
      refute File.exists?(Path.join(dir, "review.hal-c2-thread"))
    end

    # The copy `mix hal_c2.plugins.install` set aside speaks the same way.
    plugins = Path.dirname(package)
    aside = HalC2.Plugins.Package.aside_dir(plugins, "broken-keeper")
    File.rename!(package, aside)
    assert ThreadArchive.stays(review) == kept

    # A readable manifest says what it says again, and removing the package frees the thread.
    File.rm_rf!(Path.join(aside, "plugin.json"))
    File.write!(Path.join(aside, "plugin.json"), JSON.encode!(%{"id" => "broken-keeper"}))
    assert ThreadArchive.stays(review) == :ok
    File.write!(Path.join(aside, "plugin.json"), "{ \"id\": ")
    File.rm_rf!(aside)
    assert ThreadArchive.stays(review) == :ok

    # A plugins directory the MC cannot look into cannot say the package is gone.
    File.mkdir_p!(package)
    File.chmod!(plugins, 0o000)

    try do
      assert ThreadArchive.stays(review) == kept
    after
      File.chmod!(plugins, 0o700)
    end

    File.rm_rf!(package)
    assert ThreadArchive.stays(review) == :ok

    # A name that is no package id reads nothing, however it is spelled.
    for id <- ["", ".", "..", "a/b"] do
      assert HalC2.Plugins.Package.threads_stay?(id) == false
    end
  end

  # An install cut off between its two renames leaves the package aside with nothing in
  # its place. The next install, cut off in turn while it copies (a crash, a full disk:
  # here a file it cannot read), must not leave the package missing, which would read as
  # uninstalled and let a thread from before the mark be exported with no MC running.
  test "a thread its plugin keeps is kept through installs that are cut off",
       %{context: context, tmp_dir: dir} do
    context = World.create_thread(context, "Review")
    mark = %{"id" => "keeper", "kind" => "review", "listed" => false}
    context = World.patch_thread(context, "Review", %{"plugin" => mark})
    review = World.thread(context, "Review")
    kept = {:error, "Review was started by keeper, which keeps it on this machine."}
    manifest = JSON.encode!(%{"id" => "keeper", "threadsStay" => true})

    plugins = Path.join(HalC2.Paths.data_dir(), "plugins")
    installed = Path.join(plugins, "keeper")
    File.mkdir_p!(installed)
    File.write!(Path.join(installed, "plugin.json"), manifest)

    checkout = Path.join(dir, "checkout")
    package = Path.join(checkout, "plugins/keeper")
    File.mkdir_p!(Path.join(package, "mc"))
    File.write!(Path.join(package, "plugin.json"), manifest)
    locked = Path.join(package, "mc/keeper.ex")
    File.write!(locked, "defmodule Keeper do\nend\n")
    World.git!(checkout, ~w(init -q))
    Application.put_env(:hal_c2, :plugins_install_checkout, checkout)
    on_exit(fn -> Application.delete_env(:hal_c2, :plugins_install_checkout) end)

    File.rename!(installed, HalC2.Plugins.Package.aside_dir(plugins, "keeper"))
    assert ThreadArchive.stays(review) == kept

    File.chmod!(locked, 0o000)

    try do
      assert_raise File.CopyError, fn ->
        Mc.run_task(Mix.Tasks.HalC2.Plugins.Install, ["keeper"])
      end
    after
      File.chmod!(locked, 0o644)
    end

    assert ThreadArchive.stays(review) == kept
    file = Path.join(dir, "review.hal-c2-thread")
    assert ThreadArchive.export_file("Review", file) == kept
    refute File.exists?(file)
    # The version before is back in its place.
    assert File.read!(Path.join(installed, "plugin.json")) == manifest

    Mc.run_task(Mix.Tasks.HalC2.Plugins.Install, ["keeper"])
    assert File.exists?(Path.join(installed, "mc/keeper.ex"))
    refute File.exists?(HalC2.Plugins.Package.aside_dir(plugins, "keeper"))
    refute File.exists?(HalC2.Plugins.Package.staged_dir(plugins, "keeper"))
    assert ThreadArchive.stays(review) == kept
  end

  test "a failed import takes back the worktree branch it made", %{context: context, root: root} do
    {bundle, carried} = feature_bundle(context, root)
    branches = World.git!(root, ~w(for-each-ref refs/heads))
    placed = refuse_worktree(root, bundle)

    assert placed =~ "#{carried} commit\trefs/heads/feature"
    assert World.git!(root, ~w(for-each-ref refs/heads)) == branches

    assert World.git!(root, ~w(worktree list --porcelain)) =~
             ~r/\Aworktree [^\n]+\n(?!.*worktree )/s
  end

  test "a thread's new worktree says what its checkpoint left out (#623)",
       %{context: context, root: root} do
    {bundle, _carried} = feature_bundle(context, root)
    source = Path.join(context.mc.home, "laptop-shop")
    File.write!(Path.join(source, "notes.txt"), "untracked\n")
    File.mkdir_p!(Path.join(source, "target"))

    File.write!(
      Path.join(source, "target/CACHEDIR.TAG"),
      "Signature: 8a477f597d28d172789f06886806bc55"
    )

    {path, _ref, notes} = import_at_checkpoint(context, root, bundle)
    assert File.read!(Path.join(path, "notes.txt")) == "untracked\n"
    refute File.exists?(Path.join(path, "target"))
    assert [note] = Enum.filter(notes, &(&1 =~ "left out" or &1 =~ "leave out"))
    assert note =~ "Not everything in the worktree of Cart came along to #{path} on "
    assert note =~ "large untracked files: target/ (build cache)."
  end

  # The branch's own submodule was filled first, a repository in the way of the thread's file:
  # nothing of the checkpoint was put back, and nothing said so.
  test "a thread's new worktree has the file its checkpoint has in a submodule's place",
       %{context: context, root: root} do
    {bundle, source, _lib} = with_submodules(context, root)
    File.rm_rf!(Path.join(source, "lib"))
    File.write!(Path.join(source, "lib"), "the thread's\n")
    {path, _ref, notes} = import_at_checkpoint(context, root, bundle)

    assert notes == []
    assert File.read!(Path.join(path, "lib")) == "the thread's\n"
    assert File.read!(Path.join(path, "other/lib.txt")) == "lib\n"
  end

  # Which are filled is the branch's to say, as in any new worktree of it: a file the thread
  # changed left it without its submodules, and nothing said so.
  for {title, branch, thread, filled} <- [
        {"the thread turned them off", nil, "none", true},
        {"the branch has them turned off", "none", "recursive", false}
      ] do
    @branch branch
    @thread thread
    @filled filled
    test "a thread's new worktree has its submodules filled as its branch says: #{title}",
         %{context: context, root: root} do
      {bundle, source, _lib} = with_submodules(context, root, @branch)
      File.write!(Path.join(source, "hal-c2.json"), submodules_file(@thread))
      {path, _ref, notes} = import_at_checkpoint(context, root, bundle)

      assert notes == []
      assert File.read!(Path.join(path, "hal-c2.json")) == submodules_file(@thread)
      assert File.exists?(Path.join(path, "other/lib.txt")) == @filled
    end
  end

  # The archive has the checkpoints of the repository around a submodule, and none of its own.
  for how <- [:uncommitted, :committed] do
    @how how
    test "a thread's new worktree says which submodule's changes stayed behind: #{how}",
         %{context: context, root: root} do
      {bundle, source, _lib} = with_submodules(context, root)
      File.write!(Path.join(source, "other/lib.txt"), "the thread's\n")

      if @how == :committed do
        identity = ~w(-c user.email=a@example.com -c user.name=A)
        World.git!(Path.join(source, "other"), identity ++ ~w(commit -q -a -m own))
      end

      {path, _ref, notes} = import_at_checkpoint(context, root, bundle)
      assert File.read!(Path.join(path, "lib/lib.txt")) == "lib\n"
      assert File.read!(Path.join(path, "other/lib.txt")) == "lib\n"

      assert [note] = notes
      assert note =~ "What Cart had changed in git submodules at its last checkpoint did not "
      assert note =~ "come along to #{path} on "
      assert note =~ "their branch's commit of them: other."
    end
  end

  test "a thread's new worktree says that its submodules could not be filled",
       %{context: context, root: root} do
    {bundle, _source, lib} = with_submodules(context, root)
    File.rename!(lib, lib <> "-gone")
    {path, _ref, notes} = import_at_checkpoint(context, root, bundle)

    assert File.exists?(Path.join(path, ".gitmodules"))
    assert File.ls!(Path.join(path, "other")) == []
    assert [note] = notes
    assert note =~ "The git submodules in the worktree of Cart at #{path} on "
    assert note =~ "could not all be filled, so files may be missing there: "
    assert note =~ "repository '#{lib}' does not exist"
  end

  # Its branch still has the submodule, and one git has no address of ends its whole run.
  test "a thread's new worktree without a submodule the thread removed has the others",
       %{context: context, root: root} do
    {bundle, source, _lib} = with_submodules(context, root)
    World.git!(source, ~w(rm -q lib))
    {path, _ref, notes} = import_at_checkpoint(context, root, bundle)

    assert notes == []
    refute File.read!(Path.join(path, ".gitmodules")) =~ "path = lib"
    refute File.exists?(Path.join(path, "lib/lib.txt"))
    assert File.read!(Path.join(path, "other/lib.txt")) == "lib\n"
  end

  test "a thread's new worktree without its checkpoint's files says so and where they are",
       %{context: context, root: root} do
    {bundle, _carried} =
      feature_bundle(context, root, fn source ->
        File.mkdir_p!(Path.join(source, "way"))
        File.write!(Path.join(source, "way/file.txt"), "the branch's\n")
        World.git!(source, ~w(add way))
      end)

    source = Path.join(context.mc.home, "laptop-shop")
    File.rm_rf!(Path.join(source, "way"))
    File.write!(Path.join(source, "way"), "the thread's\n")
    World.put_app_env(:checkpoint_look_timeout_ms, 0)
    {path, ref, notes} = import_at_checkpoint(context, root, bundle)

    assert [note] = notes
    assert note =~ "The files in the worktree of Cart at #{path} on "
    assert note =~ "are not all as at its last checkpoint: they are those of its branch, or "
    assert note =~ "looking for git repositories in the workspace took longer than 0 ms."
    assert note =~ "It is saved in git as #{ref}. "
    refute note =~ "rewind"
    assert File.read!(Path.join(path, "way/file.txt")) == "the branch's\n"
    assert World.git!(path, ["show", "#{ref}:way"]) == "the thread's"
  end

  # Imports a thread whose last checkpoint is the laptop's clone (`feature_bundle/3`) as it is
  # now: its new worktree, the checkpoint's ref and the import's notes.
  defp import_at_checkpoint(context, root, bundle) do
    source = Path.join(context.mc.home, "laptop-shop")
    ref = @checkpoints <> "/ordinal/1"
    :ok = HalC2.Checkpoint.capture(source, ref)
    refs = Path.join(context.mc.home, "checkpoints.bundle")
    World.git!(source, ["bundle", "create", "-q", refs, ref])

    checkpoint = %{"id" => "c1", "ref" => ref, "status" => "ready", "appRunOrdinal" => 1}
    plain = archive(root, %{})

    archive =
      Map.merge(plain, %{
        "thread" => Map.put(plain["thread"], "worktreePath", "/home/a/code/shop-feature"),
        "entities" => plain["entities"] ++ [["checkpoint", "c1", checkpoint]],
        "checkpoints" => %{
          "refs" => [ref],
          "bundle" => file("checkpoints.bundle", File.read!(refs))
        },
        "worktree" => %{
          "branch" => "feature",
          "path" => "/home/a/code/shop-feature",
          "bundle" => file("worktree.bundle", File.read!(bundle))
        }
      })

    assert {:ok, %{notes: notes}} = ThreadArchive.import_archive(archive, project: "shop")

    [_, worktree] =
      World.git!(root, ~w(worktree list --porcelain)) |> String.split("\n\n", trim: true)

    ["worktree " <> path | _] = String.split(worktree, "\n")
    {path, ref, notes}
  end

  # OpenCode ran in the thread's new worktree, so the session goes before the worktree does.
  for version <- ["1.19.0", "2.4.5"] do
    @tag version: version
    test "a failed import takes back the session OpenCode #{version} imported (#1123)",
         %{context: context, root: root, tmp_dir: dir, version: version} do
      before = Application.get_env(:hal_c2, :acp_commands)

      on_exit(fn ->
        if before,
          do: Application.put_env(:hal_c2, :acp_commands, before),
          else: Application.delete_env(:hal_c2, :acp_commands)
      end)

      store = Path.join(dir, "opencode")
      fake = Path.expand("../support/fake_acp.py", __DIR__)
      env = ["env", "FAKE_ACP_SESSIONS=#{store}", "FAKE_ACP_VERSION=#{version}"]
      Application.put_env(:hal_c2, :acp_commands, %{"opencode" => env ++ ["python3", fake]})

      {info, message} =
        if version == "1.19.0",
          do:
            {%{"slug" => "calm-otter", "directory" => "/home/a/code/shop-feature"},
             %{
               "info" => %{"id" => "msg_1", "role" => "user"},
               "parts" => [%{"type" => "text", "text" => "first"}]
             }},
          else:
            {%{"location" => %{"directory" => "/home/a/code/shop-feature"}},
             %{"id" => "msg_1", "type" => "user", "text" => "first"}}

      export = %{"info" => Map.put(info, "id", "ses_cart"), "messages" => [message]}

      session = %{
        "driver" => "opencode",
        "instanceId" => "opencode",
        "providerThreadId" => "pt-cart",
        "nativeId" => "ses_cart",
        "cwd" => "/home/a/code/shop-feature",
        "files" => [file("opencode-session.json", JSON.encode!(export))]
      }

      {bundle, _carried} = feature_bundle(context, root)
      refuse_worktree(root, bundle, session)

      # It was imported into the thread's worktree, and nothing of it or the worktree is left.
      assert [import] =
               store
               |> Path.join("imports.jsonl")
               |> File.read!()
               |> String.split("\n", trim: true)

      assert %{"id" => "ses_cart", "cwd" => cwd} = JSON.decode!(import)
      refute cwd == root
      refute File.exists?(cwd)
      assert Path.wildcard(Path.join(store, "ses_*")) == []
    end
  end

  # An export or a move used to carry the attachments of messages only, so the MCP app
  # document and the tool image a turn item names were missing where the thread arrived.
  test "an archive carries the app document and tool images its turn items name",
       %{context: context} do
    context = World.create_thread(context, "Forecast")
    id = World.thread_id(context, "Forecast")
    File.mkdir_p!(Attachments.dir())
    segment = Attachments.thread_segment(id)
    app = segment <> "-mcp-app-abc123"
    shot = segment <> "-shot-1"
    extra = segment <> "-shot-2"
    File.write!(Path.join(Attachments.dir(), app <> ".html"), "<p>forecast</p>")
    File.write!(Path.join(Attachments.dir(), shot <> ".png"), "png-1")
    File.write!(Path.join(Attachments.dir(), extra <> ".png"), "png-2")

    :ok =
      HalC2.Streams.transact(id, :thread, fn state ->
        items = [
          {"app",
           %{"mcpApp" => %{"attachmentId" => app, "server" => "weather", "tool" => "forecast"}}},
          {"output", %{"output" => [%{"type" => "image", "id" => shot}, %{"type" => "text"}]}},
          {"images", %{"images" => [%{"type" => "image", "id" => extra}]}}
        ]

        {for(
           {item, fields} <- items,
           do:
             Orchestration.upsert(state, "turn-item", item, fn _ ->
               Map.put(fields, "id", item)
             end)
         ), :ok}
      end)

    file = Path.join(context.mc.home, "forecast.hal-c2-thread")
    assert {:ok, %{attachments: 3}} = ThreadArchive.export_file(id, file, session: false)
    names = [app <> ".html", shot <> ".png", extra <> ".png"]

    # The destination has none of the files: the import places them where the
    # attachments are found, and serves the app inline in its sandbox.
    for name <- names, do: File.rm!(Path.join(Attachments.dir(), name))

    assert {:ok, _} = ThreadArchive.import_file(file, replace: true)
    assert File.read!(Attachments.path(%{"id" => app})) == "<p>forecast</p>"
    assert File.read!(Attachments.path(%{"id" => shot})) == "png-1"
    assert File.read!(Attachments.path(%{"id" => extra})) == "png-2"

    {:ok, %{"relativeUrl" => url}} =
      Attachments.create_url(%{
        "resource" => %{"_tag" => "attachment", "attachmentId" => app, "disposition" => "inline"}
      })

    served = conn(:get, url) |> HalC2.Web.Router.call([])
    assert served.status == 200
    assert served.resp_body =~ "<p>forecast</p>"

    assert ["sandbox allow-scripts" <> _] =
             Plug.Conn.get_resp_header(served, "content-security-policy")
  end

  # Codex keeps an old session's rollout compressed (#4194).
  test "an archive carries a session Codex compressed as what it unpacks to, or says why not",
       %{context: context, codex: codex} do
    context = World.create_thread(context, "Compressed")
    id = World.thread_id(context, "Compressed")

    :ok =
      HalC2.Streams.transact(id, :thread, fn state ->
        thread = %{"id" => "pt", "driver" => "codex", "nativeThreadRef" => %{"nativeId" => "abc"}}

        {[
           Orchestration.upsert(state, "provider-thread", "pt", fn _ -> thread end),
           Orchestration.upsert(state, "thread", id, &Map.put(&1, "activeProviderThreadId", "pt"))
         ], :ok}
      end)

    name = "sessions/2026/09/26/rollout-2026-09-26T10-00-00-abc.jsonl"
    text = ~s({"type":"session_meta","payload":{"id":"abc"}}\n)
    packed = Path.join(codex, name <> ".zst")
    whole = IO.iodata_to_binary(:zstd.compress(text))
    File.mkdir_p!(Path.dirname(packed))
    File.write!(packed, whole)

    file = &Path.join(context.mc.home, &1 <> ".hal-c2-thread")
    assert {:ok, %{session: true}} = ThreadArchive.export_file(id, file.("whole"))

    assert %{"session" => %{"files" => [carried]}} =
             JSON.decode!(File.read!(file.("whole")))

    assert %{"fileName" => ^name, "dataBase64" => data} = carried
    assert Base.decode64!(data) == text

    File.write!(packed, binary_part(whole, 0, byte_size(whole) - 1))
    assert {:ok, %{session: false}} = ThreadArchive.export_file(id, file.("cut"))

    assert %{"session" => nil, "sessionNote" => note} = JSON.decode!(File.read!(file.("cut")))
    assert note =~ "Codex's session could not be read on "
    assert note =~ "its compressed file is damaged"

    # What it was unpacked to is gone, and Codex's own file is as it was.
    assert Path.wildcard(Path.join(HalC2.Paths.cache_dir(), "thread-bundles/*")) == []
    assert File.read!(packed) == binary_part(whole, 0, byte_size(whole) - 1)
  end

  test "an archive carries files attached to question answers (#1364)", %{context: context} do
    context = World.create_thread(context, "QuestionAnswer")
    id = World.thread_id(context, "QuestionAnswer")
    File.mkdir_p!(Attachments.dir())
    segment = Attachments.thread_segment(id)
    answer_file = segment <> "-answer-1"
    File.write!(Path.join(Attachments.dir(), answer_file <> ".txt"), "answer payload")

    :ok =
      HalC2.Streams.transact(id, :thread, fn state ->
        {[
           Orchestration.upsert(state, "turn-item", "q-item", fn _ ->
             %{
               "id" => "q-item",
               "type" => "user_input_request",
               "questionAnswer" => %{
                 "answers" => %{"q1" => "see attached"},
                 "attachmentsByQuestionId" => %{
                   "q1" => [%{"type" => "file", "id" => answer_file, "name" => "ans.txt"}]
                 }
               }
             }
           end)
         ], :ok}
      end)

    file = Path.join(context.mc.home, "question-answer.hal-c2-thread")
    assert {:ok, %{attachments: 1}} = ThreadArchive.export_file(id, file, session: false)

    File.rm!(Path.join(Attachments.dir(), answer_file <> ".txt"))
    assert Attachments.path(%{"id" => answer_file}) == nil

    assert {:ok, _} = ThreadArchive.import_file(file, replace: true)
    assert File.read!(Attachments.path(%{"id" => answer_file})) == "answer payload"
  end

  test "a version 1 archive refuses an attachment not named in its own events (#1366)", %{
    root: root
  } do
    # Thread "th-legacy" must not accept a file whose name merely shares the old prefix
    # ("th-legacy-other-secret.png") unless its own events reference it.
    archive =
      legacy(root)
      |> Map.put("attachments", [file("th-legacy-other-secret.png", "secret")])

    assert {:error, reason} = ThreadArchive.import_archive(archive, project: "shop")
    assert reason =~ "not safe to import"
    assert reason =~ "is not one of"
    assert Attachments.path(%{"id" => "th-legacy-other-secret"}) == nil
  end

  test "a version 1 archive brings the files its own events name", %{root: root} do
    archive = legacy(root)

    named =
      event("th-legacy", "message.updated", %{
        "id" => "m3",
        "threadId" => "th-legacy",
        "role" => "user",
        "text" => "Here is the screenshot.",
        "attachments" => [
          %{"type" => "image", "id" => "th-legacy-shot", "name" => "shot.png", "sizeBytes" => 4}
        ],
        "createdAt" => "2026-09-01T00:00:00.000Z"
      })

    archive =
      archive
      |> Map.update!("events", &(&1 ++ [named]))
      |> Map.put("attachments", [file("th-legacy-shot.png", "shot")])

    assert {:ok, %{thread: "th-legacy"}} = ThreadArchive.import_archive(archive, project: "shop")
    assert File.read!(Attachments.path(%{"id" => "th-legacy-shot"})) == "shot"
  end

  test "a failed import puts back a worktree branch this checkout already had",
       %{context: context, root: root} do
    # Here the branch is a commit behind the carried one: the fetch moves it on.
    World.git!(root, ~w(branch feature))
    {bundle, carried} = feature_bundle(context, root)
    branches = World.git!(root, ~w(for-each-ref refs/heads))
    refute branches =~ carried
    placed = refuse_worktree(root, bundle)

    assert placed =~ "#{carried} commit\trefs/heads/feature"
    assert World.git!(root, ~w(for-each-ref refs/heads)) == branches

    assert World.git!(root, ~w(worktree list --porcelain)) =~
             ~r/\Aworktree [^\n]+\n(?!.*worktree )/s
  end

  # The session is placed before the thread is recorded, so no thread names the worktree yet.
  for version <- ["1.19.0", "2.4.5"] do
    @tag version: version
    test "OpenCode #{version} is given the session in a new worktree as its project asks",
         %{context: context, root: root, version: version} do
      store = Mc.tmp_dir(context.mc, "opencode")
      log = Path.join(store, "starts")
      agent = OpenCodeArchive.agent(store, version)
      Env.put_app(:acp_commands, %{"opencode" => FakeBwrap.logged(agent, log)})
      start_supervised!(HalC2.Settings)
      FakeBwrap.sandbox(context.mc.home, "shop")
      trust("shop", false)
      archive = OpenCodeArchive.build(context.mc.home, root, "th-cart", version, worktree: true)

      assert {:ok, %{session: true, notes: []}} =
               ThreadArchive.import_archive(archive, project: "shop")

      assert %{"worktreePath" => worktree} = ThreadArchive.local_thread("th-cart")
      assert worktree != root
      assert [_, _ | _] = starts = FakeBwrap.starts(log, worktree)
      assert Enum.reject(starts, & &1.contained) == []
      assert Enum.filter(starts, & &1.project_config) == []
      assert FakeBwrap.starts(log, root) == []
    end

    @tag version: version
    test "a failed import takes the session of OpenCode #{version} back as its project asks",
         %{context: context, root: root, version: version} do
      store = Mc.tmp_dir(context.mc, "opencode")
      log = Path.join(store, "starts")
      agent = OpenCodeArchive.agent(store, version)
      Env.put_app(:acp_commands, %{"opencode" => FakeBwrap.logged(agent, log)})
      start_supervised!(HalC2.Settings)
      FakeBwrap.sandbox(context.mc.home, "shop")
      trust("shop", false)
      archive = OpenCodeArchive.build(context.mc.home, root, "th-cart", version, worktree: true)
      Machines.refuse_changes("th-cart")

      assert ThreadArchive.import_archive(archive, project: "shop") ==
               {:error, "The import of Cart failed: the disk is full. Nothing was imported."}

      assert [import] = store |> Path.join("imports.jsonl") |> File.stream!() |> Enum.to_list()
      assert %{"cwd" => worktree} = JSON.decode!(import)
      starts = FakeBwrap.starts(log, worktree)
      assert List.last(starts).command =~ "session delete"
      assert Enum.reject(starts, & &1.contained) == []
      assert Enum.filter(starts, & &1.project_config) == []
      assert Path.wildcard(Path.join(store, "ses_*")) == []
      refute File.exists?(worktree)
    end
  end

  # One from an MC that knows no `sessionNote` has none, and an MC that knows none reads
  # past it.
  test "an archive without its session is imported, saying why when it knows", %{root: root} do
    note = "OpenCode's session could not be read on laptop. The sandbox needs bubblewrap."

    for {fields, notes} <- [
          {%{}, []},
          {%{"sessionNote" => nil}, []},
          {%{"sessionNote" => %{"text" => note}}, []},
          {%{"sessionNote" => note}, [note]}
        ] do
      assert {:ok, %{session: false, notes: ^notes}} =
               ThreadArchive.import_archive(archive(root, fields), project: "shop", replace: true)

      assert %{"title" => "Cart"} = ThreadArchive.local_thread("th-cart")
    end
  end

  # An archive is whole or damaged, so what an import from an install would leave out or
  # keep without its time stops this one.
  test "a version 1 archive with an event that cannot be read is not imported", %{root: root} do
    damage = fn change ->
      Map.update!(
        legacy(root),
        "events",
        &List.update_at(&1, 1, fn e -> Map.merge(e, change) end)
      )
    end

    for {change, reason} <- [
          {%{"payloadJson" => "[]"}, "its payload is not an object"},
          {%{"occurredAt" => "not a time"}, "its time cannot be read"}
        ] do
      assert ThreadArchive.import_archive(damage.(change), project: "shop") ==
               {:error,
                "The import of Legacy failed: th-legacy, event 2 (message.updated): #{reason}. Nothing was imported."}

      assert ThreadArchive.local_thread("th-legacy") == nil
    end
  end

  test "a version 1 archive of a thread whose own times cannot be read is imported", %{root: root} do
    archive = legacy(root, %{"pinnedAt" => "yesterday"})
    [%{"occurredAt" => at} | _] = archive["events"]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = ThreadArchive.import_archive(archive, project: "shop")
      end)

    assert log =~ "th-legacy, event 1 (thread.created): its pinnedAt cannot be read"
    assert %{"title" => "Legacy", "pinnedAt" => ^at} = ThreadArchive.local_thread("th-legacy")
  end

  test "a thread from an earlier install reaches the store in one write", %{root: root} do
    # Room for five changes: its four entities fit in one write. An import that stored
    # its events (five changes) and then took its provider thread's session in a write
    # of its own ran out between the two and kept the events.
    room = :counters.new(1, [])
    :counters.put(room, 1, 5)
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :room, [room, "th-legacy"]})

    assert {:ok, %{thread: "th-legacy", session: false}} =
             ThreadArchive.import_archive(legacy(root), project: "shop")

    assert %{"title" => "Legacy"} = ThreadArchive.local_thread("th-legacy")

    [pt] = Machines.entities("th-legacy", "provider-thread")
    assert pt["nativeThreadRef"] == nil
  end

  test "a thread from an earlier install that cannot be stored leaves no event behind",
       %{root: root} do
    Application.put_env(:hal_c2, :store_hook, {Machines, :refuse_change, ["th-legacy"]})

    assert ThreadArchive.import_archive(legacy(root), project: "shop") ==
             {:error, "The import of Legacy failed: the disk is full. Nothing was imported."}

    refute Enum.any?(HalC2.Store.list_streams(HalC2.Store.path()), &(&1.id == "th-legacy"))
    assert ThreadArchive.local_thread("th-legacy") == nil
  end

  test "an import from a file copies the data here first, and only one that imports keeps the copy",
       %{context: context, root: root} do
    file = Path.join(context.mc.home, "cart.hal-c2-thread")
    File.write!(file, JSON.encode!(archive(root, %{})))
    store = HalC2.Store.path()
    dir = Path.join(Path.dirname(store), "before-import")
    before = HalC2.Store.list_streams(store)
    import = fn opts -> ThreadArchive.import_file(file, [project: "shop"] ++ opts) end

    # Nothing is touched while the data cannot be copied, and the thread can be imported after.
    File.write!(dir, "in the way")
    assert {:error, message} = import.([])
    assert message =~ "could not be copied before the import of Cart"
    assert message =~ "Nothing was imported."
    assert HalC2.Store.list_streams(store) == before
    assert File.read!(dir) == "in the way"
    File.rm!(dir)

    Application.put_env(:hal_c2, :store_hook, {Machines, :refuse_change, ["th-cart"]})
    assert {:error, _} = import.([])
    assert File.ls!(dir) == []
    Application.delete_env(:hal_c2, :store_hook)

    assert {:ok, %{notes: [note]}} = import.([])
    assert [name] = File.ls!(dir)
    copy = Path.join(dir, name)
    assert note == "A copy of this machine's data from before the import is at #{copy}."
    assert HalC2.Store.list_streams(copy) == before
    assert Bitwise.band(File.stat!(copy).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700

    # Refused before anything is copied; a later import leaves the first one's copy alone.
    bytes = File.read!(copy)
    assert {:error, _} = import.([])
    assert File.ls!(dir) == [name]
    assert {:ok, _} = import.(replace: true)
    assert [^name, _] = dir |> File.ls!() |> Enum.sort()
    assert File.read!(copy) == bytes
  end

  # As the import command stores one with no MC running: no stream indexes what it says.
  test "a thread imported with no streams running can be searched, and holds what came last",
       %{root: root} do
    stop_supervised!(HalC2.Streams)
    path = HalC2.Store.path()

    found = fn ->
      Enum.sort(for {_, id, _, _, _} <- HalC2.Store.search_messages(path, "%cart%", 10), do: id)
    end

    thread = ["thread", "th-cart", %{"id" => "th-cart", "title" => "Cart", "projectId" => "shop"}]

    [m1, m2] =
      for id <- ~w(m1 m2),
          do: ["message", id, %{"id" => id, "role" => "user", "text" => "the cart, #{id}"}]

    import = &ThreadArchive.import_archive(archive(root, %{"entities" => &1}), project: "shop")

    assert {:ok, _} = import.([thread, m1, m2])
    assert found.() == ~w(m1 m2)
    assert HalC2.Store.unread_threads(path) == []

    # It moved on, lost a message there, and comes back.
    {:ok, _} =
      HalC2.Store.append([
        {:thread, "th-cart",
         [{"thread", "th-cart", %{"s" => %{"movedTo" => %{"label" => "laptop"}}}}]}
      ])

    assert {:ok, _} = import.([thread, m2])
    assert found.() == ~w(m2)
    assert HalC2.Store.unread_threads(path) == []
  end

  # A bundle of the branch `feature` of a laptop's clone of `root`, a commit ahead of it,
  # and that commit, which has what `change` stages in the clone.
  defp feature_bundle(context, root, change \\ fn _source -> :ok end) do
    source = Path.join(context.mc.home, "laptop-shop")
    World.git!(context.mc.home, ["clone", "-q", root, source])
    World.git!(source, ~w(checkout -q -b feature))
    change.(source)

    World.git!(
      source,
      ~w(-c user.email=a@example.com -c user.name=A commit -q --allow-empty -m run-1)
    )

    bundle = Path.join(context.mc.home, "worktree.bundle")
    World.git!(source, ["bundle", "create", "-q", bundle, "refs/heads/feature"])
    {bundle, World.git!(source, ~w(rev-parse HEAD))}
  end

  # A `feature_bundle/3` with the submodules `lib` and `other`: the bundle, the checkout it
  # is of, and the repository both are clones of. `mode` is what its hal-c2.json says of them.
  defp with_submodules(context, root, mode \\ nil) do
    # Local submodules need the file protocol, for the MC's git as much as ours.
    for {key, value} <- [COUNT: "1", KEY_0: "protocol.file.allow", VALUE_0: "always"],
        do: World.put_env("GIT_CONFIG_#{key}", value)

    lib = World.git_repo(context, "lib")
    File.write!(Path.join(lib, "lib.txt"), "lib\n")
    World.git!(lib, ~w(add lib.txt))
    World.git!(lib, ~w(commit -q -m lib))

    {bundle, _carried} =
      feature_bundle(context, root, fn source ->
        for path <- ["lib", "other"],
            do: World.git!(source, ["submodule", "add", "-q", lib, path])

        if mode do
          File.write!(Path.join(source, "hal-c2.json"), submodules_file(mode))
          World.git!(source, ~w(add hal-c2.json))
        end
      end)

    {bundle, Path.join(context.mc.home, "laptop-shop"), lib}
  end

  defp submodules_file(mode), do: JSON.encode!(%{"worktreeSubmodules" => mode})

  defp trust(project, trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project,
        "trusted" => trusted
      })
  end

  # Imports a thread with its worktree that the store refuses. Returns the branches `root`
  # had when the store refused it: what the import placed before it failed.

  defp refuse_worktree(root, bundle, session \\ nil) do
    archive =
      archive(root, %{
        "thread" => %{
          "id" => "th-cart",
          "title" => "Cart",
          "projectId" => "shop-laptop",
          "projectRoot" => "/home/a/code/shop",
          "worktreePath" => "/home/a/code/shop-feature",
          "repository" => ThreadArchive.repository(root),
          "machine" => "laptop"
        },
        "worktree" => %{
          "branch" => "feature",
          "path" => "/home/a/code/shop-feature",
          "bundle" => file("worktree.bundle", File.read!(bundle))
        },
        "session" => session
      })

    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse_seeing, [self(), root]})

    assert ThreadArchive.import_archive(archive, project: "shop") ==
             {:error, "The import of Cart failed: the disk is full. Nothing was imported."}

    assert_received {:placed, branches}
    branches
  end

  # As `Machines.refuse_change/3` for th-cart, telling `test` the branches `root` has then.
  @doc false
  def refuse_seeing(test, root, :append_change, "th-cart") do
    if self() == Process.whereis(HalC2.Store) do
      send(test, {:placed, World.git!(root, ~w(for-each-ref refs/heads))})
      raise "the disk is full"
    end

    :ok
  end

  def refuse_seeing(_test, _root, _stage, _stream_id), do: :ok

  @doc false
  def room(room, id, :append_change, id) do
    if self() == Process.whereis(HalC2.Store) do
      if :counters.get(room, 1) == 0, do: raise("the disk is full")
      :counters.sub(room, 1, 1)
    end

    :ok
  end

  def room(_room, _id, _stage, _stream_id), do: :ok

  defp archive(root, fields) do
    Map.merge(
      %{
        "format" => "hal-c2-thread-export",
        "version" => 2,
        "thread" => %{
          "id" => "th-cart",
          "title" => "Cart",
          "projectId" => "shop-laptop",
          "projectRoot" => "/home/a/code/shop",
          "repository" => ThreadArchive.repository(root),
          "machine" => "laptop"
        },
        "updatedAt" => System.os_time(:millisecond),
        "entities" => [
          [
            "thread",
            "th-cart",
            %{"id" => "th-cart", "title" => "Cart", "projectId" => "shop-laptop"}
          ],
          [
            "provider-thread",
            "pt-cart",
            %{"id" => "pt-cart", "appThreadId" => "th-cart", "driver" => "codex"}
          ]
        ],
        "attachments" => [],
        "terminalLogs" => [],
        "checkpoints" => nil,
        "worktree" => nil,
        "session" => nil
      },
      fields
    )
  end

  # Four events, one entity each, as an earlier install exported them; `thread` is
  # merged into the thread's.
  defp legacy(root, thread \\ %{}) do
    at = "2026-09-01T00:00:00.000Z"
    id = "th-legacy"

    events = [
      event(
        id,
        "thread.created",
        Map.merge(
          %{
            "id" => id,
            "title" => "Legacy",
            "projectId" => "shop-old",
            "createdAt" => at,
            "updatedAt" => at
          },
          thread
        )
      ),
      event(id, "message.updated", %{
        "id" => "m1",
        "threadId" => id,
        "role" => "user",
        "text" => "Can you fix the cart?",
        "createdAt" => at
      }),
      event(id, "message.updated", %{
        "id" => "m2",
        "threadId" => id,
        "role" => "assistant",
        "text" => "The cart is fixed.",
        "createdAt" => at
      }),
      event(id, "provider-thread.updated", %{
        "id" => "pt-legacy",
        "appThreadId" => id,
        "driver" => "codex",
        "nativeThreadRef" => %{"driver" => "codex", "nativeId" => "thr-mc"}
      })
    ]

    %{
      "format" => "hal-c2-thread-export",
      "version" => 1,
      "exportedAt" => at,
      "thread" => %{
        "id" => id,
        "title" => "Legacy",
        "sourceProjectId" => "shop-old",
        "sourceWorkspaceRoot" => root
      },
      "events" => events,
      "attachments" => [],
      "terminalLogs" => []
    }
  end

  defp event(stream, type, payload) do
    %{
      "aggregateKind" => "thread",
      "streamId" => stream,
      "eventType" => type,
      "payloadJson" => JSON.encode!(payload),
      "occurredAt" => "2026-09-01T00:00:00.000Z",
      "applicationEventVersion" => 2
    }
  end

  defp file(name, data) do
    %{
      "fileName" => name,
      "sha256" => :crypto.hash(:sha256, data) |> Base.encode16(case: :lower),
      "dataBase64" => Base.encode64(data)
    }
  end
end

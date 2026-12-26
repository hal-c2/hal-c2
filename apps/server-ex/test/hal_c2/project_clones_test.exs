defmodule HalC2.ProjectClonesTest do
  use ExUnit.Case, async: false

  alias HalC2.SourceControl.HttpsInstead
  alias HalC2.Test.{CallTrace, CloneGate, CloneUpgrade, SshHost}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.ProjectClones)

    # A repository to clone, as a plain path remote.
    origin = Path.join(dir, "origin")
    File.mkdir_p!(origin)
    git = &System.cmd("git", &1, cd: origin, stderr_to_stdout: true)
    {_, 0} = git.(~w(init -q -b main))
    File.write!(Path.join(origin, "README.md"), "hello\n")
    {_, 0} = git.(~w(add README.md))
    {_, 0} = git.(~w(-c user.name=t -c user.email=t@t commit -q -m first))
    %{origin: origin, dir: dir}
  end

  test "git's progress lines become clone stages" do
    assert %{"stage" => "receiving", "percent" => 45, "detail" => "1.20 MiB | 2.00 MiB/s"} =
             HalC2.ProjectClones.progress(
               "Receiving objects:  45% (450/1000), 1.20 MiB | 2.00 MiB/s"
             )

    assert %{"stage" => "counting", "percent" => 100} =
             HalC2.ProjectClones.progress("remote: Counting objects: 100% (5/5), done.")

    assert %{"stage" => "checkout"} = HalC2.ProjectClones.progress("Updating files:  50% (1/2)")
    assert HalC2.ProjectClones.progress("Cloning into 'x'...") == nil
  end

  test "a project is added and its repository cloned into it", %{origin: origin, dir: dir} do
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    dest = Path.join(dir, "checkout")

    assert {:ok, %{"projectId" => "project-9", "cwd" => ^dest, "remoteUrl" => ^origin}} =
             HalC2.ProjectClones.start(%{
               "projectId" => "project-9",
               "title" => "Cloned",
               "createdAt" => "2026-09-23T00:00:00.000Z",
               "remoteUrl" => origin,
               "destinationPath" => dest
             })

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done", "percent" => 100}]}, 10_000
    assert File.read!(Path.join(dest, "README.md")) == "hello\n"

    project = HalC2.Streams.Server.state(HalC2.Streams.ensure("project-9"))

    assert %{"workspaceRoot" => ^dest, "trusted" => false} =
             HalC2.StreamState.get(project, "project")["project-9"]
  end

  # hal-c2#3971
  test "a clone goes into the empty folder whose name ends in a space, not the one beside it",
       %{origin: origin, dir: dir} do
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    beside = Path.join(dir, "checkout")
    for folder <- [beside, beside <> " "], do: File.mkdir_p!(folder)
    dest = beside <> " "

    assert {:ok, %{"cwd" => ^dest}} = start("spaced", origin, dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done", "projectId" => "spaced"}]},
                   10_000

    assert File.read!(Path.join(dest, "README.md")) == "hello\n"
    assert File.ls!(beside) == []
    assert [%{"id" => "spaced", "workspaceRoot" => ^dest}] = HalC2.Projects.stored()

    # With no folder of that name, the spaces were a stray paste.
    shop = Path.join(dir, "shop")
    assert {:ok, %{"cwd" => ^shop}} = start("pasted", origin, shop <> " \n")

    assert_receive {:hal_c2_project_clones, _,
                    [_, %{"phase" => "done", "projectId" => "pasted"}]},
                   10_000
  end

  # hal-c2#3112
  test "a token in the address's query reaches git and no client", %{origin: origin, dir: dir} do
    # The host's address leads to `origin`, under a name that keeps the query.
    hosted = Path.join(dir, "hosted")
    File.mkdir_p!(Path.join(hosted, "acme"))
    File.rename!(origin, Path.join(hosted, "acme/shop.git?private_token=s3cret"))

    on_exit(CloneGate.git_config(%{"url.#{hosted}/.insteadOf" => "https://example.com/"}))

    url = "https://example.com/acme/shop.git?private_token=s3cret"
    shown = "https://example.com/acme/shop.git"
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    dest = Path.join(dir, "shop")

    assert {:ok, %{"remoteUrl" => ^shown}} =
             HalC2.ProjectClones.start(%{
               "projectId" => "shop",
               "title" => "shop",
               "createdAt" => "2026-09-23T00:00:00.000Z",
               "remoteUrl" => url,
               "destinationPath" => dest
             })

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done", "remoteUrl" => ^shown}]},
                   10_000

    assert System.cmd("git", ~w(config remote.origin.url), cd: dest) == {url <> "\n", 0}

    assert %{"canonicalKey" => "example.com/acme/shop", "locator" => %{"remoteUrl" => ^shown}} =
             HalC2.Projects.repository_identity(dest)

    # A clone that waits for its answer (`sourceControl.cloneRepository`, the MCP tool).
    other = Path.join(dir, "shop-2")

    assert {:ok, %{"cwd" => ^other, "remoteUrl" => ^shown}} =
             HalC2.SourceControl.clone(%{"remoteUrl" => url, "destinationPath" => other})
  end

  test "a filter of the clone sees the user's locale, and git's own words stay English",
       %{origin: origin, dir: dir} do
    File.write!(Path.join(origin, ".gitattributes"), "README.md filter=locale\n")
    {_, 0} = System.cmd("git", ~w(add .gitattributes), cd: origin)
    {_, 0} = System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q -m f), cd: origin)
    seen = Path.join(dir, "locale")

    on_exit(
      HalC2.Test.CloneGate.git_config(%{
        "filter.locale.smudge" =>
          ~s(cat; printf '%s|%s|%s' "$LC_ALL" "$LANG" "$LANGUAGE" > "#{seen}"),
        "filter.locale.required" => "true"
      })
    )

    for {name, value} <- [{"LC_ALL", "C.UTF-8"}, {"LANG", "de_DE.UTF-8"}, {"LANGUAGE", "de"}] do
      previous = System.get_env(name)
      System.put_env(name, value)

      on_exit(fn ->
        if previous, do: System.put_env(name, previous), else: System.delete_env(name)
      end)
    end

    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert {:ok, _} = start("project-13", origin, Path.join(dir, "shop"))
    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done"}]}, 10_000
    assert File.read!(seen) == "C.UTF-8|de_DE.UTF-8|C"
  end

  # Upstream #33439
  test "a clone into the empty folder a forgotten clone left is its project's",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert {:ok, %{"projectId" => "left"}} = start("left", Path.join(dir, "nowhere"), dest)
    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "failed"}]}, 10_000

    # While the MC knows the failed clone, it is retried, not started over.
    assert {:error, "A clone into this destination is already in progress."} =
             start("again", origin, dest)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "left",
        "trusted" => true
      })

    :ok = stop_supervised(HalC2.ProjectClones)
    start_supervised!(HalC2.ProjectClones)
    {:ok, []} = HalC2.ProjectClones.subscribe(self())

    assert {:ok, %{"projectId" => "left", "cwd" => ^dest}} = start("again", origin, dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done", "projectId" => "left"}]},
                   10_000

    assert File.exists?(Path.join(dest, "README.md"))
    assert HalC2.ProjectClones.thread_block("again") == HalC2.ProjectClones.thread_block("left")

    # The new files were never trusted.
    assert [%{"id" => "left", "title" => "left", "trusted" => false}] = HalC2.Projects.stored()

    # A folder with files stays its project's.
    :ok = stop_supervised(HalC2.ProjectClones)
    start_supervised!(HalC2.ProjectClones)

    assert {:error, "Destination path already exists and is not empty."} =
             start("again", origin, dest)
  end

  test "a clone whose folder's project is deleted just then is refused, and others go on",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    clones = Process.whereis(HalC2.ProjectClones)
    project!("left", dest)

    {delete, clone} =
      overtaken(
        %{"type" => "project.delete", "projectId" => "left"},
        fn -> start("again", origin, dest) end
      )

    assert {:ok, _} = delete
    assert clone == {:error, "unknown project left"}
    assert phases() == []
    assert Process.whereis(HalC2.ProjectClones) == clones

    # The folder is free now.
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert {:ok, %{"projectId" => "again"}} = start("again", origin, dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done", "projectId" => "again"}]},
                   10_000
  end

  test "a clone whose folder's project moves just then is refused, and the project left as it was",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)
    project!("left", dest)

    {move, clone} =
      overtaken(
        %{"type" => "project.update", "projectId" => "left", "workspaceRoot" => moved},
        fn -> start("again", origin, dest) end
      )

    assert {:ok, _} = move
    assert {:error, "Project left has just moved to another folder." <> _} = clone
    assert [%{"id" => "left", "workspaceRoot" => ^moved, "trusted" => true}] = stored()
    assert phases() == []
    assert HalC2.ProjectClones.thread_block("left") == :ok
    assert File.ls!(dest) == []

    # The folder is free now.
    assert {:ok, %{"projectId" => "again"}} = start("again", origin, dest)
  end

  test "a clone into a project's folder that is gone, its parent too, makes it again",
       %{origin: origin, dir: dir} do
    dest = Path.join([dir, "work", "shop"])
    project!("left", dest)
    File.rm_rf!(Path.dirname(dest))
    {:ok, []} = HalC2.ProjectClones.subscribe(self())

    assert {:ok, %{"projectId" => "left"}} = start("again", origin, dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => phase} = ended]}
                   when phase in ["done", "failed"],
                   10_000

    assert ended["phase"] == "done", inspect(ended)
    assert ".git" in File.ls!(dest)
  end

  # A Windows drive root or share refuses to be made, also when it is there
  # (upstream #18265).
  test "a clone makes only the folders that are missing", %{origin: origin, dir: dir} do
    dest = Path.join([dir, "work", "shop"])
    project!("left", dest)
    File.rm_rf!(Path.dirname(dest))
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    CallTrace.calls({:file, :make_dir, 1}, [[dir], [Path.dirname(dest)], [dest]])

    assert {:ok, %{"projectId" => "left"}} = start("again", origin, dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => phase} = ended]}
                   when phase in ["done", "failed"],
                   10_000

    assert ended["phase"] == "done", inspect(ended)
    CallTrace.delivered()
    assert_received {:trace, _, :call, {:file, :make_dir, [parent]}}
    assert parent == Path.dirname(dest)
    assert_received {:trace, _, :call, {:file, :make_dir, [^dest]}}
    refute_received {:trace, _, :call, {:file, :make_dir, _}}
  end

  test "a clone that fails leaves the folder of the project it was given to, also one that was gone",
       %{dir: dir} do
    dest = Path.join(dir, "shop")
    project!("left", dest)
    File.rm_rf!(dest)
    {:ok, []} = HalC2.ProjectClones.subscribe(self())

    assert {:ok, %{"projectId" => "left"}} = start("again", Path.join(dir, "no-such"), dest)
    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "failed"}]}, 10_000
    assert File.ls(dest) == {:ok, []}
  end

  test "a clone into the folder a project moved to leaves the clone it still runs alone",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)
    gate = gated_clone(origin, "first", origin, dest)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "first",
        "workspaceRoot" => moved,
        "trusted" => true
      })

    before = {stored(), phases(), :sys.get_state(HalC2.ProjectClones)}

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "first"}} =
             start("again", origin, moved)

    assert {stored(), phases(), :sys.get_state(HalC2.ProjectClones)} == before
    assert File.ls!(moved) == []

    # It is still the project's to cancel.
    assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.cancel(%{"projectId" => "first"})
    assert {:error, :closed} = :gen_tcp.recv(gate, 0, 5_000)
    assert File.ls!(dest) == []

    # A cancelled one is retried or its project removed first, too.
    before = {stored(), phases()}

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "first"}} =
             start("again", origin, moved)

    assert {stored(), phases()} == before
  end

  test "a clone into the empty folder of a project with threads is refused, and changes nothing",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert {:ok, _} = start("first", origin, dest)
    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "done"}]}, 10_000
    thread!("first", "thread-1")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "first",
        "workspaceRoot" => moved,
        "trusted" => true
      })

    # Also while the MC still shows the clone that finished.
    before = stored()
    assert phases() == [{"first", "done"}]

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "first"}} =
             start("again", origin, moved)

    assert {stored(), phases()} == {before, [{"first", "done"}]}

    :ok = stop_supervised(HalC2.ProjectClones)
    start_supervised!(HalC2.ProjectClones)

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "first"}} =
             start("again", origin, moved)

    assert {stored(), phases()} == {before, []}
    assert File.ls!(moved) == []
    thread!("first", "thread-2")

    # Without its threads it is a project whose clone never finished, as any other.
    for id <- ["thread-1", "thread-2"] do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.delete",
          "threadId" => id,
          "commandId" => "delete-#{id}"
        })

      HalC2.Streams.flush_shell(id)
    end

    assert {:ok, %{"projectId" => "first"}} = start("again", origin, moved)
  end

  test "an address and a folder that start with a dash are not git's options", %{dir: dir} do
    dest = Path.join(dir, "-checkout")
    {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert {:ok, %{"cwd" => ^dest}} = start("dash", "-x:acme/shop", dest)

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "failed", "error" => error}]}, 10_000
    # git got as far as the host, and refuses to hand it to ssh.
    assert error =~ "strange hostname '-x' blocked"
  end

  test "a finished clone's project has its repository's identity", %{origin: origin, dir: dir} do
    hosted = Path.join(dir, "hosted")
    File.mkdir_p!(Path.join(hosted, "acme"))
    File.rename!(origin, Path.join(hosted, "acme/shop.git"))

    on_exit(
      HalC2.Test.CloneGate.git_config(%{"url.#{hosted}/.insteadOf" => "https://example.com/"})
    )

    :ok = HalC2.Shell.subscribe(self())

    assert {:ok, _} =
             HalC2.ProjectClones.start(%{
               "projectId" => "shop",
               "title" => "shop",
               "createdAt" => "2026-09-23T00:00:00.000Z",
               "remoteUrl" => "https://example.com/acme/shop.git",
               "destinationPath" => Path.join(dir, "shop")
             })

    assert_receive {:hal_c2_shell,
                    {:rows, _,
                     [
                       {"shop",
                        {"project",
                         %{"repositoryIdentity" => %{"canonicalKey" => "example.com/acme/shop"}}}}
                     ]}},
                   10_000
  end

  test "a failed clone says why and can be retried", %{dir: dir} do
    {:ok, []} = HalC2.ProjectClones.subscribe(self())

    {:ok, _} =
      HalC2.ProjectClones.start(%{
        "projectId" => "project-10",
        "title" => "Missing",
        "createdAt" => "2026-09-23T00:00:00.000Z",
        "remoteUrl" => Path.join(dir, "nowhere"),
        "destinationPath" => Path.join(dir, "missing")
      })

    assert_receive {:hal_c2_project_clones, _, [%{"phase" => "failed", "error" => error}]}, 10_000
    assert error =~ "nowhere"
    assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => "project-10"})
  end

  describe "a clone git has said nothing of for a while" do
    test "is stalled until git says something", %{origin: origin, dir: dir} do
      env(:clone_stall_after, 50)
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      gated_clone(origin, "shop", origin, Path.join(dir, "shop"))

      assert_receive {:hal_c2_project_clones, _, [%{"stalled" => true, "phase" => "running"}]},
                     10_000

      env(:clone_stall_after, 60_000)

      for {line, stage} <- [{"Receiving objects:  25% (25/100)", "receiving"}] do
        send(HalC2.ProjectClones, {:clone_progress, "shop", HalC2.ProjectClones.progress(line)})

        assert_receive {:hal_c2_project_clones, _,
                        [%{"stalled" => false, "stage" => ^stage, "percent" => 25}]}
      end
    end

    test "speaks in pieces of a line too, which are one line of its error",
         %{origin: origin, dir: dir} do
      env(:clone_stall_after, 50)
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      gate = gated_clone(origin, "shop", origin, Path.join(dir, "shop"))
      assert_receive {:hal_c2_project_clones, _, [%{"stalled" => true}]}, 10_000
      env(:clone_stall_after, 60_000)

      # The first piece was read once the clone is no longer stalled.
      CloneGate.say(gate, "git@example.com: Permission den")
      assert_receive {:hal_c2_project_clones, _, [%{"stalled" => false}]}, 10_000
      CloneGate.say(gate, "ied (publickey).")
      CloneGate.release(gate, "no")

      assert_receive {:hal_c2_project_clones, _, [%{"phase" => "failed", "error" => error}]},
                     10_000

      assert error =~ "git@example.com: Permission denied (publickey).fatal: no"
    end

    test "is not stalled by a timer git has since overtaken, nor once it is over",
         %{origin: origin, dir: dir} do
      gated_clone(origin, "shop", origin, Path.join(dir, "shop"))
      old = :sys.get_state(HalC2.ProjectClones).runs["shop"].stall
      # Words of git's that are no progress count too.
      send(HalC2.ProjectClones, {:clone_progress, "shop", %{}})
      send(HalC2.ProjectClones, {:timeout, old, {:stalled, "shop"}})
      state = :sys.get_state(HalC2.ProjectClones)
      assert %{"stalled" => false, "phase" => "running"} = state.clones["shop"]
      assert :erlang.read_timer(old) == false

      last = state.runs["shop"].stall
      assert :erlang.read_timer(last) in 1..20_000
      send(HalC2.ProjectClones, {:timeout, last, {:stalled, "shop"}})
      assert %{"stalled" => true} = :sys.get_state(HalC2.ProjectClones).clones["shop"]

      assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.cancel(%{"projectId" => "shop"})
      send(HalC2.ProjectClones, {:timeout, last, {:stalled, "shop"}})
      state = :sys.get_state(HalC2.ProjectClones)
      assert %{"stalled" => false, "phase" => "cancelled"} = state.clones["shop"]
      assert state.runs["shop"].stall == nil
    end
  end

  # A release upgrade updates the server in place, with the clones as the version before
  # kept them: without a stall timer, or what a retry is started from.
  describe "an MC upgraded in place" do
    test "goes on with a running clone, which is stalled like any other",
         %{origin: origin, dir: dir} do
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      gate = gated_clone(origin, "shop", origin, Path.join(dir, "shop"))
      server = Process.whereis(HalC2.ProjectClones)
      env(:clone_stall_after, 50)
      assert :ok = CloneUpgrade.run()

      assert_receive {:hal_c2_project_clones, _, [%{"stalled" => true, "phase" => "running"}]},
                     10_000

      env(:clone_stall_after, 60_000)
      progress = HalC2.ProjectClones.progress("Receiving objects:  25% (25/100)")
      send(HalC2.ProjectClones, {:clone_progress, "shop", progress})

      assert_receive {:hal_c2_project_clones, _,
                      [%{"stalled" => false, "stage" => "receiving", "percent" => 25}]}

      CloneGate.release(gate, "ok")
      assert %{"phase" => "done", "stalled" => false} = settled("shop")
      assert File.read!(Path.join(dir, "shop/README.md")) == "hello\n"
      assert Process.whereis(HalC2.ProjectClones) == server
    end

    test "still stops a running clone, and takes away its files", %{origin: origin, dir: dir} do
      gates(origin)
      dests = for id <- ["cancelled", "deleted"], do: Path.join(dir, id)
      for dest <- dests, do: {:ok, _} = start(Path.basename(dest), origin, dest)
      gates = for dest <- dests, do: CloneGate.await(Path.basename(dest))
      assert :ok = CloneUpgrade.run()

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.cancel(%{"projectId" => "cancelled"})

      assert :ok = HalC2.ProjectClones.discard("deleted")
      assert Enum.map(dests, &File.ls!/1) == [[], []]
      for gate <- gates, do: :gen_tcp.close(gate)
      assert [{"cancelled", "cancelled"}] = phases()
    end

    test "retries the clones that had failed or were cancelled, and keeps the others",
         %{origin: origin, dir: dir} do
      gates(origin)
      dest = &Path.join(dir, &1)
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      {:ok, _} = start("failed", dest.("nowhere"), dest.("failed"))
      assert %{"phase" => "failed", "error" => error} = settled("failed")
      {:ok, _} = start("cancelled", origin, dest.("cancelled"))
      gate = CloneGate.await("cancelled")
      {:ok, _} = HalC2.ProjectClones.cancel(%{"projectId" => "cancelled"})
      :gen_tcp.close(gate)
      {:ok, _} = start("running", origin, dest.("running"))
      running = CloneGate.await("running")
      server = Process.whereis(HalC2.ProjectClones)
      assert :ok = CloneUpgrade.run()

      flush_clones()

      for id <- ["failed", "cancelled"],
          do:
            assert({:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => id}))

      assert %{"phase" => "failed", "error" => ^error} = settled("failed")
      CloneGate.release(CloneGate.await("cancelled"), "ok")
      assert %{"phase" => "done", "remoteUrl" => ^origin} = settled("cancelled")
      assert File.read!(dest.("cancelled/README.md")) == "hello\n"

      CloneGate.release(running, "ok")
      assert %{"phase" => "done"} = settled("running")
      assert Process.whereis(HalC2.ProjectClones) == server
    end

    test "retries a clone whose key the host refused over SSH only", %{origin: origin, dir: dir} do
      host = host(dir, "git@gitlab.example.com: Permission denied (publickey).")
      File.mkdir_p!(Path.join(dir, "hosted/acme"))
      File.rename!(origin, Path.join(dir, "hosted/acme/shop.git"))
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      {:ok, _} = clone_hosted(Path.join(dir, "shop"), %{"protocol" => "ssh"})
      assert %{"phase" => "failed", "error" => error, "repository" => found} = settled("shop")
      assert :ok = CloneUpgrade.run()

      # The user may have asked for SSH, which the version before did not keep.
      assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => "shop"})

      assert %{"phase" => "failed", "error" => ^error, "repository" => ^found} = settled("shop")
      assert SshHost.connections(host) == 2
    end

    test "understands what the workers from before it say", %{dir: dir} do
      # This process stands in for one, which goes on in the code it was started with.
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      server = Process.whereis(HalC2.ProjectClones)
      ids = ~w(done failed stopping)

      before = %{clones: clones_before(ids, dir), runs: runs_before(ids, dir)}
      assert :ok = CloneUpgrade.run(&Map.merge(&1, before))

      for id <- ids do
        send(server, {:clone_git, self(), id, %{pid: self()}, nil})
        progress = %{"stage" => "resolving", "percent" => 100, "detail" => nil}
        send(server, {:clone_progress, id, progress})
      end

      state = :sys.get_state(server)

      for id <- ids do
        assert %{"stage" => "resolving", "stalled" => false} = state.clones[id]
        assert {%{pid: _}, nil} = state.runs[id].git
        assert :erlang.read_timer(state.runs[id].stall) in 1..20_000
      end

      stop = Task.async(fn -> HalC2.ProjectClones.cancel(%{"projectId" => "stopping"}) end)
      assert_receive :clone_stop, 10_000
      send(server, {:clone_finished, self(), "stopping", {:error, "git clone stopped"}})
      assert {:ok, %{"applied" => true}} = Task.await(stop, HalC2.Test.Wait.ms())

      send(server, {:clone_finished, self(), "failed", {:error, "fatal: no"}})
      assert %{"phase" => "failed", "error" => "fatal: no"} = settled("failed")
      send(server, {:clone_finished, self(), "done", :ok})
      assert %{"phase" => "done", "percent" => 100} = settled("done")

      state = :sys.get_state(server)
      assert %{"phase" => "cancelled"} = state.clones["stopping"]
      assert for({_, %{stall: timer}} <- state.runs, timer != nil, do: timer) == []
      assert Process.whereis(HalC2.ProjectClones) == server
    end

    test "answers a cancel that was under way", %{dir: dir} do
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      server = Process.whereis(HalC2.ProjectClones)

      before = %{clones: clones_before(["shop"], dir), runs: runs_before(["shop"], dir)}
      assert :ok = CloneUpgrade.run(&Map.merge(&1, before))

      stop = Task.async(fn -> HalC2.ProjectClones.cancel(%{"projectId" => "shop"}) end)
      assert_receive :clone_stop, 10_000
      assert :ok = CloneUpgrade.run()

      send(server, {:clone_finished, self(), "shop", {:error, "git clone stopped"}})
      assert {:ok, %{"applied" => true}} = Task.await(stop, HalC2.Test.Wait.ms())
      assert [%{"phase" => "cancelled", "stalled" => false}] = clones()
      assert Process.whereis(HalC2.ProjectClones) == server
    end

    test "shows and keeps its clones as it does new ones, and an upgrade after it changes nothing",
         %{origin: origin, dir: dir} do
      gates(origin)
      {:ok, _} = start("before", origin, Path.join(dir, "before"))
      before = CloneGate.await("before")
      assert :ok = CloneUpgrade.run()
      {:ok, _} = start("after", origin, Path.join(dir, "after"))
      later = CloneGate.await("after")

      state = :sys.get_state(HalC2.ProjectClones)
      keys = fn clones, of -> clones |> of.() |> Map.keys() |> Enum.sort() end
      for of <- [& &1["before"], & &1["after"]], do: assert(of.(state.clones)["stalled"] == false)
      assert keys.(state.clones, & &1["before"]) == keys.(state.clones, & &1["after"])
      assert keys.(state.runs, & &1["before"]) == keys.(state.runs, & &1["after"])

      assert keys.(state.runs, & &1["before"].clone) == keys.(state.runs, & &1["after"].clone)

      assert HalC2.ProjectClones.code_change(nil, state, []) == {:ok, state}
      for gate <- [before, later], do: CloneGate.release(gate, "ok")
    end
  end

  # What the version before stall timers kept of running clones whose worker is this process.
  defp clones_before(ids, dir) do
    Map.new(ids, fn id ->
      {id,
       %{
         "projectId" => id,
         "remoteUrl" => "https://example.com/#{id}.git",
         "destinationPath" => Path.join(dir, id),
         "repository" => nil,
         "phase" => "running",
         "stage" => "connecting",
         "percent" => nil,
         "detail" => nil,
         "error" => nil,
         "startedAt" => "2026-09-23T00:00:00.000Z",
         "endedAt" => nil,
         "sequence" => 0
       }}
    end)
  end

  defp runs_before(ids, dir) do
    Map.new(ids, fn id ->
      dest = Path.join(dir, id)

      {id,
       %{
         url: "https://example.com/#{id}.git",
         dest: dest,
         real: dest,
         worker: self(),
         git: nil,
         removing: nil,
         waiters: []
       }}
    end)
  end

  defp clones, do: Map.values(:sys.get_state(HalC2.ProjectClones).clones)

  defp flush_clones do
    receive do
      {:hal_c2_project_clones, _, _} -> flush_clones()
    after
      0 -> :ok
    end
  end

  describe "a clone whose SSH key the host refuses" do
    @refused "git@gitlab.example.com: Permission denied (publickey)."

    setup %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "hosted/acme"))
      :ok
    end

    test "is cloned over HTTPS, at the address the host gives", %{origin: origin, dir: dir} do
      host = host(dir, @refused)
      File.rename!(origin, Path.join(dir, "hosted/acme/shop.git"))
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      dest = Path.join(dir, "shop")

      assert {:ok, %{"remoteUrl" => "git@gitlab.example.com:acme/shop.git"}} = clone_hosted(dest)
      assert %{"phase" => "done", "remoteUrl" => https} = settled("shop")
      assert https == SshHost.https_url("acme/shop")
      assert System.cmd("git", ~w(config remote.origin.url), cd: dest) == {https <> "\n", 0}
      assert File.read!(Path.join(dest, "README.md")) == "hello\n"
      assert SshHost.connections(host) == 1
    end

    test "says why both failed, and starts over from SSH on a retry", %{dir: dir} do
      host = host(dir, @refused)
      {:ok, []} = HalC2.ProjectClones.subscribe(self())
      {:ok, _} = clone_hosted(Path.join(dir, "shop"))

      assert %{"phase" => "failed", "error" => error} = settled("shop")
      assert [ssh, https] = String.split(error, "Cloning over HTTPS instead also failed: ")
      assert ssh =~ @refused
      assert https =~ "hosted/acme/shop"
      assert SshHost.connections(host) == 1

      assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => "shop"})
      assert %{"phase" => "failed", "error" => ^error} = settled("shop")
      assert SshHost.connections(host) == 2
    end

    test "stays on SSH when the user asked for it, on a retry too", %{origin: origin, dir: dir} do
      host = host(dir, @refused)
      File.rename!(origin, Path.join(dir, "hosted/acme/shop.git"))
      {:ok, []} = HalC2.ProjectClones.subscribe(self())

      for {id, input} <- [
            {"chosen", %{"protocol" => "ssh"}},
            {"pasted", %{"remoteUrl" => SshHost.ssh_url("acme/shop"), "repository" => nil}}
          ] do
        {:ok, _} = clone_hosted(Path.join(dir, id), input)
        assert %{"phase" => "failed", "error" => error} = settled(id)
        assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => id})
        assert %{"phase" => "failed", "error" => ^error, "remoteUrl" => url} = settled(id)
        assert url == SshHost.ssh_url("acme/shop")
        refute error =~ "Cloning over HTTPS"
      end

      assert SshHost.connections(host) == 4
    end

    test "is not cloned over HTTPS for anything but a refused key", %{origin: origin, dir: dir} do
      File.rename!(origin, Path.join(dir, "hosted/acme/shop.git"))
      {:ok, []} = HalC2.ProjectClones.subscribe(self())

      for {said, i} <- Enum.with_index(not_a_refused_key()) do
        host(dir, said)
        id = "shop-#{i}"
        {:ok, _} = clone_hosted(Path.join(dir, id))
        assert %{"phase" => "failed", "error" => error} = settled(id)
        refute error =~ "Cloning over HTTPS"
        assert File.ls!(Path.join(dir, id)) == []

        assert {:error, %{"detail" => detail}} =
                 HalC2.SourceControl.clone(%{
                   "provider" => "gitlab",
                   "repository" => "acme/shop",
                   "destinationPath" => Path.join(dir, "waited")
                 })

        refute detail =~ "Cloning over HTTPS"
        refute File.exists?(Path.join(dir, "waited"))
      end
    end

    test "is cloned over HTTPS too when the caller waits for it", %{origin: origin, dir: dir} do
      host = host(dir, @refused)
      dest = Path.join(dir, "shop")

      input = %{
        "provider" => "gitlab",
        "repository" => "acme/shop",
        "destinationPath" => dest
      }

      assert {:error, %{"detail" => detail}} = HalC2.SourceControl.clone(input)
      assert detail =~ @refused
      assert detail =~ "Cloning over HTTPS instead also failed: "
      refute File.exists?(dest)

      File.rename!(origin, Path.join(dir, "hosted/acme/shop.git"))
      assert {:ok, %{"remoteUrl" => https}} = HalC2.SourceControl.clone(input)
      assert https == SshHost.https_url("acme/shop")
      assert File.read!(Path.join(dest, "README.md")) == "hello\n"
      assert SshHost.connections(host) == 2

      File.rm_rf!(dest)
      assert {:error, _} = HalC2.SourceControl.clone(Map.put(input, "protocol", "ssh"))
      refute File.exists?(dest)
    end

    test "is never sent to an address that is not the host's own over HTTPS" do
      found = %{"url" => "https://h.example/a/b", "sshUrl" => "git@h.example:a/b.git"}
      ssh = found["sshUrl"]
      assert HttpsInstead.address(%{}, ssh, found) == found["url"]
      assert HttpsInstead.address(%{"protocol" => "auto"}, ssh, found) == found["url"]
      assert HttpsInstead.address(%{"protocol" => "ssh"}, ssh, found) == nil
      assert HttpsInstead.address(%{}, found["url"], found) == nil
      assert HttpsInstead.address(%{}, ssh, nil) == nil

      assert HttpsInstead.address(%{}, ssh, %{found | "url" => "http://h.example/a/b"}) == nil
      assert HttpsInstead.address(%{}, ssh, %{found | "url" => nil}) == nil
    end

    test "is told by ssh's words, not the server's" do
      assert HttpsInstead.refused_key?([
               @refused,
               "fatal: Could not read from remote repository."
             ])

      assert HttpsInstead.refused_key?([
               "me@h: Permission denied (gssapi-with-mic,publickey,password)."
             ])

      for said <- not_a_refused_key(),
          do: refute(HttpsInstead.refused_key?(String.split(said, "\n")), said)
    end
  end

  # What SSH prints when a clone fails, but not because the host refused the key.
  defp not_a_refused_key do
    [
      "Host key verification failed.",
      """
      @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
      @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
      @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
      IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
      Someone could be eavesdropping on you right now (man-in-the-middle attack)!
      It is also possible that a host key has just been changed.
      The fingerprint for the ED25519 key sent by the remote host is
      SHA256:x.
      Please contact your system administrator.
      Add correct host key in /home/sam/.ssh/known_hosts to get rid of this message.
      Offending ED25519 key in /home/sam/.ssh/known_hosts:1
      Password authentication is disabled to avoid man-in-the-middle attacks.
      #{@refused}\
      """,
      "ssh: Could not resolve hostname gitlab.example.com: Name or service not known",
      "ssh: connect to host gitlab.example.com port 22: Connection timed out",
      "ERROR: Repository not found.",
      "remote: Permission denied (publickey).",
      "me@gitlab.example.com: Permission denied (password)."
    ]
  end

  # The host `HalC2.Test.SshHost`, whose HTTPS addresses lead into the folder "hosted".
  defp host(dir, said) do
    host = SshHost.write(Path.join(dir, "host"), said, Path.join(dir, "hosted") <> "/")
    env(:glab_command, host.glab)
    env(:gh_command, host.gh)
    on_exit(CloneGate.git_config(host.config))
    host
  end

  defp clone_hosted(dest, input \\ %{}) do
    %{
      "projectId" => Path.basename(dest),
      "title" => "shop",
      "createdAt" => "2026-09-23T00:00:00.000Z",
      "provider" => "gitlab",
      "repository" => "acme/shop",
      "destinationPath" => dest
    }
    |> Map.merge(input)
    |> Map.reject(fn {_, value} -> value == nil end)
    |> HalC2.ProjectClones.start()
  end

  # The clone once it is over, from the changes that came since this was last asked.
  defp settled(id) do
    receive do
      {:hal_c2_project_clones, _, clones} ->
        clone = Enum.find(clones, &(&1["projectId"] == id))
        if clone && clone["phase"] in ["done", "failed"], do: clone, else: settled(id)
    after
      10_000 -> flunk("the clone #{id} never ended")
    end
  end

  defp env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  test "a local remote is spelled out against the clone's parent folder", %{dir: dir} do
    dest = Path.join(dir, "shop")
    assert HalC2.ProjectClones.address("origin", dest) == Path.join(dir, "origin")
    assert HalC2.ProjectClones.address("./up/../origin/", dest) == Path.join(dir, "origin")
    assert HalC2.ProjectClones.address("/srv/origin", dest) == "/srv/origin"

    assert HalC2.ProjectClones.address("../origin", dest) ==
             Path.join(Path.dirname(dir), "origin")

    for url <- ["https://example.com/a.git", "git@example.com:a.git", "ext::cmd %S"],
        do: assert(HalC2.ProjectClones.address(url, dest) == url)
  end

  test "a clone from a relative local path is cancelled and its files taken away",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    gate = gated_clone(origin, "project-11", "./origin/", dest)

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.cancel(%{"projectId" => "project-11"})

    assert File.ls!(dest) == []
    assert File.exists?(Path.join(origin, ".git/config"))
    :gen_tcp.close(gate)

    assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => "project-11"})
  end

  test "a cancel leaves the files the user added while the clone ran",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    gate = gated_clone(origin, "project-12", origin, dest)
    File.write!(Path.join(dest, "mine.txt"), "the user's")
    File.mkdir_p!(Path.join(dest, "notes"))
    File.write!(Path.join(dest, "notes/todo.txt"), "the user's")

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.cancel(%{"projectId" => "project-12"})

    assert File.ls!(dest) |> Enum.sort() == ["mine.txt", "notes"]
    assert File.read!(Path.join(dest, "notes/todo.txt")) == "the user's"
    :gen_tcp.close(gate)

    # Not the clone's, so a retry is refused rather than cloned over them.
    assert {:error, "Destination path contains files that are not from the clone."} =
             HalC2.ProjectClones.retry(%{"projectId" => "project-12"})
  end

  test "a project being added is already blocked for threads", %{origin: origin, dir: dir} do
    # Its stream holds the project's creation, as when the MC is busy.
    stream = HalC2.Streams.ensure("project-13")
    :sys.suspend(stream)
    :erlang.trace(stream, true, [:receive])

    start =
      Task.async(fn ->
        HalC2.ProjectClones.start(%{
          "projectId" => "project-13",
          "title" => "Busy",
          "createdAt" => "2026-09-23T00:00:00.000Z",
          "remoteUrl" => origin,
          "destinationPath" => Path.join(dir, "busy")
        })
      end)

    assert_receive {:trace, ^stream, :receive, {:"$gen_call", _, _}}, 5_000

    assert {:error, "The repository is still being cloned."} =
             HalC2.ProjectClones.thread_block("project-13")

    :erlang.trace(stream, false, [:receive])
    :sys.resume(stream)
    assert {:ok, _} = Task.await(start)
  end

  test "a cancel kills what git started along with git", %{origin: origin, dir: dir} do
    # The filter leaves a process behind that holds git's pipes and never notices
    # git going, as a stuck helper would.
    dest = Path.join(dir, "shop")
    gate = gated_clone(origin, "project-14", origin, dest, &"#{&1} & exec sleep 120")

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.cancel(%{"projectId" => "project-14"})

    assert File.ls!(dest) == []
    :gen_tcp.close(gate)
  end

  # hal-c2/hal-c2#3700: git is reported as soon as it exits, whatever it left running.
  describe "a helper that outlives git" do
    test "keeps a cancelled clone's files, and its retry, until it ends",
         %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      gate = gated_clone(origin, "project-15", origin, dest)
      helper = CloneGate.leave_helper(gate, dest)
      wrote = File.ls!(dest)
      assert ".git" in wrote

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.cancel(%{"projectId" => "project-15"})

      # git and the gate in its group are gone; the helper is not, nor was it signalled.
      assert {:error, :closed} = :gen_tcp.recv(gate, 0, 5_000)
      assert File.ls!(dest) == wrote
      CloneGate.order(helper, "write #{dest}/.git/late")
      assert File.exists?(Path.join(dest, ".git/config"))

      assert {:error, error} = HalC2.ProjectClones.retry(%{"projectId" => "project-15"})
      assert error =~ "may still be writing to this folder (process #{helper.pid})"
      assert File.exists?(Path.join(dest, ".git/late"))

      CloneGate.end_helper(helper)

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.retry(%{"projectId" => "project-15"})

      gate = CloneGate.await("shop")
      refute File.exists?(Path.join(dest, ".git/late"))
      CloneGate.release(gate, "ok")
    end

    test "keeps a deleted project's files", %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      gate = gated_clone(origin, "project-17", origin, dest)
      helper = CloneGate.leave_helper(gate, dest)

      assert :ok = HalC2.ProjectClones.discard("project-17")
      assert File.exists?(Path.join(dest, ".git/config"))
      assert {:ok, []} = HalC2.ProjectClones.subscribe(self())
      CloneGate.end_helper(helper)
    end

    test "keeps a failed clone's files, its retry and its project's deletion included",
         %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      gate = gated_clone(origin, "project-18", origin, dest)
      helper = CloneGate.leave_helper(gate, dest)
      fail(gate, "project-18")

      assert {:error, error} = HalC2.ProjectClones.retry(%{"projectId" => "project-18"})
      assert error =~ "(process #{helper.pid})"
      assert :ok = HalC2.ProjectClones.discard("project-18")
      assert File.exists?(Path.join(dest, ".git/config"))
      CloneGate.end_helper(helper)
    end

    # As ssh's `ControlPersist` connection and git's credential cache do.
    test "holds up no cancelled clone when it works elsewhere", %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      helper = CloneGate.leave_helper(gated_clone(origin, "project-20", origin, dest), dir)

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.cancel(%{"projectId" => "project-20"})

      assert File.ls!(dest) == []

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.retry(%{"projectId" => "project-20"})

      CloneGate.release(CloneGate.await("shop"), "ok")
      CloneGate.end_helper(helper)
    end

    test "holds up no failed clone when it works elsewhere", %{origin: origin, dir: dir} do
      gate = gated_clone(origin, "project-22", origin, Path.join(dir, "shop"))
      helper = CloneGate.leave_helper(gate, dir)
      fail(gate, "project-22")

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.retry(%{"projectId" => "project-22"})

      CloneGate.release(CloneGate.await("shop"), "ok")
      CloneGate.end_helper(helper)
    end

    # As a gpg-agent that git's credential helper started does.
    test "holds up no cancelled clone when it cannot be read", %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      gated_clone(origin, "project-16", origin, dest)
      real = :sys.get_state(HalC2.ProjectClones).runs["project-16"].real
      {agent, pid} = unreadable([{"HAL_C2_CLONE_FOLDER", real}])

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.cancel(%{"projectId" => "project-16"})

      assert File.ls!(dest) == []

      assert {:ok, %{"applied" => true}} =
               HalC2.ProjectClones.retry(%{"projectId" => "project-16"})

      refute HalC2.Subprocess.Orphans.gone?(pid)
      CloneGate.release(CloneGate.await("shop"), "ok")
      kill(agent)
    end

    # A fetch that fails has git empty the folder, so nothing in it says a helper is there.
    test "keeps a new clone out of the folder of a forgotten or deleted project",
         %{origin: origin, dir: dir} do
      for {id, forget} <- [
            {"project-23", fn _ -> restart() end},
            {"project-24", &(:ok = HalC2.ProjectClones.discard(&1))}
          ] do
        dest = Path.join(dir, id)
        port = CloneGate.listen()
        on_exit(CloneGate.git_config(%{"protocol.ext.allow" => "always"}))
        url = CloneGate.transport_url(port, id, origin)
        assert {:ok, _} = start(id, url, dest)
        gate = CloneGate.await(id)
        helper = CloneGate.leave_helper(gate, dest)
        fail(gate, id)
        assert File.ls!(dest) == []
        forget.(id)

        # An agent's clone, and one of a client's that is its project's again.
        writing = "may still be writing to this folder (process #{helper.pid})"
        input = %{"remoteUrl" => origin, "destinationPath" => dest}
        assert {:error, %{"detail" => detail}} = HalC2.SourceControl.clone(input)
        assert detail =~ writing

        {:ok, _} =
          HalC2.Projects.mutate(%{
            "type" => "project.update",
            "projectId" => id,
            "trusted" => true
          })

        before = {stored(), phases()}
        assert {:error, error} = start("again", origin, dest)
        assert error =~ writing
        assert {stored(), phases()} == before
        assert HalC2.ProjectClones.thread_block(id) == :ok
        assert File.ls!(dest) == []
        CloneGate.order(helper, "write #{dest}/late")
        assert File.ls!(dest) == ["late"]
        File.rm!(Path.join(dest, "late"))

        CloneGate.end_helper(helper)
        {:ok, _} = HalC2.ProjectClones.subscribe(self())
        assert {:ok, %{"projectId" => ^id}} = start("again", origin, dest)

        assert_receive {:hal_c2_project_clones, _, [%{"projectId" => ^id, "phase" => "done"}]},
                       10_000

        :ok = HalC2.ProjectClones.discard(id)
      end
    end

    test "adds no project for a new clone it keeps out", %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      gate = gated_clone(origin, "gone", origin, dest)
      helper = CloneGate.leave_helper(gate, dest)
      fail(gate, "gone")
      {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "gone"})
      for name <- File.ls!(dest), do: File.rm_rf!(Path.join(dest, name))

      assert {:error, error} = start("again", origin, dest)
      assert error =~ "may still be writing to this folder (process #{helper.pid})"
      assert {stored(), phases()} == {[], []}
      CloneGate.end_helper(helper)
    end

    # What `docs/user/source-control.md` says of a cancel that left files.
    test "leaves a cancelled clone to be retried, not cloned anew, until its project goes",
         %{origin: origin, dir: dir} do
      dest = Path.join(dir, "shop")
      helper = CloneGate.leave_helper(gated_clone(origin, "first", origin, dest), dest)
      {:ok, %{"applied" => true}} = HalC2.ProjectClones.cancel(%{"projectId" => "first"})
      CloneGate.end_helper(helper)

      assert {:error, "A clone into this destination is already in progress."} =
               start("again", origin, dest)

      assert {:ok, %{"applied" => true}} = HalC2.ProjectClones.retry(%{"projectId" => "first"})
      CloneGate.release(CloneGate.await("shop"), "ok")
    end

    # An agent's clone, or a client's that waits for it (`HalC2.SourceControl.clone/2`).
    test "keeps the files of an untracked clone that failed", %{origin: origin, dir: dir} do
      dest = Path.join(dir, "untracked")
      gates(origin)
      input = %{"remoteUrl" => origin, "destinationPath" => dest}
      clone = Task.async(fn -> HalC2.SourceControl.clone(input) end)
      gate = CloneGate.await("untracked")
      helper = CloneGate.leave_helper(gate, dest)
      CloneGate.release(gate, "denied")

      assert {:error, _} = Task.await(clone, 20_000)
      assert File.exists?(Path.join(dest, ".git/config"))
      CloneGate.order(helper, "write #{dest}/late")

      assert {:error, %{"detail" => detail}} = HalC2.SourceControl.clone(input)
      assert detail =~ "may still be writing to this folder (process #{helper.pid})"
      assert File.exists?(Path.join(dest, "late"))
      CloneGate.end_helper(helper)
    end

    defp restart do
      :ok = stop_supervised(HalC2.ProjectClones)
      start_supervised!(HalC2.ProjectClones)
    end

    defp fail(gate, id) do
      {:ok, _} = HalC2.ProjectClones.subscribe(self())
      CloneGate.release(gate, "denied")

      assert_receive {:hal_c2_project_clones, _, [%{"projectId" => ^id, "phase" => "failed"}]},
                     10_000
    end
  end

  # As on macOS, and for a clone from before an upgrade, which names its folder to nobody.
  test "a cancel that cannot tell a helper removes the files", %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    unnamed = &"env -u HAL_C2_CLONE_FOLDER #{&1}"
    gate = gated_clone(origin, "project-19", origin, dest, unnamed)
    helper = CloneGate.leave_helper(gate, dest)

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.cancel(%{"projectId" => "project-19"})

    assert File.ls!(dest) == []

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.retry(%{"projectId" => "project-19"})

    CloneGate.release(CloneGate.await("shop"), "ok")
    CloneGate.end_helper(helper)
  end

  # No test can hold a killed git in the kernel, so the server is told a process that
  # works elsewhere and cannot be read is the clone's git, whose report is held back until
  # the stop times out.
  test "a git that was killed and never went keeps the files until it goes",
       %{origin: origin, dir: dir} do
    dest = Path.join(dir, "shop")
    gate = gated_clone(origin, "project-21", origin, dest)
    {stuck, pid} = unreadable([])
    %{git: {git, _}, worker: worker} = :sys.get_state(HalC2.ProjectClones).runs["project-21"]
    :ok = :sys.suspend(git.pid)
    group = HalC2.Subprocess.program_group(pid, nil)
    :sys.replace_state(HalC2.ProjectClones, &put_in(&1.runs["project-21"].git, {stuck, group}))

    cancel =
      Task.async(fn -> HalC2.ProjectClones.cancel(%{"projectId" => "project-21"}) end)

    # Stopped: git and its gate are gone.
    assert {:error, :closed} = :gen_tcp.recv(gate, 0, 5_000)
    send(HalC2.ProjectClones, {:stop_timeout, "project-21", worker})
    assert {:ok, %{"applied" => true}} = Task.await(cancel, HalC2.Test.Wait.ms())
    assert File.exists?(Path.join(dest, ".git/config"))

    assert {:error, error} = HalC2.ProjectClones.retry(%{"projectId" => "project-21"})
    assert error =~ "(process #{pid})"

    kill(stuck)

    assert {:ok, %{"applied" => true}} =
             HalC2.ProjectClones.retry(%{"projectId" => "project-21"})

    CloneGate.release(CloneGate.await("shop"), "ok")
  end

  # A process working in `/` that protects its memory (PR_SET_DUMPABLE 0), as gpg-agent
  # and ssh-agent do. It ends with its stdin, so with this test too.
  defp unreadable(env) do
    script =
      "import ctypes, sys; ctypes.CDLL(None).prctl(4, 0, 0, 0, 0); " <>
        "print('hidden', flush=True); sys.stdin.read()"

    {:ok, proc} = Exile.Process.start_link(["python3", "-c", script], cd: "/", env: env)
    assert {:ok, "hidden\n"} = Exile.Process.read(proc)
    {:ok, pid} = Exile.Process.os_pid(proc)
    assert {:error, :eacces} = File.read("/proc/#{pid}/environ")
    {proc, pid}
  end

  defp kill(proc) do
    exit_ref = proc.exit_ref
    Exile.Process.kill(proc, :sigkill)
    assert_receive {^exit_ref, _status}, 5_000
  end

  # hal-c2/hal-c2#3399: a stop killed git's group by its id, which could be another
  # program's once git was reaped. The handle here is git's in all but its id, which a
  # stranger's group has: the stranger is left alone, and git still running is killed.
  # A pid comes round again only after every other one has, so the stranger starts ticks
  # after git: one of git's tick would look like git's own leader.
  test "a stop leaves alone a group that is no longer git's" do
    {:ok, git} = Exile.Process.start_link(["sleep", "600"])
    {:ok, os_pid} = Exile.Process.os_pid(git)
    {mark, _} = HalC2.Subprocess.Orphans.new_mark()
    group = HalC2.Subprocess.program_group(os_pid, mark)
    past(group.seen)

    {:ok, stranger} =
      HalC2.Subprocess.start(["sh", "-c", "echo $$; while read l; do :; done"], scope: false)

    reader = stranger.reader
    assert_receive {:subprocess_lines, ^reader, [line]}, 5_000
    pid = line |> String.trim() |> String.to_integer()
    exit_ref = git.exit_ref

    HalC2.ProjectClones.kill({git, %{group | id: pid}})

    assert_receive {^exit_ref, _status}, 5_000
    refute HalC2.Subprocess.Orphans.gone?(pid)
    assert {:ok, _} = HalC2.Subprocess.stop(stranger)
  end

  defp past(started) do
    unless HalC2.Subprocess.Orphans.older?(started, HalC2.Subprocess.Orphans.stamp()),
      do: past(started)
  end

  # A project the user trusts at the folder `root`, which is made.
  defp project!(id, root) do
    File.mkdir_p!(root)

    {:ok, _} =
      HalC2.Projects.mutate(
        %{"type" => "project.create", "projectId" => id, "title" => id, "workspaceRoot" => root},
        trusted: true
      )
  end

  defp thread!(project, id) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "commandId" => "create-#{id}",
        "threadId" => id,
        "projectId" => project,
        "title" => id
      })

    HalC2.Streams.flush_shell(id)
  end

  defp stored, do: Enum.sort_by(HalC2.Projects.stored(), & &1["id"])
  defp phases, do: Enum.sort(:ets.tab2list(HalC2.ProjectClones))

  # What `mutation` of a project and `clone`, whose folder is that project's, are answered
  # when the clone was decided first and the project's stream takes the mutation first:
  # held, it gets the mutation and then the clone's update.
  defp overtaken(%{"projectId" => id} = mutation, clone) do
    clones = Process.whereis(HalC2.ProjectClones)
    stream = HalC2.Streams.ensure(id)
    :ok = :sys.suspend(stream)
    1 = :erlang.trace(stream, true, [:receive])
    mutation = Task.async(fn -> HalC2.Projects.mutate(mutation) end)
    assert_receive {:trace, ^stream, :receive, {:"$gen_call", _, _}}, 10_000
    clone = Task.async(clone)
    assert_receive {:trace, ^stream, :receive, {:"$gen_call", {^clones, _}, _}}, 10_000
    :erlang.trace(stream, false, [:receive])
    :ok = :sys.resume(stream)
    {Task.await(mutation), Task.await(clone)}
  end

  defp start(id, url, dest) do
    HalC2.ProjectClones.start(%{
      "projectId" => id,
      "title" => id,
      "createdAt" => "2026-09-23T00:00:00.000Z",
      "remoteUrl" => url,
      "destinationPath" => dest
    })
  end

  # Starts cloning `url` into `dest` as project `id`, held at the checkout of
  # README.md (a smudge filter gate, run as `filter.(gate)`); returns the gate.
  defp gated_clone(origin, id, url, dest, filter \\ & &1) do
    gates(origin, filter)
    File.mkdir_p!(dest)

    assert {:ok, _} =
             HalC2.ProjectClones.start(%{
               "projectId" => id,
               "title" => "Gated",
               "createdAt" => "2026-09-23T00:00:00.000Z",
               "remoteUrl" => url,
               "destinationPath" => dest
             })

    gate = CloneGate.await(Path.basename(dest))
    assert File.exists?(Path.join(dest, ".git/config"))
    gate
  end

  # Has every clone of `origin` hold at the checkout of README.md, at a gate named after
  # its folder.
  defp gates(origin, filter \\ & &1) do
    File.write!(Path.join(origin, ".gitattributes"), "README.md filter=gate\n")
    {_, 0} = System.cmd("git", ~w(add .gitattributes), cd: origin)
    {_, 0} = System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q -m gate), cd: origin)
    port = CloneGate.listen()

    on_exit(
      CloneGate.git_config(%{
        "filter.gate.smudge" => filter.(CloneGate.smudge(port, "@cwd")),
        "filter.gate.required" => "true"
      })
    )
  end

  describe "taking a clone's files away" do
    setup %{origin: origin, dir: dir} do
      File.mkdir_p!(Path.join(origin, "src/lib"))
      File.write!(Path.join(origin, "src/lib/util.txt"), "util\n")
      {_, 0} = System.cmd("git", ~w(add -A), cd: origin)

      {_, 0} =
        System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q -m second), cd: origin)

      dest = Path.join(dir, "shop")
      {_, 0} = System.cmd("git", ["clone", "-q", "--", origin, dest], stderr_to_stdout: true)
      File.write!(Path.join(dest, "mine.txt"), "the user's")
      File.mkdir_p!(Path.join(dest, "src/notes"))
      File.write!(Path.join(dest, "src/notes/todo.txt"), "the user's")
      %{dest: dest, run: %{dest: dest, real: HalC2.ProjectClones.canonical(dest), url: origin}}
    end

    test "takes only what git wrote", %{dest: dest, run: run} do
      assert HalC2.ProjectClones.remove_checkout(run) == :ok
      assert File.ls!(dest) |> Enum.sort() == ["mine.txt", "src"]
      assert File.ls!(Path.join(dest, "src")) == ["notes"]
      assert File.read!(Path.join(dest, "src/notes/todo.txt")) == "the user's"
    end

    test "leaves a repository that is not the clone's", %{dest: dest, run: run} do
      assert HalC2.ProjectClones.remove_checkout(%{run | url: "https://example.com/other.git"}) ==
               :refused

      assert File.exists?(Path.join(dest, ".git/config"))
      assert File.exists?(Path.join(dest, "README.md"))
    end

    test "leaves a folder that holds another project", %{dest: dest, run: run} do
      inner = Path.join(dest, "src/notes")

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "notes",
          "title" => "Notes",
          "workspaceRoot" => inner
        })

      assert HalC2.ProjectClones.remove_checkout(run) == :refused
      assert File.exists?(Path.join(dest, "README.md"))
    end

    test "leaves a folder that became a link to somewhere else", %{dir: dir, dest: dest, run: run} do
      moved = Path.join(dir, "moved")
      File.rename!(dest, moved)
      File.ln_s!(moved, dest)

      assert HalC2.ProjectClones.remove_checkout(run) == :refused
      assert File.exists?(Path.join(moved, ".git/config"))
    end

    test "leaves the root, the home folder and paths not spelled out", %{run: run} do
      for dest <- ["/", System.user_home!(), Path.dirname(System.user_home!()), "shop", "/a/../b"] do
        assert HalC2.ProjectClones.remove_checkout(%{run | dest: dest, real: dest}) == :refused
      end
    end
  end
end

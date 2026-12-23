defmodule HalC2.ProjectClonesTest do
  use ExUnit.Case, async: false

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

  # hal-c2#3112
  test "a token in the address's query reaches git and no client", %{origin: origin, dir: dir} do
    # The host's address leads to `origin`, under a name that keeps the query.
    hosted = Path.join(dir, "hosted")
    File.mkdir_p!(Path.join(hosted, "acme"))
    File.rename!(origin, Path.join(hosted, "acme/shop.git?private_token=s3cret"))

    on_exit(
      HalC2.Test.CloneGate.git_config(%{"url.#{hosted}/.insteadOf" => "https://example.com/"})
    )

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

  # Starts cloning `url` into `dest` as project `id`, held at the checkout of
  # README.md (a smudge filter gate, run as `filter.(gate)`); returns the gate.
  defp gated_clone(origin, id, url, dest, filter \\ & &1) do
    File.write!(Path.join(origin, ".gitattributes"), "README.md filter=gate\n")
    {_, 0} = System.cmd("git", ~w(add .gitattributes), cd: origin)
    {_, 0} = System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q -m gate), cd: origin)
    port = HalC2.Test.CloneGate.listen()

    on_exit(
      HalC2.Test.CloneGate.git_config(%{
        "filter.gate.smudge" => filter.(HalC2.Test.CloneGate.smudge(port, "@cwd")),
        "filter.gate.required" => "true"
      })
    )

    File.mkdir_p!(dest)

    assert {:ok, _} =
             HalC2.ProjectClones.start(%{
               "projectId" => id,
               "title" => "Gated",
               "createdAt" => "2026-09-23T00:00:00.000Z",
               "remoteUrl" => url,
               "destinationPath" => dest
             })

    gate = HalC2.Test.CloneGate.await(Path.basename(dest))
    assert File.exists?(Path.join(dest, ".git/config"))
    gate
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

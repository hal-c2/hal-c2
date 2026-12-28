defmodule HalC2.AutoPullTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry})

    origin = Path.join(dir, "origin.git")
    other = Path.join(dir, "other")
    repo = Path.join(dir, "repo")
    git(dir, ~w(init -q --bare -b main) ++ [origin])
    git(dir, ["clone", "-q", origin, other])
    commit(other, "first")
    git(other, ~w(push -q origin main))
    git(dir, ["clone", "-q", origin, repo])
    # Someone else pushes after this checkout was made.
    commit(other, "second")
    git(other, ~w(push -q origin main))

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "Repo",
        "workspaceRoot" => repo
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()
    %{repo: repo}
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  defp commit(cwd, message) do
    File.write!(Path.join(cwd, "#{message}.txt"), message)
    git(cwd, ~w(add .))
    git(cwd, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", message])
  end

  # Someone pushes a file that needs a filter, which `refuse_filter/1` makes fail in a checkout.
  defp push_filtered(dir) do
    other = Path.join(dir, "other")
    File.write!(Path.join(other, ".gitattributes"), "z.txt filter=broken\n")
    File.write!(Path.join(other, "z.txt"), "z")
    commit(other, "third")
    git(other, ~w(push -q origin main))
  end

  defp refuse_filter(repo) do
    for {key, value} <- [smudge: "false", clean: "cat", required: "true"],
        do: git(repo, ["config", "filter.broken.#{key}", value])
  end

  defp head_message(repo) do
    {out, 0} = System.cmd("git", ~w(log -1 --format=%s), cd: repo)
    String.trim(out)
  end

  test "a project that asks for it is pulled at boot; others are left alone", %{repo: repo} do
    :ok = HalC2.Projects.auto_pull()
    assert head_message(repo) == "first"

    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"projectSettingsOverrides" => %{"p1" => %{"defaultAutoPull" => true}}},
        version
      )

    # Local changes keep the checkout as it is.
    File.write!(Path.join(repo, "first.txt"), "edited")
    :ok = HalC2.Projects.auto_pull()
    assert head_message(repo) == "first"

    git(repo, ~w(checkout -q -- first.txt))
    :ok = HalC2.Projects.auto_pull()
    assert head_message(repo) == "second"
  end

  test "an MC without automatic actions pulls nothing at boot", %{repo: repo} do
    Application.put_env(:hal_c2, :auto_actions, false)
    on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"projectSettingsOverrides" => %{"p1" => %{"defaultAutoPull" => true}}},
        version
      )

    :ok = HalC2.Projects.auto_pull()
    assert head_message(repo) == "first"
  end

  # Upstream #19686. Git writes the files it can before the one its filter refuses, and
  # leaves HEAD where it was: only a fresh read shows what the pull left behind.
  test "a boot pull that fails part-way has the checkout's watcher read it again", %{
    repo: repo,
    tmp_dir: dir
  } do
    start_supervised!({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    {_, version} = HalC2.Settings.get()

    # No timed fetch: it would read the checkout whether or not the pull asked.
    {:ok, _} =
      HalC2.Settings.put(
        %{
          "projectSettingsOverrides" => %{"p1" => %{"defaultAutoPull" => true}},
          "backgroundActivity" => %{"profile" => "battery-saver"}
        },
        version
      )

    push_filtered(dir)
    refuse_filter(repo)

    assert %{"local" => %{"hasWorkingTreeChanges" => false}} =
             HalC2.Vcs.Watch.subscribe(repo, self())

    # The watcher's own first reads end here, so what follows is what the pull asked for.
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    HalC2.Test.VcsWatch.settle(watch)

    log = ExUnit.CaptureLog.capture_log(fn -> :ok = HalC2.Projects.auto_pull() end)
    assert log =~ "automatic pull of #{repo} failed"
    assert head_message(repo) == "first"

    # The reads the pull asked for end here.
    HalC2.Test.VcsWatch.settle(watch)
    assert_received {:hal_c2_vcs, ^repo, %{"local" => %{"hasWorkingTreeChanges" => true} = local}}

    assert "second.txt" in Enum.map(local["workingTree"]["files"], & &1["path"])
  end

  # Projects are read in no order of theirs, so both fail: the second is tried whichever it is.
  test "a pull that fails at boot does not keep another project from being pulled", %{
    repo: repo,
    tmp_dir: dir
  } do
    second = Path.join(dir, "second")
    git(dir, ["clone", "-q", Path.join(dir, "origin.git"), second])
    git(second, ~w(reset -q --hard HEAD~1))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p2",
        "title" => "Second",
        "workspaceRoot" => second
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p2", _}]}}, HalC2.Test.Wait.ms()
    {_, version} = HalC2.Settings.get()
    on = %{"defaultAutoPull" => true}

    {:ok, _} =
      HalC2.Settings.put(%{"projectSettingsOverrides" => %{"p1" => on, "p2" => on}}, version)

    push_filtered(dir)
    for root <- [repo, second], do: refuse_filter(root)
    log = ExUnit.CaptureLog.capture_log(fn -> :ok = HalC2.Projects.auto_pull() end)
    for root <- [repo, second], do: assert(log =~ "automatic pull of #{root} failed")
  end

  # The watcher's fetch pulls with a checkout's time limit (hal-c2#3394): a pull whose git
  # hangs is stopped, with what git started, and logged as failed.
  @tag timeout: 20_000
  test "a watcher's automatic pull whose git hangs is stopped and logged", %{
    repo: repo,
    tmp_dir: dir
  } do
    start_supervised!({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"projectSettingsOverrides" => %{"p1" => %{"defaultAutoPull" => true}}},
        version
      )

    git = Path.join(dir, "git-blocks")
    fifo = git <> ".fifo"
    {_, 0} = System.cmd("mkfifo", [fifo])

    File.write!(git, """
    #!/bin/sh
    case "$*" in *"pull --ff-only"*) read x < "$0.fifo" & echo $! > "$0.child"; wait; exit 1;; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    Application.put_env(:hal_c2, :worktree_timeout, 500)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :git_command)
      Application.delete_env(:hal_c2, :worktree_timeout)
      System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", fifo])
    end)

    assert %{"_tag" => "snapshot"} = HalC2.Vcs.Watch.subscribe(repo, self())
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        HalC2.Test.VcsWatch.settle(watch)
        send(watch, :fetch)
        HalC2.Test.VcsWatch.settle(watch)
      end)

    assert log =~ "automatic pull of #{repo} failed"
    assert log =~ "git pull timed out after 500 ms"
    child = String.trim(File.read!(git <> ".child"))
    refute match?({_, 0}, System.cmd("sh", ["-c", ~s(kill -0 "$1" 2>/dev/null), "sh", child]))
    assert head_message(repo) == "first"
  end
end

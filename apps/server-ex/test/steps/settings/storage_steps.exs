defmodule HalC2.Steps.Settings.Storage do
  @moduledoc """
  Steps for `features/settings/storage.feature`: the MC's storage sweep
  (`HalC2.StorageCleanup`) against real worktrees of the scenario's project. Merged
  pull requests come from the fake `gh` (`test/support/fake_gh.py`); the
  project gets an `origin` on "github.com" so the MC asks it.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)

  # --- rules -------------------------------------------------------------------------

  step ~r/^the user turned on deleting (?<rule>worktrees of deleted threads|worktrees idle for \d+ days|worktrees of threads settled for \d+ days|merged worktrees|unchanged worktrees)(?: only)?$/,
       %{args: [rule]} = context do
    rules =
      case rule do
        "worktrees of deleted threads" ->
          %{"worktreeOnDelete" => true}

        "worktrees of threads settled for " <> days ->
          %{
            "worktreeSettledAfterDays" =>
              days |> String.trim_trailing(" days") |> String.to_integer()
          }

        "merged worktrees" ->
          %{"worktreeOnMerge" => true}

        "unchanged worktrees" ->
          %{"worktreeUnchanged" => true}

        "worktrees idle for " <> days ->
          %{"worktreeAfterDays" => days |> String.trim_trailing(" days") |> String.to_integer()}
      end

    World.update_settings(context, %{"storageCleanup" => rules})
  end

  step ~r/^the user turned on deleting (?<files>browser captures|rotated logs) after (?<days>\d+) days$/,
       %{args: [files, days]} = context do
    days = String.to_integer(days)

    case files do
      "browser captures" ->
        World.update_settings(context, %{
          "storageCleanup" => %{"browserArtifactsAfterDays" => days}
        })

      "rotated logs" ->
        # An MC that has run a while has rotated logs, some of them old.
        context
        |> World.update_settings(%{"storageCleanup" => %{"logsAfterDays" => days}})
        |> Map.put(:logs, logs(context, days))
    end
  end

  # --- worktrees ---------------------------------------------------------------------

  step "a thread's worktree has a merged pull request", context do
    merged_worktree(context, "merged work")
  end

  # Settled a day ago: the unchanged rule waits for settlement or archive (upstream #35941).
  step "a thread's worktree has no commits beyond the default branch", context do
    context
    |> origin()
    |> World.worktree_thread("unchanged work")
    |> World.patch_thread("unchanged work", %{
      "createdAt" => World.iso_from_now(-World.days(2)),
      "settledAt" => World.iso_from_now(-World.days(1))
    })
  end

  step ~r/^an idle thread's worktree (?<condition>has uncommitted changes|has an open terminal|is shared with another thread|is checked out on a different branch|holds ignored files besides node_modules)$/,
       %{args: [condition]} = context do
    context = idle_worktree(context, "idle work")
    %{path: path, branch: branch} = context.worktree

    case condition do
      "has uncommitted changes" ->
        File.write!(Path.join(path, "README.md"), "changed\n")

      "has an open terminal" ->
        World.open_terminal(World.thread_id(context, "idle work"), path)

      "is shared with another thread" ->
        World.worktree_thread(context, "sharing work", nil, %{
          "branch" => branch,
          "worktreePath" => path,
          "createdAt" => World.iso_from_now(-World.days(9))
        })

      "is checked out on a different branch" ->
        World.git!(path, ~w(checkout -q -b other))

      "holds ignored files besides node_modules" ->
        File.write!(Path.join(path, ".gitignore"), ".env\nnode_modules/\n")
        World.git!(path, ~w(add .gitignore))
        World.git!(path, ~w(commit -q -m ignore))
        File.mkdir_p!(Path.join(path, "node_modules/left-pad"))
        File.write!(Path.join(path, ".env"), "SECRET=1\n")
    end

    context
  end

  # "the default" sets nothing, so the scenario sees what an untouched install keeps.
  step ~r/^"Keep worktrees with local changes" is set to "(?<choice>[^"]+)"(?<default>, the default)?$/,
       %{args: [choice | default]} = context do
    keep_when =
      case choice do
        "Any local files" -> "any-local-files"
        "Uncommitted changes" -> "uncommitted-changes"
        "Edited tracked files" -> "tracked-changes"
        # A typo, or a choice a newer client offers.
        "One this MC does not know" -> "keep-newer"
      end

    if (List.first(default) || "") == "" do
      World.update_settings(context, %{"storageCleanup" => %{"worktreeKeepWhen" => keep_when}})
    else
      {settings, _} = HalC2.Settings.get()
      refute Map.has_key?(settings["storageCleanup"] || %{}, "worktreeKeepWhen")
      assert HalC2.StorageCleanup.rules(settings, nil)["worktreeKeepWhen"] == keep_when
      context
    end
  end

  step ~r/^an idle thread's worktree has (?<changes>only an ignored "\.env" file|only "node_modules"|an untracked file|an edited tracked file|a repository with unpushed commits in an ignored folder)$/,
       %{args: [changes]} = context do
    context = idle_worktree(context, "idle work")
    path = context.worktree.path

    if String.starts_with?(changes, "only") or String.starts_with?(changes, "a repository") do
      File.write!(Path.join(path, ".gitignore"), ".env\nnode_modules/\ndeps/\n")
      World.git!(path, ~w(add .gitignore))
      World.git!(path, ~w(commit -q -m ignore))
    end

    case changes do
      ~s(only an ignored ".env" file) ->
        File.write!(Path.join(path, ".env"), "SECRET=1\n")
        Map.put(context, :expected_reason, "Has ignored files (.env)")

      ~s(only "node_modules") ->
        File.mkdir_p!(Path.join(path, "node_modules/left-pad"))
        File.write!(Path.join(path, "node_modules/left-pad/index.js"), "module.exports = 1\n")
        context

      "an untracked file" ->
        File.write!(Path.join(path, "notes.txt"), "draft\n")
        Map.put(context, :expected_reason, "Has uncommitted changes (1 file)")

      "an edited tracked file" ->
        File.write!(Path.join(path, "README.md"), "changed\n")
        Map.put(context, :expected_reason, "Has uncommitted changes (1 file)")

      # A library checked out by hand, with a commit that exists nowhere else.
      "a repository with unpushed commits in an ignored folder" ->
        nested = Path.join(path, "deps/lib")
        File.mkdir_p!(nested)
        World.git!(nested, ~w(init -q))
        File.write!(Path.join(nested, "fix.txt"), "unpushed\n")
        World.git!(nested, ~w(add fix.txt))
        World.git!(nested, ~w(commit -q -m fix))
        Map.put(context, :expected_reason, "Has a nested repository (deps/lib/)")
    end
  end

  # The sweep's `:removing` stage holds the worktree's lease after every look but the
  # last; the agent's change lands there.
  step ~r/^the agent (?<change>edits a tracked file|adds an untracked file|adds an ignored "\.env" file) just as the sweep removes the worktree$/,
       %{args: [change]} = context do
    {file, content, reason} =
      case change do
        "edits a tracked file" -> {"README.md", "changed\n", "Has uncommitted changes (1 file)"}
        "adds an untracked file" -> {"notes.txt", "draft\n", "Has uncommitted changes (1 file)"}
        ~s(adds an ignored ".env" file) -> {".env", "SECRET=1\n", "Has ignored files (.env)"}
      end

    path = context.worktree.path
    hook = {__MODULE__, :write_at, [Path.join(path, file), content]}
    World.put_app_env(:storage_cleanup_hook, hook)
    files = Map.put(files(path), Path.join(path, file), content)
    Map.merge(context, %{expected_reason: reason, files: files})
  end

  @doc false
  def write_at(file, content, :removing, _path), do: File.write!(file, content)
  def write_at(_file, _content, _stage, _path), do: :ok

  step "the worktree is kept with every file in it", context do
    assert kept_reason(context) == context.expected_reason
    assert files(context.worktree.path) == context.files
    context
  end

  # Every file in the worktree but Git's own, with what it holds.
  defp files(path) do
    for file <- Path.wildcard(Path.join(path, "**"), match_dot: true),
        File.regular?(file) and Path.basename(file) != ".git",
        into: %{},
        do: {file, File.read!(file)}
  end

  step "the thread keeps its branch so it can be checked out again", context do
    %{thread: title, path: path, branch: branch, root: root} = context.worktree
    thread = World.thread(context, title)
    assert thread["branch"] == branch
    assert thread["worktreePath"] == path

    assert {:ok, %{"worktree" => %{"path" => ^path}}} =
             HalC2.Vcs.create_worktree(%{"cwd" => root, "refName" => branch, "path" => path})

    assert World.git!(path, ~w(rev-parse --abbrev-ref HEAD)) == branch
    context
  end

  # --- a thread that becomes active mid-sweep ----------------------------------------

  step "a worktree about to be removed as idle", context do
    context
    |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
    |> idle_worktree("idle work")
  end

  # The sweep asks the terminal hub whether anything runs in the worktree before
  # its git checks; the scenario stands in for the hub and lets the user's
  # message land while the sweep waits on that answer.
  step "the user sends a message in its thread before removal", context do
    context = World.start_storage_cleanup(context)
    refute Process.whereis(HalC2.Terminal.Hub), "a real terminal hub is running"
    Process.register(self(), HalC2.Terminal.Hub)
    cleanup = Process.whereis(HalC2.StorageCleanup)
    task = Task.async(fn -> HalC2.StorageCleanup.sweep() end)

    send_message = fn ->
      World.add_message(context, "idle work", "user", "One more thing")
    end

    try do
      assert hub(task, cleanup, send_message, false), "the sweep never checked the worktree"
    after
      Process.unregister(HalC2.Terminal.Hub)
    end

    assert World.row(context, "idle work")["latestUserMessageAt"]
    context
  end

  defp hub(task, cleanup, send_message, sent?) do
    receive do
      {:"$gen_call", {pid, _} = from, :summaries} ->
        sent? = sent? or (pid == cleanup and (send_message.() && true))
        GenServer.reply(from, [])
        hub(task, cleanup, send_message, sent?)

      {ref, :ok} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        sent?
    after
      30_000 -> flunk("the sweep did not finish")
    end
  end

  # --- defaults and changes ----------------------------------------------------------

  # Worktrees and files every rule would remove, on an MC whose settings were
  # never touched.
  step "a fresh MC", context do
    context = origin(context)

    {context, worktrees} =
      Enum.reduce(
        [
          &deleted_worktree(&1, "deleted work"),
          &World.worktree_thread(&1, "unchanged work"),
          &idle_worktree(&1, "idle work", 400),
          &merged_worktree(&1, "merged work")
        ],
        {context, []},
        fn make, {context, paths} ->
          context = make.(context)
          {context, [context.worktree.path | paths]}
        end
      )

    files = [capture(context, 400) | logs(context, 1).old]
    Map.put(context, :removables, worktrees ++ files)
  end

  step "nothing is removed", context do
    rules = HalC2.StorageCleanup.rules(HalC2.Settings.settings(), World.project(context).id)
    # What keeps a worktree is not a removal rule.
    {"any-local-files", rules} = Map.pop(rules, "worktreeKeepWhen")
    assert Enum.all?(rules, fn {_rule, on} -> on in [nil, false] end)

    assert get_in(HalC2.Settings.settings(), ["storageCleanup", "browserArtifactsAfterDays"]) ==
             nil

    assert get_in(HalC2.Settings.settings(), ["storageCleanup", "logsAfterDays"]) == nil

    for path <- context.removables, do: assert(File.exists?(path), "#{path} was removed")
    context
  end

  step "an old worktree that no rule covers", context do
    context = context |> idle_worktree("idle work", 30) |> World.sweep_storage()
    assert File.dir?(context.worktree.path)
    context
  end

  step "the user turns on a rule that covers it", context do
    {{:ok, read}, context} = World.call(context, "hal-c2.readSettings")

    settings =
      World.deep_merge(read["settings"], %{"storageCleanup" => %{"worktreeAfterDays" => 7}})

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => read["version"]
      })

    assert {:ok, _} = reply
    context
  end

  # No hourly tick is scheduled in scenarios (`World.start_storage_cleanup/1`), so
  # the removal can only come from the settings change.
  step "the MC sweeps without waiting for the next hour", context do
    assert Application.get_env(:hal_c2, :storage_cleanup_first_ms) == nil
    _ = :sys.get_state(HalC2.StorageCleanup)
    refute File.exists?(context.worktree.path)
    context
  end

  # --- project overrides -------------------------------------------------------------

  step "worktree cleanup is off for the environment", context do
    off = %{
      "worktreeAfterDays" => nil,
      "worktreeOnMerge" => false,
      "worktreeOnDelete" => false,
      "worktreeUnchanged" => false
    }

    context =
      context
      |> World.update_settings(%{"storageCleanup" => off})
      |> World.create_project("web")
      |> merged_worktree("api work", "api")

    api = context.worktree.path
    context = merged_worktree(context, "web work", "web")
    Map.put(context, :merged, %{"api" => api, "web" => context.worktree.path})
  end

  step "project {string} turns on deleting merged worktrees", %{args: [project]} = context do
    id = World.project(context, project).id
    rules = %{"mode" => "custom", "rules" => %{"worktreeOnMerge" => true}}

    World.update_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"worktreeCleanup" => rules}}
    })
  end

  step "merged worktrees in {string} are removed", %{args: [project]} = context do
    refute File.exists?(context.merged[project])
    context
  end

  step "merged worktrees in other projects are kept", context do
    others = Map.drop(context.merged, ["api"])
    assert others != %{}
    for {_project, path} <- others, do: assert(File.dir?(path), "#{path} was removed")
    context
  end

  # --- browser captures and logs -----------------------------------------------------

  step "a capture from {int} days ago", %{args: [days]} = context do
    capture = capture(context, days)
    recent = capture(context, 1)

    {{:ok, %{"relativeUrl" => url}}, context} =
      World.call(context, "assets.createUrl", %{
        "resource" => %{"_tag" => "media-file", "threadId" => "thread-1", "path" => capture}
      })

    assert get(context, url) == 200
    Map.put(context, :capture, %{path: capture, recent: recent, url: url})
  end

  step "the capture is deleted", context do
    refute File.exists?(context.capture.path)
    assert File.exists?(context.capture.recent), "a newer capture was deleted too"
    context
  end

  step "its old link no longer opens", context do
    assert get(context, context.capture.url) == 404
    context
  end

  step "rotated logs older than {int} days are deleted", %{args: [_days]} = context do
    for path <- context.logs.old, do: refute(File.exists?(path), "#{path} was kept")
    assert File.exists?(context.logs.recent), "a newer rotated log was deleted"
    context
  end

  step "the current logs are kept", context do
    for path <- context.logs.current, do: assert(File.exists?(path), "#{path} was deleted")
    context
  end

  # --- settled threads ---------------------------------------------------------------

  step "a thread settles and the MC sweeps storage within a minute", context do
    context
    |> World.worktree_thread("settled work")
    |> World.patch_thread("settled work", %{"settledAt" => World.iso_from_now(0)})
    |> World.sweep_storage()
  end

  step "the worktree is kept so the project's settle script can run in it", context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == "Settled moments ago"
    context
  end

  step "the next sweep after that minute removes it", context do
    past = World.iso_from_now(-61_000)

    context =
      context
      |> World.patch_thread("settled work", %{"settledAt" => past, "createdAt" => past})
      |> World.sweep_storage()

    assert %{"outcome" => "removed", "reason" => "Settled for 0 days"} = outcome(context)
    refute File.exists?(context.worktree.path)
    context
  end

  step "a thread was settled 3 days ago and its session has stopped", context do
    three_days_ago = World.iso_from_now(-World.days(3))

    context =
      context
      |> World.fake_codex()
      |> idle_worktree("settled work", 3)
      |> World.add_message("settled work", "user", "Fix the login bug", three_days_ago)
      |> World.add_message("settled work", "assistant", "Fixed it.", three_days_ago)
      |> World.patch_thread("settled work", %{"settledAt" => three_days_ago})

    assert Registry.count(HalC2.Codex.Registry) == 0
    context
  end

  step "the thread keeps its branch and its history", context do
    %{path: path, branch: branch} = context.worktree
    thread = World.thread(context, "settled work")
    assert thread["branch"] == branch
    assert thread["worktreePath"] == path

    id = World.thread_id(context, "settled work")

    texts =
      HalC2.Streams.ensure(id)
      |> HalC2.Streams.Server.state()
      |> HalC2.StreamState.list("message")
      |> Enum.map(& &1["text"])

    assert "Fix the login bug" in texts and "Fixed it." in texts
    context
  end

  step "the user sends the thread a new message", context do
    title = context.worktree.thread
    context = World.socket_message(context, title, "One more thing")
    World.await_run(context, title, &(&1["status"] == "completed"))
    context
  end

  step "its worktree is checked out again from the branch", context do
    %{path: path, branch: branch} = context.worktree
    assert File.dir?(path)
    assert World.git!(path, ~w(rev-parse --abbrev-ref HEAD)) == branch
    assert World.thread(context, context.worktree.thread)["worktreePath"] == path
    context
  end

  # --- the last look before removal --------------------------------------------------

  step "a worktree about to be removed is being measured", context do
    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
      |> idle_worktree("idle work")

    thread = World.thread_id(context, "idle work")
    World.put_app_env(:storage_cleanup_hook, {__MODULE__, :start_turn_at, [self(), thread]})
    context
  end

  step "its thread starts a turn before the measuring ends", context do
    context = World.sweep_storage(context)
    assert_received {:turn_started, :measuring}
    assert World.row(context, "idle work")["activeRunId"]
    assert kept_reason(context) == "Thread activity or shared worktree changed since check"
    context
  end

  @doc false
  # The sweep's `:measuring` stage: the thread's turn starts, its row committed before
  # the sweep goes on.
  def start_turn_at(test, thread, stage, _path) do
    if stage == :measuring do
      {id, run} = run(thread, "running", World.iso_from_now(0))
      {:ok, _} = HalC2.Streams.commit(thread, :thread, [{"run", id, %{"s" => run}}])
      :ok = HalC2.Streams.flush_shell(thread)
      send(test, {:turn_started, stage})
    end

    :ok
  end

  # The sweep is held where it is about to remove the folder, holding its lease, while
  # the terminal asks for that lease; the trace on the lease server is the receipt that
  # the terminal is waiting before the sweep goes on.
  step ~r/^a terminal is (?<action>opened|restarted) in that worktree while the sweep is removing it$/,
       %{args: [action]} = context do
    context = World.start_storage_cleanup(context)
    World.start_terminals()
    %{path: path, root: root} = context.worktree
    thread = World.thread_id(context, "idle work")

    # A terminal restarted into the worktree was running elsewhere (in the project).
    if action == "restarted", do: World.open_terminal(thread, root)

    # In the worktree's own git folder, which goes with it: gone once the sweep removed
    # it, whether or not the terminal then made the worktree again.
    {git_dir, 0} = System.cmd("git", ["-C", path, "rev-parse", "--absolute-git-dir"])
    marker = Path.join(String.trim(git_dir), "before-the-sweep")
    File.write!(marker, "")

    input = %{"threadId" => thread, "terminalId" => "term-1", "cwd" => path}
    World.put_app_env(:storage_cleanup_hook, {__MODULE__, :pause_at, [self(), :removing]})
    sweep = Task.async(fn -> HalC2.StorageCleanup.sweep() end)

    paused =
      receive do
        {:paused, :removing, pid} -> pid
      after
        30_000 -> flunk("the sweep never came to removing the worktree")
      end

    lease = Process.whereis(HalC2.WorkspaceLease)
    :erlang.trace(lease, true, [:receive])
    start = if action == "opened", do: :open, else: :restart
    terminal = Task.async(fn -> apply(HalC2.Terminal, start, [input]) end)
    terminal_pid = terminal.pid

    receive do
      {:trace, ^lease, :receive, {:"$gen_call", {^terminal_pid, _}, {:acquire, _}}} -> :ok
    after
      10_000 -> flunk("the terminal never asked for the worktree's lease")
    end

    :erlang.trace(lease, false, [:receive])
    assert HalC2.WorkspaceLease.held() == [real(path)]
    assert Task.yield(terminal, 0) == nil, "the terminal started while the sweep held the folder"
    send(paused, :go)
    assert :ok = Task.await(sweep, 30_000)

    Map.merge(context, %{
      terminal_start: Task.await(terminal, 30_000),
      swept_marker: marker
    })
  end

  @doc false
  def pause_at(test, wanted, stage, _path) do
    if stage == wanted do
      send(test, {:paused, stage, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end

    :ok
  end

  step "the sweep and the terminal's start run one after the other", context do
    refute File.exists?(context.swept_marker), "the sweep did not remove the worktree"
    # The start came after the whole removal, and made the thread's worktree again.
    assert {:ok, %{"status" => "running", "cwd" => cwd}} = context.terminal_start
    assert cwd == context.worktree.path
    assert File.regular?(Path.join(cwd, ".git"))
    context
  end

  step "the terminal is never started inside a folder that is being deleted", context do
    path = context.worktree.path

    # Linux calls a removed folder a process is still in "<path> (deleted)".
    {:ok, %{"pid" => shell}} = context.terminal_start
    assert File.read_link!("/proc/#{shell}/cwd") == real(path)
    context
  end

  # --- deleted threads ---------------------------------------------------------------

  step "a thread was deleted and its cleanup steps have not all finished", context do
    Mc.ensure(HalC2.Orchestration.Effects)
    context = World.worktree_thread(context, "deleted work")
    id = World.thread_id(context, "deleted work")
    World.put_app_env(:effects_hook, {__MODULE__, :hold_effect, [self(), id, "terminal.cleanup"]})
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
    World.await_row(id, & &1["deletedAt"])

    held =
      receive do
        {:effect_held, effect, pid} -> {effect, pid}
      after
        10_000 -> flunk("the deletion's terminal cleanup never ran")
      end

    Map.put(context, :held_effect, held)
  end

  @doc false
  def hold_effect(test, thread, type, :execute, %{"threadId" => thread, "type" => type} = record) do
    id = record["id"]
    send(test, {:effect_held, id, self()})

    receive do
      {:release_effect, ^id} -> :ok
    after
      30_000 -> :ok
    end
  end

  def hold_effect(_test, _thread, _type, _stage, _record), do: :ok

  step "a thread was deleted and one of its cleanup steps failed for good", context do
    Mc.ensure(HalC2.Orchestration.Effects)
    context = World.worktree_thread(context, "deleted work")
    id = World.thread_id(context, "deleted work")
    World.put_app_env(:effects_hook, {__MODULE__, :fail_effect, [id, "attachment.cleanup"]})
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
    World.await_row(id, & &1["deletedAt"])
    # Every try fails; the drain returns once the last one is recorded.
    :ok = HalC2.Orchestration.Effects.drain(id)

    assert [%{"type" => "attachment.cleanup", "status" => "failed"}] =
             HalC2.Orchestration.Effects.effects(id)

    context
  end

  @doc false
  def fail_effect(thread, type, :execute, %{"threadId" => thread, "type" => type}),
    do: raise("the attached files could not be removed")

  def fail_effect(_thread, _type, _stage, _record), do: :ok

  step "its worktree is kept", context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == "Thread deletion is still pending"
    context
  end

  step "the cleanup steps have finished and the MC sweeps storage again", context do
    {effect, pid} = context.held_effect
    send(pid, {:release_effect, effect})
    id = World.thread_id(context, "deleted work")
    :ok = HalC2.Orchestration.Effects.drain(id)

    assert Enum.all?(
             HalC2.Orchestration.Effects.effects(id),
             &(&1["status"] not in ["pending", "running"])
           )

    World.sweep_storage(context)
  end

  step "a deleted thread's worktree is set not to show untracked files in its status",
       context do
    context = deleted_worktree(context, "deleted work")
    World.git!(context.worktree.path, ~w(config status.showUntrackedFiles no))
    assert World.git!(context.worktree.path, ~w(status --porcelain)) == ""
    context
  end

  step "it holds an untracked file {string}", %{args: [name]} = context do
    File.write!(Path.join(context.worktree.path, name), "mine\n")
    assert World.git!(context.worktree.path, ~w(status --porcelain)) == ""
    Map.put(context, :untracked, name)
  end

  step "the worktree is kept with {string}", %{args: [name]} = context do
    assert File.read!(Path.join(context.worktree.path, name)) == "mine\n"
    assert kept_reason(context) == "Has uncommitted changes (1 file)"
    context
  end

  # --- a session stopping --------------------------------------------------------------

  # A provider runtime as `HalC2.Orchestration.release_session/2` finds and stops one.
  defmodule Session do
    @moduledoc false
    use GenServer, restart: :temporary

    def start_link(thread_id),
      do:
        GenServer.start_link(__MODULE__, thread_id,
          name: {:via, Registry, {HalC2.Codex.Registry, thread_id}}
        )

    @impl true
    def init(thread_id) do
      HalC2.StorageCleanup.watch_session(thread_id)
      {:ok, nil}
    end

    @impl true
    def handle_call(:release, _from, state), do: {:stop, :normal, :ok, state}
  end

  step ~r/^(?<state>no deleted thread's worktree was kept by the last sweep|the last sweep kept a deleted thread's worktree for its open session|the last sweep kept a deleted thread's worktree for its local changes, and the session ran in it|a thread was deleted and no sweep has finished since)$/,
       %{args: [state]} = context do
    context = World.start_storage_cleanup(context)
    open = &ExUnit.Callbacks.start_supervised!({Session, &1})

    deleted = fn context, ago ->
      context
      |> World.worktree_thread("deleted work")
      |> World.patch_thread("deleted work", %{"deletedAt" => World.iso_from_now(-ago)})
    end

    {context, title} =
      case state do
        "no deleted thread's worktree was kept by the last sweep" ->
          {context |> World.worktree_thread("live work") |> World.sweep_storage(), "live work"}

        "the last sweep kept a deleted thread's worktree for its open session" ->
          context = deleted.(context, World.days(1))
          open.(World.thread_id(context, "deleted work"))
          context = World.sweep_storage(context)
          assert kept_reason(context) == "Provider session is still open"
          {context, "deleted work"}

        "the last sweep kept a deleted thread's worktree for its local changes" <> _ ->
          context = deleted.(context, World.days(1))
          File.write!(Path.join(context.worktree.path, "README.md"), "changed\n")
          context = World.sweep_storage(context)
          assert kept_reason(context) == "Has uncommitted changes (1 file)"
          {context, "deleted work"}

        "a thread was deleted and no sweep has finished since" ->
          context = context |> World.worktree_thread("live work") |> World.sweep_storage()
          {deleted.(context, 0), "deleted work"}
      end

    id = World.thread_id(context, title)
    unless Registry.lookup(HalC2.Codex.Registry, id) != [], do: open.(id)
    Map.put(context, :stopping, id)
  end

  # A folder no thread uses goes into the report of any sweep that runs from here on.
  step "a thread's agent session stops", context do
    sentinel = managed(context, "sentinel")
    File.mkdir_p!(sentinel)
    File.touch!(sentinel, System.os_time(:second) - 7_200)
    stop_session(context.stopping)
    Map.put(context, :sentinel, sentinel)
  end

  step ~r/^the MC (?<sweeps>sweeps storage on its own|does not sweep storage)$/,
       %{args: [sweeps]} = context do
    reported =
      for %{"kind" => "unused", "path" => path} <- HalC2.StorageCleanup.report(), do: path

    assert context.sentinel in reported == (sweeps == "sweeps storage on its own")
    context
  end

  # --- features/threads/archive-delete.feature: a deleted thread's subagents ------------

  # Both subagents are at work: each has a running run and its agent's session open.
  step "{string} and the subagents it started are the only threads using its worktree",
       %{args: [title]} = context do
    context = context |> World.start_storage_cleanup() |> World.worktree_thread(title)
    context = Map.put(context, :subagents, ["First subagent", "Second subagent"])

    Enum.reduce(context.subagents, context, fn subagent, context ->
      context =
        context
        |> share(subagent, "subagent", title)
        |> World.add_run(subagent, "running", nil, %{"id" => "run-#{subagent}"})

      ExUnit.Callbacks.start_supervised!({Session, World.thread_id(context, subagent)},
        id: subagent
      )

      context
    end)
  end

  step "the user chose to always remove orphaned worktrees", context do
    World.update_settings(context, %{"storageCleanup" => %{"worktreeOnDelete" => true}})
  end

  # Each subagent's run ends before its session does, so what a sweep finds in between
  # is an idle thread whose session is open. No sweep is asked for once the work ends.
  step "the worktree is removed once its subagents are no longer working", context do
    [first, last] = context.subagents
    path = context.worktree.path
    World.sweep_storage(context)
    assert kept_reason(context) == "Thread is running or has pending work"

    for subagent <- [first, last] do
      assert File.dir?(path)

      World.put_entity(context, subagent, "run", "run-#{subagent}", %{
        "s" => %{"status" => "completed", "completedAt" => World.iso_from_now(0)}
      })

      World.sweep_storage(context)
      assert File.dir?(path)
      stop_session(World.thread_id(context, subagent))
    end

    refute File.exists?(path)
    assert outcome(context)["outcome"] == "removed"
    context
  end

  # --- folders no thread uses ---------------------------------------------------------

  step ~r/^(?<kind>a linked git worktree|a plain folder) in the MC's worktrees directory that no thread, deleted or not, uses$/,
       %{args: [kind]} = context do
    context = World.create_project(context, "api")
    path = managed(context, "stray")

    case kind do
      "a linked git worktree" ->
        World.git!(World.project(context).root, ["worktree", "add", "-q", "-b", "stray", path])

      "a plain folder" ->
        File.mkdir_p!(path)
        File.write!(Path.join(path, "notes.txt"), "mine\n")
    end

    Map.put(context, :unused, path)
  end

  step "it was last changed more than an hour ago", context do
    File.touch!(context.unused, System.os_time(:second) - 7200)
    context
  end

  step "the report lists it as kept with its full path and its size", context do
    entry = unused_entry(context.unused)
    assert entry["outcome"] == "kept"
    assert entry["path"] == context.unused and Path.type(entry["path"]) == :absolute
    assert is_integer(entry["bytes"]) and entry["bytes"] > 0
    context
  end

  step "its reason reads {string}", %{args: [reason]} = context do
    assert unused_entry(context.unused)["reason"] == reason
    context
  end

  step "its files stay on disk", context do
    assert File.ls!(context.unused) != []
    context
  end

  step "its size does not count toward the bytes recovered", context do
    %{"entries" => entries, "bytesRecovered" => bytes} = HalC2.StorageCleanup.delete_now()
    assert Enum.any?(entries, &(&1["path"] == context.unused))
    assert bytes == 0
    context
  end

  step ~r/^a folder in the MC's worktrees directory that (?<situation>.+)$/,
       %{args: [situation]} = context do
    context = World.create_project(context, "api")
    two_hours_ago = System.os_time(:second) - 7200

    # One folder nobody uses, which the sweep must report, so a missing entry means
    # the folder was looked at and passed over.
    control = managed(context, "control")
    File.mkdir_p!(control)
    File.touch!(control, two_hours_ago)

    {context, paths} =
      case situation do
        "an archived, deleted or subagent thread uses" ->
          context = World.worktree_thread(context, "parent work")
          parent = World.thread_id(context, "parent work")

          context =
            context
            |> World.worktree_thread("archived work")
            |> World.patch_thread("archived work", %{"archivedAt" => World.iso_from_now(0)})
            |> World.worktree_thread("deleted work")
            |> World.patch_thread("deleted work", %{"deletedAt" => World.iso_from_now(0)})
            |> World.worktree_thread("subagent work")
            |> World.patch_thread("subagent work", %{
              "lineage" => %{
                "parentThreadId" => parent,
                "relationshipToParent" => "subagent",
                "rootThreadId" => parent
              }
            })

          {context,
           for(
             t <- ["archived work", "deleted work", "subagent work"],
             do: World.row(context, t)["worktreePath"]
           )}

        "holds a folder a thread uses" ->
          outer = managed(context, "outer")
          inner = Path.join(outer, "inner")
          File.mkdir_p!(inner)

          context =
            World.create_thread(context, "nested work", nil, %{
              "branch" => "nested",
              "worktreePath" => inner
            })

          {context, [outer, inner]}

        "is the root of a project, deleted or not" ->
          [kept, deleted] = for name <- ~w(kept-root deleted-root), do: managed(context, name)
          for root <- [kept, deleted], do: World.git!(File.cwd!(), ["init", "-q", root])

          context =
            context
            |> World.create_project("kept root", %{"workspaceRoot" => kept})
            |> World.create_project("deleted root", %{"workspaceRoot" => deleted})

          {:ok, _} =
            HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "deleted-root"})

          {context, [kept, deleted]}

        "is a symbolic link" ->
          target = Path.join(context.mc.home, "elsewhere")
          File.mkdir_p!(target)
          link = managed(context, "link")
          File.mkdir_p!(Path.dirname(link))
          File.ln_s!(target, link)
          {context, [link]}

        "was changed within the last hour" ->
          fresh = managed(context, "fresh")
          File.mkdir_p!(fresh)
          {context, [fresh]}

        "cannot be read" ->
          locked = managed(context, "locked")
          File.mkdir_p!(locked)
          File.chmod!(locked, 0o000)
          ExUnit.Callbacks.on_exit(fn -> File.chmod(locked, 0o700) end)
          {context, [locked]}
      end

    for path <- paths,
        situation != "was changed within the last hour",
        do: System.cmd("touch", ["-h", "-d", "@#{two_hours_ago}", path])

    Map.merge(context, %{control: control, used: Enum.map(paths, &Path.expand/1)})
  end

  step "it is not reported as unused", context do
    assert unused_entry(context.control)

    reported =
      for %{"kind" => "unused", "path" => path} <- HalC2.StorageCleanup.report(), do: path

    assert reported == [context.control]
    context
  end

  # A folder in the MC's managed worktrees, under the scenario project's repository name.
  defp managed(context, name) do
    {:ok, data} = HalC2.Paths.real(HalC2.Paths.data_dir())
    Path.join([data, "worktrees", Path.basename(World.project(context, "api").root), name])
  end

  defp unused_entry(path) do
    report = HalC2.StorageCleanup.report() || []

    Enum.find(report, &(&1["kind"] == "unused" and &1["path"] == path)) ||
      flunk("the last sweep did not report #{path} as unused: #{inspect(report)}")
  end

  # --- Delete now ------------------------------------------------------------------

  # Upstream: Delete now was off unless an age rule was on.
  step "the only cleanup rule on is deleting worktrees of settled threads", context do
    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeSettledAfterDays" => 1}})
      |> idle_worktree("settled work")
      |> World.patch_thread("settled work", %{"settledAt" => World.iso_from_now(-World.days(2))})

    assert HalC2.StorageCleanup.rules(HalC2.Settings.settings(), nil)
           |> Map.take(~w(worktreeAfterDays worktreeOnMerge worktreeOnDelete worktreeUnchanged))
           |> Map.values()
           |> Enum.all?(&(&1 in [nil, false]))

    context
  end

  # One worktree the rules remove, one they keep and one whose removal fails.
  step "the user turned on worktree cleanup rules", context do
    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
      |> idle_worktree("kept work")

    kept = context.worktree.path
    File.write!(Path.join(kept, "README.md"), "changed\n")
    context = idle_worktree(context, "failing work")
    failing = context.worktree.path
    context = idle_worktree(context, "removed work")
    removed = context.worktree.path
    hook = {__MODULE__, :delete_now_at, [self(), failing, removed]}
    World.put_app_env(:storage_cleanup_hook, hook)
    Map.put(context, :delete_now, %{kept: kept, failing: failing, removed: removed})
  end

  # The automatic sweep comes due while Delete now's run is under way.
  @doc false
  def delete_now_at(test, failing, removed, stage, path) do
    send(test, {:cleanup_stage, stage, path})

    cond do
      path == failing and stage == :measuring -> raise "the disk said no"
      path == removed and stage == :measuring -> send(self(), :tick)
      true -> :ok
    end
  end

  step "the user chooses Delete now in Storage settings", context do
    context = World.start_storage_cleanup(context)
    {result, context} = World.call!(context, "hal-c2.deleteStorageNow")

    # The other machine's Storage settings, where it kept one too.
    case context[:storage_peer] do
      %{node: peer} ->
        there = :erpc.call(peer, HalC2.StorageCleanup, :delete_now, [], 300_000)
        Map.merge(context, %{deleted_now: result, deleted_now_peer: there})

      nil ->
        Map.put(context, :deleted_now, result)
    end
  end

  step "the rule runs once", context do
    %{"entries" => [entry], "bytesRecovered" => bytes} = context.deleted_now
    assert entry["path"] == Path.expand(context.worktree.path)
    assert entry["outcome"] == "removed" and entry["reason"] == "Settled for 2 days"
    assert bytes == entry["bytes"] and bytes > 0
    refute File.exists?(context.worktree.path)
    context
  end

  step "the rules run once, never alongside the automatic sweep", context do
    %{failing: failing, removed: removed} = context.delete_now
    # The automatic sweep the hook queued runs after, and has finished once this answers.
    _ = HalC2.StorageCleanup.report()
    stages = drain_stages([])
    removing = Enum.find_index(stages, &(&1 == {:removing, removed}))
    measured = for {{:measuring, ^failing}, at} <- Enum.with_index(stages), do: at
    assert removing != nil, inspect(stages)
    # Once in Delete now's run and once in the automatic one, after it ended.
    assert [_, second] = measured
    assert second > removing
    context
  end

  step "the last run lists each worktree removed, kept or failed, with removed sizes, why each was kept, and each failure's reason",
       context do
    %{kept: kept, failing: failing, removed: removed} = context.delete_now
    by_path = Map.new(context.deleted_now["entries"], &{&1["path"], &1})

    assert %{"outcome" => "removed", "bytes" => bytes} = by_path[Path.expand(removed)]
    assert is_integer(bytes) and bytes > 0

    assert %{"outcome" => "kept", "reason" => "Has uncommitted changes (1 file)"} =
             by_path[Path.expand(kept)]

    assert %{"outcome" => "failed", "reason" => "the disk said no"} =
             by_path[Path.expand(failing)]

    context
  end

  step "it shows how much space was recovered", context do
    %{"entries" => entries, "bytesRecovered" => recovered} = context.deleted_now
    assert recovered == Enum.sum(for %{"outcome" => "removed", "bytes" => b} <- entries, do: b)
    assert recovered > 0
    context
  end

  defp drain_stages(stages) do
    receive do
      {:cleanup_stage, stage, path} -> drain_stages([{stage, path} | stages])
    after
      0 -> Enum.reverse(stages)
    end
  end

  # --- space recovered, cleanup results across machines, and sweep steps ---------

  step "a worktree about to be removed has dependencies hardlinked from a shared package store",
       context do
    context = removable_with_dependencies(context)
    store = Path.join(context.mc.home, "pnpm-store")
    File.mkdir_p!(store)
    File.write!(Path.join(store, "index.js"), :binary.copy("x", 1_048_576))
    dir = Path.join(context.worktree.path, "node_modules/left-pad")
    File.mkdir_p!(dir)
    :ok = File.ln(Path.join(store, "index.js"), Path.join(dir, "index.js"))
    context
  end

  step ~r/^a worktree about to be removed has pnpm dependencies from a store (?<where>on the same disk|on another disk)$/,
       %{args: [where]} = context do
    context = removable_with_dependencies(context)
    store = Path.join(context.mc.home, "pnpm-store")
    File.mkdir_p!(store)
    modules = Path.join(context.worktree.path, "node_modules")
    package = Path.join(modules, ".pnpm/left-pad@1.0.0/node_modules/left-pad")
    File.mkdir_p!(package)
    # A clone or reflink of the store's file has one link, like a copy.
    File.write!(Path.join(package, "index.js"), :binary.copy("x", 1_048_576))

    File.write!(
      Path.join(modules, ".modules.yaml"),
      JSON.encode!(%{"storeDir" => store, "virtualStoreDir" => ".pnpm"})
    )

    if where == "on another disk",
      do: World.put_app_env(:storage_cleanup_device, {__MODULE__, :other_disk, [store]})

    context
  end

  @doc false
  def other_disk(store, path, device), do: if(path == store, do: device + 1, else: device)

  step "the rules remove it", context do
    context = World.start_storage_cleanup(context)
    result = HalC2.StorageCleanup.delete_now()
    refute File.exists?(context.worktree.path), inspect(result["entries"])
    Map.put(context, :deleted_now, result)
  end

  step ~r/^the space recovered (?<counts>leaves out|includes) (?:the hardlinked files|those dependencies)$/,
       %{args: [counts]} = context do
    %{"bytesRecovered" => bytes} = context.deleted_now
    assert bytes > 0, "the worktree's own files were not counted"

    case counts do
      "leaves out" -> assert bytes < 1_048_576, "#{bytes} bytes counted"
      "includes" -> assert bytes >= 1_048_576, "#{bytes} bytes counted"
    end

    context
  end

  step "two machines each kept a worktree named {string}", %{args: [name]} = context do
    World.put_env("HAL_C2_LABEL", "laptop")
    rule = %{"storageCleanup" => %{"worktreeAfterDays" => 8}}
    # Clustering names this node, and the sidebar files rows under the node that made
    # them: this machine's project and thread come after, as they would on a real MC.
    peer = HalC2.Test.Mc.start_peer(context.mc)
    context = context |> World.create_project("shop") |> World.update_settings(rule)
    root = World.project(context, "shop").root
    {:ok, data} = HalC2.Paths.real(HalC2.Paths.data_dir())
    path = Path.join([data, "worktrees", Path.basename(root), name])
    World.git!(root, ["worktree", "add", "-q", "-b", name, path])

    context =
      World.create_thread(context, "cart here", "shop", %{
        "branch" => name,
        "worktreePath" => path
      })

    call = &:erpc.call(peer, &1, &2, &3)
    :ok = call.(System, :put_env, ["HAL_C2_LABEL", "desktop"])
    repo = Path.join(context.mc.home, "peer-api")
    File.mkdir_p!(repo)
    World.git!(repo, ~w(init -q -b main))
    File.write!(Path.join(repo, "README.md"), "peer\n")
    World.git!(repo, ~w(add README.md))
    World.git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m init))

    {:ok, _} =
      call.(HalC2.Projects, :mutate, [
        %{
          "type" => "project.create",
          "projectId" => "peer-api",
          "title" => "api",
          "workspaceRoot" => repo
        },
        [trusted: true]
      ])

    {:ok, data} = call.(HalC2.Paths, :real, [call.(HalC2.Paths, :data_dir, [])])
    peer_path = Path.join([data, "worktrees", "peer-api", name])
    World.git!(repo, ["worktree", "add", "-q", "-b", name, peer_path])

    {:ok, _} =
      call.(HalC2.Orchestration, :dispatch, [
        %{
          "type" => "thread.create",
          "threadId" => "th-cart-there",
          "projectId" => "peer-api",
          "title" => "cart there",
          "branch" => name,
          "worktreePath" => peer_path,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        }
      ])

    :ok = call.(HalC2.Streams, :flush_shell, ["peer-api"])
    :ok = call.(HalC2.Streams, :flush_shell, ["th-cart-there"])
    {settings, version} = call.(HalC2.Settings, :get, [])
    {:ok, _} = call.(HalC2.Settings, :put, [World.deep_merge(settings, rule), version])

    Map.put(context, :storage_peer, %{
      node: peer,
      here: %{path: path, root: root, thread: World.thread_id(context, "cart here")},
      there: %{path: peer_path, root: repo, thread: "th-cart-there"}
    })
  end

  step "each result names its machine, its checkout, its full folder and its thread", context do
    %{here: here, there: there} = context.storage_peer

    results = [
      {"laptop", here, context.deleted_now["entries"]},
      {"desktop", there, context.deleted_now_peer["entries"]}
    ]

    ids =
      for {machine, expected, entries} <- results do
        entry =
          Enum.find(entries, &(&1["threadId"] == expected.thread)) ||
            flunk("#{machine} did not report its worktree: #{inspect(entries)}")

        assert entry["machine"] == machine
        assert entry["projectPath"] == expected.root
        assert entry["path"] == expected.path and Path.type(entry["path"]) == :absolute
        assert Path.basename(entry["path"]) == "feature-cart"
        assert entry["threadTitle"] in ["cart here", "cart there"]
        assert is_binary(entry["environmentId"])
        entry["environmentId"]
      end

    assert Enum.uniq(ids) == ids
    context
  end

  step "a project worktree was added at {string} inside the MC's worktrees directory for that project",
       %{args: [name]} = context do
    context = World.create_project(context, "api")
    path = managed(context, name)
    File.mkdir_p!(Path.dirname(path))
    World.git!(World.project(context).root, ["worktree", "add", "-q", "-b", "replay", path])
    hour_ago = System.os_time(:second) - 7200
    File.touch!(path, hour_ago)
    File.touch!(Path.dirname(path), hour_ago)
    Map.put(context, :unused, path)
  end

  step "no thread uses it", context do
    # A thread elsewhere, so the sidebar has been read.
    World.create_thread(context, "elsewhere")
  end

  step "the report lists {string} as an unused git worktree", %{args: [name]} = context do
    entry = unused_entry(managed(context, name))
    assert entry["outcome"] == "kept" and entry["reason"] == "No thread uses this worktree"
    context
  end

  step "the folder {string} is not reported as a plain folder", %{args: [name]} = context do
    path = managed(context, name)
    refute Enum.any?(HalC2.StorageCleanup.report(), &(&1["path"] == path))
    context
  end

  step "{int} threads' worktrees were kept and {int} unused folders were found",
       %{args: [kept, unused]} = context do
    context =
      context
      |> World.create_project("api")
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})

    for n <- 1..kept do
      path = Path.join([context.mc.home, "elsewhere", "kept-#{n}"])
      File.mkdir_p!(path)
      World.create_thread(context, "kept #{n}", nil, %{"worktreePath" => path})
    end

    paths =
      for n <- 1..unused do
        path = managed(context, "unused-#{n}")
        File.mkdir_p!(path)
        File.touch!(path, System.os_time(:second) - 7200)
        path
      end

    Map.put(context, :unused_paths, paths)
  end

  step "the 200-entry report lists failed and removed entries first, then the unused folders, then the other kept entries",
       context do
    report = HalC2.StorageCleanup.report()
    assert length(report) == 200
    {unused, rest} = Enum.split(report, length(context.unused_paths))
    assert Enum.sort(for(e <- unused, do: e["path"])) == Enum.sort(context.unused_paths)
    assert Enum.all?(unused, &(&1["kind"] == "unused"))
    assert Enum.all?(rest, &(&1["kind"] == "worktree" and &1["outcome"] == "kept"))
    context
  end

  step "unused folders too large to measure in {int} seconds", context do
    context = World.create_project(context, "api") |> World.create_thread("elsewhere")

    paths =
      for name <- ~w(big-1 big-2) do
        path = managed(context, name)
        File.mkdir_p!(path)
        File.write!(Path.join(path, "data.bin"), "data")
        File.touch!(path, System.os_time(:second) - 7200)
        path
      end

    # No time left to measure in, the budget being what the scenario controls.
    World.put_app_env(:storage_cleanup_measure_ms, 0)
    Map.put(context, :unused_paths, paths)
  end

  step "the folders it did not finish measuring are reported with an unknown size", context do
    for path <- context.unused_paths, do: assert(unused_entry(path)["bytes"] == nil)
    context
  end

  step "they are measured again on the next sweep", context do
    World.put_app_env(:storage_cleanup_measure_ms, 30_000)
    context = World.sweep_storage(context)
    for path <- context.unused_paths, do: assert(unused_entry(path)["bytes"] == 4)
    context
  end

  step "a folder already measured is not walked again while it stays unused", context do
    # Measuring again would find no time and report the size unknown.
    World.put_app_env(:storage_cleanup_measure_ms, 0)
    context = World.sweep_storage(context)
    for path <- context.unused_paths, do: assert(unused_entry(path)["bytes"] == 4)
    context
  end

  step "a log file of the current name and a numbered rotation of it are both 40 days old",
       context do
    old_at = System.os_time(:second) - 40 * 86_400
    dir = Path.join(context.mc.home, "logs")

    Map.put(context, :rotation, %{
      rotated: write_log(Path.join(dir, "mc.log.1"), old_at),
      kept: [write_log(Path.join(dir, "mc.log"), old_at)]
    })
  end

  step "a file in the logs folder that is not a log is 40 days old", context do
    old_at = System.os_time(:second) - 40 * 86_400
    dir = Path.join(context.mc.home, "logs")

    others =
      for name <- ~w(notes.txt mc.log.old mc.log.1.txt),
          do: write_log(Path.join(dir, name), old_at)

    update_in(context.rotation.kept, &(&1 ++ others))
  end

  step "the numbered rotation is deleted", context do
    refute File.exists?(context.rotation.rotated)
    context
  end

  step "the log of the current name and the other file are kept", context do
    for path <- context.rotation.kept, do: assert(File.exists?(path), "#{path} was deleted")
    context
  end

  step "a sweep of browser captures is under way", context do
    context =
      World.update_settings(context, %{"storageCleanup" => %{"browserArtifactsAfterDays" => 14}})

    captures = for _ <- 1..3, do: capture(context, 20)
    context = World.start_storage_cleanup(context)
    World.put_app_env(:storage_cleanup_hook, {__MODULE__, :pause_at, [self(), :deleting]})
    sweep = Task.async(fn -> HalC2.StorageCleanup.sweep() end)
    assert_receive {:paused, :deleting, sweeper}, 30_000
    Map.put(context, :capture_sweep, %{task: sweep, sweeper: sweeper, captures: captures})
  end

  step "the user turns off deleting browser captures", context do
    context =
      World.update_settings(context, %{"storageCleanup" => %{"browserArtifactsAfterDays" => nil}})

    World.put_app_env(:storage_cleanup_hook, nil)
    send(context.capture_sweep.sweeper, :go)
    :ok = Task.await(context.capture_sweep.task, 60_000)
    context
  end

  step "the sweep deletes no further captures", context do
    # The sweep the rule change queued has run too once this answers.
    _ = HalC2.StorageCleanup.report()

    for path <- context.capture_sweep.captures,
        do: assert(File.exists?(path), "#{path} was deleted")

    context
  end

  step "the user turned on worktree and rotated log cleanup", context do
    context
    |> World.capture_log()
    |> World.create_project("api")
    |> World.update_settings(%{
      "storageCleanup" => %{"worktreeAfterDays" => 8, "logsAfterDays" => 30}
    })
    |> Map.put(:logs, logs(context, 30))
  end

  step "the worktree cleanup fails", context do
    {:ok, data} = HalC2.Paths.real(HalC2.Paths.data_dir())
    File.mkdir_p!(Path.join(data, "worktrees"))
    World.put_app_env(:storage_cleanup_hook, {__MODULE__, :fail_at, [:sweeping]})
    context
  end

  @doc false
  def fail_at(wanted, stage, _path) do
    if stage == wanted, do: raise("the disk said no"), else: :ok
  end

  step "rotated logs older than the limit are still deleted", context do
    for path <- context.logs.old, do: refute(File.exists?(path), "#{path} was kept")
    for path <- context.logs.current, do: assert(File.exists?(path), "#{path} was deleted")
    context
  end

  step "the failure is logged", context do
    assert World.logged(context) =~ "worktree cleanup failed: the disk said no"
    context
  end

  # A worktree idle for 9 days under a rule removing those idle for 8, its
  # node_modules ignored as a project's would be.
  defp removable_with_dependencies(context) do
    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
      |> idle_worktree("dependencies")

    path = context.worktree.path
    exclude = Path.expand(World.git!(path, ~w(rev-parse --git-path info/exclude)), path)
    File.mkdir_p!(Path.dirname(exclude))
    File.write!(exclude, "node_modules/\n", [:append])
    context
  end

  # --- a repository without a remote ------------------------------------------------

  step ~r/^"api" has no remote and its own checkout is on (?<checkout>the branch "main"|a detached HEAD)$/,
       %{args: [checkout]} = context do
    context = World.create_project(context, "api")
    root = World.project(context, "api").root
    assert World.git!(root, ~w(remote)) == ""
    if checkout == "a detached HEAD", do: World.git!(root, ~w(checkout -q --detach))
    context
  end

  step ~r/^a settled thread's worktree (?<commits>has no commits beyond "main"|has a commit "main" does not have|has no commits of its own)$/,
       %{args: [commits]} = context do
    context =
      context
      |> idle_worktree("idle work")
      |> World.patch_thread("idle work", %{"settledAt" => World.iso_from_now(-World.days(2))})

    if commits == ~s(has a commit "main" does not have), do: commit(context, "feature.txt")
    context
  end

  # --- what the default branch has -----------------------------------------------------

  step "a thread's worktree has commits the default branch does not have", context do
    context |> origin() |> World.worktree_thread("branch work") |> commit("feature.txt")
  end

  step "a thread's worktree on branch {string} has commits the default branch does not have",
       %{args: [branch]} = context do
    context
    |> origin()
    |> World.worktree_thread("#{branch} work", nil, %{"branch" => branch})
    |> commit("feature.txt")
  end

  step "no merged pull request covers them", context do
    gh_rule(context, %{"args" => ["pr list", context.worktree.branch], "stdout" => []})
  end

  step ~r/^GitHub says pull request (?<number>\d+) from "(?<branch>[^"]+)" was squash merged (?<detail>.+)$/,
       %{args: [number, branch, detail]} = context do
    head = World.git!(context.worktree.path, ~w(rev-parse HEAD))
    base = if detail =~ "release branch", do: "release", else: "main"
    context = gh_rule(context, merged_pr(context, String.to_integer(number), branch, base, head))

    if detail =~ "later commit",
      do: commit(context, "later.txt"),
      else: context
  end

  step "a thread's worktree whose pull request was squash merged at its current head", context do
    context =
      context |> origin() |> World.worktree_thread("squashed work") |> commit("feature.txt")

    %{path: path, branch: branch} = context.worktree
    head = World.git!(path, ~w(rev-parse HEAD))
    gh_rule(context, merged_pr(context, 7, branch, "main", head))
  end

  step "its pull request was not read", context do
    calls =
      case File.read(Path.join(context.mc.home, "gh.log")) do
        {:ok, log} -> log |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
        {:error, :enoent} -> []
      end

    refute Enum.any?(calls, &(Enum.join(&1["args"], " ") =~ "pr list")),
           "the sweep asked for the pull request: #{inspect(calls)}"

    context
  end

  # An origin whose default is "trunk", pushed to and never fetched from, so the
  # checkout has no `origin/HEAD`.
  step "the repository's remote was added by hand, so the checkout does not record its default branch",
       context do
    context =
      context |> World.worktree_thread("trunk work") |> World.github_origin_by_hand("trunk")

    %{root: root} = World.project(context)
    World.git!(root, ~w(push -q origin main:trunk))
    assert {_, code} = System.cmd("git", ~w(symbolic-ref -q refs/remotes/origin/HEAD), cd: root)
    assert code != 0
    commit(context, "feature.txt")
  end

  step ~r/^the remote says its default is "trunk" and the worktree's commits are (?<where>on "trunk"|only on "main")$/,
       %{args: [where]} = context do
    %{path: path, branch: branch} = context.worktree
    target = if where == ~s(on "trunk"), do: "trunk", else: "main"
    World.git!(path, ["push", "-q", "origin", "#{branch}:#{target}"])
    head = World.git!(path, ~w(rev-parse HEAD))
    context = gh_rule(context, merged_pr(context, 9, branch, target, head))
    if target == "main", do: Map.put(context, :expected_reason, "Not merged"), else: context
  end

  # Its commits are on a "main" the remote has, which a guess at the default would
  # take as merged.
  step "the remote cannot be asked for its default branch", context do
    %{path: path, branch: branch, root: root} = context.worktree
    World.git!(path, ["push", "-q", "origin", "#{branch}:main"])
    head = World.git!(path, ~w(rev-parse HEAD))
    World.git!(root, ["remote", "set-url", "origin", "git@github.com:acme/missing.git"])
    context = gh_rule(context, merged_pr(context, 9, branch, "main", head))
    Map.put(context, :expected_reason, "Default branch is unavailable")
  end

  # --- statuses ------------------------------------------------------------------------

  step ~r/^a thread whose last turn (?<ended>completed|was interrupted|failed|was cancelled|was rolled back) has been idle for 9 days with no pending work$/,
       %{args: [ended]} = context do
    status =
      Map.fetch!(
        %{
          "completed" => "completed",
          "was interrupted" => "interrupted",
          "failed" => "failed",
          "was cancelled" => "cancelled",
          "was rolled back" => "rolled_back"
        },
        ended
      )

    context = idle_worktree(context, "idle work")
    context = World.add_run(context, "idle work", status, World.iso_from_now(-World.days(9)))
    row = World.row(context, "idle work")
    assert row["status"] == status and row["activeRunId"] == nil
    context
  end

  # Upstream #24689: the thread failed, which reads as idle, while its continuation waits.
  step ~r/^a thread in a new worktree with no commits stopped on a usage limit and (?<waits>is set to resume at the reset|is snoozed until a reset that has not come|auto-resume is on but nothing is scheduled yet)$/,
       %{args: [waits]} = context do
    title = "limited work"
    run = "run-limit-#{System.unique_integer([:positive])}"
    reset = World.iso_from_now(World.days(1))

    context =
      context
      |> origin()
      |> World.worktree_thread(title)
      |> World.add_run(title, "failed", nil, %{"id" => run, "rootNodeId" => "node-#{run}"})
      |> World.add_item(title, "error-#{run}", "error", run, %{
        "status" => "failed",
        "failure" => %{"class" => "usage_limit", "message" => "limit", "resetAt" => reset}
      })

    World.await_row(World.thread_id(context, title), &(&1["usageLimitResetAt"] == reset))
    recovery = %{"runId" => run, "resetAt" => reset, "autoResume" => false, "snooze" => false}

    case waits do
      "is set to resume at the reset" ->
        World.patch_thread(context, title, %{
          "limitRecovery" => %{recovery | "autoResume" => true}
        })

      "is snoozed until a reset that has not come" ->
        World.patch_thread(context, title, %{
          "limitRecovery" => %{recovery | "snooze" => true},
          "snoozedUntil" => reset
        })

      "auto-resume is on but nothing is scheduled yet" ->
        World.update_settings(context, %{"autoResumeLimitedThreads" => true})
    end
  end

  step "the worktree is kept because its thread has pending work", context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == "Thread is running or has pending work"
    context
  end

  # --- shared worktrees ----------------------------------------------------------------

  step "a thread and a subagent it delegated to share its worktree", context do
    context |> idle_worktree("parent work") |> share("subagent work", "subagent")
  end

  step "a thread and two subagents it delegated to share its worktree on its branch", context do
    context
    |> idle_worktree("parent work")
    |> share("first subagent", "subagent")
    |> share("second subagent", "subagent", "first subagent")
  end

  step "all three have been idle for 9 days with no pending work", context do
    for title <- ["parent work", "first subagent", "second subagent"],
        do: assert(World.row(context, title)["status"] == "idle")

    context
  end

  step ~r/^(?<condition>the subagent is on another branch|the subagent has no branch|a forked thread also works in the worktree|an unrelated thread also works in the worktree)$/,
       %{args: [condition]} = context do
    case condition do
      "the subagent is on another branch" ->
        World.patch_thread(context, "subagent work", %{"branch" => "other"})

      "the subagent has no branch" ->
        World.patch_thread(context, "subagent work", %{"branch" => nil})

      "a forked thread also works in the worktree" ->
        share(context, "forked work", "fork")

      "an unrelated thread also works in the worktree" ->
        share(context, "unrelated work", nil)
    end
  end

  step "the worktree is kept with the reason {string}", %{args: [reason]} = context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == reason
    context
  end

  step "a thread idle for 9 days shares its worktree with a subagent that worked 2 days ago",
       context do
    context
    |> idle_worktree("parent work")
    |> share("subagent work", "subagent")
    |> World.add_message(
      "subagent work",
      "user",
      "Keep going",
      World.iso_from_now(-World.days(2))
    )
    |> Map.put(:expected_reason, "Inactive for 2 of 8 days")
  end

  # The archived thread's worktree goes; the one it shares with a thread that has
  # changes in it is checked by the sweep too (`a worktree an archived thread shares…`).
  step "an archived thread's worktree has been idle for 9 days with nothing to lose", context do
    context =
      context
      |> idle_worktree("archived sharing")
      |> World.patch_thread("archived sharing", %{"archivedAt" => World.iso_from_now(0)})
      |> share("changing work", nil)

    File.write!(Path.join(context.worktree.path, "README.md"), "changed\n")
    shared = context.worktree.path

    context
    |> idle_worktree("archived work")
    |> World.patch_thread("archived work", %{"archivedAt" => World.iso_from_now(0)})
    |> Map.put(:shared_with_archived, shared)
  end

  step "a worktree an archived thread shares with one that could lose work is kept", context do
    path = context.shared_with_archived
    assert File.read!(Path.join(path, "README.md")) == "changed\n"
    entry = Enum.find(HalC2.StorageCleanup.report(), &(&1["path"] == Path.expand(path)))
    assert %{"outcome" => "kept", "reason" => "Shared by 2 threads"} = entry
    context
  end

  step "two independent threads use the same worktree through real and symlinked paths",
       context do
    context = idle_worktree(context, "idle work")
    %{path: path, branch: branch} = context.worktree
    link = Path.join(context.mc.home, "linked-parent")
    File.ln_s!(Path.dirname(path), link)

    World.worktree_thread(context, "sharing work", nil, %{
      "branch" => branch,
      "worktreePath" => Path.join(link, Path.basename(path))
    })
  end

  step "one becomes eligible for storage cleanup", context do
    context |> inspection_policy() |> World.sweep_storage()
  end

  step "the MC keeps the checkout as shared", context do
    assert File.dir?(context.worktree.path)

    assert [%{"outcome" => "kept", "reason" => "Shared by 2 threads"}] =
             HalC2.StorageCleanup.report()

    context
  end

  step "cleanup may discard untracked and ignored files in an idle worktree", context do
    context = context |> inspection_policy() |> idle_worktree("idle work") |> submodule()
    path = context.worktree.path
    File.write!(Path.join(path, ".gitignore"), ".env\n")
    World.git!(path, ~w(add .gitignore))
    File.write!(Path.join(path, ".env"), "secret")
    File.write!(Path.join(path, "notes.txt"), "notes")
    context
  end

  step "the MC cannot inspect a nested submodule during cleanup", context do
    path = context.worktree.path
    lib = Path.join(path, "lib")
    child = World.git_repo(context, "child")
    World.git!(lib, ~w(-c protocol.file.allow=always submodule --quiet add) ++ [child, "child"])
    World.git!(lib, ~w(-c user.name=t -c user.email=t@t commit -qm child))
    World.git!(lib, ~w(push -q origin HEAD:fixture))
    World.git!(path, ~w(add lib))
    World.git!(path, ~w(commit -qm nested))
    admin = World.git!(Path.join(lib, "child"), ~w(rev-parse --absolute-git-dir))
    World.git!(lib, ~w(submodule deinit child))
    File.write!(Path.join(admin, "HEAD"), "not a ref\n")
    assert World.git!(path, ~w(status --porcelain --untracked-files=no)) == ""
    World.sweep_storage(context)
  end

  step "the worktree is kept with all its untracked and ignored files", context do
    assert kept_reason(context) =~ "could not be inspected"
    assert File.read!(Path.join(context.worktree.path, ".env")) == "secret"
    assert File.read!(Path.join(context.worktree.path, "notes.txt")) == "notes"
    context
  end

  step "the project moved to another clone and an idle worktree of the old clone qualifies for removal",
       context do
    context = context |> inspection_policy() |> idle_worktree("idle work")
    project = World.project(context)
    clone = Path.join(context.mc.home, "other-clone")
    World.git!(project.root, ["clone", "-q", project.root, clone])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "workspaceRoot" => clone
      })

    World.await_row(project.id, &(&1["workspaceRoot"] == clone))
    context
  end

  step "the old clone no longer lists the worktree and its folder is gone", context do
    %{path: path, root: root} = context.worktree
    assert outcome(context)["outcome"] == "removed"
    refute File.exists?(path)
    refute World.git!(root, ~w(worktree list --porcelain)) =~ path
    context
  end

  step ~r/^a thread's worktree has an edit to tracked file "(?<file>[^"]+)" marked (?<flag>assume-unchanged|skip-worktree)$/,
       %{args: [file, flag]} = context do
    context = context |> inspection_policy() |> idle_worktree("idle work") |> commit(file)
    path = context.worktree.path
    World.git!(path, ["update-index", "--" <> flag, file])
    File.write!(Path.join(path, file), "local edit")
    assert World.git!(path, ~w(status --porcelain)) == ""
    Map.put(context, :edited_file, Path.join(path, file))
  end

  step ~r/^the worktree is kept and reports "(?<reason>[^"]+)"$/, %{args: [reason]} = context do
    assert kept_reason(context) == reason
    assert File.read!(context.edited_file) == "local edit"
    context
  end

  step "an idle thread's stored worktree path is below a regular file", context do
    file = Path.join(context.mc.home, "regular")
    File.write!(file, "file")

    World.worktree_thread(context, "idle work", nil, %{
      "worktreePath" => Path.join(file, "gone"),
      "createdAt" => World.iso_from_now(-World.days(9))
    })
  end

  step "the thread's worktree counts as already gone", context do
    assert {:error, :enotdir} = File.stat(context.worktree.path)
    refute Enum.any?(HalC2.StorageCleanup.report(), &(&1["path"] == context.worktree.path))
    context
  end

  step "the sweep reports no failure for it", context do
    refute Enum.any?(HalC2.StorageCleanup.report(), &(&1["outcome"] == "failed"))
    context
  end

  step "an idle thread's worktree holds 3,000 untracked files", context do
    context = idle_worktree(context, "idle work")

    for n <- 1..3000,
        do: File.touch!(Path.join(context.worktree.path, "untracked-local-file-#{n}.txt"))

    context
  end

  step "the worktree is kept because its local changes exceed the inspection limit", context do
    assert kept_reason(context) == "Local changes exceed the inspection limit"
    assert File.dir?(context.worktree.path)
    context
  end

  defp inspection_policy(context) do
    World.update_settings(context, %{
      "storageCleanup" => %{"worktreeAfterDays" => 8, "worktreeKeepWhen" => "tracked-changes"}
    })
  end

  # --- submodules ----------------------------------------------------------------------

  step "an idle thread's worktree has initialized submodules with nothing to lose", context do
    context |> idle_worktree("idle work") |> submodule()
  end

  step "an idle thread's worktree has a submodule whose only unpushed commits are checkpoints",
       context do
    context = context |> idle_worktree("idle work") |> submodule()
    %{path: path} = context.worktree
    # Even where every ref update is logged, a reflog the sweep reads.
    World.git!(Path.join(path, "lib"), ~w(config core.logAllRefUpdates always))
    File.write!(Path.join(path, "lib/README.md"), "edited by a turn\n")
    :ok = HalC2.Checkpoint.capture(path, HalC2.Checkpoint.ref("scope", 1))
    World.git!(Path.join(path, "lib"), ~w(checkout -q -- README.md))
    assert HalC2.Checkpoint.exists?(Path.join(path, "lib"), HalC2.Checkpoint.ref("scope", 1))
    context
  end

  step "an idle thread's worktree has a submodule with a commit not pushed anywhere", context do
    context = context |> idle_worktree("idle work") |> submodule()
    %{path: path} = context.worktree
    lib = Path.join(path, "lib")
    File.write!(Path.join(lib, "local.txt"), "unpublished\n")
    World.git!(lib, ~w(add local.txt))
    World.git!(lib, ~w(-c user.email=hal-c2@example.com -c user.name=HAL-C2 commit -q -m local))
    World.git!(path, ~w(add lib))
    World.git!(path, ~w(commit -q -m bump))

    Map.put(
      context,
      :expected_reason,
      "Submodule has commits not on a remote-tracking ref"
    )
  end

  # --- browser captures through links --------------------------------------------------

  step "the captures folder holds a symbolic link to an old file elsewhere", context do
    old = System.os_time(:second) - 400 * 86_400
    target = Path.join([context.mc.home, "elsewhere", "kept.png"])
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, "mine\n")
    File.touch!(target, old)
    dir = Path.join(context.mc.home, "browser-artifacts")
    File.mkdir_p!(dir)
    link = Path.join(dir, "browser-screenshot-link.png")
    File.ln_s!(target, link)
    {_, 0} = System.cmd("touch", ["-h", "-d", "@#{old}", link])
    Map.put(context, :link, %{target: target, path: link, mtime: File.stat!(target).mtime})
  end

  # Upstream #24097: a link above the folder made every sweep say "No expired files".
  step "the HAL-C2 home is a symbolic link to another disk", context do
    link = context.mc.home <> "-link"
    File.ln_s!(context.mc.home, link)
    ExUnit.Callbacks.on_exit(fn -> File.rm(link) end)
    World.put_app_env(:home, link)
    assert HalC2.Paths.data_dir() == link
    context
  end

  step "the logs folder itself is a symbolic link", context do
    dir = Path.join(context.mc.home, "logs")
    disk = Path.join(context.mc.home, "logs-disk")
    File.rename!(dir, disk)
    File.ln_s!(disk, dir)
    context
  end

  step ~r/^the folder holds (?<kind>rotated logs|browser captures) 40 days old$/,
       %{args: [kind]} = context do
    case kind do
      # Written when the rule was turned on, 40 days old for a 30-day rule.
      "rotated logs" -> context
      "browser captures" -> Map.put(context, :old, [capture(context, 40)])
    end
  end

  step ~r/^the old (?<kind>rotated logs|browser captures) are (?<outcome>deleted|kept)$/,
       %{args: [kind, outcome]} = context do
    old = if kind == "rotated logs", do: context.logs.old, else: context.old

    for path <- old do
      if outcome == "deleted",
        do: refute(File.exists?(path), "#{path} was kept"),
        else: assert(File.exists?(path), "#{path} was deleted")
    end

    context
  end

  step "the file the link points to is untouched", context do
    %{target: target, mtime: mtime} = context.link
    assert File.read!(target) == "mine\n"
    assert File.stat!(target).mtime == mtime
    context
  end

  step "the link is left in place", context do
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(context.link.path)
    assert File.read_link!(context.link.path) == context.link.target
    context
  end

  # --- eligibility (upstream #35941, #34984, #30026, #35397, #21545) -----------------

  step "only unchanged worktree cleanup is enabled for an idle thread without new commits",
       context do
    context
    |> World.update_settings(%{"storageCleanup" => %{"worktreeUnchanged" => true}})
    |> origin()
    |> idle_worktree("unchanged work")
  end

  step "the MC sweeps before the thread is settled or archived", context do
    row = World.row(context, "unchanged work")
    assert row["settledAt"] == nil and row["archivedAt"] == nil
    World.sweep_storage(context)
  end

  step "the sweep keeps the worktree", context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == "Not settled"
    context
  end

  step "an idle worktree qualifies for removal except that its branch was renamed while nobody was watching",
       context do
    context =
      context
      |> World.update_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 8}})
      |> idle_worktree("renamed work")

    %{path: path, branch: branch} = context.worktree
    World.git!(path, ["branch", "-m", branch, "renamed-work"])
    context
  end

  step "it keeps the worktree and records the new branch on the thread", context do
    assert File.dir?(context.worktree.path)
    assert kept_reason(context) == "Repository or branch changed"
    World.await_row(World.thread_id(context, "renamed work"), &(&1["branch"] == "renamed-work"))
    context
  end

  step "the MC next sweeps storage", context do
    World.sweep_storage(context)
  end

  step "it removes the worktree", context do
    assert outcome(context)["outcome"] == "removed"
    refute File.exists?(context.worktree.path)
    context
  end

  step "the user turned on only deleting worktrees of threads settled for {int} days",
       %{args: [days]} = context do
    World.update_settings(context, %{"storageCleanup" => %{"worktreeSettledAfterDays" => days}})
  end

  step "a finished subagent of {string} has a worktree of its own", %{args: [parent]} = context do
    context = World.create_thread(context, parent)

    context
    |> subagent_worktree("finished subagent", parent)
    |> World.add_run("finished subagent", "completed", World.iso_from_now(-120_000))
  end

  step "{string} settles and the MC sweeps storage after the settle script's minute",
       %{args: [parent]} = context do
    context
    |> settle(parent)
    |> World.sweep_storage()
  end

  step "the subagent's worktree is removed", context do
    assert %{"outcome" => "removed", "reason" => "Settled for 0 days"} = outcome(context)
    refute File.exists?(context.worktree.path)
    context
  end

  # A subagent still at work, and one whose own parent (between it and the settled
  # thread) is: both keep their worktrees until that work ends.
  step "it is kept while the subagent or any thread between it and {string} is still working",
       %{args: [parent]} = context do
    working = subagent_worktree(context, "working subagent", parent)
    working = World.add_run(working, "working subagent", "running")
    assert World.row(working, "working subagent")["activeRunId"] != nil

    middle =
      working
      |> World.create_thread("middle subagent")
      |> World.patch_thread("middle subagent", %{"lineage" => lineage(working, parent)})
      |> World.add_run("middle subagent", "running")

    nested = subagent_worktree(middle, "nested subagent", "middle subagent")
    World.sweep_storage(nested)

    assert File.dir?(working.worktree.path)
    assert kept_reason(working) == "Thread is running or has pending work"
    assert File.dir?(nested.worktree.path)
    assert kept_reason(nested) == "Not settled"

    # Once the thread between them stops, the nested subagent's worktree goes too.
    run = World.row(nested, "middle subagent")["activeRunId"]
    nested = World.add_run(nested, "middle subagent", "completed", nil, %{"id" => run})

    World.await_row(
      World.thread_id(nested, "middle subagent"),
      &(&1["activeRunId"] == nil and &1["status"] == "completed")
    )

    World.sweep_storage(nested)
    refute File.exists?(nested.worktree.path)
    context
  end

  # Both settled over a minute ago, so that only the parent being active holds the worktree.
  step "{string} settled and the subagent settled with it", %{args: [parent]} = context do
    settle_by_hand(context, parent, -61_000)
    settle_subagents(context)
  end

  step "the user takes {string} up again and the MC sweeps storage",
       %{args: [parent]} = context do
    context = context |> World.fake_codex() |> World.socket_message(parent, "One more thing")
    World.await_run(context, parent, &(&1["status"] == "completed"))

    World.await_row(
      World.thread_id(context, parent),
      &(&1["settledOverride"] == nil and &1["status"] == "completed")
    )

    World.sweep_storage(context)
  end

  step "the subagent's worktree is kept", context do
    assert World.row(context, "finished subagent")["settledOverride"] == "settled"
    assert kept_reason(context) == "Not settled"
    assert File.dir?(context.worktree.path)
    context
  end

  step "it is removed only once {string} has been settled again for the settle script's minute",
       %{args: [parent]} = context do
    settle_by_hand(context, parent, 0)
    context = context |> settle_subagents() |> World.sweep_storage()
    assert kept_reason(context) == "Settled moments ago"
    assert File.dir?(context.worktree.path)

    context =
      context
      |> World.patch_thread(parent, %{"settledAt" => World.iso_from_now(-61_000)})
      |> World.sweep_storage()

    assert %{"outcome" => "removed", "reason" => "Settled for 0 days"} = outcome(context)
    refute File.exists?(context.worktree.path)
    context
  end

  step "auto-resume for usage-limited threads is turned on", context do
    World.update_settings(context, %{"autoResumeLimitedThreads" => true})
  end

  step "deleting worktrees inactive for {int} day is turned on", %{args: [days]} = context do
    World.update_settings(context, %{"storageCleanup" => %{"worktreeAfterDays" => days}})
  end

  step "an idle thread failed on a usage limit six days ago with its reset five days overdue and recovery unarmed",
       context do
    title = "overdue work"
    run = "run-limit-#{System.unique_integer([:positive])}"
    stopped = World.iso_from_now(-World.days(6))
    reset = World.iso_from_now(-World.days(5))

    context =
      context
      |> idle_worktree(title, 6)
      |> World.add_run(title, "failed", stopped, %{"id" => run, "rootNodeId" => "node-#{run}"})
      |> World.add_item(title, "error-#{run}", "error", run, %{
        "status" => "failed",
        "failure" => %{"class" => "usage_limit", "message" => "limit", "resetAt" => reset}
      })

    row = World.await_row(World.thread_id(context, title), &(&1["usageLimitResetAt"] == reset))
    assert row["status"] == "failed" and row["lastErrorClass"] == "usage_limit"
    assert row["limitRecovery"] == nil
    context
  end

  step "the stale worktree is removed instead of being held as pending work", context do
    assert %{"outcome" => "removed", "reason" => "Inactive for 6 days"} = outcome(context)
    refute File.exists?(context.worktree.path)
    context
  end

  # Linux has no Windows paths: the scenario's spellings stand for the worktree's own
  # path and another case of it, which only a Windows MC takes as the same folder.
  step "an idle thread's worktree is {string}", %{args: [spelling]} = context do
    context |> idle_worktree("idle work") |> Map.put(:windows_path, spelling)
  end

  step ~r/^(?<user>a terminal|a live agent session) is open at "(?<spelling>[^"]+)"$/,
       %{args: [user, spelling]} = context do
    assert String.downcase(spelling) == String.downcase(context.windows_path)
    assert spelling != context.windows_path
    other = String.upcase(context.worktree.path)
    assert other != context.worktree.path

    context =
      case user do
        "a terminal" ->
          World.start_terminals()

          # Linux has no Windows shell to start, so the terminal opens as on Linux.
          os = Application.get_env(:hal_c2, :os_type)
          Application.put_env(:hal_c2, :os_type, {:unix, :linux})

          {:ok, %{"pid" => shell}} =
            try do
              HalC2.Terminal.open(%{
                "threadId" => World.thread_id(context, "idle work"),
                "terminalId" => "term-case",
                "cwd" => context.mc.home,
                "worktreePath" => other
              })
            after
              Application.put_env(:hal_c2, :os_type, os)
            end

          ExUnit.Callbacks.on_exit(fn ->
            System.cmd("kill", ["-9", "#{shell}"], stderr_to_stdout: true)
          end)

          Map.put(context, :expected_reason, "Open terminal")

        # A subagent of the thread whose session works in the worktree under the other case.
        "a live agent session" ->
          %{worktree: worktree} = context

          context =
            context
            |> World.worktree_thread("session work", nil, %{
              "branch" => worktree.branch,
              "worktreePath" => other
            })
            |> World.patch_thread("session work", %{
              "lineage" => lineage(context, "idle work")
            })

          World.start_storage_cleanup(context)
          live_session(World.thread_id(context, "session work"))

          context
          |> Map.put(:worktree, worktree)
          |> Map.put(:expected_reason, "Provider session is still open")
      end

    context
  end

  # --- merged branches ---------------------------------------------------------------

  step ~r/^the user turned on deleting merged (?<what>branches|worktrees and merged branches)$/,
       %{args: [what]} = context do
    worktrees = if what == "branches", do: %{}, else: %{"worktreeOnMerge" => true}
    rules = Map.put(worktrees, "branchOnMerge", true)
    World.update_settings(context, %{"storageCleanup" => rules})
  end

  step "a thread's pull request was squash merged at its worktree's current head and its session has stopped",
       context do
    context = context |> World.fake_codex() |> squash_merged("merged work")
    assert Registry.count(HalC2.Codex.Registry) == 0
    context
  end

  step "a thread's worktree is gone and its branch was squash merged at its last commit",
       context do
    context = squash_merged(context, "merged work")
    %{path: path, root: root} = context.worktree
    World.git!(root, ["worktree", "remove", path])
    context
  end

  step ~r/^(?<situation>the branch got a later commit|the branch is checked out in a folder of the user|another thread is on the branch|the branch is the project's default branch)$/,
       %{args: [situation]} = context do
    %{branch: branch, root: root} = context.worktree

    case situation do
      "the branch got a later commit" ->
        tree = World.git!(root, ["rev-parse", "#{branch}^{tree}"])
        later = World.git!(root, ["commit-tree", "-m", "later", "-p", branch, tree])
        World.git!(root, ["branch", "-f", branch, later])
        put_in(context.worktree[:head], later)

      "the branch is checked out in a folder of the user" ->
        World.git!(root, ["worktree", "add", "-q", Path.join(context.mc.home, "by-hand"), branch])
        context

      "another thread is on the branch" ->
        World.create_thread(context, "other work", nil, %{"branch" => branch})

      "the branch is the project's default branch" ->
        World.git!(root, ~w(checkout -q --detach))
        context = World.patch_thread(context, "merged work", %{"branch" => "main"})
        head = World.git!(root, ~w(rev-parse main))
        update_in(context.worktree, &Map.merge(&1, %{branch: "main", head: head}))
    end
  end

  step "its branch is deleted on this machine but not on the remote", context do
    %{branch: branch, root: root, head: head} = context.worktree
    assert commit_of(root, branch) == nil
    remote = Path.join(context.fake_remotes, "acme/#{World.project(context).id}.git")
    assert commit_of(remote, branch) == head
    reason = "Pull request was merged, and branch #{branch} was deleted"
    assert %{"outcome" => "removed", "reason" => ^reason} = outcome(context)
    context
  end

  # As a host does after a merge, seen here by a fetch that prunes.
  step "the remote deletes the merged branch", context do
    %{branch: branch, root: root} = context.worktree
    remote = Path.join(context.fake_remotes, "acme/#{World.project(context).id}.git")
    World.git!(remote, ["update-ref", "-d", "refs/heads/#{branch}"])
    World.git!(root, ["update-ref", "-d", "refs/remotes/origin/#{branch}"])
    context
  end

  step "it has the commits the branch had", context do
    %{branch: branch, path: path, root: root, head: head} = context.worktree
    assert World.git!(path, ~w(rev-parse HEAD)) == head
    assert commit_of(root, branch) == head
    context
  end

  step "the branch is kept as it is with the reason {string}", %{args: [reason]} = context do
    %{branch: branch, root: root, head: head} = context.worktree
    assert commit_of(root, branch) == head
    assert kept_reason(context) == "Branch #{branch} is kept: #{reason}"
    context
  end

  step "an idle thread's worktree holds ignored files whose names take over 64 KB", context do
    context = idle_worktree(context, "idle work")
    path = context.worktree.path
    File.write!(Path.join(path, ".gitignore"), "*.log\n")
    World.git!(path, ~w(add .gitignore))
    World.git!(path, ~w(commit -q -m ignore))
    names = for n <- 1..400, do: String.duplicate("x", 200) <> "-#{n}.log"
    assert names |> Enum.join() |> byte_size() > 64 * 1024
    for name <- names, do: File.write!(Path.join(path, name), "")
    context
  end

  # --- an agent's cleanup --------------------------------------------------------------

  step "{string} has an idle worktree with nothing to lose and one with uncommitted changes",
       %{args: [project]} = context do
    [free, changed] =
      for title <- ["free work", "changed work"], do: idle_in(context, title, project)

    File.write!(Path.join(changed.path, "README.md"), "changed\n")

    context
    |> Map.put(:agent_cleanup, %{free: free.path, changed: changed.path})
    |> World.start_storage_cleanup()
  end

  step "another project has an idle worktree with nothing to lose", context do
    context = World.create_project(context, "other")
    put_in(context.agent_cleanup[:other], idle_in(context, "other work", "other").path)
  end

  defp idle_in(context, title, project) do
    context = World.worktree_thread(context, title, project)
    World.patch_thread(context, title, %{"createdAt" => World.iso_from_now(-World.days(9))})
    context.worktree
  end

  step ~r/^the agent of "(?<caller>[^"]+)" (?<does>reads what the storage cleanup would do|runs the storage cleanup)$/,
       %{args: [caller, does]} = context do
    tool =
      if does == "runs the storage cleanup",
        do: "hal_c2_worktree_cleanup_run",
        else: "hal_c2_worktree_cleanup_preview"

    Map.put(context, :mcp_result, World.mcp_tool(context, caller, tool))
  end

  step "it reads that the first would be removed, why the second stays, and the rules in force",
       context do
    {:ok, result} = context.mcp_result
    assert %{"worktreeAfterDays" => 8, "worktreeOnMerge" => false} = result["rules"]
    entries = Map.new(result["entries"], &{&1["path"], &1})
    %{free: free, changed: changed} = context.agent_cleanup
    assert map_size(entries) == 2

    assert %{"outcome" => "remove", "reason" => "Inactive for 9 days"} = entries[free]

    assert %{"outcome" => "keep", "reason" => "Has uncommitted changes (1 file)"} =
             entries[changed]

    context
  end

  step "both worktrees are still there", context do
    for {_, path} <- context.agent_cleanup, do: assert(File.dir?(path), "#{path} was removed")
    context
  end

  step "it is told that the first was removed, its size, and why the second stays", context do
    %{free: free, changed: changed} = context.agent_cleanup

    assert {:ok, %{"removed" => 1, "total" => 2, "bytesRecovered" => bytes} = result} =
             context.mcp_result

    assert [
             %{"outcome" => "removed", "path" => ^free, "bytes" => ^bytes},
             %{"outcome" => "kept", "path" => ^changed} = kept
           ] = result["entries"]

    assert bytes > 0
    assert kept["reason"] == "Has uncommitted changes (1 file)"
    refute File.exists?(free)
    context
  end

  step "the worktrees with uncommitted changes and of the other project are still there",
       context do
    %{changed: changed, other: other} = context.agent_cleanup
    assert File.read!(Path.join(changed, "README.md")) == "changed\n"
    assert File.dir?(other)
    context
  end

  step "it is told which settings are off and that only the user can turn one on", context do
    assert {:ok, %{"off" => off, "removed" => 0, "entries" => []}} = context.mcp_result
    assert off =~ "Every cleanup rule is off"
    assert off =~ "Delete inactive worktrees" and off =~ "Delete merged worktrees"
    assert off =~ "Only the user can turn one on, in Settings > Storage"
    context
  end

  step "the agent of {string} delegated a task with a worktree of its own, which has finished",
       %{args: [caller]} = context do
    Mc.ensure(HalC2.Workspace)
    context = context |> World.worktree_setup() |> origin()

    assert {:ok, %{"childThreadId" => child, "status" => "completed"}} =
             World.mcp_tool(context, caller, "delegate_task", %{
               "task" => "say done",
               "mode" => "wait",
               "workspace" => %{"type" => "worktree"}
             })

    # As the idle timeout does.
    :ok = HalC2.Orchestration.release_session(child)
    :ok = HalC2.Streams.flush_shell(child)
    row = World.await_row(child, &(&1["worktreePath"] && &1["activeRunId"] == nil))
    root = World.project(context).root
    worktree = %{path: row["worktreePath"], branch: row["branch"], root: root}

    context
    |> put_in([:threads, "worker"], child)
    |> Map.put(:worktree, Map.put(worktree, :thread, "worker"))
    |> commit("feature.txt")
  end

  step "the worker's pull request was squash merged", context do
    %{path: path, branch: branch} = context.worktree
    context = World.start_storage_cleanup(context)
    gh_rule(context, merged_pr(context, 7, branch, "main", World.git!(path, ~w(rev-parse HEAD))))
  end

  step "the worker's worktree is removed although its thread was never settled", context do
    path = context.worktree.path
    assert World.row(context, "worker")["settledAt"] == nil
    assert {:ok, %{"removed" => 1, "entries" => [entry]}} = context.mcp_result
    assert %{"outcome" => "removed", "reason" => "Pull request was merged"} = entry
    assert entry["path"] == Path.expand(path)
    refute File.exists?(path)
    context
  end

  # --- helpers -----------------------------------------------------------------------

  # A thread whose branch, pushed, was squash merged with it at its last commit, which
  # the scenario's worktree has as `:head`.
  defp squash_merged(context, title) do
    context = context |> origin() |> World.worktree_thread(title) |> commit("feature.txt")
    %{path: path, branch: branch} = context.worktree
    World.git!(path, ["push", "-q", "origin", branch])
    head = World.git!(path, ~w(rev-parse HEAD))

    context
    |> gh_rule(merged_pr(context, 7, branch, "main", head))
    |> put_in([:worktree, :head], head)
  end

  # The commit `branch` is at in the repository at `cwd`, or nil without such a branch.
  defp commit_of(cwd, branch) do
    args = ["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}"]

    case System.cmd("git", args, cd: cwd) do
      {commit, 0} -> String.trim(commit)
      _ -> nil
    end
  end

  # Stops the thread's agent session and waits for the stop's receipt, sent once the
  # sweep it started, if any, is done.
  defp stop_session(id) do
    test = self()
    handler = {__MODULE__, :session_stopped, test}
    event = [:hal_c2, :storage_cleanup, :session_stopped]
    :telemetry.attach(handler, event, fn _, _, receipt, _ -> send(test, receipt) end, nil)

    try do
      :ok = HalC2.Orchestration.release_session(id)
      assert_receive %{thread_id: ^id}, 30_000
    after
      :telemetry.detach(handler)
    end
  end

  # The last sweep's result for the scenario's worktree, and why it kept it.
  defp outcome(context) do
    path = Path.expand(context.worktree.path)
    report = HalC2.StorageCleanup.report() || []

    Enum.find(report, &(&1["path"] == path)) ||
      flunk("the last sweep did not report #{path}: #{inspect(report)}")
  end

  defp kept_reason(context) do
    entry = outcome(context)
    assert entry["outcome"] == "kept", "the worktree was not kept: #{inspect(entry)}"
    entry["reason"]
  end

  defp commit(context, file) do
    path = context.worktree.path
    File.write!(Path.join(path, file), "#{file}\n")
    World.git!(path, ["add", file])
    World.git!(path, ["commit", "-q", "-m", file])
    context
  end

  # A fake `gh` rule answering the branch's pull request: merged into `base` from `head`.
  defp merged_pr(context, number, branch, base, head) do
    pr = %{
      "number" => number,
      "title" => branch,
      "url" => "https://github.com/acme/#{World.project(context).id}/pull/#{number}",
      "baseRefName" => base,
      "headRefName" => branch,
      "headRefOid" => head,
      "state" => "MERGED",
      "isDraft" => false,
      "updatedAt" => World.iso_from_now(0),
      "mergedAt" => World.iso_from_now(0)
    }

    %{"args" => ["pr list", branch], "stdout" => [pr]}
  end

  # Another thread, idle as long, in the scenario's worktree on its branch: under
  # `parent` as `relationship` ("subagent", "fork"), or unrelated with none.
  defp share(context, title, relationship, parent \\ "parent work") do
    %{path: path, branch: branch} = worktree = context.worktree

    context =
      context
      |> World.worktree_thread(title, nil, %{"branch" => branch, "worktreePath" => path})
      |> World.patch_thread(title, %{"createdAt" => World.iso_from_now(-World.days(9))})

    context =
      if relationship do
        parent_id = World.thread_id(context, parent)
        root = get_in(World.thread(context, parent), ["lineage", "rootThreadId"]) || parent_id

        World.patch_thread(context, title, %{
          "lineage" => %{
            "parentThreadId" => parent_id,
            "relationshipToParent" => relationship,
            "rootThreadId" => root
          }
        })
      else
        context
      end

    Map.put(context, :worktree, worktree)
  end

  # A submodule cloned from a repository of its own and committed in the worktree.
  defp submodule(context) do
    lib = World.git_repo(context, "lib-#{System.unique_integer([:positive])}")
    path = context.worktree.path

    World.git!(path, [
      "-c",
      "protocol.file.allow=always",
      "submodule",
      "--quiet",
      "add",
      lib,
      "lib"
    ])

    World.git!(path, ~w(commit -q -m submodule))
    assert File.exists?(Path.join(path, "lib/README.md"))
    context
  end

  defp run(thread, status, at) do
    id = "run-#{System.unique_integer([:positive])}"

    {id,
     %{
       "id" => id,
       "threadId" => thread,
       "ordinal" => System.unique_integer([:positive, :monotonic]),
       "providerInstanceId" => "codex",
       "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
       "providerThreadId" => nil,
       "userMessageId" => nil,
       "rootNodeId" => nil,
       "activeAttemptId" => nil,
       "status" => status,
       "queuePosition" => nil,
       "requestedAt" => at,
       "startedAt" => at,
       "completedAt" => nil,
       "checkpointId" => nil,
       "contextHandoffId" => nil
     }}
  end

  defp real(path) do
    {:ok, real} = HalC2.Paths.real(path)
    real
  end

  defp deleted_worktree(context, title) do
    context = World.worktree_thread(context, title)
    id = World.thread_id(context, title)
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
    World.await_row(id, & &1["deletedAt"])
    :ok = HalC2.Orchestration.Effects.drain(id)
    context
  end

  # `title` on a worktree of its own, a subagent of `parent`, created two minutes ago.
  defp subagent_worktree(context, title, parent) do
    context
    |> World.worktree_thread(title)
    |> World.patch_thread(title, %{
      "createdAt" => World.iso_from_now(-120_000),
      "lineage" => lineage(context, parent)
    })
  end

  defp lineage(context, parent) do
    parent_id = World.thread_id(context, parent)
    root = get_in(World.thread(context, parent), ["lineage", "rootThreadId"]) || parent_id

    %{
      "parentThreadId" => parent_id,
      "relationshipToParent" => "subagent",
      "rootThreadId" => root
    }
  end

  # The user settles `title`, `ms` from now.
  defp settle_by_hand(context, title, ms) do
    id = World.thread_id(context, title)

    command = %{
      "type" => "thread.settle",
      "threadId" => id,
      "settledAt" => World.iso_from_now(ms)
    }

    {:ok, _} = HalC2.Orchestration.dispatch(command)
    World.await_row(id, &(&1["settledOverride"] == "settled"))
  end

  # What settles the subagents of a settled thread.
  defp settle_subagents(context) do
    Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    :ok = HalC2.Orchestration.Settlement.sweep()

    World.await_row(
      World.thread_id(context, "finished subagent"),
      &(&1["settledOverride"] == "settled")
    )

    context
  end

  # Settled just over the settle script's minute ago.
  defp settle(context, title) do
    past = World.iso_from_now(-61_000)
    World.patch_thread(context, title, %{"settledAt" => past, "createdAt" => past})
  end

  # A provider session for `thread_id`, as a live runtime registers it, until the scenario ends.
  defp live_session(thread_id) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
        send(test, :registered)
        Process.sleep(:infinity)
      end)

    receive do
      :registered -> :ok
    after
      5_000 -> flunk("the session did not register")
    end

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp idle_worktree(context, title, days \\ 9) do
    context
    |> World.worktree_thread(title)
    |> World.patch_thread(title, %{"createdAt" => World.iso_from_now(-World.days(days))})
  end

  # A worktree whose branch was merged into `main` on origin through a pull request.
  defp merged_worktree(context, title, project \\ nil) do
    context = context |> origin(project) |> World.worktree_thread(title, project)
    %{path: path, branch: branch} = context.worktree
    File.write!(Path.join(path, "feature.txt"), "#{title}\n")
    World.git!(path, ~w(add feature.txt))
    World.git!(path, ["commit", "-q", "-m", title])
    World.git!(path, ["push", "-q", "origin", "#{branch}:main"])

    pr = %{
      "number" => System.unique_integer([:positive]),
      "title" => title,
      "url" => "https://github.com/acme/#{World.project(context, project).id}/pull/1",
      "baseRefName" => "main",
      "headRefName" => branch,
      "state" => "MERGED",
      "isDraft" => false,
      "updatedAt" => World.iso_from_now(0)
    }

    gh_rule(context, %{"args" => ["pr list", branch], "stdout" => [pr]})
  end

  defp origin(context, project \\ nil) do
    id = World.project(context, project).id

    if id in (context[:origins] || []),
      do: context,
      else:
        context
        |> World.github_origin(project)
        |> Map.update(:origins, [id], &[id | &1])
  end

  # Adds a rule to the fake `gh`, installing it on first use. No repository has an open
  # pull request: the MC reads that list before it asks for a branch's own.
  defp gh_rule(context, rule) do
    rules_path = Path.join(context.mc.home, "gh-rules.json")

    unless context[:gh_rules] do
      World.put_app_env(:gh_command, @fake_gh)
      World.put_env("FAKE_GH_RULES", rules_path)
      World.put_env("FAKE_GH_LOG", Path.join(context.mc.home, "gh.log"))
    end

    none_open = %{"args" => ["api graphql"], "stdin" => ["PullRequestListOpen"], "pulls" => []}
    rules = (context[:gh_rules] || [none_open]) ++ [rule]
    File.write!(rules_path, JSON.encode!(rules))
    Map.put(context, :gh_rules, rules)
  end

  defp capture(context, days_ago) do
    dir = Path.join(context.mc.home, "browser-artifacts")
    File.mkdir_p!(dir)
    path = Path.join(dir, "browser-screenshot-#{System.unique_integer([:positive])}.png")
    File.write!(path, <<137, 80, 78, 71, 13, 10, 26, 10>>)
    File.touch!(path, System.os_time(:second) - days_ago * 86_400)
    path
  end

  # The MC's logs: rotated ones older than `days`, a rotated one newer than
  # that, and the current files (as old as the oldest, so only rotation spares them).
  defp logs(context, days) do
    dir = Path.join(context.mc.home, "logs")
    old_at = System.os_time(:second) - (days + 10) * 86_400
    write = fn name, at -> write_log(Path.join(dir, name), at) end

    %{
      old: [
        write.("server.log.1", old_at),
        write.("server.trace.ndjson.1", old_at),
        write.("provider/codex.log.3", old_at)
      ],
      recent: write.("server.log.2", System.os_time(:second) - 86_400),
      current: [
        write.("server.log", old_at),
        write.("server.trace.ndjson", old_at),
        write.("provider/codex.log", old_at)
      ]
    }
  end

  # --- database repair and the home's lock (#24963) ------------------------------------

  # A home of its own, its store made before the MC gave space back as it ran, so the
  # doctor has a repair to make.
  step "the user runs database repair against a HAL-C2 home", context do
    home = HalC2.Test.Mc.tmp_dir(context.mc, "repaired-home")
    store = Path.join(home, "hal-c2.sqlite")
    {:ok, pid} = HalC2.Store.start_link(path: store, name: nil)
    GenServer.stop(pid)
    {:ok, db} = Exqlite.Sqlite3.open(store)
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA auto_vacuum = NONE; VACUUM")
    Exqlite.Sqlite3.close(db)

    Map.put(context, :repair, %{
      store: store,
      lock: HalC2.HomeLock.path(home),
      record: Path.join(home, "server-runtime.json")
    })
  end

  # The MC starting is its boot taking the home's lock (`HalC2.Application`), between the
  # doctor choosing its repairs and making them.
  step "another server tries to start during compaction", %{repair: repair} = context do
    choose = fn repairs ->
      send(self(), {:started, HalC2.HomeLock.acquire(path: repair.lock)})
      repairs
    end

    result =
      HalC2.Doctor.command([],
        path: repair.store,
        lock: repair.lock,
        record: repair.record,
        tty?: true,
        choose: choose
      )

    assert_received {:started, started}
    Map.put(context, :repair, Map.merge(repair, %{result: result, started: started}))
  end

  step "the repair holds the home ownership lock so the starting server exits cleanly instead of hitting a locked database",
       %{repair: repair} = context do
    assert repair.started == {:error, :held}
    assert {:ok, report} = repair.result
    assert report =~ "Store size"
    # Done, the home is free again for the MC.
    assert HalC2.HomeLock.with_lock(repair.lock, fn -> :free end) == :free
    context
  end

  # The live MC is an OS process of its own holding the lock, as an MC does, its
  # runtime record naming it.
  step "if a live process already owns the home when repair starts, the refusal names that process",
       %{repair: repair} = context do
    sqlite3 = System.find_executable("sqlite3") || flunk("these steps need sqlite3")
    port = Port.open({:spawn_executable, sqlite3}, [:binary, :exit_status, args: [repair.lock]])
    Port.command(port, "BEGIN EXCLUSIVE;\nSELECT 'held';\n")
    assert_receive {^port, {:data, "held" <> _}}, 5_000
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    origin = "http://127.0.0.1:#{context.mc.port}"
    File.write!(repair.record, JSON.encode!(%{"pid" => os_pid, "origin" => origin}))

    try do
      assert {:error, message} =
               HalC2.Doctor.command(["--fix"],
                 path: repair.store,
                 lock: repair.lock,
                 record: repair.record
               )

      assert message =~ "process #{os_pid} (#{origin})"
      assert message =~ "Nothing was changed"
    after
      Port.close(port)
    end

    context
  end

  defp write_log(path, at) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "log\n")
    File.touch!(path, at)
    path
  end

  defp get(context, url) do
    Application.ensure_all_started(:inets)
    target = ~c"http://127.0.0.1:#{context.mc.port}#{url}"
    {:ok, {{_, status, _}, _, _}} = :httpc.request(:get, {target, []}, [], [])
    status
  end
end

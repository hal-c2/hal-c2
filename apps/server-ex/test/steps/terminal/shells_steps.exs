defmodule HalC2.Steps.Terminal.Shells do
  @moduledoc """
  Steps for `features/terminal/sessions.feature`: which shell a terminal starts and
  what it is told, a terminal of a thread whose worktree is gone, whose saved output
  is read, and what settling a thread does to its terminals.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.Mc.{Terminal, World}

  # --- which shell, and how it is started ---------------------------------------------------

  step ~r/^the user's "\$SHELL" path contains a space such as "(?<path>[^"]+)"$/,
       %{args: [path]} = context do
    context = Terminal.ensure(context)
    shell = stand_in(Terminal.folder(context, path))
    # What the value was cut to before: another user's home, whose name starts alike.
    File.mkdir_p!(shell |> String.split(" ") |> hd())
    Map.put(context, :spaced_shell, shell)
  end

  step "the MC opens an integrated terminal", context do
    plain = stand_in(Terminal.folder(context, "/bin/bash"))

    {started, context} =
      Enum.map_reduce(
        [
          {"path", context.spaced_shell},
          {"path and flag", context.spaced_shell <> " -l"},
          {"plain and flag", plain <> " -l"}
        ],
        context,
        fn {id, value}, context ->
          Terminal.put_env("SHELL", value)
          {line, context} = stand_in_line(context, id)
          {line, context}
        end
      )

    Map.merge(context, %{started: started, plain_shell: plain})
  end

  step ~r/^it starts that shell path intact while still splitting trailing flags like "\/bin\/bash -l"$/,
       context do
    %{spaced_shell: spaced, plain_shell: plain} = context
    assert context.started == ["#{spaced}|", "#{spaced}|", "#{plain}|"]
    context
  end

  step "the MC runs on macOS and the user's shell is Bash", context do
    context = Terminal.ensure(context)
    World.put_app_env(:os_type, {:unix, :darwin})
    # The real Bash in a home of the scenario's, whose files say which of them it read.
    home = Terminal.mkdir(context, "/Users/me")
    File.write!(Path.join(home, ".bash_profile"), "echo read-bash-profile\nPS1='$ '\n")
    File.write!(Path.join(home, ".bashrc"), "echo read-bashrc\nPS1='$ '\n")
    Terminal.put_env("HOME", home)
    Terminal.put_env("SHELL", System.find_executable("bash"))
    context
  end

  step ~r/^Bash starts as a login shell and reads "~\/\.bash_profile"$/, context do
    history = await_history(context, "read-bash-profile")
    refute history =~ "read-bashrc"

    {_, context} = Terminal.attach!(context, "asking", session(context))
    context = Terminal.write(context, "asking", "shopt -q login_shell && echo 'is a 'login\n")
    {_, _, context} = Terminal.await_output(context, "asking", "is a login")
    context
  end

  # fish is not on every machine that runs this: a stand-in named `fish` holds the
  # prompt back the ten seconds fish does, unless `fish_features` says not to ask, as
  # fish 4.1's own check of that list does.
  step "the user's shell is fish 4.1 or newer", context do
    context = Terminal.ensure(context)

    fish =
      stand_in(Terminal.folder(context, "/usr/bin/fish"), """
      case ",$fish_features," in
        *,no-query-term,*) ;;
        *) sleep 10; echo "warning: fish could not read response to Primary Device Attribute query" ;;
      esac
      printf 'fish_features=%s> ' "$fish_features"
      read _
      """)

    Terminal.put_env("SHELL", fish)
    context
  end

  step "the prompt appears without a ten-second wait or a terminal-query warning", context do
    history = await_history(context, "> ")
    assert history == "fish_features=no-query-term> "
    context
  end

  step ~r/^fish_features holds "no-query-term" beside any flags the user already set$/, context do
    Terminal.put_env("fish_features", "qmark-noglob,ampersand-nobg-in-token")
    {_, context} = Terminal.open!(context, %{"terminalId" => "with-flags"})
    history = await_history(context, "> ")
    assert history == "fish_features=qmark-noglob,ampersand-nobg-in-token,no-query-term> "
    context
  end

  step ~r/^the user's environment sets fish_features to "(?<value>[^"]+)"$/,
       %{args: [value]} = context do
    context = Terminal.ensure(context)
    Terminal.put_env("fish_features", value)
    context
  end

  step ~r/^the shell sees fish_features as "(?<value>[^"]+)"$/, %{args: [value]} = context do
    {output, context} = Terminal.run(context, "default", ~S(echo "<$fish_features>"))
    assert output =~ "\n<#{value}>" or output =~ "\r<#{value}>"
    context
  end

  step ~r/^the shell sees TERM_PROGRAM "(?<name>[^"]+)" and TERM_PROGRAM_VERSION the MC's version$/,
       %{args: [name]} = context do
    # The MC of this scenario was started from another terminal, which said its name.
    Terminal.put_env("TERM_PROGRAM", "ghostty")
    Terminal.put_env("TERM_PROGRAM_VERSION", "1.3.0")
    {_, context} = Terminal.open!(context, %{"terminalId" => "inherited"})
    version = to_string(Application.spec(:hal_c2, :vsn))
    assert version =~ ~r/^\d+\.\d+/

    for id <- ["term-1", "inherited"], reduce: context do
      context -> assert_term_program(context, id, "#{name} #{version}")
    end
  end

  step "a value the user set for either is kept", context do
    version = to_string(Application.spec(:hal_c2, :vsn))

    for {id, env, seen} <- [
          {"named", %{"TERM_PROGRAM" => "mine"}, "mine #{version}"},
          {"versioned", %{"TERM_PROGRAM_VERSION" => "7"}, "hal-c2 7"},
          {"blank", %{"TERM_PROGRAM" => ""}, " #{version}"}
        ],
        reduce: context do
      context ->
        {_, context} = Terminal.open!(context, %{"terminalId" => id, "env" => env})
        assert_term_program(context, id, seen)
    end
  end

  step ~r/^a subagent thread whose id is (?<length>\d+) characters long$/,
       %{args: [length]} = context do
    context = context |> Terminal.ensure() |> World.create_project("app")
    length = String.to_integer(length)
    id = String.pad_trailing("subagent:", length, "x")
    context = World.create_thread(context, "Subagent", "app", %{"threadId" => id})
    assert String.length(World.thread_id(context, "Subagent")) == length
    context
  end

  step "the user opens a terminal in it", context do
    {snapshot, context} =
      Terminal.open!(context, %{
        "threadId" => World.thread_id(context, "Subagent"),
        "terminalId" => "term-1",
        "cwd" => World.project(context, "app").root
      })

    {_, context} = Terminal.attach!(context, "default")
    Map.put(context, :snapshot, snapshot)
  end

  step "a shell starts in the thread's workspace", context do
    root = World.project(context, "app").root
    assert %{"status" => "running", "pid" => pid, "cwd" => ^root} = context.snapshot
    assert File.read_link!("/proc/#{pid}/cwd") == real(root)
    # It takes input, and what it prints is kept with the thread.
    {output, context} = Terminal.run(context, "default", "echo long''-id")
    assert output =~ "long-id"
    {{:ok, _}, context} = World.call(context, "terminal.close", session(context))
    [{"term-1", saved}] = HalC2.Terminal.saved_scrollback(context.terminal["threadId"])
    assert saved =~ "long-id"
    context
  end

  defp assert_term_program(context, id, seen) do
    context = Terminal.put_input(context, Map.put(context.terminal, "terminalId", id))
    {_, context} = Terminal.attach!(context, id, session(context))

    {output, context} =
      Terminal.run(context, id, ~S(echo "<$TERM_PROGRAM $TERM_PROGRAM_VERSION>"))

    assert output =~ "<#{seen}>\r\n"
    context
  end

  # A script at `path` that says how it was started, in place of a shell this machine
  # may not have.
  defp stand_in(path, body \\ ~S(printf '%s|%s\n' "$0" "$*"; read _)) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ["#!/bin/sh\n", body, "\n"])
    File.chmod!(path, 0o755)
    path
  end

  # What the stand-in a terminal named `id` started said of itself.
  defp stand_in_line(context, id) do
    {_, context} = Terminal.open!(context, %{"terminalId" => id})
    {context |> await_history("\r\n") |> String.trim(), context}
  end

  # The terminal's output once it holds `text`, on a client of its own; within the time a
  # fish waiting for its answers would still be waiting.
  defp await_history(context, text) do
    name = "reader #{System.unique_integer([:positive])}"
    {snapshot, context} = Terminal.attach!(context, name, session(context))

    if snapshot["history"] =~ text do
      snapshot["history"]
    else
      {output, _, _} = Terminal.await_output(context, name, text)
      snapshot["history"] <> output
    end
  end

  defp session(context), do: Map.take(context.terminal, ["threadId", "terminalId"])

  # --- a worktree storage cleanup removed -----------------------------------------------------

  step "storage cleanup has removed an idle thread's managed worktree", context do
    context = context |> Terminal.ensure() |> World.start_storage_cleanup()
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"storageCleanup" => %{"worktreeAfterDays" => 1}}, version)
    context = World.worktree_thread(context, "idle work")
    thread = World.thread_id(context, "idle work")
    # Idle for longer than the day the settings allow.
    context =
      World.patch_thread(context, "idle work", %{"createdAt" => "2026-01-01T00:00:00.000Z"})

    context =
      Map.put(context, :removed_worktree, World.thread(context, "idle work")["worktreePath"])

    sweep_worktree(context)

    Terminal.put_input(context, %{
      "threadId" => thread,
      "terminalId" => "term-1",
      "cwd" => context.removed_worktree,
      "worktreePath" => context.removed_worktree
    })
  end

  step "a client opens, attaches to, or restarts that thread's terminal", context do
    input = context.terminal

    # Each starts with the worktree gone and leaves its shell's folder behind it.
    {opened, context} = Terminal.open!(context)
    seen = [started(opened)]
    context = close_and_sweep(context)

    {attached, context} = Terminal.attach!(context, "default", input)
    seen = [started(attached) | seen]

    # An exited shell's terminal is still there, and an attach may start it again.
    {:ok, _} = HalC2.Terminal.write(Map.put(input, "data", "exit\n"))
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "exited"))
    sweep_worktree(context)

    {again, context} =
      Terminal.attach!(context, "second", Map.put(input, "restartIfNotRunning", true))

    seen = [started(again) | seen]
    context = close_and_sweep(context)

    {{:ok, restarted}, context} =
      World.call(context, "terminal.restart", Map.merge(input, %{"cols" => 80, "rows" => 24}))

    Map.put(context, :started, [started(restarted) | seen])
  end

  step "the MC recreates the thread's managed worktree before starting the shell", context do
    path = context.removed_worktree
    assert length(context.started) == 4

    for {snapshot, folder, branch} <- context.started do
      assert %{"status" => "running", "cwd" => ^path} = snapshot
      # The shell's own folder, which was there when it started: not "<path> (deleted)".
      assert folder == real(path)
      assert branch == World.thread(context, "idle work")["branch"]
    end

    context
  end

  defp close_and_sweep(context) do
    {{:ok, _}, context} = World.call(context, "terminal.close", context.terminal)
    sweep_worktree(context)
    context
  end

  defp sweep_worktree(context) do
    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(context.removed_worktree), "storage cleanup kept the worktree"
  end

  defp started(%{"pid" => pid} = snapshot) do
    {branch, 0} = System.cmd("git", ["-C", snapshot["cwd"], "branch", "--show-current"])
    {snapshot, File.read_link!("/proc/#{pid}/cwd"), String.trim(branch)}
  end

  defp real(path), do: HalC2.Workspace.real(path)

  # --- the older layout's logs ------------------------------------------------------------

  @uuid "3b45b26e-8bda-401b-a0fd-470ca2bffaf3"

  step "two threads store terminal history in the same history directory", context do
    context = Terminal.ensure(context)
    :ok = HalC2.Terminal.put_scrollback("th-owner", "term-1", "the owner's output\n")

    # The other thread, by ids whose older log name takes the current layout's prefix.
    others = ["terminal:#{@uuid}", "Terminal_#{@uuid}", "TERMINAL:#{@uuid}:fork"]
    Map.put(context, :history_others, others)
  end

  step ~r/^a terminal lookup or cleanup resolves a legacy history name starting with "terminal_" in any letter case$/,
       context do
    {seen, context} =
      Enum.map_reduce(context.history_others, context, fn id, context ->
        log = older_log(id)
        assert String.downcase(Path.basename(log)) =~ ~r/^terminal_/
        File.write!(log, "another thread's output\n")

        {snapshot, context} = Terminal.open!(context, %{"threadId" => id})
        looked_up = File.read(log)

        {{:ok, _}, context} =
          World.call(context, "terminal.close", %{"threadId" => id, "deleteHistory" => true})

        {%{history: snapshot["history"], looked_up: looked_up, cleaned: File.read(log)}, context}
      end)

    Map.put(context, :legacy_lookups, seen)
  end

  step "the legacy lookup rejects that name so one thread can never read or delete another thread's history",
       context do
    assert length(context.legacy_lookups) == 3

    for seen <- context.legacy_lookups do
      refute seen.history =~ "another thread's output"
      assert seen.looked_up == {:ok, "another thread's output\n"}
      assert seen.cleaned == {:ok, "another thread's output\n"}
    end

    assert HalC2.Terminal.saved_scrollback("th-owner") == [{"term-1", "the owner's output\n"}]
    context
  end

  # --- a settled thread's terminals ---------------------------------------------------------

  # A subshell that waits, forked with job control off as a prompt theme's worker is: a
  # copy of the shell in the shell's own process group.
  step "a terminal's shell is waiting at an idle prompt and its prompt theme has forked a copy of the shell",
       context do
    context = at_prompt(context)
    fifo = Terminal.folder(context, "/prompt-helper")
    File.mkdir_p!(Path.dirname(fifo))
    {_, 0} = System.cmd("mkfifo", [fifo])
    {_, context} = Terminal.run(context, "default", "set +m; { (read _ < #{sh(fifo)}) & }")

    shell = context.snapshot["pid"]
    assert [helper] = children(shell)
    assert Terminal.comm(helper) == Terminal.comm(shell)
    context
  end

  step "the terminal's running state is read", context do
    :ok = HalC2.Terminal.Hub.refresh()
    # The hub told the terminal what it saw, and the terminal tells the hub in turn.
    :sys.get_state(Terminal.session(context.terminal))
    %{"threadId" => thread} = context.terminal
    assert [summary] = Enum.filter(HalC2.Terminal.Hub.summaries(), &(&1["threadId"] == thread))
    Map.put(context, :summary, summary)
  end

  step "the terminal is not running", context do
    assert %{"status" => "running", "hasRunningSubprocess" => false} = context.summary
    # Nor does it keep the terminal open once its thread is settled.
    shell = context.snapshot["pid"]
    assert HalC2.Terminal.Hub.idle?(shell, "/bin/sh")
    context
  end

  step "a thread's only terminal is a shell waiting at an idle prompt", context do
    at_prompt(context)
  end

  step "that terminal is closed", context do
    assert {:ok, _} = context.settle_reply
    closed(context)
  end

  step "a thread has a terminal running {string}", %{args: [command]} = context do
    context = context |> at_prompt() |> Terminal.write("default", command <> "\n")
    name = command |> String.split() |> hd()

    {_, context} =
      Terminal.await_event(
        context,
        "default",
        &(&1["type"] == "activity" and &1["hasRunningSubprocess"] and &1["label"] == name),
        10_000
      )

    assert [running] = children(context.snapshot["pid"])
    Map.merge(context, %{running: running, running_name: name})
  end

  step "that terminal keeps running", context do
    assert {:ok, _} = context.settle_reply
    session = Terminal.session(context.terminal)
    # Asked by the settle, the terminal has read the processes by the first answer and
    # would have closed by the second.
    for _ <- 1..2, do: :sys.get_state(session)
    assert Terminal.session(context.terminal) == session
    shell = context.snapshot["pid"]
    assert %{status: "running", os_pid: ^shell} = :sys.get_state(session)
    assert children(shell) == [context.running]
    assert Terminal.comm(context.running) == context.running_name
    context
  end

  step "a settled thread's idle terminal has been closed", context do
    context = at_prompt(context)
    {output, context} = Terminal.run(context, "default", "echo before''-closing")
    assert output =~ "before-closing"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.settle",
        "threadId" => context.terminal["threadId"]
      })

    closed(context)
  end

  step "the user opens that terminal again", context do
    {reopened, context} = Terminal.open!(context)
    # A client that comes to it later sees the same.
    {seen, context} = Terminal.attach!(context, "second", session(context))
    Map.merge(context, %{reopened: reopened, seen: seen})
  end

  step "the terminal still shows the output from before it closed", context do
    for snapshot <- [context.reopened, context.seen],
        do: assert(snapshot["history"] =~ "before-closing\r\n")

    context
  end

  step "a new shell starts in the same folder", context do
    %{"pid" => first, "cwd" => folder} = context.snapshot
    assert %{"status" => "running", "pid" => shell, "cwd" => ^folder} = context.reopened
    assert shell != first
    assert File.read_link!("/proc/#{shell}/cwd") == real(folder)
    {output, context} = Terminal.run(context, "second", "echo after''-reopening")
    assert output =~ "after-reopening"
    context
  end

  # A thread whose one terminal is at its prompt, with the "default" client on it. What
  # it was given counts from now on, not from the two seconds after it.
  defp at_prompt(context) do
    World.put_app_env(:terminal_quiet_ms, 0)
    title = "Terminal work"
    context = context |> Terminal.ensure() |> World.create_project("app")
    context = World.create_thread(context, title, "app")

    {snapshot, context} =
      Terminal.open!(context, %{
        "threadId" => World.thread_id(context, title),
        "terminalId" => "term-1",
        "cwd" => World.project(context, "app").root
      })

    {_, context} = Terminal.attach!(context, "default", session(context))
    Map.merge(context, %{thread: title, snapshot: snapshot})
  end

  # The client is told, the shell is gone, and no list shows the terminal.
  defp closed(context) do
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "closed"))
    Terminal.await_exit(context.snapshot["pid"])
    %{"threadId" => thread, "terminalId" => terminal} = context.terminal
    assert Registry.lookup(HalC2.Terminal.Registry, {thread, terminal}) == []
    refute Enum.any?(HalC2.Terminal.Hub.summaries(), &(&1["threadId"] == thread))
    context
  end

  defp children(pid) do
    "/proc/#{pid}/task/#{pid}/children"
    |> File.read!()
    |> String.split()
    |> Enum.map(&String.to_integer/1)
  end

  # The older layout named a log after the thread, what a file name cannot hold as `_`.
  defp older_log(thread_id) do
    name = String.replace(thread_id, ~r/[^a-zA-Z0-9._-]/, "_") <> ".log"
    Path.join([HalC2.Paths.state_dir(), "terminals", name])
  end
end

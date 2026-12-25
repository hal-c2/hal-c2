defmodule HalC2.CheckpointOldSecretsPropTest do
  @moduledoc """
  A state machine of `HalC2.Checkpoint.OldSecrets`: checkpoints of a repository with the
  MC's directory in it, captured by an MC that leaves its own files out and by an older
  one that did not, deleted, and cleaned, by a cleaning that git stops at any step, that
  finds a checkpoint captured again or deleted as it moves its ref, or that git refuses
  the new trees of.

  Whatever came before, one more cleaning leaves every checkpoint with the user's files as
  they were captured and nothing that leads to the MC's. No cleaning loses one: a
  checkpoint git refused keeps its commit, and the user is told how many those are. A
  deleted one stays gone, one with nothing to remove keeps its commit, nothing of the
  user's moves, and the user is told once if there was something to tell, and only then.

  Each command is a few git processes, so the cases stay few.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import ExUnit.CaptureLog

  alias HalC2.{Checkpoint, Prop, Store, StreamState, Streams}
  alias HalC2.Checkpoint.OldSecrets

  @moduletag :capture_log
  @case_ms 15_000
  @thread "t1"
  @secret "mc-secret"
  @token "mc-home/access-token"
  @title "Access token found in old checkpoints"
  @at "2026-01-01T00:00:00Z"

  @tag timeout: max(120_000, Prop.numtests(20) * @case_ms)
  property "no checkpoint leads to the MC's own files, whatever a cleaning ran into",
    numtests: Prop.numtests(20),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        final = if result == :ok, do: clean(:none), else: :not_run
        failures = if result == :ok, do: failures(settled(state, :none), final), else: []
        Prop.stop_services()

        (result == :ok and failures == [])
        |> when_fail(
          IO.puts([Prop.report(cmds, history, state, result), "\n", inspect(failures)])
        )
        |> aggregate(command_names(cmds))
      end
    end
  end

  ## The model: the checkpoints by their number, with the user's files each was captured
  ## with and, for one nothing is to be taken out of, its commit; which of them may still
  ## hold the MC's files (a cleaning that was stopped may have come to some); and whether
  ## the user was told.

  def initial_state, do: %{refs: %{}, old: [], told: :no}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :capture, [ordinal(), oneof([:old, :old, :new]), files()]}},
      {1, {:call, __MODULE__, :prune, [ordinal()]}},
      {3, {:call, __MODULE__, :clean, [meanwhile()]}}
    ])
  end

  defp ordinal, do: integer(0, 2)
  defp files, do: vector(2, oneof(["one\n", "two\n"]))

  # What happens during a cleaning.
  defp meanwhile do
    frequency([
      {1, :none},
      {2, {:stopped, integer(1, 14)}},
      {2, {:captured, ordinal(), oneof([:old, :new]), files()}},
      {1, {:pruned, ordinal()}},
      {1, :refused}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, _, :capture, [n, how, files]}),
    do: captured(state, n, how, files, {:call, Map, :get, [result, :commit]})

  def next_state(state, _result, {:call, _, :prune, [n]}), do: pruned(state, n)
  def next_state(state, _result, {:call, _, :clean, [meanwhile]}), do: settled(state, meanwhile)

  defp captured(state, n, how, files, commit) do
    state = pruned(state, n)
    commit = if how == :new, do: commit
    state = put_in(state.refs[n], {files, commit})
    if how == :old, do: %{state | old: [n | state.old]}, else: state
  end

  defp pruned(state, n),
    do: %{state | refs: Map.delete(state.refs, n), old: List.delete(state.old, n)}

  # A stopped one may have told of what it found or not yet; the next one does.
  defp settled(state, {:stopped, _step}) do
    told = if state.old != [] and state.told == :no, do: :maybe, else: state.told
    %{state | told: told}
  end

  defp settled(%{old: [_ | _]} = state, :refused), do: %{state | told: :yes}

  defp settled(state, meanwhile) do
    told = if state.old != [], do: :yes, else: state.told
    state = %{state | told: told, old: []}

    case meanwhile do
      {:captured, n, how, files} -> captured(state, n, how, files, nil)
      {:pruned, n} -> pruned(state, n)
      _ -> state
    end
  end

  def postcondition(state, {:call, _, :clean, [{:stopped, _}]}, result) do
    result.users_kept and result.told <= 1 and (state.told != :yes or result.told == 1) and
      Enum.all?(0..2, &(wrong(state, &1, result.refs[&1]) == nil))
  end

  def postcondition(state, {:call, _, :clean, [meanwhile]}, result),
    do:
      failures(settled(state, meanwhile), result) == [] and
        (meanwhile == :refused or result.held == 0)

  def postcondition(_state, _call, _result), do: true

  # What is wrong after a cleaning that came to its end.
  defp failures(state, result) do
    told =
      case state.told do
        :yes -> [1]
        :maybe -> [0, 1]
        :no -> [0]
      end

    List.flatten([
      if(result.users_kept, do: [], else: :users_moved),
      if(result.told in told, do: [], else: {:told, result.told, state.told}),
      if(result.left in [nil, result.held], do: [], else: {:left, result.left, result.held}),
      if(state.old == [] and result.leaks, do: :leaks, else: []),
      for(n <- 0..2, wrong = wrong(state, n, result.refs[n]), do: {n, wrong, result.refs[n]})
    ])
  end

  defp wrong(state, n, got) do
    case {state.refs[n], got} do
      {nil, %{commit: nil}} ->
        nil

      {nil, _} ->
        :came_back

      {_, %{commit: nil}} ->
        :lost

      {{files, commit}, got} ->
        cond do
          got.status != "ready" ->
            :marked_missing

          users(got, n in state.old) != Enum.zip(["a.txt", "docs/access-token"], files) ->
            :other_files

          commit != nil and got.commit != commit ->
            :rewritten

          true ->
            nil
        end
    end
  end

  # The files of a checkpoint, but for the MC's where they may still be.
  defp users(got, old?),
    do: Enum.sort(if old?, do: Map.delete(got.files, @token), else: got.files)

  ## The commands

  def capture(n, how, [a, token]) do
    repo = repo()
    write!(repo, "a.txt", a)
    write!(repo, "docs/access-token", token)
    write!(repo, @token, "#{@secret} #{System.unique_integer()}\n")
    ref = ref(n)
    home = Application.fetch_env!(:hal_c2, :home)
    if how == :old, do: Application.put_env(:hal_c2, :home, Process.get(:elsewhere))
    :ok = Checkpoint.capture(repo, ref)
    Application.put_env(:hal_c2, :home, home)
    if how == :old, do: OldSecrets.look_again()
    record(n)
    %{commit: commit(ref)}
  end

  def prune(n), do: delete(ref(n))

  # Runs the cleaning, and answers with what the repository and the thread hold then.
  def clean(meanwhile) do
    before = users()
    then = arrange(meanwhile)
    capture_log(fn -> :ok = OldSecrets.run() end)
    Application.delete_env(:hal_c2, :git_command)
    # What the notice counts: those that hold the files as the cleaning ends.
    held = Enum.count(0..2, &((commit = commit(ref(&1))) && files(commit)[@token]))
    then.()
    # `then` captures as another MC would, from files of its own.
    Map.put(observe(users() == before), :held, held)
  end

  ## What gets in a cleaning's way

  defp arrange(:none), do: fn -> :ok end

  # Every git from the `step`th on fails, as for an MC that is gone.
  defp arrange({:stopped, step}) do
    count = scratch("count")

    git_command("""
    echo x >> '#{count}'
    [ "$(wc -l < '#{count}')" -ge #{step} ] && { echo stopped >&2; exit 200; }
    """)

    fn -> :ok end
  end

  defp arrange(:refused) do
    git_command(~s(case "$*" in *mktree*\) echo "cannot make a tree" >&2; exit 128;; esac))
    fn -> :ok end
  end

  # Right before the MC moves the checkpoint's ref, or after the cleaning if it did not.
  defp arrange({:pruned, n}), do: race(n, "update-ref -d #{ref(n)}", fn -> :ok end)

  defp arrange({:captured, n, how, files}) do
    commit = by_hand(ref(n), how, files)

    race(n, "update-ref #{ref(n)} #{commit}", fn ->
      if how == :old, do: OldSecrets.look_again()
      record(n)
    end)
  end

  defp race(n, command, then) do
    raced = scratch("raced")

    git_command("""
    case "$*" in *update-ref*#{ref(n)}*)
      [ -e '#{raced}' ] || { touch '#{raced}'; "$REAL" #{command} >&2; }
    ;; esac
    """)

    fn ->
      if not File.exists?(raced) do
        git(String.split(command, " "))
        then.()
      end
    end
  end

  defp git_command(script) do
    path = scratch("git")
    real = System.find_executable("git")
    File.write!(path, "#!/bin/sh\nREAL='#{real}'\n#{script}\nexec \"$REAL\" \"$@\"\n")
    File.chmod!(path, 0o755)
    Application.put_env(:hal_c2, :git_command, path)
  end

  # A checkpoint's commit as an MC of either version makes it, without its ref.
  defp by_hand(ref, how, [a, token]) do
    index = [{"GIT_INDEX_FILE", scratch("index")}]
    secret = "#{@secret} #{System.unique_integer()}\n"
    files = [{"a.txt", a}, {"docs/access-token", token}]
    files = if how == :old, do: [{@token, secret} | files], else: files

    for {path, text} <- files do
      file = scratch("blob")
      File.write!(file, text)
      blob = String.trim(git!(["hash-object", "-w", file]))
      git!(["update-index", "--add", "--cacheinfo", "100644,#{blob},#{path}"], index)
    end

    tree = String.trim(git!(~w(write-tree), index))
    String.trim(git!(["commit-tree", tree, "-m", "hal-c2 checkpoint ref=#{ref}"]))
  end

  ## What is there

  defp observe(users_kept) do
    state = Streams.state(@thread)

    refs =
      for n <- 0..2, into: %{} do
        commit = commit(ref(n))
        id = Checkpoint.checkpoint_id(Checkpoint.scope_id(@thread), n)
        status = StreamState.fetch(state, "checkpoint", id)["status"]
        {n, %{commit: commit, status: status, files: commit && files(commit)}}
      end

    told = Enum.filter(StreamState.list(state, "turn-item"), &(&1["title"] == @title))

    left =
      for %{"message" => message} <- told do
        case Regex.run(~r/could not clean (\d+)/, message) do
          [_, left] -> String.to_integer(left)
          nil -> 0
        end
      end

    told = %{told: length(told), left: List.first(left)}
    Map.merge(%{refs: refs, leaks: leaks?(), users_kept: users_kept}, told)
  end

  defp files(commit) do
    for path <- lines(git!(["ls-tree", "-r", "--name-only", commit])),
        into: %{},
        do: {path, git!(["show", "#{commit}:#{path}"])}
  end

  # Whether git comes to a file of the MC's from any checkpoint.
  defp leaks? do
    case lines(git!(~w(for-each-ref --format=%\(refname\) refs/hal-c2))) do
      [] -> false
      refs -> git!(["rev-list", "--objects" | refs]) =~ "mc-home"
    end
  end

  # What is the user's: the branches, HEAD, the index and the files.
  defp users do
    for args <- [
          ~w(for-each-ref refs/heads),
          ~w(symbolic-ref HEAD),
          ~w(ls-files --stage),
          ~w(status --porcelain -uall)
        ],
        do: git!(args)
  end

  defp record(n) do
    scope = Checkpoint.scope_id(@thread)
    id = Checkpoint.checkpoint_id(scope, n)

    entity = %{
      "id" => id,
      "threadId" => @thread,
      "scopeId" => scope,
      "ordinalWithinScope" => n,
      "ref" => ref(n),
      "status" => "ready",
      "files" => [],
      "capturedAt" => @at
    }

    {:ok, _} = Streams.commit(@thread, :thread, [{"checkpoint", id, %{"s" => entity}}])
    :ok
  end

  ## A case's repository, thread and services

  defp start do
    home = Prop.scratch_home("checkpoint-old-secrets")
    # The tests' git reads no config of the developer's.
    Prop.put_system_env("GIT_CONFIG_GLOBAL", "/dev/null")
    Prop.put_env(:checkpoint_retry_ms, 1)
    Prop.put_env(:git_command, "git")

    Prop.start_services([
      {Store, path: Path.join(home, "store.sqlite")},
      Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Vcs.Registry},
      {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one}
    ])

    repo = Path.join(HalC2.Paths.canonical(home), "repo")
    Process.put(:elsewhere, Path.join(home, "elsewhere"))
    Process.put(:repo, repo)
    File.mkdir_p!(repo)
    git!(~w(init -q -b main))
    git!(~w(config user.name t))
    git!(~w(config user.email t@t))
    # Where the MC marks each git it runs.
    File.write!(Path.join(repo, ".git/info/exclude"), "/mc-home/git/\n")
    write!(repo, "a.txt", "zero\n")
    git!(~w(add a.txt))
    git!(~w(commit -q -m init))
    write!(repo, "a.txt", "staged\n")
    git!(~w(add a.txt))
    write!(repo, @token, @secret <> "\n")
    Prop.put_env(:home, Path.join(repo, "mc-home"))

    project = %{"id" => "p1", "title" => "App", "workspaceRoot" => repo, "deletedAt" => nil}
    {:ok, _} = Streams.commit("p1", :project, [{"project", "p1", %{"s" => project}}])
    :ok = Streams.flush_shell("p1")

    row = %{"id" => @thread, "projectId" => "p1", "updatedAt" => @at, "deletedAt" => nil}
    run = %{"id" => "run-1", "threadId" => @thread, "ordinal" => 1, "status" => "completed"}
    scope = Checkpoint.scope(@thread, "run-1", "n", nil, repo, @at)

    {:ok, _} =
      Streams.commit(@thread, :thread, [
        {"thread", @thread, %{"s" => row}},
        {"run", "run-1", %{"s" => run}},
        {"checkpoint-scope", scope["id"], %{"s" => scope}}
      ])

    :ok = Streams.flush_shell(@thread)
  end

  defp repo, do: Process.get(:repo)
  defp ref(n), do: Checkpoint.ref(Checkpoint.scope_id(@thread), n)

  defp scratch(name),
    do: Path.join(Path.dirname(repo()), "#{name}-#{System.unique_integer([:positive])}")

  defp commit(ref) do
    case git(["rev-parse", "--verify", "--quiet", ref]) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  defp delete(ref) do
    git!(["update-ref", "-d", ref])
    :ok
  end

  defp lines(out), do: String.split(out, "\n", trim: true)

  defp git!(args, env \\ []) do
    {out, 0} = git(args, env)
    out
  end

  defp git(args, env \\ []),
    do: System.cmd("git", args, cd: repo(), stderr_to_stdout: true, env: env)

  defp write!(root, name, text) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end
end

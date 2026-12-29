defmodule HalC2.Git do
  @moduledoc """
  Runs git for checkpoints and review diffs. Output past `:max_bytes` is dropped
  and reported as truncated, so a huge diff never lands in memory whole.
  """

  require Logger

  # The process asking whether SSH answers for GitHub (`use_gh_for_github/0`).
  @asking HalC2.Git.GitHubSsh

  # The time limit `bounded/2` gives the runs in its process, and the tag it ends them by.
  @bound {__MODULE__, :bound}

  # How long a caller waits on its run's guard or watcher, which answer at once unless
  # the file system or the scheduler has stalled. A bound keeps the wait out of
  # `HalC2.Credo.WaitsInChangingCode`'s way; a helper past it is killed.
  @helper_wait 60_000

  # A git that talks to a remote starts ssh, `git-remote-https` and credential helpers,
  # which can hang on the network long after the caller is gone: such a run always
  # stops its children, under a key of its own when the caller names none. A
  # `submodule update` fetches and clones its submodules the same way.
  @network ~w(fetch pull push clone ls-remote)
  # The most of each output a run past its limit is reported with.
  @said_bytes 2_000

  # What an `:unattended` git is run with, so that nothing it starts can ask. An empty
  # `GIT_ASKPASS` stops git's terminal, `core.askPass` and `SSH_ASKPASS` prompts alike,
  # and Git Credential Manager takes `GCM_INTERACTIVE`. ssh sends its password,
  # passphrase and host key questions to `false`, whatever ssh command git is set to
  # run. A credential helper still answers; without a display one cannot open a window.
  @unattended_env [
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_ASKPASS", ""},
    {"SSH_ASKPASS", "false"},
    {"SSH_ASKPASS_REQUIRE", "force"},
    {"GCM_INTERACTIVE", "never"}
  ]
  @unattended_config ~w(-c credential.interactive=false)
  @displays ~w(DISPLAY WAYLAND_DISPLAY)

  # The commands that run the hooks of a commit, a checkout or a merge.
  @hooked ~w(am checkout cherry-pick commit merge rebase revert switch worktree)

  @type result :: %{status: integer | term, out: binary, err: binary, truncated: boolean}

  @doc """
  Those of `HalC2.Subprocess.Env.repository_vars/0` that the MC's own environment sets, less
  those a call names in its `env` (`[{name, value}]`): the ones every git the MC runs must not
  see.
  """
  @spec inherited_overrides([{String.t(), String.t()}]) :: [String.t()]
  def inherited_overrides(env \\ []) do
    given = MapSet.new(env, fn {name, _} -> to_string(name) end)

    for name <- HalC2.Subprocess.Env.repository_vars(),
        System.get_env(name) != nil,
        name not in given,
        do: name
  end

  @doc """
  An `env -u ...` command prefix (or `[]`) for a git the MC starts without `run/3`:
  put it in front of `git`, as `run/3` does.
  """
  @spec env_prefix() :: [String.t()]
  def env_prefix do
    case env_prefix_args() do
      [] -> []
      args -> ["env" | args]
    end
  end

  @doc "`env_prefix/0` without the `env` itself, for `System.cmd(\"env\", ...)`."
  @spec env_prefix_args() :: [String.t()]
  def env_prefix_args, do: Enum.flat_map(inherited_overrides(), &["-u", &1])

  @doc """
  Runs `git args` in `cwd`. Options: `:env` (`[{name, value}]`), `:unset` (names of
  variables of the MC's environment git does not see, beside the repository-location
  ones the MC inherited, which every run drops unless `:env` names them), `:unattended`
  (nobody asked for this run or waits to answer it: a remote that needs a password or
  a host key confirmed fails at once, and nothing is shown on the machine),
  `:input` (stdin: a binary, or
  an enumerable of binaries streamed to it),
  `:max_bytes` (default 50 MB; bounds stdout, setting `truncated` past it, while
  stderr keeps its own rolling tail of `:max_bytes` without counting against stdout),
  `:timeout` (ms; none by default, or `bounded/2`'s), `:on_stderr` (called
  with each chunk of stderr as it arrives), `:on_stdout` (called with each chunk of
  stdout as it arrives, which is then not held: the result's `out` is empty; git is
  stopped once stdout passes `:max_bytes`, no more of it is passed on, and the
  result is `truncated` with the status `:stopped`),
  `:watch` with `:max_write_bytes` and `:stop_children` (the file or directory git
  may grow by at most that many bytes from its starting size, or from `:write_baseline`
  when given, so multiple steps on one directory tree can share a single budget: past
  it git and what it started are killed
  and the run fails saying so) and `:stop_children` (a key: a git that does not
  finish, or whose caller dies, takes the programs it started with it before this
  returns; see `stop_children/1`. A `fetch`, `pull`, `push`, `clone`, `ls-remote`
  or `submodule update` does so under a key of its own when none is given), `:read` and
  `:write` (files and folders outside the repository git needs, for a project whose agent
  runs in the sandbox: git is then contained too, see `HalC2.Git.Contained`). Fails only when
  git cannot be started, will not exit, or runs past its timeout or its write
  bound, saying which. One that talks to a remote and runs past its timeout also says
  the end of what it had printed: often why the other side did not answer.
  `Application.get_env(:hal_c2, :git_command)` stands in for `git`.

  Most commands wait for one of the MC's turns first (`takes_turn?/1`), a wait `:timeout`
  does not count.
  """
  @spec run(Path.t(), [String.t()], keyword) :: {:ok, result} | {:error, String.t()}
  def run(cwd, args, opts \\ []) do
    case {opts[:timeout], Process.get(@bound)} do
      {nil, {ms, tag}} ->
        case take_turn(args, fn -> run_git(cwd, args, Keyword.put(opts, :timeout, ms)) end) do
          {:error, {:timeout, reason}} -> throw({tag, reason})
          result -> result
        end

      _given ->
        with {:error, {:timeout, reason}} <- take_turn(args, fn -> run_git(cwd, args, opts) end),
             do: {:error, reason}
    end
  end

  # The wait for a turn comes before git's own time limit starts.
  defp take_turn(args, run),
    do: if(takes_turn?(args), do: HalC2.CommandTurns.run(:git, run), else: run.())

  @doc """
  Whether `git args` counts among the commands the MC runs at once
  (`HalC2.CommandTurns`). Those that talk to a remote, or run the user's hooks, take as
  long as those do: they neither wait for a turn nor hold up a status read with one.
  """
  def takes_turn?(args), do: not network?(args) and command_name(args) not in @hooked

  @doc """
  Runs `fun` in place, giving every `run/3` in it that names no `:timeout` of its own
  `ms`: `{:ok, result}`, or `{:error, "git <command> timed out after <ms> ms"}` once one
  runs past it, which ends `fun` there. Within another `bounded/2` in the same process,
  `fun` runs under that one's limit, and a timeout ends the outer one.
  """
  @spec bounded(timeout, (-> result)) :: {:ok, result} | {:error, String.t()} when result: var
  def bounded(ms, fun) do
    case Process.get(@bound) do
      {_ms, _tag} ->
        {:ok, fun.()}

      nil ->
        tag = make_ref()
        Process.put(@bound, {ms, tag})

        try do
          {:ok, fun.()}
        catch
          :throw, {^tag, reason} -> {:error, reason}
        after
          Process.delete(@bound)
        end
    end
  end

  @doc """
  Runs a program the caller streams itself, `fun.(argv, env)`, as `run/3` runs git with
  `:stop_children` and a `:timeout` of `ms`: `argv` is the given one, wrapped, and `env`
  the entries it must be started with. Once it runs past `ms`, or its caller dies, the
  program and what it started are stopped. `fun` returns `{:ok, result}` for a run that
  ended (anything else stops what is left of it); `within/2`'s result.
  """
  @spec stopping([String.t()], timeout, ([String.t()], [{String.t(), String.t()}] -> result)) ::
          {:ok, result} | {:exit, term} | :timeout
        when result: var
  def stopping(argv, ms, fun) do
    stopping_children({__MODULE__, make_ref()}, argv, fn argv, env ->
      within(ms, fn -> fun.(argv, env) end)
    end)
  end

  # The MC, its clients and its plugins read the diffs git writes, so the user's settings
  # for reading diffs in a terminal must not change their form: blank context lines
  # written empty, submodules shown as a log, other path prefixes, or paths from the
  # folder git runs in. No flag undoes the first (upstream #29579, #29852).
  @diff_format ~w(-c diff.suppressBlankEmpty=false -c diff.submodule=short
                  -c diff.relative=false -c diff.noprefix=false -c diff.mnemonicPrefix=false
                  -c diff.srcPrefix=a/ -c diff.dstPrefix=b/)

  defp run_git(cwd, args, opts) do
    case HalC2.Git.Contained.place(cwd) do
      nil -> launch(cwd, args, opts)
      {:ok, place} -> HalC2.Git.Contained.run(place, cwd, args, opts, &launch/3)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # The program as it is started: contained, where `opts` has a `:contain`.
  def launch(cwd, args, opts) do
    # A bare repository among a project's files is not opened as the repository of the
    # folder it sits in, as its config and hooks would then run (a repository that is
    # meant is named: `GIT_DIR`). Reads never take the index lock a user's git needs.
    # A checkout's own `core.fsmonitor` names a program `git status` would run:
    # repository configuration never picks a program for the MC to execute.
    # `env -u` execs git in its place, so a pid or group taken for git stays git's.
    {prompt_env, prompt_config, displays} =
      if opts[:unattended],
        do: {@unattended_env, @unattended_config, @displays},
        else: {[], [], []}

    unset_names =
      Enum.uniq((opts[:unset] || []) ++ displays ++ inherited_overrides(opts[:env] || []))

    unset = Enum.flat_map(unset_names, &["-u", &1])

    # A port leaves out a variable whose value is empty, so `env` sets those: git
    # refuses a `GIT_CONFIG_KEY_<n>` whose `GIT_CONFIG_VALUE_<n>` is missing, and an
    # empty value (`credential.helper =`, which drops the helpers before it) is real.
    # The last value of a name is the one it gets, and a name unset stays unset.
    # The MC reads git's failures in English (a held lock is retried, a locked index
    # explained): `LANGUAGE=C` makes gettext print English whatever language the
    # system speaks, while the rest of the user's locale still reaches hooks. A
    # caller's own `LANGUAGE` wins.
    {empty, env} =
      ([{"GIT_OPTIONAL_LOCKS", "0"}, {"LANGUAGE", "C"} | opts[:env] || []] ++ prompt_env)
      |> Enum.reverse()
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reverse()
      |> Enum.split_with(&match?({_, ""}, &1))

    prefix =
      unset ++
        for {name, ""} <- empty, name not in unset_names, do: name <> "="

    argv =
      if(prefix == [], do: [], else: ["env" | prefix]) ++
        [
          Application.get_env(:hal_c2, :git_command, "git"),
          "-c",
          "safe.bareRepository=explicit",
          "-c",
          "core.fsmonitor=false",
          # The MC reads git's output (and shows some of it to the writer model), so a
          # checkout's colour setting must never colour it. `color.ui` alone does
          # not win over the per-command settings, so those are switched off too.
          "-c",
          "color.ui=false",
          "-c",
          "color.diff=false",
          "-c",
          "color.status=false",
          "-c",
          "color.branch=false",
          "-c",
          "color.grep=false"
          | @diff_format ++ prompt_config ++ args
        ]

    case if(contain = opts[:contain], do: contain.(argv, env), else: {:ok, argv, env}) do
      {:ok, argv, env} -> start(cwd, args, argv, Keyword.put(opts, :env, env))
      {:error, reason} -> {:error, reason}
    end
  end

  defp start(cwd, args, argv, opts) do
    # Always in a task, also without a timeout: Exile's process is linked to the one
    # streaming, and when it stops abnormally (`:kill_timeout`, git gone but its exit
    # status never delivered) that link would take the caller down with it.
    run = fn argv, mark ->
      opts = Keyword.update!(opts, :env, &(&1 ++ mark))
      limit = opts[:timeout] || :infinity

      if limit != :infinity and network?(args),
        do: within_saying(limit, &stream("git", argv, cwd, [{:said, &1} | opts])),
        else: within(limit, fn -> stream("git", argv, cwd, opts) end)
    end

    key = opts[:stop_children] || network_key(args)
    # What git writes on disk is bounded as its output is: a watcher measures the
    # watched file or directory as git runs and kills its group past the bound, and
    # the growth is measured once more when it ends, for a git that finished
    # between two looks.
    watch = opts[:watch]
    max_write = opts[:max_write_bytes]

    before =
      if watch && max_write && key do
        case opts[:write_baseline] do
          n when is_integer(n) -> n
          nil -> watched_bytes(watch)
        end
      end

    # A caller-given baseline may already be spent by earlier steps of one budget.
    if is_integer(opts[:write_baseline]) and is_integer(before) and
         watched_bytes(watch) - before > max_write do
      {:error,
       "git #{command_name(args)} to #{Enum.join(List.wrap(watch), ", ")} wrote more than #{max_write} bytes"}
    else
      watching = if(is_integer(before), do: watch_writes(watch, max_write, key, before))

      result =
        case if(key, do: stopping_children(key, argv, run), else: run.(argv, [])) do
          {:ok, result} ->
            result

          {:exit, reason} ->
            {:error, "git #{command_name(args)} exited: #{inspect(reason)}"}

          :timeout ->
            {:error, {:timeout, timed_out(args, opts)}}

          {:timeout, said} ->
            {:error, {:timeout, "#{timed_out(args, opts)}. It had printed:\n#{said}"}}
        end

      case watching do
        nil ->
          result

        {watcher, flag, before} ->
          # A watcher stopping git's group finishes first, so what git started is gone
          # once this returns.
          ref = Process.monitor(watcher)
          send(watcher, :stop)

          receive do
            {:DOWN, ^ref, :process, _, _} -> :ok
          after
            @helper_wait ->
              Process.exit(watcher, :kill)
              Process.demonitor(ref, [:flush])
          end

          if :atomics.get(flag, 1) == 1 or watched_bytes(watch) - before > max_write,
            do:
              {:error,
               "git #{command_name(args)} to #{Enum.join(List.wrap(watch), ", ")} wrote more than #{max_write} bytes"},
            else: result
      end
    end
  end

  defp timed_out(args, opts),
    do: "git #{command_name(args)} timed out after #{opts[:timeout]} ms"

  # `run/3`'s `:stop_children` for a network git whose caller named none.
  defp network_key(args), do: if(network?(args), do: {__MODULE__, make_ref()})

  defp network?(["-c", _pair | rest]), do: network?(rest)
  defp network?(["submodule" | rest]), do: "update" in rest
  defp network?([command | _rest]), do: command in @network
  defp network?([]), do: false

  # The subcommand of `args` as a failure names it, past the `-c name=value`
  # pairs a caller may put first (a fetch's credential helper, say).
  defp command_name(["-c", _pair | rest]), do: command_name(rest)
  defp command_name([command | _rest]), do: command
  defp command_name([]), do: ""

  # Watches `watch` (a path, or the paths git writes under) while git runs: past
  # `max_write` bytes above `before` it records the breach in the flag and kills git's
  # group (`stop_children/1`). Checks once a second, as a directory of many files
  # is not measured for less than that. Callers watching a shared directory serialize
  # writers or watch directories of their own, and pass `:write_baseline` when multiple
  # steps share one budget. The watcher ends with the caller that started it, as well as
  # when `run/3` is done with it.
  defp watch_writes(watch, max_write, key, before) do
    flag = :atomics.new(1, [])
    caller = self()

    watcher =
      HalC2.Pump.spawn(__MODULE__, %{
        watch: watch,
        max_write: max_write,
        key: key,
        before: before,
        flag: flag,
        caller: caller,
        ref: nil
      })

    {watcher, flag, before}
  end

  @doc false
  # `HalC2.Pump`'s step for `stopping_children/3`'s guard: it watches the caller and,
  # when the caller ends before the run does, stops what git started.
  # It makes the run's file itself once it watches, and tells the caller how that went
  # (to `reply`, an alias the caller drops when it stops waiting): a caller that dies
  # while the file is made cannot leave it behind, because the guard's stop comes after
  # the file exists. A caller that gave up waiting sends `:abort`, which the guard reads
  # only once the file is made, so the guard removes it whenever that is.
  # The run file is `run_file/1`'s, named by this MC under its own `state/git`.
  # sobelow_skip ["Traversal.FileModule"]
  def step(%{guard: file, caller: caller, reply: reply} = guard, :start) do
    ref = Process.monitor(caller)
    made = with :ok <- File.mkdir_p(Path.dirname(file)), do: File.touch(file)
    send(reply, {__MODULE__, :guarding, self(), made})

    case made do
      :ok -> {:receive, %{DOWN: true, abort: true}, :infinity, %{guard | ref: ref}}
      {:error, _reason} -> {:done, :ok}
    end
  end

  def step(%{guard: file, ref: ref}, {:message, {:DOWN, ref, :process, _pid, _reason}}) do
    stop_run(file)
    {:done, :ok}
  end

  def step(%{guard: file}, {:message, :abort}) do
    stop_run(file)
    {:done, :ok}
  end

  # `HalC2.Pump`'s step for `watch_writes/3`'s watcher: it watches the caller first,
  # then looks at the growth once a second until the caller ends or the bound is passed.
  def step(%{caller: caller} = watcher, :start),
    do: {:receive, %{DOWN: true, stop: true}, 1_000, %{watcher | ref: Process.monitor(caller)}}

  def step(%{ref: ref}, {:message, {:DOWN, ref, :process, _pid, _reason}}), do: {:done, :ok}

  def step(_watcher, {:message, :stop}), do: {:done, :ok}

  def step(watcher, {:message, _other}),
    do: {:receive, %{DOWN: true, stop: true}, 1_000, watcher}

  def step(watcher, :timeout) do
    if watched_bytes(watcher.watch) - watcher.before > watcher.max_write do
      :atomics.put(watcher.flag, 1, 1)
      stop_children(watcher.key)
      {:done, :ok}
    else
      {:receive, %{DOWN: true, stop: true}, 1_000, watcher}
    end
  end

  defp watched_bytes(watch),
    do: Enum.reduce(List.wrap(watch), 0, fn path, total -> total + tree_bytes(path) end)

  @doc """
  The bytes at `path`: a file's, or every file under a directory, links counted
  as themselves. What goes or cannot be read while git works counts as nothing.
  """
  def tree_bytes(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> Enum.sum(Enum.map(names, &tree_bytes(Path.join(path, &1))))
          _ -> 0
        end

      {:ok, %{size: size}} ->
        size

      _ ->
        0
    end
  end

  # The program claims its run file as it starts, adding its pid and, where marks cannot
  # be read, its start (spaces as `_`), so the claim is still one rename.
  @claim ~S"""
  s=; [ -d /proc/self ] || s=.$(LC_ALL=C TZ=UTC ps -o lstart= -p $$ | tr ' ' _)
  mv "$0" "$0.$$$s" 2>/dev/null || exit 1; exec "$@"
  """

  # Exile starts a program as the leader of its own session, so its children are in the
  # group its pid names; killing the task signals only the program, and only afterwards.
  # A caller that cannot run its own cleanup (killed, or a link's exit it does not
  # trap) has a guard that watches it do so.
  #
  # The program is told where `stop_children/1` finds it by a file of the run's own
  # under `state/git`: the run's guard creates it, and the program claims it before it
  # becomes git by renaming it to carry its pid (Exile's stream does not tell it). A
  # rename is atomic, so `stop_children/1` deleting the unclaimed file first means a
  # program that has not claimed it yet never will: it finds the file gone and exits
  # instead of becoming git. There is no mark to outlive the run: a stop with no run in
  # progress finds no file and writes none, and the run removes its file, claimed or
  # not, once it ends (the guard's stop does when the caller is gone).
  #
  # The file's name ends in the run's mark, which git and what it starts carry in their
  # environment, so a stop signals the group only while it is the run's (`stop_run/1`).
  # Where marks cannot be read (no `/proc`: macOS) the program adds its start, as `ps`
  # tells it, to its claim, so a stop knows its group while it leads it.
  # The run file is `run_file/1`'s, named by this MC under its own `state/git`.
  # sobelow_skip ["Traversal.FileModule"]
  defp stopping_children(key, argv, run) do
    {mark, entry} = HalC2.Subprocess.Orphans.new_mark()
    file = run_file(key, mark)
    reply = Process.alias([:reply])
    guard = HalC2.Pump.spawn(__MODULE__, %{guard: file, caller: self(), reply: reply, ref: nil})

    receive do
      {__MODULE__, :guarding, ^guard, :ok} ->
        :ok

      {__MODULE__, :guarding, ^guard, {:error, reason}} ->
        raise File.Error, reason: reason, action: "create run file", path: file
    after
      # A guard still making the file (a slow disk) removes it once it has: killing it
      # could land after the file is made, leaving it behind.
      @helper_wait ->
        Process.unalias(reply)

        receive do
          {__MODULE__, :guarding, ^guard, _made} -> :ok
        after
          0 -> :ok
        end

        send(guard, :abort)
        raise File.Error, reason: :etimedout, action: "create run file", path: file
    end

    result =
      try do
        run.(["sh", "-c", @claim, file | argv], [entry])
      catch
        # The caller is stopping (`within/2`): what git started goes first.
        :exit, reason ->
          stop_run(file)
          Process.exit(guard, :kill)
          exit(reason)
      end

    # The guard goes last, so a caller killed during the cleanup still has it; its stop
    # on a run already cleaned up finds nothing to do.
    if match?({:ok, {:ok, _}}, result),
      do: Enum.each([file | claimed(file)], &File.rm/1),
      else: stop_run(file)

    Process.exit(guard, :kill)
    result
  end

  @doc """
  Kills what a `run/3` with `stop_children: key` still has running, git and the programs
  it started, and returns once they are gone. Nothing when it has ended.
  """
  def stop_children(key) do
    prefix = children_prefix(key)
    dir = Path.dirname(prefix)

    for name <- ls(dir), String.starts_with?(name, Path.basename(prefix)), uniq: true do
      [hash, run | _] = String.split(name, ".")
      Path.join(dir, hash <> "." <> run)
    end
    |> Enum.each(&stop_run/1)
  end

  # Removing the unclaimed file is the stop for a program yet to claim it; a claimed one
  # names the group to kill.
  # The run file is `run_file/1`'s, named by this MC under its own `state/git`.
  # sobelow_skip ["Traversal.FileModule"]
  defp stop_run(file) do
    with {:error, _} <- File.rm(file) do
      mark = file |> Path.basename() |> String.split(".") |> List.last()

      for path <- claimed(file) do
        with "." <> claim <- String.replace_prefix(path, file, ""),
             %{} = group <- claimed_group(claim, mark),
             do: stop_group(HalC2.Subprocess.confirm_group(group))

        File.rm(path)
      end
    end

    :ok
  end

  @doc false
  # The process group a run's claim `<pid>[.<start>]` names, as
  # `HalC2.Subprocess.program_group/2` gives it, for a run with the mark `mark`; nil for
  # a claim that does not read. It was never seen leading: a member is the run's by its
  # mark, or the leader by its start.
  @spec claimed_group(String.t(), String.t()) :: HalC2.Subprocess.group() | nil
  def claimed_group(claim, mark) do
    {pid, started} =
      case String.split(claim, ".", parts: 2) do
        [pid, started] -> {pid, started |> String.replace("_", " ") |> String.trim()}
        [pid] -> {pid, ""}
      end

    case Integer.parse(pid) do
      {id, ""} when id > 0 ->
        %{id: id, leader: if(started != "", do: started), mark: mark, seen: nil}

      _ ->
        nil
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  # `<os pid>-<key hash>.<run's mark>`, and `.<claim>` once the program claimed it.
  defp children_prefix(key),
    do: Path.join([HalC2.Paths.state_dir(), "git", "#{System.pid()}-#{:erlang.phash2(key)}."])

  defp run_file(key, mark), do: children_prefix(key) <> mark

  defp claimed(file) do
    dir = Path.dirname(file)
    name = Path.basename(file) <> "."
    for entry <- ls(dir), String.starts_with?(entry, name), do: Path.join(dir, entry)
  end

  # SIGKILL cannot be held off, so this waits only for the kernel to take them down. A
  # group that is no longer the run's is left alone (`HalC2.Subprocess.signal_group/2`).
  defp stop_group(group, tries \\ 100) do
    case HalC2.Subprocess.signal_group(group, :sigkill) do
      :ok when tries > 0 ->
        Process.sleep(50)
        stop_group(group, tries - 1)

      :ok ->
        Logger.warning("git's process group #{group.id} outlived SIGKILL")

      _gone ->
        :ok
    end
  end

  # Killing the task takes the program with it: Exile stops a process its owner
  # left, and the task stays linked so killing the caller takes both. Exits are
  # trapped around the wait, so a task that exits abnormally reports
  # `{:exit, reason}` here instead of taking the caller with it. A caller that did
  # not trap exits itself still stops on another process's exit signal (its
  # supervisor's `:shutdown`, a linked owner's crash) as it would have, taking the
  # task with it, rather than carrying on once the task is done. It stops by
  # `exit/1`, so the `after` cleanups up its stack run, and marks itself stopped, so a
  # catch-all up there that would take the exit for git's failure ends it instead
  # (`exit_if_stopped/0`).
  @doc """
  Runs `fun` in a task given `ms` to finish (`nil` runs it in place):
  `{:ok, result}`, `{:exit, reason}` or `:timeout`.
  """
  def within(nil, fun), do: {:ok, fun.()}

  def within(ms, fun) do
    trap = Process.flag(:trap_exit, true)
    task = Task.async(fun)

    try do
      await(task, ms, trap)
    after
      # The task may still be ending: unlinked, its exit is here by now or never comes.
      Process.unlink(task.pid)

      receive do
        {:EXIT, pid, _reason} when pid == task.pid -> :ok
      after
        0 -> :ok
      end

      Process.flag(:trap_exit, trap)

      # A caller that did not trap exits stops on a linked process's failure, as it
      # would have.
      with false <- trap, {:failed, reason} <- HalC2.Exits.untrapped(), do: stopped(reason)
    end
  end

  # `within/2` for `fun`, which `stream/4` with the `:said` it is given: a run past `ms` is
  # `{:timeout, text}` when it had printed something, stderr first. What it printed is kept
  # apart from its task, which is killed.
  defp within_saying(ms, fun) do
    said = {:ets.new(__MODULE__, [:public]), self()}

    try do
      with :timeout <- within(ms, fn -> fun.(said) end) do
        {table, _caller} = said

        text =
          for(kind <- [:stderr, :stdout], {_, tail} <- :ets.lookup(table, kind), do: tail)
          |> Enum.map(&(&1 |> String.replace_invalid() |> String.trim()))
          |> Enum.reject(&(&1 == ""))
          |> Enum.join("\n")

        if text == "", do: :timeout, else: {:timeout, text}
      end
    after
      said |> elem(0) |> :ets.delete()
    end
  end

  defp say(nil, _kind, _data), do: :ok

  defp say({table, caller}, kind, data) do
    before = for {_, tail} <- :ets.lookup(table, kind), do: tail
    :ets.insert(table, {kind, tail_bytes([before, data], @said_bytes)})

    # Tests let the limit of a run pass at what it said, by sending `caller`
    # `{HalC2.Git, :overdue}`: `{module, function, args}`, called with `caller` and that.
    case Application.get_env(:hal_c2, :git_said_hook) do
      {m, f, a} -> apply(m, f, a ++ [caller, IO.iodata_to_binary(data)])
      nil -> :ok
    end
  end

  @doc """
  Ends the calling process if it was stopped while `within/2` waited, with the reason
  it was stopped for; `:ok` otherwise. A catch-all around git that goes on with work
  calls it first: what it caught may be that stop, which is not git's failure.
  """
  def exit_if_stopped do
    case Process.get({__MODULE__, :stopped}) do
      nil -> :ok
      {:stopped, reason} -> exit(reason)
    end
  end

  defp stopped(reason) do
    Process.put({__MODULE__, :stopped}, {:stopped, reason})
    exit(reason)
  end

  defp await(%Task{ref: ref, pid: pid} = task, ms, trap) do
    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {:ok, result}

      {:DOWN, ^ref, _, _, reason} ->
        {:exit, reason}

      {:EXIT, from, reason} when from != pid and not trap and reason != :normal ->
        Task.shutdown(task, :brutal_kill)
        stopped(reason)

      {__MODULE__, :overdue} ->
        overdue(task)
    after
      ms -> overdue(task)
    end
  end

  defp overdue(task) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      {:exit, reason} -> {:exit, reason}
      nil -> :timeout
    end
  end

  defp stream(name, argv, cwd, opts) do
    max = Keyword.get(opts, :max_bytes, 50_000_000)
    said = opts[:said]

    # Git that closed its output gets time to exit before it is killed: on a machine
    # deep in swap that takes longer than Exile's default.
    exile_opts =
      [
        cd: cwd,
        env: HalC2.Subprocess.Env.overlay(Keyword.get(opts, :env, [])),
        stderr: :consume,
        ignore_epipe: true,
        exit_timeout: 30_000
      ] ++
        case opts[:input] do
          nil -> []
          # No chunk for empty input: Exile raises on an empty write.
          input when is_binary(input) -> [input: Enum.reject([input], &(&1 == ""))]
          input -> [input: input]
        end

    {out, {err, _}, out_size, status} =
      argv
      |> Exile.stream(exile_opts)
      |> Enum.reduce_while({[], {[], 0}, 0, nil}, fn
        {:stdout, data}, {out, err, out_size, status} when out_size < max ->
          say(said, :stdout, data)
          out_size = out_size + IO.iodata_length(data)

          # A caller taking stdout as it arrives (`:on_stdout`) does not have it
          # held here as well. It has all it takes once stdout passes `max`:
          # git is stopped there (halting the stream closes its output and ends
          # it) rather than drained to its deadline into a caller that gives the
          # run up anyway.
          if on_stdout = opts[:on_stdout] do
            on_stdout.(IO.iodata_to_binary(data))

            if out_size > max,
              do: {:halt, {out, err, out_size, :stopped}},
              else: {:cont, {out, err, out_size, status}}
          else
            {:cont, {[out, data], err, out_size, status}}
          end

        {:stdout, data}, {out, err, out_size, status} ->
          out_size = out_size + IO.iodata_length(data)

          if opts[:on_stdout],
            do: {:halt, {out, err, out_size, :stopped}},
            else: {:cont, {out, err, out_size, status}}

        {:stderr, data}, {out, {err, kept}, out_size, status} ->
          say(said, :stderr, data)
          if on_stderr = opts[:on_stderr], do: on_stderr.(data)

          # A rolling tail, not a head that fills and then discards: the
          # lines a caller acts on are at the end of a long stderr. It is
          # cut back to `max` only once it holds twice that, so a chatty git
          # costs linear copying. Stderr keeps its own bound and does not
          # count against stdout's `max_bytes` or `truncated`.
          length = IO.iodata_length(data)

          err =
            if kept + length > 2 * max,
              do: {tail_bytes([err, data], max), max},
              else: {[err, data], kept + length}

          {:cont, {out, err, out_size, status}}

        {:exit, status}, {out, err, out_size, _} ->
          {:cont, {out, err, out_size, status}}
      end)

    out = IO.iodata_to_binary(out)
    err = IO.iodata_to_binary(err)

    {:ok,
     %{
       status: exit_code(status),
       out: binary_part(out, 0, min(byte_size(out), max)),
       # stderr keeps its tail: the lines a caller acts on (a refusal, the
       # last lines of a failure) are at the end, not the start.
       err:
         binary_part(
           err,
           byte_size(err) - min(byte_size(err), max),
           min(byte_size(err), max)
         ),
       truncated: out_size > max
     }}
  rescue
    error -> {:error, "#{name} could not be started: #{Exception.message(error)}"}
  catch
    # Exile exits the caller when the program outlives every signal (`:kill_timeout`).
    :exit, reason -> {:error, "#{name} did not exit: #{inspect(reason)}"}
  end

  # Tracing is off, as a trace of a fetch can carry its credentials into an error.
  @untraced ~w(GIT_TRACE GIT_TRACE_CURL GIT_TRACE_CURL_NO_DATA GIT_CURL_VERBOSE
               GIT_TRACE_PACKET GIT_TRACE_PACKFILE GIT_TRACE_SETUP GIT_TRACE2
               GIT_TRACE2_EVENT GIT_TRACE2_PERF)

  @doc """
  `run/3`'s `:env` and `:unset` for git in a repository the MC keeps for itself, such
  as the code review plugin's clones: the user's git config is left out (its
  `insteadOf` can turn an HTTPS address into SSH, and its hooks have no business
  there), git never prompts, an inherited `GIT_SSL_NO_VERIFY` does not turn off a
  server's certificate check, nor `GIT_CONFIG` point `git config` at another file
  than the one a fetch reads, and tracing is off.

  `repository` is the directory git runs in, or nil (`git init`). One with no `.git` in
  it is a bare repository and is named to git (`GIT_DIR`), as `run/3` has git look
  for none on its own.
  """
  def isolated(repository) do
    bare =
      if repository && not File.exists?(Path.join(repository, ".git")),
        do: [{"GIT_DIR", repository}],
        else: []

    [
      env:
        bare ++
          [
            {"GIT_TERMINAL_PROMPT", "0"},
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            {"GIT_CONFIG_NOSYSTEM", "1"},
            {"GIT_TRACE_REDACT", "1"}
          ],
      unset: ["GIT_CONFIG", "GIT_SSL_NO_VERIFY" | @untraced]
    ]
  end

  @doc "Runs git and returns its stdout when it exits 0."
  @spec ok(Path.t(), [String.t()], keyword) :: {:ok, binary} | {:error, term}
  def ok(cwd, args, opts \\ []) do
    case run(cwd, args, opts) do
      {:ok, %{status: 0, out: out}} -> {:ok, out}
      {:ok, %{status: status, err: err}} -> {:error, {status, String.trim(err)}}
      error -> error
    end
  end

  @doc """
  The path git printed as `out` (`rev-parse --show-toplevel`, `--git-dir`, `--git-path`):
  all of it but the newline git ends it with, as a folder's name may end in a space.
  """
  def path(out), do: String.replace_suffix(out, "\n", "")

  @doc """
  The path `text`, a file git keeps one in (`commondir`), holds. As git reads it, a line
  end of Windows is no part of it either.
  """
  def path_in_file(text), do: text |> path() |> String.trim_trailing("\r")

  @doc """
  The checked-out branch, or nil when HEAD is detached. `opts` go to `run/3`; nil too when
  git fails or runs past a `:timeout` given.
  """
  def current_branch(root, opts \\ []) do
    # The full ref, not `--short`: a tag of the same name makes git print `heads/<name>`.
    case ok(root, ~w(symbolic-ref -q HEAD), opts) do
      {:ok, "refs/heads/" <> branch} ->
        String.trim(branch) |> then(&if(&1 == "", do: nil, else: &1))

      _ ->
        nil
    end
  end

  @doc """
  The branch this one merges into: its gh-merge-base, the branch it tracks when
  that is another branch (it was cut from it), the remote's default branch,
  then main or master; remote-tracking refs preferred. An unqualified name is the primary
  remote's branch, which a pull request is opened against (`compared_base/2` otherwise).
  """
  def base_branch(root, branch), do: base_branch(root, branch, fn _candidate -> nil end)

  @doc """
  The base to show a branch's changes against. As `base_branch/2`, but the default branch
  is taken from where the local one tracks it: beside a fork that lags behind, that is the
  repository the work is based on, and its commits are not the branch's (upstream #15393).
  A base named with its remote stays that one.
  """
  def compared_base(root, branch) do
    base_branch(root, branch, fn default ->
      with %{remote: remote, ref: ref} when is_binary(remote) <- upstream(root, default),
           true <- ref?(root, "refs/remotes/#{ref}") do
        ref
      else
        _ -> nil
      end
    end)
  end

  # `followed` answers the ref to take for the default branch, or nil.
  defp base_branch(root, branch, followed) do
    configured = git_line(root, ["config", "--get", "branch.#{branch}.gh-merge-base"])
    remote = primary_remote(root)

    # A base named on any remote ("upstream/main") is that remote's branch, not origin's.
    if configured not in [nil, ""] and ref?(root, "refs/remotes/#{configured}"),
      do: configured,
      else: base_branch(root, branch, configured, remote, followed)
  end

  defp base_branch(root, branch, configured, remote, followed) do
    default =
      remote &&
        case git_line(root, ["symbolic-ref", "refs/remotes/#{remote}/HEAD"]) do
          "refs/remotes/" <> rest -> String.replace_prefix(rest, "#{remote}/", "")
          _ -> nil
        end

    # A branch tracking another branch was cut from it, so that branch is its
    # base; tracking its own name (or itself under a remote's prefix) says nothing.
    # The tracked ref keeps its remote ("upstream/develop"), so the candidate loop
    # cannot substitute the primary remote's branch of the same name.
    tracked =
      case upstream(root, branch) do
        %{remote: nil, ref: name} ->
          if same_branch?(root, branch, name), do: nil, else: name

        %{remote: remote, ref: ref} ->
          if same_branch?(root, branch, String.replace_prefix(ref, "#{remote}/", "")),
            do: nil,
            else: ref

        _ ->
          nil
      end

    defaults = if default in [nil, ""], do: ["main", "master"], else: [default]

    [configured, tracked, default, "main", "master"]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map(fn named ->
      named
      |> String.replace_prefix("origin/", "")
      |> then(
        &if(remote && remote != "origin",
          do: String.replace_prefix(&1, "#{remote}/", ""),
          else: &1
        )
      )
      |> then(&{&1, &1 == named and &1 in defaults})
    end)
    |> Enum.reject(fn {candidate, _default?} -> candidate == "" or candidate == branch end)
    |> Enum.find_value(fn {candidate, default?} ->
      ref = if default?, do: followed.(candidate)

      cond do
        ref -> ref
        # A candidate that already names its remote ("upstream/develop") is that ref.
        ref?(root, "refs/remotes/#{candidate}") -> candidate
        remote && ref?(root, "refs/remotes/#{remote}/#{candidate}") -> "#{remote}/#{candidate}"
        ref?(root, "refs/heads/#{candidate}") -> candidate
        true -> nil
      end
    end)
  end

  @doc """
  What `branch` tracks, read from its config rather than git's shortened name (a local
  branch called "origin/feature/tax" makes git print the upstream "remotes/origin/..."):
  `%{remote: name | nil, ref: "origin/feature/tax"}`, or nil. A branch that tracks a local
  branch has no remote (git writes "." for it). `opts` go to `run/3`; nil too when git
  fails or runs past a `:timeout` given.
  """
  def upstream(root, branch, opts \\ []) do
    remote = git_line(root, ["config", "--get", "branch.#{branch}.remote"], opts)
    merge = git_line(root, ["config", "--get", "branch.#{branch}.merge"], opts)

    case {remote, merge} do
      {r, "refs/heads/" <> name} when r not in [nil, ""] ->
        if r == ".", do: %{remote: nil, ref: name}, else: %{remote: r, ref: "#{r}/#{name}"}

      _ ->
        nil
    end
  end

  @doc "`origin` when it exists, else the first remote, or nil."
  def primary_remote(root) do
    remotes = remotes(root)
    if "origin" in remotes, do: "origin", else: List.first(remotes)
  end

  @doc "The repository's remote names, or [] when it has none or git fails."
  def remotes(root) do
    case ok(root, ["remote"]) do
      {:ok, out} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end

  @doc """
  The repository's remotes with the URL each is fetched from (`remote_url/2`; nil when it
  has none), `[{name, url}]` in the order git lists them, or [] when git fails. Read from
  the configuration, as `git remote -v` also prints a partial clone's filter after the
  URL (upstream #16316) and applies `insteadOf`.
  """
  def remote_urls(root) do
    case ok(root, ["config", "-z", "--get-regexp", "^remote\\..+\\.[^.]+$"]) do
      {:ok, out} ->
        out
        |> String.split("\0", trim: true)
        |> Enum.reduce(%{}, fn entry, remotes ->
          [key | value] = String.split(entry, "\n", parts: 2)
          [_, name, option] = Regex.run(~r/^remote\.(.+)\.([^.]+)$/s, key)
          url = if option == "url", do: List.first(value)
          Map.update(remotes, name, url, &(&1 || url))
        end)
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc """
  What `git remote -v` lists, `[{name, url, "fetch" | "push"}]` in git's order, or [] when
  git fails: the addresses git connects to, with `insteadOf` applied. An address is whole,
  spaces and all, without the filter git prints after a partial clone's.
  """
  def listed_remotes(root) do
    case ok(root, ~w(remote -v)) do
      {:ok, out} ->
        for line <- String.split(out, "\n"),
            [_, name, url, use] <-
              [Regex.run(~r/^(\S+)\t(.+) \((fetch|push)\)(?: \[[^\]]*\])?$/, line)],
            do: {name, url, use}

      _ ->
        []
    end
  end

  @doc """
  The URL `remote` is fetched from, as configured (before any `insteadOf`), or nil. A
  remote can list more than one URL, a push mirror after the first; git fetches from
  the first, where `git config --get` would answer the last.
  """
  def remote_url(root, remote) do
    case ok(root, ["config", "--get-all", "remote.#{remote}.url"]) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> List.first()
      _ -> nil
    end
  end

  @doc """
  Whether the local `branch` is the branch `name` itself: named `name`, or `name` under
  a remote's prefix ("upstream/effect-atom" for "effect-atom" when "upstream" is a
  remote). Any other prefix ("fix/main" for "main") names a branch of its own.
  """
  def same_branch?(root, branch, name) do
    branch == name or Enum.any?(remotes(root), &(branch == "#{&1}/#{name}"))
  end

  @doc """
  Whether another branch sits on `name`'s path, so git cannot create it: branches are
  files under `refs/heads`, and `hal-c2` and `hal-c2/x` would need one path to be both
  a file and a folder. A branch named exactly `name` is not in the way.
  """
  def branch_path_taken?(root, name), do: branch_in_the_way(root, name) != nil

  @doc "The branch that sits on `name`'s path (`branch_path_taken?/2`), or nil."
  def branch_in_the_way(root, name) do
    [first | _] = String.split(name, "/")

    case ok(root, ["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/#{first}"]) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> Enum.find(&on_path?(&1, name))
      _ -> nil
    end
  end

  @doc "Whether any of `branches` sits on `name`'s path (`branch_path_taken?/2`)."
  def branch_path_taken_by?(branches, name), do: Enum.any?(branches, &on_path?(&1, name))

  defp on_path?(branch, name),
    do: String.starts_with?(name, branch <> "/") or String.starts_with?(branch, name <> "/")

  @doc """
  Has every git the MC starts (its own, its agents' and its terminals') reach GitHub
  with the GitHub CLI's sign-in when there is one: GitHub's SSH addresses go over
  HTTPS, and `gh auth git-credential` answers for them. An MC running as a service
  has no SSH agent, so a key behind a passphrase never answers there.

  Where SSH does answer for GitHub, git is left on SSH: the CLI's sign-in has no
  `workflow` scope when it was made for SSH, and HTTPS would refuse a push that
  changes a workflow. Only an MC with an SSH agent asks (`ssh -T git@github.com`,
  which GitHub greets for a key it takes, the agent's or a file's), so a service
  stays off the network here, and an MC without an agent stays on HTTPS even where
  a key file without a passphrase would answer.

  On SSH, git reaches GitHub's addresses as it is configured, and `gh auth
  git-credential` still answers for its HTTPS ones.

  Asking does not hold up the caller (the upgrader, at boot). It runs in a process
  of its own; until SSH answers or is refused, git keeps SSH if the last call chose
  it and goes over HTTPS otherwise, and an SSH that cannot reach GitHub or runs past
  its time leaves that route as it is. Calls run one at a time, and a later one stops
  an earlier one still asking. Returns `{:asking, pid}` while it asks, the process
  ending once git has the answer, and `:ok` when there was nothing to ask. Each
  choice is logged with why.

  A user's own `https://github.com/` rule would undo the rewrite (git rewrites an
  address once, by the longest matching prefix, and the first one on a tie), so the
  file also holds a rule for each first character of an owner's name, one character
  longer than theirs, that keeps the address on HTTPS. It beats any rule for the
  whole host, one to an HTTPS mirror as much as one to SSH. A rule for one owner
  (`https://github.com/acme/`) is longer and still wins: an `insteadOf` for a fetch
  (a push stays on HTTPS, as git takes a `pushInsteadOf` over any `insteadOf`), a
  `pushInsteadOf` for a push.

  Git includes a file the MC owns and writes again on each call (at boot and after
  a hot update), so a later sign-in or sign-out reaches git already running too.

  The probe asks plain `ssh`, not git's configured SSH command (`GIT_SSH`,
  `GIT_SSH_COMMAND`, `core.sshCommand`). A key that only reaches git through such
  a setting is therefore classified as refused and git goes over HTTPS.
  """
  def use_gh_for_github do
    file = Path.join(HalC2.Paths.state_dir(), "github.gitconfig")
    # The upgrader calls at boot, and a hot update from whichever process asks for it.
    :global.trans({@asking, self()}, fn -> set_up_github(file) end, [node()])
  end

  defp set_up_github(file) do
    include(file)
    stop_asking()

    case github_route() do
      {:ask, ssh, %{https: https, ssh: on_ssh} = configs} ->
        # SSH the last call chose stands until SSH answers otherwise. Recognised by
        # its marker, not byte for byte: the file embeds the gh path of its day.
        # The provisional write is the fresh config of whichever route stands,
        # so a moved gh is picked up at once even when the probe then cannot
        # reach GitHub and writes nothing itself.
        provisional =
          if match?({:ok, "# GitHub answers SSH" <> _}, File.read(file)),
            do: on_ssh,
            else: https

        write_config(file, provisional)

        # Bounded, so a caller that died before `:ask` leaves nothing waiting.
        {:ok, pid} =
          Task.start(fn ->
            receive do
              :ask -> ask_ssh(file, ssh, configs)
            after
              10_000 -> :ok
            end
          end)

        Process.register(pid, @asking)
        send(pid, :ask)
        {:asking, pid}

      config ->
        write_config(file, config)
        :ok
    end
  end

  # GIT_CONFIG_COUNT entries come after every config file, as `-c` does. Every program
  # the MC starts inherits them, so they are set in an order a concurrent spawn never
  # sees half of: the key and value first, then the count that makes them visible.
  defp include(file) do
    {set, unset} = include_env(System.get_env(), file)
    Enum.each(set, fn {name, value} -> System.put_env(name, value) end)
    Enum.each(unset, &System.delete_env/1)
  end

  @doc false
  # The `{set, unset}` that has `env`'s GIT_CONFIG_COUNT entries include `file`, the
  # count last in `set`. git refuses every entry when one of the first COUNT keys or
  # values is missing (`missing config value GIT_CONFIG_VALUE_0`), and so would every
  # program the MC starts: an MC started from such an environment keeps only the
  # complete entries, as does one whose count is not a number. Nothing when `file` is
  # already included and the entries are whole.
  @spec include_env(%{String.t() => String.t()}, Path.t()) ::
          {[{String.t(), String.t()}], [String.t()]}
  def include_env(env, file) do
    count =
      case Integer.parse(env["GIT_CONFIG_COUNT"] || "0") do
        {count, ""} when count >= 0 -> count
        _ -> 0
      end

    whole =
      for n <- 0..(count - 1)//1,
          key when is_binary(key) <- [env["GIT_CONFIG_KEY_#{n}"]],
          value when is_binary(value) <- [env["GIT_CONFIG_VALUE_#{n}"]],
          do: {key, value}

    entries =
      if {"include.path", file} in whole, do: whole, else: whole ++ [{"include.path", file}]

    if entries == whole and length(whole) == count and env["GIT_CONFIG_COUNT"] != nil do
      {[], []}
    else
      set =
        entries
        |> Enum.with_index()
        |> Enum.flat_map(fn {{key, value}, n} ->
          [{"GIT_CONFIG_KEY_#{n}", key}, {"GIT_CONFIG_VALUE_#{n}", value}]
        end)

      unset =
        for n <- length(entries)..(count - 1)//1,
            name <- ["GIT_CONFIG_KEY_#{n}", "GIT_CONFIG_VALUE_#{n}"],
            Map.has_key?(env, name),
            do: name

      {set ++ [{"GIT_CONFIG_COUNT", Integer.to_string(length(entries))}], unset}
    end
  end

  # A file that could not be written is left out: git skips a missing include.
  defp write_config(file, config) do
    tmp = file <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(tmp, config),
         do: File.rename(tmp, file)
  end

  # The config git gets, or `{:ask, ssh, %{https: config, ssh: config}}` when SSH may
  # answer for GitHub, so git gets the SSH config instead of the HTTPS one.
  defp github_route do
    gh = HalC2.Executable.find("gh")

    cond do
      gh == nil -> as_configured("the GitHub CLI is not installed")
      not gh_signed_in?() -> as_configured("the GitHub CLI is not signed in")
      true -> github_route(gh)
    end
  end

  defp github_route(gh) do
    https = https_config(gh)
    ssh = HalC2.Executable.find("ssh")

    cond do
      System.get_env("SSH_AUTH_SOCK") in [nil, ""] -> over_https(https, "no SSH agent")
      ssh == nil -> over_https(https, "no ssh is installed")
      true -> {:ask, ssh, %{https: https, ssh: ssh_config(gh)}}
    end
  end

  defp as_configured(why) do
    Logger.info("Git reaches GitHub as it is configured: #{why}.")
    ""
  end

  defp over_https(https, why) do
    Logger.info("Git reaches GitHub over HTTPS with the GitHub CLI's sign-in: #{why}.")
    https
  end

  defp https_config(gh) do
    """
    [url "https://github.com/"]
    \tinsteadOf = git@github.com:
    \tinsteadOf = ssh://git@github.com/
    #{keep_https_rules()}\
    #{credential_config(gh)}\
    """
  end

  # Also what tells a call that the last one chose SSH, apart from a signed-out file.
  defp ssh_config(gh) do
    "# GitHub answers SSH: git reaches it as configured, with gh for HTTPS.\n" <>
      credential_config(gh)
  end

  defp credential_config(gh) do
    # Git runs the helper through a shell, which would split a path with a space.
    helper = "!'#{String.replace(gh, "'", "'\\''")}' auth git-credential"

    """
    [credential "https://github.com"]
    \t# An empty helper drops the ones configured before, as `gh auth setup-git` does.
    \thelper =
    \thelper = "#{String.replace(helper, ~w(\\ "), &("\\" <> &1))}"
    """
  end

  # `https://github.com/a` kept as it is, for a..z, A..Z and 0..9 (the first character
  # of any owner name GitHub allows): each is longer than a user's `https://github.com/`
  # rule, so it wins. `pushInsteadOf` does the same for pushes, which a user's own
  # `pushInsteadOf` would take over.
  defp keep_https_rules do
    for first <- Enum.concat([?a..?z, ?A..?Z, ?0..?9]), into: "" do
      prefix = "https://github.com/" <> <<first>>
      "[url \"#{prefix}\"]\n\tinsteadOf = #{prefix}\n\tpushInsteadOf = #{prefix}\n"
    end
  end

  defp stop_asking do
    with pid when is_pid(pid) <- Process.whereis(@asking) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  # Runs as `@asking`. An ssh past its time is not left behind: `within/2` kills the
  # process that owns it, and Exile then the program. An agent without keys is refused too.
  defp ask_ssh(file, ssh, %{https: https, ssh: on_ssh}) do
    ms = Application.get_env(:hal_c2, :github_ssh_timeout, 8_000)

    argv = [
      ssh | ~w(-T -o BatchMode=yes -o ConnectTimeout=3 -o ServerAliveInterval=3 git@github.com)
    ]

    ask = &stream("ssh", argv, Path.dirname(file), max_bytes: 65_536, said: &1)

    case within_saying(ms, ask) do
      {:ok, {:ok, %{out: out, err: err}}} ->
        # ssh prints server banners and any ProxyCommand output verbatim;
        # non-UTF-8 bytes must not crash the asking before it can log why.
        said = (out <> err) |> String.replace_invalid() |> String.trim()

        cond do
          # GitHub greets a key it knows and then exits 1, as it gives no shell.
          said =~ "successfully authenticated" ->
            Logger.info("Git stays on SSH for GitHub, which answers it.")
            write_config(file, on_ssh)

          said =~ "Permission denied" ->
            Logger.info(
              "Git reaches GitHub over HTTPS with the GitHub CLI's sign-in: " <>
                "GitHub refused SSH (#{last_line(said)})."
            )

            write_config(file, https)

          said =~ "Host key verification failed" or said =~ "authenticity of host" ->
            Logger.info(
              "Git keeps its route to GitHub: SSH cannot verify GitHub's host key; " <>
                "run `ssh -T git@github.com` once to trust it."
            )

          true ->
            Logger.info(
              "Git keeps its route to GitHub: SSH did not reach it (#{last_line(said)})."
            )
        end

      {:ok, {:error, reason}} ->
        Logger.info("Git keeps its route to GitHub: #{reason}.")

      {:exit, reason} ->
        Logger.info("Git keeps its route to GitHub: ssh exited: #{inspect(reason)}.")

      :timeout ->
        Logger.info("Git keeps its route to GitHub: SSH did not answer in #{ms} ms.")

      {:timeout, said} ->
        Logger.info(
          "Git keeps its route to GitHub: SSH did not answer in #{ms} ms. " <>
            "It had printed: #{HalC2.OneLine.text(said, @said_bytes)}"
        )
    end
  end

  defp last_line(text),
    do: text |> String.split("\n") |> List.last() |> String.slice(0, 200)

  # Read from gh's hosts file rather than asked of gh, which would open the keyring
  # holding the token at boot.
  defp gh_signed_in? do
    case File.read(Path.join(HalC2.GitHub.config_dir(), "hosts.yml")) do
      {:ok, hosts} -> Regex.match?(~r/^github\.com:/m, hosts)
      {:error, _} -> false
    end
  end

  defp ref?(root, ref),
    do: match?({:ok, _}, ok(root, ["show-ref", "--verify", "--quiet", ref]))

  defp git_line(root, args, opts \\ []) do
    case ok(root, args, opts) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  # The last `max` bytes of a stream, however it arrived in chunks.
  defp tail_bytes(iodata, max) do
    binary = IO.iodata_to_binary(iodata)

    binary_part(
      binary,
      byte_size(binary) - min(byte_size(binary), max),
      min(byte_size(binary), max)
    )
  end

  defp exit_code({:status, code}), do: code
  defp exit_code(other), do: other
end

defmodule HalC2.ProviderCli do
  @moduledoc """
  Which installed copy of a provider's CLI runs, for an instance with no `binaryPath`.

  A machine often has several: one mise installed, an OS package, an npm launcher whose
  platform package is gone. The candidates, in order, are the copy the user's mise runs,
  every match on the MC's PATH, and for Codex the managed one (`HalC2.Codex.Installation`),
  which goes ahead of a native `codex` without its `codex-code-mode-host` beside it: every
  Code Mode call of that one would fail. The first that works runs. With one candidate
  there is nothing to choose, so it is not checked and its adapter reports its failure.

  A candidate works when `<cli> --version` exits 0, which stands until the file changes, and
  no start of it has died. A failed check, and a CLI that died as a session started
  (`failover/2`), pass it over until the file changes, `@recheck_ms` pass or the user
  refreshes the providers (`forget/0`). When every copy that answers `--version` died as it
  started, the instance or the machine is as likely to be why as the copies are: the first
  runs again, and its adapter reports what it says.

  A start is judged by the copy it ran, which `starting/2` notes as it begins: by the time
  it opens or dies another start may have changed which copy runs, or an update its file.

  Omarchy puts dispatchers first on the PATH, which set the selected account's home and
  run the next CLI of that name on the PATH. A dispatcher stays the program that is
  started, whichever copy runs, and `env/3` makes that copy the next one it finds.

  An instance whose own variables set `PATH` picks its CLI by that PATH, when it starts,
  also through a dispatcher its `binaryPath` names.

  Test seams (application env): `:provider_cli_mise` (the mise to ask, false for none),
  `:provider_cli_skip_dirs` (PATH folders not searched) and `:provider_cli_clock` (the
  time in milliseconds).
  """

  alias HalC2.Codex.Installation
  alias HalC2.Settings

  # Any other name is run as it is.
  @names ~w(claude codex grok opencode pi muse)

  @probe_ms 10_000
  @mise_ms 5_000
  # A failure may have been the machine's doing, or mended without the launcher changing:
  # npm installs a missing platform package beside it.
  @recheck_ms 10 * 60_000

  # A check never starts a CLI's own updater.
  @probe_env [
    {"DISABLE_AUTOUPDATER", "1"},
    {"GROK_DISABLE_AUTOUPDATER", "1"},
    {"MUSE_NO_AUTO_UPDATE", "1"}
  ]

  @dispatchers "/omarchy/agent-accounts/bin"

  @typedoc "The copy a start runs, and which file it was then (`identity/1`)."
  @type start :: %{cli: String.t(), id: tuple | nil}

  @doc """
  `command`, what `instance` runs, with the copy that runs in place of a bare CLI name. A
  `binaryPath`, any other program and a CLI found nowhere are left as they are. A caller
  that already read `settings` gives them, so one start goes by one read.
  """
  @spec command(String.t(), [String.t()], map) :: [String.t()]
  def command(instance, command, settings \\ Settings.settings())

  def command(instance, [exe | args] = command, settings) do
    with true <- is_binary(exe) and Path.basename(exe) == exe,
         false <- own_program?(instance, settings),
         %{run: run} <- choose(name(exe)) do
      [run | args]
    else
      _ -> command
    end
  end

  def command(_instance, command, _settings), do: command

  @doc """
  The CLI `path`, the program of `instance`, runs: for an Omarchy dispatcher the one behind
  it, which an instance's own `PATH` names when it sets one, else `path`.
  """
  @spec target(String.t(), String.t(), map) :: String.t()
  def target(instance, path, settings \\ Settings.settings()) do
    own = own_path(instance, settings)

    cond do
      not dispatcher?(path) -> path
      own != nil -> behind(name(path), own) || path
      choice = choose(name(path)) -> choice.cli
      true -> path
    end
  end

  @doc """
  The CLI that ends up running when `instance` starts `program` by `settings`: looked for on
  the instance's own `PATH` when it sets one, past a dispatcher. Nil when there is none.
  """
  @spec find(String.t(), String.t(), map) :: String.t() | nil
  def find(instance, program, settings) do
    found = found(program, own_path(instance, settings))
    found && target(instance, found, settings)
  end

  # What a dispatcher finds on `path`.
  defp behind(name, path) do
    path
    |> String.split(":", trim: true)
    |> Enum.reject(&dispatchers?/1)
    |> Enum.find_value(&found(name, &1))
  end

  @doc """
  What Settings shows for `argv`, the command of `instance`: `{:ok, binary}` with the
  contract's `ServerProvider.binary`, `{:error, message}` naming why each candidate was
  passed over when none works, or nil when there is no CLI.
  """
  @spec status(String.t(), [String.t()]) :: {:ok, map} | {:error, String.t()} | nil
  def status(instance, argv) do
    settings = Settings.settings()

    case not binary_path?(instance, settings) && chosen(argv) do
      %{state: :broken} = choice ->
        {:error, "No installed #{name(choice.cli)} works. #{reasons(choice.skipped)}."}

      %{cli: cli} = choice ->
        {:ok, binary(cli, choice.skipped ++ passed_by(choice))}

      _ ->
        cli = find(instance, List.first(argv), settings)
        # A dispatcher with no CLI behind it is none.
        if cli != nil and not dispatcher?(cli), do: {:ok, binary(cli, [])}
    end
  end

  @doc """
  The copy that `argv`, a command of `instance`, runs. Taken as the program is started, for
  `worked/1`, `failover/2` and `unproven?/1`. Nil for a start that is not judged: of a
  `binaryPath`, a CLI on the instance's own `PATH` or any other program.
  """
  @spec starting(String.t(), [String.t()]) :: start | nil
  def starting(instance, argv) do
    settings = Settings.settings()

    with exe when is_binary(exe) <- program(argv),
         true <- Path.type(exe) == :absolute and name(exe) in @names,
         false <- own_program?(instance, settings),
         cli = target(instance, exe, settings),
         {_dispatcher, clis} = candidates(name(exe)),
         true <- cli in clis do
      %{cli: cli, id: identity(cli)}
    else
      _ -> nil
    end
  end

  @doc """
  Whether the copy `started` runs has opened no session yet while another could run in its
  place: its start is then worth waiting for, to fail over within it.
  """
  @spec unproven?(start | nil) :: boolean
  def unproven?(nil), do: false

  def unproven?(%{cli: cli, id: id}),
    do:
      not match?({:ok, _}, recall(:start, cli, id)) and
        match?(%{state: :works, sole: false}, choose(name(cli)))

  @doc """
  The CLI `started` failed with `reason` before its session opened. `:next` when it died
  and another copy (or a newer file in its place) now runs, so the caller starts again with
  the instance's command; `:none` when the failure is the answer.
  """
  @spec failover(start | nil, term) :: :next | :none
  def failover(nil, _reason), do: :none

  def failover(%{cli: cli} = started, reason) do
    with true <- pass_over(started, reason),
         %{state: :works, cli: next} <- choose(name(cli)),
         true <- %{cli: next, id: identity(next)} != started do
      :next
    else
      _ -> :none
    end
  end

  @doc "The CLI `started` opened a session, so an earlier failure of it no longer counts."
  @spec worked(start | nil) :: :ok
  def worked(nil), do: :ok

  def worked(%{cli: cli, id: id}) do
    if identity(cli) == id and not match?({:ok, _}, recall(:start, cli, id)),
      do: remember(:start, cli, id, {:ok, nil})

    :ok
  end

  @doc "Why `path` is passed over, or nil when it is not. Checks nothing."
  @spec failure(String.t()) :: String.t() | nil
  def failure(path) do
    id = identity(path)

    case recall(:start, path, id) || recall(:check, path, id) do
      {:error, reason} -> reason
      _ -> nil
    end
  end

  @doc """
  Passes the copy `started` ran over from now on when `reason`, what the start failed with,
  says it died. Whether it did. A file that replaced it meanwhile is not blamed.
  """
  @spec pass_over(start, term) :: boolean
  def pass_over(%{cli: cli, id: id}, reason) do
    said = died(reason)

    if said != nil and identity(cli) == id,
      do: remember(:start, cli, id, {:error, summary(said, "exited as it started")})

    said != nil
  end

  @doc """
  The contract's `ServerProvider.binary` for `cli`, with the `{path, reason}` of each copy
  `skipped` ahead of it.
  """
  @spec binary(String.t(), [{String.t(), String.t()}]) :: map
  def binary(cli, []), do: %{"path" => shown(cli)}

  def binary(cli, skipped),
    do: %{"path" => shown(cli), "skipped" => "#{reasons(skipped)}. Using #{label(cli)}."}

  @doc "Checks again every copy that was passed over, and asks mise again."
  @spec forget() :: :ok
  def forget do
    for {{__MODULE__, _kind, _path} = key, {_id, _at, {:error, _}}} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    # What mise last said stays, for when it does not answer.
    for name <- @names, {_at, path} <- [mise_answer(name)], do: put_mise(name, nil, path)
    :ok
  end

  @doc """
  `env`, the variables `argv` is started with, for an Omarchy dispatcher: with the folder of
  the copy that runs on its PATH ahead of any other that has a CLI of that name, which makes
  it the one the dispatcher finds. That is the copy `started` ran, when given: another start
  may have changed which one runs since. Any other program's are left as they are, and so is
  a `PATH` an instance's own variables set. A project's `PATH` that the agent gets inside its
  sandbox (`HalC2.AgentSandbox.Carried`) finds that copy too.
  """
  # A copy that npm installed under mise's Node brings that Node's folder along: the
  # user's global Node, behind whatever a project's environment put ahead.
  @spec env([String.t()], [{String.t(), String.t()}], start | nil) :: [{String.t(), String.t()}]
  def env(argv, env, started \\ nil) do
    exe = program(argv)
    given = List.last(for {"PATH", path} <- env, do: path)

    with true <- is_binary(exe) and dispatcher?(exe),
         false <- given != nil and given in own_paths(),
         %{cli: cli} <- ran(started, name(exe)) || choose(name(exe)) do
      path = given || HalC2.Subprocess.Env.clean()["PATH"] || ""
      ahead = &ahead(&1, cli, name(exe))

      for {name, value} <- env, name != "PATH" do
        if HalC2.AgentSandbox.Carried.plain(to_string(name)) == "PATH",
          do: {name, ahead.(value)},
          else: {name, value}
      end ++ [{"PATH", ahead.(path)}]
    else
      _ -> env
    end
  end

  # The start is another CLI's when an agent runs through one (Antigravity).
  defp ran(%{cli: cli} = started, name), do: if(name(cli) == name, do: started)
  defp ran(nil, _name), do: nil

  @doc "`path` with the folder of `cli` ahead of any other that has a `name`."
  @spec ahead(String.t(), String.t(), String.t()) :: String.t()
  def ahead(path, cli, name) do
    dir = Path.dirname(cli)

    {before, rest} =
      path
      |> String.split(":", trim: true)
      |> Enum.split_while(
        &(dispatchers?(&1) or not HalC2.ProviderInstall.executable?(Path.join(&1, name)))
      )

    Enum.join(before ++ [dir | rest -- [dir]], ":")
  end

  @doc "Which file `path` is, or nil when there is none: it changes when the file is replaced."
  # sobelow_skip ["Traversal.FileModule"]
  @spec identity(String.t()) :: tuple | nil
  def identity(path) do
    real = real_path(path)

    case File.stat(real, time: :posix) do
      # npm gives every file one fixed modification time, so the inode and its change count.
      {:ok, stat} -> {real, stat.inode, stat.size, stat.mtime, stat.ctime}
      _ -> nil
    end
  end

  @doc "`path` with every link followed."
  @spec real_path(String.t()) :: String.t()
  def real_path(path) do
    case :file.read_link_all(path) do
      {:ok, target} -> real_path(Path.expand(to_string(target), Path.dirname(path)))
      _ -> path
    end
  end

  # --- choosing ------------------------------------------------------------------------

  # `run` is the program to start and `cli` the CLI that ends up running, which differ for
  # a dispatcher; `skipped` the candidates passed over ahead of it, with why; `sole` that
  # there was no other. `state` is `:works`, `:died` when each copy that answers `--version`
  # died as it started, or `:broken` when none answers. Nil when there is no candidate: a
  # dispatcher with no CLI behind it deletes itself when run.
  defp choose(name) when name in @names do
    case candidates(name) do
      {_dispatcher, []} ->
        nil

      {dispatcher, [cli]} ->
        %{run: dispatcher || cli, cli: cli, skipped: [], state: :works, sole: true}

      {dispatcher, clis} ->
        {state, cli, skipped} = first_working(clis)
        %{run: dispatcher || cli, cli: cli, skipped: skipped, state: state, sole: false}
    end
  end

  defp choose(_name), do: nil

  # The CLI that runs, with why each ahead of it does not; when none answers, why for all.
  defp first_working(clis) do
    judged =
      Enum.reduce_while(clis, [], fn cli, bad ->
        case judge(cli) do
          :works -> {:halt, {:works, cli, reasons_of(bad)}}
          {kind, reason} -> {:cont, bad ++ [{cli, kind, reason}]}
        end
      end)

    with [{first, _, _} | _] = bad <- judged do
      case Enum.split_while(bad, &(elem(&1, 1) == :broken)) do
        {_, []} -> {:broken, first, reasons_of(bad)}
        {broken, [{cli, _, _} | _]} -> {:died, cli, reasons_of(broken)}
      end
    end
  end

  defp reasons_of(bad), do: for({cli, _kind, reason} <- bad, do: {cli, reason})

  # The choice whose program `argv` starts.
  defp chosen(argv) do
    exe = program(argv)
    choice = is_binary(exe) and Path.type(exe) == :absolute and choose(name(exe))
    if choice && choice.run == exe, do: choice
  end

  # What `argv` runs, past the `env -u` that takes inherited variables away.
  defp program(["env" | rest]), do: program(rest)
  defp program(["-u", _name | rest]), do: program(rest)
  defp program([exe | _]), do: exe
  defp program(_argv), do: nil

  # The mise copy runs without a look at the PATH. Its first match is what a terminal
  # runs, so a broken one is named all the same.
  defp passed_by(%{cli: cli, sole: false, skipped: []}) do
    with true <- mise?(cli),
         path when path != nil <-
           cli |> name() |> path_matches() |> Enum.find(&(not dispatcher?(&1))),
         {_kind, reason} <- judge(path) do
      [{path, reason}]
    else
      _ -> []
    end
  end

  defp passed_by(_choice), do: []

  # --- candidates ----------------------------------------------------------------------

  # The dispatcher that starts a CLI, when there is one, and the copies in order.
  defp candidates(name) do
    {dispatchers, found} = Enum.split_with(path_matches(name), &dispatcher?/1)

    clis =
      (List.wrap(mise_path(name)) ++ found) |> Enum.uniq_by(&real_path/1) |> with_managed(name)

    {List.first(dispatchers), clis}
  end

  defp path_matches(name),
    do: for(dir <- path_dirs(), found = found(name, dir), uniq: true, do: found)

  @doc "The folders of the PATH a provider's program is searched in, in order."
  @spec path_dirs() :: [String.t()]
  def path_dirs do
    skip = Application.get_env(:hal_c2, :provider_cli_skip_dirs, [])

    separator =
      if match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type())),
        do: ";",
        else: ":"

    for dir <- String.split(System.get_env("PATH") || "", separator),
        Path.type(dir) == :absolute,
        dir not in skip,
        do: dir
  end

  # The program `name` on `path`, the MC's PATH when nil.
  defp found(name, nil), do: System.find_executable(name)

  defp found(name, path) do
    case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      false -> nil
      found -> to_string(found)
    end
  end

  defp with_managed(clis, "codex") do
    case Installation.active() do
      {:ok, %{executable: managed}} ->
        {ahead, behind} =
          clis
          |> Enum.reject(&Installation.managed?/1)
          |> Enum.split_while(&(not without_host?(&1)))

        ahead ++ [managed | behind]

      _ ->
        clis
    end
  end

  defp with_managed(clis, _name), do: clis

  # A native Codex without its Code Mode host beside it. A launcher (a script, or a
  # version manager's shim, whose real file has another name) finds its own Codex.
  # Reads two bytes of a `codex` on the PATH.
  # sobelow_skip ["Traversal.FileModule"]
  defp without_host?(path) do
    real = real_path(path)
    ext = Path.extname(real)

    launcher? =
      if HalC2.Acp.windows?(),
        do: ext != ".exe",
        else: match?({:ok, "#!"}, File.open(real, [:read, :binary], &IO.binread(&1, 2)))

    host = "codex-code-mode-host" <> if(ext == ".exe", do: ext, else: "")

    String.starts_with?(Path.basename(real), "codex") and not launcher? and
      not HalC2.ProviderInstall.executable?(Path.join(Path.dirname(real), host))
  end

  # The copy the user's mise runs in their home folder.
  defp mise_path(name) do
    case mise_answer(name) do
      nil -> ask_mise(name, nil)
      {at, path} -> if recent?(at) and usable?(path), do: path, else: ask_mise(name, path)
    end
  end

  defp usable?(path), do: path == nil or File.regular?(path)

  # `{when it answered, the copy or nil}`, nil when it was never asked.
  defp mise_answer(name), do: :persistent_term.get({__MODULE__, :mise, name}, nil)

  defp put_mise(name, at, path),
    do: HalC2.PersistentTerm.put({__MODULE__, :mise, name}, {at, path})

  defp ask_mise(name, previous) do
    path =
      with mise when is_binary(mise) <- mise() do
        case HalC2.Command.run(mise, ["which", name], [timeout: @mise_ms, input: ""] ++ at_home()) do
          {:ok, %{code: 0, stdout: out}} -> existing(String.trim(out))
          {:ok, _} -> nil
          # No answer in time says nothing about what is installed.
          {:error, _} -> existing(previous)
        end
      else
        _ -> nil
      end

    put_mise(name, now(), path)
    path
  end

  defp existing(path), do: if(path not in [nil, ""] and File.regular?(path), do: path)

  defp mise do
    with nil <- Application.get_env(:hal_c2, :provider_cli_mise),
         nil <- System.find_executable("mise"),
         do: existing(Path.join(HalC2.Paths.user_home(), ".local/bin/mise"))
  end

  @doc "Whether `path` is one of Omarchy's dispatchers, which run the next CLI on the PATH."
  @spec dispatcher?(String.t()) :: boolean
  def dispatcher?(path), do: dispatchers?(Path.dirname(path))

  defp dispatchers?(dir), do: String.ends_with?(String.trim_trailing(dir, "/"), @dispatchers)

  # --- checking -----------------------------------------------------------------------

  # Whether `cli` runs: `:works`, `{:broken, reason}` for one that does not answer
  # `--version`, or `{:died, reason}` for one that does and died as it started.
  defp judge(cli) do
    id = identity(cli)

    with nil <- recall(:start, cli, id),
         {:ok, _version} <- check(cli, id) do
      :works
    else
      {:ok, _opened} ->
        :works

      {:error, reason} ->
        if match?({:error, _}, check(cli, id)), do: {:broken, reason}, else: {:died, reason}
    end
  end

  # What was last seen of the file `id` at `path`, nil when that says nothing (any more):
  # how its `--version` ended (`:check`, `{:ok, version | nil}`) or its last start (`:start`).
  defp recall(kind, path, id) do
    case :persistent_term.get({__MODULE__, kind, path}, nil) do
      {^id, _at, {:ok, _} = result} -> result
      {^id, at, result} -> if recent?(at), do: result
      _ -> nil
    end
  end

  defp remember(kind, path, id, result),
    do: HalC2.PersistentTerm.put({__MODULE__, kind, path}, {id, now(), result})

  defp check(path, id), do: recall(:check, path, id) || run_check(path, id)

  defp run_check(path, id) do
    env = @probe_env ++ HalC2.Subprocess.Env.probe_vars()
    opts = [timeout: @probe_ms, input: "", output: :truncate, env: env] ++ at_home()

    result =
      case HalC2.Command.run(path, ["--version"], opts) do
        {:ok, %{code: 0, stdout: out}} ->
          {:ok, version(out)}

        {:ok, %{code: code, stdout: out, stderr: err}} ->
          said = if String.trim(err) == "", do: out, else: err
          {:error, summary(said, "exited with code #{code}")}

        {:error, {:timed_out, _}} ->
          {:error, "did not answer --version in time"}

        {:error, _} ->
          {:error, "could not be started"}
      end

    remember(:check, path, id, result)
    result
  end

  defp version(out) do
    case Regex.run(~r/\d+\.\d+\.\d+[0-9A-Za-z.+-]*/, out) do
      [version] -> version
      nil -> nil
    end
  end

  @doc """
  What a CLI said as it died, or nil for a failure that is not its end: an answer it
  gave, or a wait that ran out.
  """
  @spec died(term) :: String.t() | nil
  def died(%{"ended" => true} = reason), do: reason["stderr"] || ""
  def died({:shutdown, {:exited, _status, said}}), do: to_string(said)
  def died({:shutdown, {:ended, reason}}), do: died(reason)
  def died({:shutdown, :cannot_start}), do: "could not be started"
  def died({:spawn, _}), do: "could not be started"
  def died({:exited, said}), do: said
  def died(reason) when reason in [:closed, :epipe, :enoent], do: ""
  def died(_reason), do: nil

  # One line of what a CLI printed: its error, else the last thing it said, to the end of
  # the sentence. Advice after it (how to reinstall) is for a copy the user need not mend.
  defp summary(said, otherwise) do
    lines =
      said
      |> HalC2.Acp.Stderr.redact()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    line =
      Enum.find_value(lines, List.last(lines), fn line ->
        case Regex.run(~r/^(?:\S+ )?(?:(?:\w*Error|error|fatal):|ERROR\b:?) *(.+)$/, line) do
          [_, error] -> error
          nil -> nil
        end
      end)

    cond do
      line == nil -> otherwise
      line =~ "[spawner]" or line =~ "execvp()" -> "could not be started"
      true -> line |> String.split(~r/(?<=[.!?])\s/) |> hd() |> String.trim_trailing(".") |> cut()
    end
  end

  defp cut(text),
    do: if(String.length(text) > 200, do: String.slice(text, 0, 199) <> "…", else: text)

  # --- showing -----------------------------------------------------------------------

  defp reasons(skipped),
    do: Enum.map_join(skipped, "; ", fn {path, reason} -> "#{shown(path)}: #{reason}" end)

  defp label(cli) do
    version =
      case name(cli) in @names && check(cli, identity(cli)) do
        {:ok, version} when is_binary(version) -> " " <> version
        _ -> ""
      end

    cond do
      mise?(cli) -> "mise #{name(cli)}#{version}"
      name(cli) == "codex" and Installation.managed?(cli) -> "HAL-C2's own codex#{version}"
      true -> "#{shown(cli)}#{version}"
    end
  end

  defp mise?(path), do: match?({_at, ^path}, mise_answer(name(path)))

  defp shown(path), do: HalC2.Acp.Stderr.redact(path)

  # --- shared ------------------------------------------------------------------------

  defp name(path), do: Regex.replace(~r/\.(exe|cmd|bat)$/i, Path.basename(path), "")

  defp binary_path?(instance, settings),
    do: Settings.instance_setting(instance, "binaryPath", settings) != nil

  defp own_path(instance, settings), do: Settings.instance_env(instance, settings)["PATH"]

  # Whether the user names what `instance` runs, or where to look for it.
  defp own_program?(instance, settings),
    do: binary_path?(instance, settings) or own_path(instance, settings) != nil

  # `env/3` is given a program's variables and not whose they are. An instance's PATH goes
  # over the project's (`HalC2.ProjectEnvironment.merge/3`), so it arrives as it was set.
  defp own_paths do
    settings = Settings.settings()

    for {id, _} <- settings["providerInstances"] || %{}, path = own_path(id, settings), do: path
  end

  # Where a project's own mise or npm settings do not reach the CLI.
  defp at_home do
    home = HalC2.Paths.user_home()
    if File.dir?(home), do: [cd: home], else: []
  end

  defp recent?(at), do: at != nil and now() - at < @recheck_ms

  defp now do
    clock =
      Application.get_env(:hal_c2, :provider_cli_clock) ||
        fn -> System.monotonic_time(:millisecond) end

    clock.()
  end
end

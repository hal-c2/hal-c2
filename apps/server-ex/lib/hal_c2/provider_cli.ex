defmodule HalC2.ProviderCli do
  @moduledoc """
  Which installed copy of a provider's CLI runs, for an instance with no `binaryPath`.

  A machine often has several: one mise installed, an OS package, an npm launcher whose
  platform package is gone. The candidates, in order, are the copy the user's mise runs,
  every match on the MC's PATH, and for Codex the managed one (`HalC2.Codex.Installation`),
  which goes ahead of a native `codex` without its `codex-code-mode-host` beside it: every
  Code Mode call of that one would fail. The first that works runs. With one candidate
  there is nothing to choose, so it is not checked and its adapter reports its failure.

  A candidate works when `<cli> --version` exits 0. That stands until the file changes. A
  failed check, and a CLI that died as a session started (`failover/3`), pass it over until
  the file changes, `@recheck_ms` pass or the user refreshes the providers (`forget/0`).

  Omarchy puts dispatchers first on the PATH, which set the selected account's home and
  run the next CLI of that name on the PATH. A dispatcher stays the program that is
  started, and `dispatch_path/1` puts the mise copy next on the PATH it starts with.

  An instance whose own variables set `PATH` picks its CLI by that PATH, when it starts.

  Test seams (application env): `:provider_cli_mise` (the mise to ask, false for none)
  and `:provider_cli_skip_dirs` (PATH folders not searched).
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

  @doc """
  `command`, what `instance` runs, with the copy that runs in place of a bare CLI name. A
  `binaryPath`, any other program and a CLI found nowhere are left as they are.
  """
  @spec command(String.t(), [String.t()]) :: [String.t()]
  def command(instance, [exe | args] = command) do
    with true <- is_binary(exe) and Path.basename(exe) == exe,
         false <- binary_path?(instance) or own_path(instance) != nil,
         %{run: run} <- choose(name(exe)) do
      [run | args]
    else
      _ -> command
    end
  end

  def command(_instance, command), do: command

  @doc "The CLI `path` runs: the one behind it for an Omarchy dispatcher, else `path`."
  @spec target(String.t()) :: String.t()
  def target(path) do
    case dispatcher?(path) && choose(name(path)) do
      %{cli: cli} -> cli
      _ -> path
    end
  end

  @doc """
  What Settings shows for `argv`, the command of `instance`: `{:ok, binary}` with the
  contract's `ServerProvider.binary`, `{:error, message}` naming why each candidate was
  passed over when none works, or nil when there is no CLI.
  """
  @spec status(String.t(), [String.t()]) :: {:ok, map} | {:error, String.t()} | nil
  def status(instance, argv) do
    case not binary_path?(instance) && candidate(argv) do
      %{works: false} = choice ->
        {:error, "No installed #{name(choice.cli)} works. #{reasons(choice.skipped)}."}

      %{cli: cli} = choice ->
        {:ok, binary(cli, choice.skipped ++ passed_by(choice))}

      _ ->
        if found = found(List.first(argv), own_path(instance)),
          do: {:ok, binary(found, [])}
    end
  end

  @doc """
  Whether the CLI `argv` starts has opened no session yet while another copy could run in
  its place: its start is then worth waiting for, to fail over within it.
  """
  @spec unproven?([String.t()]) :: boolean
  def unproven?(argv) do
    case candidate(argv) do
      %{works: true, sole: false, cli: cli} ->
        :persistent_term.get({__MODULE__, :opened, cli}, nil) != identity(cli)

      _ ->
        false
    end
  end

  @doc """
  The CLI of `instance`, started with `argv`, failed with `reason` before its session
  opened. `:next` when it died and another copy now runs in its place, so the caller
  starts again with the instance's command; `:none` when the failure is the answer.
  """
  @spec failover(String.t(), [String.t()], term) :: :next | :none
  def failover(instance, argv, reason) do
    with true <- died(reason) != nil,
         false <- binary_path?(instance),
         %{sole: false, cli: cli} <- candidate(argv) do
      pass_over(cli, reason)

      if match?(%{works: true}, choose(name(cli))), do: :next, else: :none
    else
      # Another start already passed this copy over.
      :replaced -> :next
      _ -> :none
    end
  end

  @doc "The CLI `argv` started opened a session, so an earlier failure of it no longer counts."
  @spec worked([String.t()]) :: :ok
  def worked(argv) do
    with %{sole: false, cli: cli} <- candidate(argv), id when id != nil <- identity(cli) do
      if match?({:error, _}, known(cli, id)), do: remember(cli, id, {:ok, nil})

      if :persistent_term.get({__MODULE__, :opened, cli}, nil) != id,
        do: HalC2.PersistentTerm.put({__MODULE__, :opened, cli}, id)
    end

    :ok
  end

  @doc "Why `path` is passed over, or nil when it is not. Checks nothing."
  @spec failure(String.t()) :: String.t() | nil
  def failure(path) do
    case known(path, identity(path)) do
      {:error, reason} -> reason
      _ -> nil
    end
  end

  @doc """
  Passes `path` over from now on when `reason`, what a start of it failed with, says it
  died. Whether it did.
  """
  @spec pass_over(String.t(), term) :: boolean
  def pass_over(path, reason) do
    said = died(reason)

    if said,
      do: remember(path, identity(path), {:error, summary(said, "exited as it started")})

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
  def forget, do: HalC2.PersistentTerm.put({__MODULE__, :epoch}, make_ref())

  @doc """
  `path` (a PATH) with the mise copies of the CLIs Omarchy dispatches right after its
  dispatchers, which then run them. Asks and checks nothing: `command/2` did.
  """
  # A copy that npm installed under mise's Node brings that Node's folder along: the
  # user's global Node, behind whatever a project's environment put ahead.
  @spec dispatch_path(String.t()) :: String.t()
  def dispatch_path(path) do
    with true <- String.contains?(path, @dispatchers),
         {ahead, [dir | rest]} <-
           path |> String.split(":") |> Enum.split_while(&(not dispatchers?(&1))) do
      added =
        for name <- @names,
            File.regular?(Path.join(dir, name)),
            {_epoch, _at, cli} when is_binary(cli) <- [mise_answer(name)],
            failure(cli) == nil,
            uniq: true,
            do: Path.dirname(cli)

      Enum.join(ahead ++ [dir | added] ++ (rest -- added), ":")
    else
      _ -> path
    end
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
  # there was no other. Nil when there is none.
  defp choose(name) when name in @names do
    mise = mise_path(name)
    {dispatchers, found} = Enum.split_with(path_matches(name), &dispatcher?/1)
    clis = (List.wrap(mise) ++ found) |> Enum.uniq_by(&real_path/1) |> with_managed(name)

    # What a dispatcher runs: the mise copy (`dispatch_path/1`), else the first on the PATH.
    behind = fn cli -> cli == mise or real_path(cli) == real_path(List.first(found) || "") end

    case first_working(clis) do
      # A dispatcher with no CLI behind it deletes itself when run.
      _ when clis == [] ->
        nil

      {[], [cli]} when length(clis) == 1 ->
        run = if dispatchers != [] and behind.(cli), do: hd(dispatchers), else: cli
        %{run: run, cli: cli, skipped: [], works: true, sole: true}

      {bad, []} ->
        %{run: hd(clis), cli: hd(clis), skipped: bad, works: false, sole: false}

      {bad, [cli | _]} ->
        choice = %{run: cli, cli: cli, skipped: bad, works: true, sole: false}

        if dispatchers != [] and behind.(cli),
          do: dispatched(choice, hd(dispatchers)),
          else: choice
    end
  end

  defp choose(_name), do: nil

  # The CLIs ahead of the first that works, with why each does not, and the rest.
  defp first_working([_only] = clis), do: {[], clis}

  defp first_working(clis) do
    Enum.reduce_while(clis, {[], clis}, fn cli, {bad, [_ | rest] = left} ->
      case verdict(cli, identity(cli)) do
        {:ok, _version} -> {:halt, {bad, left}}
        {:error, reason} -> {:cont, {bad ++ [{cli, reason}], rest}}
      end
    end)
  end

  # A dispatcher is checked with the CLI behind it, which works.
  defp dispatched(choice, dispatcher) do
    case verdict(dispatcher, {identity(dispatcher), identity(choice.cli)}) do
      {:ok, _version} -> %{choice | run: dispatcher}
      {:error, reason} -> %{choice | skipped: [{dispatcher, reason} | choice.skipped]}
    end
  end

  # The choice whose program `argv` starts (past an `env -u` prefix); `:replaced` when
  # `argv` starts a candidate that has been passed over since.
  defp candidate(argv) do
    exe = Enum.find(argv, &(Path.type(&1) == :absolute and name(&1) in @names))
    choice = exe && choose(name(exe))

    cond do
      choice == nil -> nil
      choice.run == exe -> choice
      choice.works and List.keymember?(choice.skipped, exe, 0) -> :replaced
      true -> nil
    end
  end

  # The mise copy runs without a look at the PATH. Its first match is what a terminal
  # runs, so a broken one is named all the same.
  defp passed_by(%{cli: cli, sole: false, skipped: []}) do
    with true <- mise?(cli),
         path when path != nil <-
           cli |> name() |> path_matches() |> Enum.find(&(not dispatcher?(&1))),
         {:error, reason} <- verdict(path, identity(path)) do
      [{path, reason}]
    else
      _ -> []
    end
  end

  defp passed_by(_choice), do: []

  # --- candidates ----------------------------------------------------------------------

  defp path_matches(name) do
    skip = Application.get_env(:hal_c2, :provider_cli_skip_dirs, [])
    separator = if match?({:win32, _}, :os.type()), do: ";", else: ":"

    for dir <- String.split(System.get_env("PATH") || "", separator),
        Path.type(dir) == :absolute,
        dir not in skip,
        found = found(name, dir),
        uniq: true,
        do: found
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
    {epoch, at, path} = mise_answer(name) || {nil, 0, nil}

    if epoch == epoch() and now() - at < @recheck_ms and (path == nil or File.regular?(path)),
      do: path,
      else: ask_mise(name, path)
  end

  defp mise_answer(name), do: :persistent_term.get({__MODULE__, :mise, name}, nil)

  defp ask_mise(name, previous) do
    epoch = epoch()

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

    HalC2.PersistentTerm.put({__MODULE__, :mise, name}, {epoch, now(), path})
    path
  end

  defp existing(path), do: if(path not in [nil, ""] and File.regular?(path), do: path)

  defp mise do
    with nil <- Application.get_env(:hal_c2, :provider_cli_mise),
         nil <- System.find_executable("mise"),
         do: existing(Path.join(HalC2.Paths.user_home(), ".local/bin/mise"))
  end

  defp dispatcher?(path), do: dispatchers?(Path.dirname(path))
  defp dispatchers?(dir), do: String.ends_with?(String.trim_trailing(dir, "/"), @dispatchers)

  # --- checking -----------------------------------------------------------------------

  # `{:ok, version | nil}` or `{:error, reason}`, kept under the path with the file it was
  # said of (`id`).
  defp verdict(path, id), do: known(path, id) || check(path, id)

  defp known(path, id) do
    case :persistent_term.get({__MODULE__, :verdict, path}, nil) do
      {^id, _epoch, _at, {:ok, _} = result} ->
        result

      {^id, epoch, at, result} ->
        if epoch == epoch() and now() - at < @recheck_ms, do: result

      _ ->
        nil
    end
  end

  defp remember(path, id, result),
    do:
      HalC2.PersistentTerm.put(
        {__MODULE__, :verdict, path},
        {id, epoch(), now(), result}
      )

  defp check(path, id) do
    opts = [timeout: @probe_ms, input: "", output: :truncate, env: @probe_env] ++ at_home()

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

    remember(path, id, result)
    result
  end

  defp version(out) do
    case Regex.run(~r/\d+\.\d+\.\d+[0-9A-Za-z.+-]*/, out) do
      [version] -> version
      nil -> nil
    end
  end

  # What a CLI said as it died, or nil for a failure that is not its end: an answer it
  # gave, or a wait that ran out.
  defp died(%{"ended" => true} = reason), do: reason["stderr"] || ""
  defp died({:shutdown, {:exited, _status, said}}), do: to_string(said)
  defp died({:shutdown, {:ended, reason}}), do: died(reason)
  defp died({:shutdown, :cannot_start}), do: "could not be started"
  defp died({:spawn, _}), do: "could not be started"
  defp died({:exited, said}), do: said
  defp died(reason) when reason in [:closed, :epipe, :enoent], do: ""
  defp died(_reason), do: nil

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
      case known(cli, identity(cli)) do
        {:ok, version} when is_binary(version) -> " " <> version
        _ -> ""
      end

    cond do
      mise?(cli) -> "mise #{name(cli)}#{version}"
      name(cli) == "codex" and Installation.managed?(cli) -> "HAL-C2's own codex#{version}"
      true -> "#{shown(cli)}#{version}"
    end
  end

  defp mise?(path), do: match?({_epoch, _at, ^path}, mise_answer(name(path)))

  defp shown(path), do: HalC2.Acp.Stderr.redact(path)

  # --- shared ------------------------------------------------------------------------

  defp name(path), do: Regex.replace(~r/\.(exe|cmd|bat)$/i, Path.basename(path), "")

  defp binary_path?(instance), do: Settings.instance_setting(instance, "binaryPath") != nil
  defp own_path(instance), do: Settings.instance_env(instance)["PATH"]

  # Where a project's own mise or npm settings do not reach the CLI.
  defp at_home do
    home = HalC2.Paths.user_home()
    if File.dir?(home), do: [cd: home], else: []
  end

  defp epoch, do: :persistent_term.get({__MODULE__, :epoch}, nil)
  defp now, do: System.monotonic_time(:millisecond)
end

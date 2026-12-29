defmodule HalC2.LoginShell do
  @moduledoc """
  The environment an MC started by a service manager or a desktop launcher is missing:
  the search path, certificate settings, SSH agent, JDK and mise record the user's login
  shell sets up, a `HOME` from the user's account, and on Linux the session bus. Boot
  (`HalC2.Application`) puts it into the MC's own environment, which every command the
  MC starts inherits.

  The shell runs once as an interactive login shell (`-ilc`, `-l -c` for Nushell) in a
  session of its own, with no terminal and standard input at end of input, and prints
  its environment between two markers. A shell that fails, prints no environment, or
  has not answered within `:login_shell_timeout` (5 seconds) is killed with everything
  it started, and the MC keeps the environment it was given. One that ran out of time is
  asked once more, for up to `:login_shell_retry_timeout` (20 seconds), since a slow
  profile is likelier than a stuck one (upstream #23356).

  The markers and the environment come from one `sh` the shell `exec`s, and the command
  never spells a marker whole: a `DEBUG` trap that prints each command it runs (a common
  terminal-title snippet) fires once, before the first marker, and cannot fake either.

  Windows has no login shell: a launcher hands the MC the environment of the moment it
  started, which misses what the user saved in their settings since. PowerShell reads
  the saved settings (the Machine and User variables) instead, and the folders npm,
  Node, Volta, pnpm, bun and scoop usually put commands in are searched as well. A
  PowerShell that does not answer in time is told to stop and left behind, not waited
  on: one stuck in the kernel survives even being killed.
  """
  require Logger

  @start "__HAL_C2_LOGIN_ENV_START__"
  @end_marker "__HAL_C2_LOGIN_ENV_END__"
  @timeout 5_000
  @retry_timeout 20_000

  # Kept when the MC has them; taken from the login shell when it has not. JAVA_HOME is
  # the JDK the Android emulator and Gradle need (upstream #22856).
  @filled ~w(SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS SSH_AUTH_SOCK JAVA_HOME)

  @type env :: %{String.t() => String.t()}

  @doc """
  Puts the login shell's environment into the MC's own, unless `config :hal_c2,
  login_shell: false` (tests, which never run the developer's shell).
  """
  def install do
    if Application.get_env(:hal_c2, :login_shell, true) do
      for {name, value} <- changes(System.get_env()), do: System.put_env(name, value)
    end

    :ok
  end

  @doc """
  What `env` gains: `HOME` from the account when it has none, the login shell's `PATH`
  folders ahead of the ones `env` names (each once), the variables in `@filled` and
  mise's record (`MISE_*`, `__MISE_*`) that `env` lacks, and on Linux the session bus.
  `opts`: `:shell` (default `SHELL`, then the account's, then `/bin/sh`), `:timeout`,
  `:retry_timeout` (nil asks only once), `:home` (a function giving the account's home folder), `:platform` (default
  `config :hal_c2, :os_type`, then the OS). On Windows it is `merge_windows/2` of the
  user's saved settings instead.
  """
  @spec changes(env, keyword()) :: [{String.t(), String.t()}]
  def changes(env, opts \\ []) do
    case Keyword.get_lazy(opts, :platform, &platform/0) do
      {:win32, _} -> windows_changes(env, opts)
      platform -> posix_changes(env, platform, opts)
    end
  end

  # `config :hal_c2, :os_type` stands in for the OS in tests.
  defp platform, do: Application.get_env(:hal_c2, :os_type, :os.type())

  defp posix_changes(env, platform, opts) do
    home = if blank?(env["HOME"]), do: Keyword.get(opts, :home, &account_home/0).()

    home_change = if blank?(home), do: [], else: [{"HOME", home}]
    env = Map.merge(env, Map.new(home_change))
    shell = Keyword.get_lazy(opts, :shell, fn -> shell(env) end)

    timeout = Keyword.get_lazy(opts, :timeout, &timeout/0)
    retry = Keyword.get_lazy(opts, :retry_timeout, &retry_timeout/0)

    login =
      case ask(shell, env, timeout, retry) do
        {:ok, login} ->
          merge(env, login)

        {:error, reason} ->
          Logger.warning(
            "could not read the environment of login shell #{shell}: #{describe(reason)}"
          )

          []
      end

    home_change ++ login ++ bus(env, platform)
  end

  # A shell that ran out of time is asked once more with the longer limit.
  defp ask(shell, env, timeout, retry) do
    case read_posix(shell, env, timeout) do
      {:error, {:no_answer, waited}} when retry != nil ->
        Logger.warning(
          "login shell #{shell} gave no environment within #{waited} ms; " <>
            "asking it again for up to #{retry} ms"
        )

        read_posix(shell, env, retry)

      result ->
        result
    end
  end

  @doc "How long boot waits for the login shell: `:login_shell_timeout`, 5 seconds."
  def timeout, do: Application.get_env(:hal_c2, :login_shell_timeout, @timeout)

  @doc """
  How long boot waits for a login shell that ran out of `timeout/0` when it asks again:
  `:login_shell_retry_timeout`, 20 seconds.
  """
  def retry_timeout, do: Application.get_env(:hal_c2, :login_shell_retry_timeout, @retry_timeout)

  @doc "The changes the login shell's `login` environment makes to `env`."
  @spec merge(env, env) :: [{String.t(), String.t()}]
  def merge(env, login) do
    current = env["PATH"]

    path =
      case merge_path(login["PATH"], current) do
        "" -> []
        ^current -> []
        path -> [{"PATH", path}]
      end

    filled =
      for {name, value} <- login,
          name in @filled or String.starts_with?(name, ["MISE_", "__MISE_"]),
          blank?(env[name]) and not blank?(value),
          do: {name, value}

    path ++ Enum.sort(filled)
  end

  @doc """
  The folders of `first` then `rest`, each once, blank entries dropped. A folder is kept
  as written: POSIX allows spaces at its ends (`/opt/tools `), so trimming one would
  lose it.
  """
  def merge_path(first, rest) do
    [first, rest]
    |> Enum.flat_map(&String.split(&1 || "", ":"))
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
    |> Enum.join(":")
  end

  @doc "Where providers' installers put their programs on Linux and macOS, under `home` first."
  def provider_folders(home) do
    Enum.map(
      ~w(.local/bin .opencode/bin .grok/bin .bun/bin .npm-global/bin .volta/bin
         .local/share/pnpm .local/share/mise/shims),
      &Path.join(home, &1)
    ) ++ ~w(/opt/homebrew/bin /usr/local/bin)
  end

  @doc """
  The search path naming `first`'s folders then `rest`'s, each once, as this OS writes
  one: `merge_path/2`, or `merge_windows_path/1` on Windows, whose folders hold a `:`.
  """
  def join_path(first, rest) do
    case platform() do
      {:win32, _} -> merge_windows_path([first, rest])
      _ -> merge_path(first, rest)
    end
  end

  @doc """
  The environment `shell` sets up as an interactive login shell started with `env`,
  `{:error, reason}` when it gives none within `timeout` milliseconds. `opts`:
  `:group_taken`, a function given the port and the shell's process group once the MC
  has taken the group and before it lets the shell start (tests).
  """
  @spec read(String.t(), env, timeout(), keyword()) :: {:ok, env} | {:error, String.t()}
  def read(shell, env, timeout, opts \\ []) do
    with {:error, reason} <- read_posix(shell, env, timeout, opts),
         do: {:error, describe(reason)}
  end

  defp read_posix(shell, env, timeout, opts \\ []) do
    case HalC2.Executable.find("sh") do
      nil -> {:error, "no sh to start it with"}
      sh -> run(sh, shell, env, timeout, Keyword.get(opts, :group_taken))
    end
  end

  defp describe({:no_answer, timeout}), do: "it gave no environment within #{timeout} ms"
  defp describe(reason), do: reason

  # `sh` waits for a line on standard input, then closes it and drops the shell's error
  # output as it becomes the shell: its pid is the session's and process group's (an
  # Erlang port's program starts a session of its own), so killing the group takes
  # whatever the shell started. The shell sees `env` and nothing else of the MC's
  # environment, but for the mark that tells its processes from others
  # (`HalC2.Subprocess.signal_group/2`).
  defp run(sh, shell, env, timeout, group_taken) do
    script = ~s(read -r _ && exec "$0" "$@" </dev/null 2>/dev/null)
    {mark, {mark_var, _}} = HalC2.Subprocess.Orphans.new_mark()
    env = env |> Map.new() |> Map.put(mark_var, mark)
    unset = for {name, _} <- System.get_env(), not Map.has_key?(env, name), do: {name, false}

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", script, shell | args(shell, sh)],
        env:
          for(
            {name, value} <- Enum.to_list(env) ++ unset,
            do: {to_charlist(name), charlist(value)}
          )
      ])

    # The group is taken before the line lets the shell start, while `sh` surely leads
    # it: a shell that exits at once would have no pid left to ask for, and one taken
    # later would count what the shell started by then as its own, mark or none.
    group =
      with {:os_pid, pid} <- Port.info(port, :os_pid),
           do: HalC2.Subprocess.program_group(pid, mark)

    if group_taken, do: group_taken.(port, group)
    Port.command(port, "\n")

    deadline = System.monotonic_time(:millisecond) + timeout
    {exited?, result} = collect(port, {[], ""}, deadline, {timeout, :posix})
    # Whatever the shell left running in its group goes too, while the group is still
    # the shell's: once the shell is reaped, only its mark shows a helper is its own.
    HalC2.Subprocess.signal_group(HalC2.Subprocess.confirm_group(group), :sigkill)
    unless exited?, do: reap(port)
    with {:ok, read} <- result, do: {:ok, Map.delete(read, mark_var)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  # The shell's exit, once the kill took it.
  defp reap(port) do
    receive do
      {^port, {:data, _}} -> reap(port)
      {^port, {:exit_status, _}} -> :ok
    after
      1_000 -> if Port.info(port), do: Port.close(port)
    end
  end

  defp charlist(false), do: false
  defp charlist(value), do: to_charlist(value)

  # `tail` is the end of what came before, for a marker split across two reads. `names` is
  # whose variable names are kept: `:posix` or `:windows`.
  defp collect(port, {acc, tail}, deadline, {timeout, names} = limits) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        acc = [acc | data]

        if String.contains?(tail <> data, @end_marker),
          do: {false, parse(acc, names)},
          else: collect(port, {acc, last(tail <> data)}, deadline, limits)

      {^port, {:exit_status, status}} ->
        {true, {:error, "it exited with status #{status} before giving its environment"}}
    after
      left -> {false, {:error, {:no_answer, timeout}}}
    end
  end

  defp last(text) do
    size = byte_size(@end_marker)
    if byte_size(text) > size, do: binary_part(text, byte_size(text) - size, size), else: text
  end

  defp parse(acc, names) do
    text = IO.iodata_to_binary(acc)

    with [_, after_start] <- :binary.split(text, @start <> "\n"),
         [body | _] <- :binary.split(after_start, @end_marker) do
      env =
        for entry <- String.split(body, <<0>>),
            [name, value] <- [String.split(entry, "=", parts: 2)],
            name?(name, names),
            into: %{},
            do: {name, value}

      {:ok, env}
    else
      _ -> {:error, "its output had no environment"}
    end
  end

  # A shell's variable names. Windows allows any name without `=`, `ProgramFiles(x86)` too.
  defp name?(name, :posix), do: name =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  defp name?(name, :windows), do: name =~ ~r/^[^=\x00-\x1f]+$/

  # --- Windows -------------------------------------------------------------------------

  # What the user saved in their settings, Machine then User (User wins), with `Path` the
  # two joined. Written straight to the output in UTF-8, the same framing `parse/2` reads.
  @windows_script """
  $ErrorActionPreference = 'Stop'
  try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch {}
  $all = @{}
  foreach ($scope in 'Machine', 'User') {
    $vars = [Environment]::GetEnvironmentVariables($scope)
    foreach ($name in $vars.Keys) { $all[$name] = $vars[$name] }
  }
  $all['Path'] = (@('Machine', 'User') | ForEach-Object { [Environment]::GetEnvironmentVariable('Path', $_) } | Where-Object { $_ }) -join ';'
  $out = [Console]::Out
  $out.Write("#{@start}`n")
  foreach ($name in $all.Keys) { $out.Write("$name=$($all[$name])`0") }
  $out.Write('#{@end_marker}')
  $out.Flush()
  """

  defp windows_changes(env, opts) do
    timeout = Keyword.get_lazy(opts, :timeout, &timeout/0)

    settings =
      case powershell(env) do
        nil ->
          Logger.warning("could not read the user's environment settings: no PowerShell found")
          %{}

        program ->
          case read_windows(program, env, timeout) do
            {:ok, settings} ->
              settings

            {:error, reason} ->
              Logger.warning(
                "could not read the user's environment settings with #{program}: #{reason}"
              )

              %{}
          end
      end

    merge_windows(env, settings)
  end

  @doc """
  The changes the user's saved `settings` make to a Windows `env`: the folders of the
  `env`'s own PATH, then the settings' PATH, then `usual_folders/1`, each once (`;`
  separated, compared regardless of case, quotes and a trailing separator), under the
  `env`'s own spelling of the name; and the variables in `settings` that `env` lacks.
  """
  @spec merge_windows(env, env) :: [{String.t(), String.t()}]
  def merge_windows(env, settings) do
    {key, current} = Enum.find(env, {"Path", nil}, fn {name, _} -> path_name?(name) end)
    saved = Enum.find_value(settings, fn {name, value} -> path_name?(name) && value end)
    path = merge_windows_path([current, saved | usual_folders(env)])

    path_change = if path in ["", current], do: [], else: [{key, path}]
    names = MapSet.new(for {name, value} <- env, not blank?(value), do: String.upcase(name))

    filled =
      for {name, value} <- settings,
          not path_name?(name) and not blank?(value),
          not MapSet.member?(names, String.upcase(name)),
          do: {name, value}

    path_change ++ Enum.sort(filled)
  end

  @doc "The `;`-separated folders of `paths` in order, each once whatever its case or quotes."
  @spec merge_windows_path([String.t() | nil]) :: String.t()
  def merge_windows_path(paths) do
    paths
    |> Enum.flat_map(&String.split(&1 || "", ";"))
    |> Enum.map(&(&1 |> String.replace("\"", "") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(
      &(&1
        |> String.replace("/", "\\")
        |> String.trim_trailing("\\")
        |> String.downcase())
    )
    |> Enum.join(";")
  end

  @doc "Where npm, Node, Volta, pnpm, bun and scoop usually put commands for this user."
  @spec usual_folders(env) :: [String.t()]
  def usual_folders(env) do
    [
      {"APPDATA", ["npm"]},
      {"LOCALAPPDATA", ["Programs\\nodejs", "Volta\\bin", "pnpm"]},
      {"USERPROFILE", [".local\\bin", ".bun\\bin", "scoop\\shims"]}
    ]
    |> Enum.flat_map(fn {name, folders} ->
      case lookup(env, name) do
        nil -> []
        root -> for folder <- folders, do: String.trim_trailing(root, "\\") <> "\\" <> folder
      end
    end)
  end

  defp path_name?(name), do: String.upcase(name) == "PATH"

  # Windows names are the same whatever their case.
  defp lookup(env, name) do
    name = String.upcase(name)

    Enum.find_value(env, fn {key, value} ->
      String.upcase(key) == name and not blank?(value) and String.trim(value)
    end)
  end

  # `pwsh.exe` then `powershell.exe` on the PATH, else the one Windows ships.
  defp powershell(env) do
    Enum.find_value(["pwsh.exe", "powershell.exe"], &on_path(env, &1)) ||
      system_program(env, "WindowsPowerShell\\v1.0\\powershell.exe")
  end

  defp on_path(env, program) do
    (lookup(env, "PATH") || "")
    |> String.split(";")
    |> Enum.map(&(&1 |> String.replace("\"", "") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&Path.join(&1, program))
    |> Enum.find(&HalC2.Executable.regular?/1)
  end

  defp system_program(env, name) do
    root = lookup(env, "SystemRoot")
    path = root && Path.join([root, "System32", name])
    if path && File.regular?(path), do: path
  end

  # The settings are read without the user's profile, so a slow or broken one changes
  # nothing. On time out `taskkill` is told to stop the tree and the port is let go
  # without waiting on either: a process stuck in the kernel outlives them both.
  defp read_windows(program, env, timeout) do
    command =
      @windows_script
      |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
      |> Base.encode64()

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", command],
        env: for({name, value} <- env, do: {to_charlist(name), to_charlist(value)})
      ])

    deadline = System.monotonic_time(:millisecond) + timeout

    case collect(port, {[], ""}, deadline, {timeout, :windows}) do
      {true, result} ->
        result

      {false, {:ok, _} = result} ->
        let_go(port)
        result

      {false, {:error, reason}} ->
        with {:os_pid, pid} <- Port.info(port, :os_pid), do: stop_windows(env, pid)
        let_go(port)
        {:error, describe(reason)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp let_go(port), do: if(Port.info(port), do: Port.close(port))

  # `taskkill` is found on the PATH or in System32 and runs fixed arguments and a pid,
  # never a shell. It may hang on a stuck process too, so nothing waits on it.
  # sobelow_skip ["CI.System"]
  defp stop_windows(env, pid) do
    case on_path(env, "taskkill.exe") || system_program(env, "taskkill.exe") do
      nil -> :ok
      taskkill -> Task.start(fn -> System.cmd(taskkill, ["/F", "/T", "/PID", "#{pid}"]) end)
    end
  end

  # Nushell takes neither `-i` with `-c` nor POSIX syntax; `^` runs a program. Any
  # other shell `exec`s `sh`, which prints the markers it is given, split in two by
  # quotes so no command the shell echoes holds one whole, around its environment.
  # `env` goes by its full path: the profile may leave its folder out of the PATH
  # (upstream #35617).
  defp args(shell, sh) do
    env = HalC2.Executable.find("env") || "env"

    if Path.basename(shell) in ["nu", "nushell"] do
      ["-l", "-c", ~s(print "#{@start}"; ^"#{env}" -0; print -n "#{@end_marker}")]
    else
      script = ~s(printf "%s\\n" "$1"; "$3" -0; printf "%s" "$2")
      words = Enum.join([halves(@start), halves(@end_marker), sh_word(env)], " ")
      ["-ilc", "exec #{sh_word(sh)} -c '#{script}' sh #{words}"]
    end
  end

  # A word every POSIX shell, and fish, reads back as `text`.
  defp sh_word(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  # `marker` as two quoted halves the shell joins into one word.
  defp halves(marker) do
    {left, right} = String.split_at(marker, div(String.length(marker), 2))
    "'#{left}''#{right}'"
  end

  defp shell(env) do
    cond do
      not blank?(env["SHELL"]) -> env["SHELL"]
      shell = account_field(6) -> shell
      true -> "/bin/sh"
    end
  end

  defp account_home, do: account_field(5)

  @doc false
  # A field of this account's passwd entry (5 the home folder, 6 the shell), or nil.
  # macOS has no `getent`: its directory service answers `dscl` instead. `os` and `cmd`
  # are what a test substitutes.
  # `cmd` runs fixed programs (`dscl`, `id`, `getent`) with argument lists, never a shell.
  # sobelow_skip ["CI.System"]
  def account_field(index, os \\ :os.type(), cmd \\ &System.cmd/3)

  def account_field(index, {:unix, :darwin}, cmd) do
    key = if index == 5, do: "NFSHomeDirectory", else: "UserShell"

    with user when is_binary(user) <- account_user(cmd),
         {out, 0} <-
           cmd.("dscl", [".", "-read", "/Users/" <> user, "NFSHomeDirectory", "UserShell"],
             stderr_to_stdout: true
           ),
         value when is_binary(value) <- Map.get(parse_dscl(out), key),
         false <- blank?(value) do
      value
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def account_field(index, _os, cmd) do
    with {uid, 0} <- cmd.("id", ["-u"], stderr_to_stdout: true),
         {line, 0} <- cmd.("getent", ["passwd", String.trim(uid)], stderr_to_stdout: true),
         value when is_binary(value) <-
           line |> String.trim() |> String.split(":") |> Enum.at(index),
         false <- blank?(value) do
      value
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The account's name: USER or LOGNAME when set, else `id -un`.
  defp account_user(cmd) do
    case Enum.find([System.get_env("USER"), System.get_env("LOGNAME")], &(not blank?(&1))) do
      nil ->
        case cmd.("id", ["-un"], stderr_to_stdout: true) do
          {name, 0} -> if blank?(name), do: nil, else: String.trim(name)
          _ -> nil
        end

      name ->
        name
    end
  end

  @doc false
  # `dscl . -read` output as `%{key => value}`. A value too long or spaced for the
  # key's line sits on the next line, indented.
  def parse_dscl(text) do
    text
    |> String.split("\n")
    |> Enum.reduce({%{}, nil}, fn line, {acc, last} ->
      cond do
        match = Regex.run(~r/^([A-Za-z0-9_]+):[ ]?(.*)$/, line) ->
          [_, key, value] = match
          {Map.put(acc, key, String.trim(value)), key}

        last != nil and String.starts_with?(line, " ") and Map.get(acc, last) == "" ->
          {Map.put(acc, last, String.trim(line)), last}

        true ->
          {acc, last}
      end
    end)
    |> elem(0)
  end

  # A launcher outside the login session sets no bus address; the session's bus is
  # `bus` in the user's runtime folder.
  defp bus(env, {:unix, :linux}) do
    if blank?(env["DBUS_SESSION_BUS_ADDRESS"]) do
      runtime =
        if blank?(env["XDG_RUNTIME_DIR"]),
          do: account_runtime_dir(),
          else: env["XDG_RUNTIME_DIR"]

      bus = runtime && Path.join(runtime, "bus")

      if bus && match?({:ok, %File.Stat{type: :other}}, File.stat(bus)),
        do: [{"DBUS_SESSION_BUS_ADDRESS", "unix:path=" <> bus}],
        else: []
    else
      []
    end
  end

  defp bus(_env, _platform), do: []

  defp account_runtime_dir do
    case HalC2.Executable.cmd("id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> "/run/user/" <> String.trim(uid)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""
end

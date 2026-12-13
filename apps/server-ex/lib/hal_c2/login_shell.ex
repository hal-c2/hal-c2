defmodule HalC2.LoginShell do
  @moduledoc """
  The environment an MC started by a service manager or a desktop launcher is missing:
  the search path, certificate settings, SSH agent and mise record the user's login
  shell sets up, a `HOME` from the user's account, and on Linux the session bus. Boot
  (`HalC2.Application`) puts it into the MC's own environment, which every command the
  MC starts inherits.

  The shell runs once as an interactive login shell (`-ilc`, `-l -c` for Nushell) in a
  session of its own, with no terminal and standard input at end of input, and prints
  its environment between two markers. A shell that fails, prints no environment, or
  has not answered within `:login_shell_timeout` (5 seconds) is killed with everything
  it started, and the MC keeps the environment it was given.
  """
  require Logger

  @start "__HAL_C2_LOGIN_ENV_START__"
  @end_marker "__HAL_C2_LOGIN_ENV_END__"
  @timeout 5_000

  # Kept when the MC has them; taken from the login shell when it has not.
  @filled ~w(SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS SSH_AUTH_SOCK)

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
  `:home` (a function giving the account's home folder), `:platform`.
  """
  @spec changes(env, keyword()) :: [{String.t(), String.t()}]
  def changes(env, opts \\ []) do
    home = if blank?(env["HOME"]), do: Keyword.get(opts, :home, &account_home/0).()

    home_change = if blank?(home), do: [], else: [{"HOME", home}]
    env = Map.merge(env, Map.new(home_change))
    shell = Keyword.get_lazy(opts, :shell, fn -> shell(env) end)

    timeout = Keyword.get_lazy(opts, :timeout, &timeout/0)

    login =
      case read(shell, env, timeout) do
        {:ok, login} ->
          login

        {:error, reason} ->
          Logger.warning("could not read the environment of login shell #{shell}: #{reason}")
          %{}
      end

    home_change ++ merge(env, login) ++ bus(env, Keyword.get(opts, :platform, :os.type()))
  end

  @doc "How long boot waits for the login shell: `:login_shell_timeout`, 5 seconds."
  def timeout, do: Application.get_env(:hal_c2, :login_shell_timeout, @timeout)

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

  @doc "The folders of `first` then `rest`, each once, empty entries dropped."
  def merge_path(first, rest) do
    [first, rest]
    |> Enum.flat_map(&String.split(&1 || "", ":"))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(":")
  end

  @doc """
  The environment `shell` sets up as an interactive login shell started with `env`,
  `{:error, reason}` when it gives none within `timeout` milliseconds.
  """
  @spec read(String.t(), env, timeout()) :: {:ok, env} | {:error, String.t()}
  def read(shell, env, timeout) do
    case System.find_executable("sh") do
      nil -> {:error, "no sh to start it with"}
      sh -> run(sh, shell, env, timeout)
    end
  end

  # `sh` closes standard input and drops the shell's error output before it becomes the
  # shell: its pid is the session's and process group's (an Erlang port's program
  # starts a session of its own), so killing the group takes whatever the shell started.
  # The shell sees `env` and nothing else of the MC's environment.
  defp run(sh, shell, env, timeout) do
    script = ~s(exec "$0" "$@" </dev/null 2>/dev/null)
    unset = for {name, _} <- System.get_env(), not Map.has_key?(env, name), do: {name, false}

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", script, shell | args(shell)],
        env:
          for(
            {name, value} <- Enum.to_list(env) ++ unset,
            do: {to_charlist(name), charlist(value)}
          )
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + timeout
    {exited?, result} = collect(port, {[], ""}, deadline, timeout)
    # Whatever the shell left running in its group goes too.
    System.cmd("kill", ["-KILL", "-#{pid}"], stderr_to_stdout: true)
    unless exited?, do: reap(port)
    result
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

  # `tail` is the end of what came before, for a marker split across two reads.
  defp collect(port, {acc, tail}, deadline, timeout) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        acc = [acc | data]

        if String.contains?(tail <> data, @end_marker),
          do: {false, parse(acc)},
          else: collect(port, {acc, last(tail <> data)}, deadline, timeout)

      {^port, {:exit_status, status}} ->
        {true, {:error, "it exited with status #{status} before giving its environment"}}
    after
      left -> {false, {:error, "it gave no environment within #{timeout} ms"}}
    end
  end

  defp last(text) do
    size = byte_size(@end_marker)
    if byte_size(text) > size, do: binary_part(text, byte_size(text) - size, size), else: text
  end

  defp parse(acc) do
    text = IO.iodata_to_binary(acc)

    with [_, after_start] <- :binary.split(text, @start <> "\n"),
         [body | _] <- :binary.split(after_start, @end_marker) do
      env =
        for entry <- String.split(body, <<0>>),
            [name, value] <- [String.split(entry, "=", parts: 2)],
            name =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/,
            into: %{},
            do: {name, value}

      {:ok, env}
    else
      _ -> {:error, "its output had no environment"}
    end
  end

  # Nushell takes neither `-i` with `-c` nor POSIX syntax; `^env` is the program.
  defp args(shell) do
    if Path.basename(shell) in ["nu", "nushell"] do
      ["-l", "-c", ~s(print "#{@start}"; ^env -0; print -n "#{@end_marker}")]
    else
      ["-ilc", ~s(printf '%s\\n' '#{@start}'; env -0; printf '%s' '#{@end_marker}')]
    end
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
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> "/run/user/" <> String.trim(uid)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""
end

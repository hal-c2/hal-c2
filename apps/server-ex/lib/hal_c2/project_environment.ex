defmodule HalC2.ProjectEnvironment do
  @moduledoc """
  The variables a terminal in a checkout would have, for the agent sessions started
  there: what the checkout's mise config, direnv `.envrc` or a dotenv file declares,
  so a `.mcp.json` that expands `${SOME_URL}` works in an app-launched session too.

  It is off unless a project turns it on (the project-scoped `projectEnvironment`
  setting: `"off"`, `"auto"` or `"dotenv"`), because loading runs the checkout's own
  configuration. `"auto"` loads mise when a mise config applies to the thread's
  working directory and mise is installed, then direnv when an `.envrc` applies and
  direnv is installed. direnv runs over mise's variables, as its hook does in a
  mise-activated shell, so a PATH it builds keeps mise's tools, and its variables win.
  `"dotenv"` reads
  `projectEnvironmentFile` (`.env` by default), relative to the working directory.
  The working directory is the thread's worktree, not the project root, since a
  worktree's config can differ. An untrusted project never runs mise or direnv;
  the session gets a notice instead. Dotenv parsing executes nothing and remains
  available. Once a project is trusted, the managers' own trust still applies: an
  `.envrc` that is not `direnv allow`ed or a mise config that is not `mise trust`ed
  is reported, never bypassed.

  In a project whose agent runs in the sandbox (`HalC2.AgentSandbox`), that agent may
  write all of these files, so what they say holds only in the sandbox. The managers run
  in one, with what the project's agent may reach, and a dotenv file is read in one
  (`HalC2.Git.Contained.program/5`). The variables themselves pass through what the MC
  starts outside it under names nothing reads (`HalC2.AgentSandbox.Carried`), and one that
  moves a provider's sign-in out of the project's folders is left out with a notice.

  Every session also gets its thread's temp folder (`HalC2.Scratch`), whether or not
  the project's environment is on.

  Precedence, lowest first: the MC's own environment, the thread's temp folder, the
  project's, then the launch environment the adapter built (the provider instance's
  variables and those HAL-C2 sets for the session). The project never sets a `HAL_C2_*` variable, nor one
  the launch command removes with `env -u`.

  Loading runs under one timeout, shared by both managers, and never fails a launch: a manager that fails, is not
  trusted or runs too long leaves the session with its usual environment and a
  notice on the thread saying why. Values are secrets-adjacent, so they are never
  logged or sent to a client; the log names the loader and how many variables it set.
  """

  alias HalC2.AgentSandbox.Paths
  alias HalC2.Git.Contained
  alias HalC2.ManagedPolicy
  alias HalC2.ManagedPolicy.Limits
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Entities

  require Logger

  @type env :: [{String.t(), String.t()}]

  @timeout_ms 10_000
  @max_output 4_000_000
  @default_file ".env"
  @once {__MODULE__, :once}

  # The files that make a mise config apply to a directory, looked for in it and
  # every directory above it.
  @mise_files ~w(mise.toml mise.local.toml .mise.toml .mise.local.toml .config/mise.toml
                 .config/mise/config.toml mise/config.toml .mise/config.toml .tool-versions)
  # direnv's state from an MC started in a direnv shell would make it export a diff
  # against that directory instead of this one's variables.
  @direnv_state ~w(DIRENV_DIR DIRENV_FILE DIRENV_DIFF DIRENV_WATCHES)

  @doc """
  `env`, the launch environment an adapter built for a session of `context` (a turn:
  `:cwd`, `:project_id`, the thread as `:thread_id` or in `:ids`, which also shows a
  notice on its run, and the sandbox it runs in as `:contain`), with the project
  environment and the thread's temp folder under it. `command` is the launch command,
  whose `env -u` names stay unset. A failure to load is a notice on the run and a log line, never an error.
  """
  @spec for_turn(map, env, [String.t()]) :: env
  def for_turn(context, env, command \\ []) do
    project = Map.get(context, :project_id)
    cwd = Map.get(context, :cwd)

    sandboxed = Map.get(context, :sandbox, false) or Map.get(context, :review_sandbox, false)

    {loaded, warnings} =
      if not sandboxed and is_binary(project) and is_binary(cwd) do
        settings = HalC2.Settings.for_project(project)
        capped? = Limits.max_mode() != nil and source(settings) != "off"

        trust =
          cond do
            capped? -> :capped
            source(settings) == "auto" -> HalC2.Projects.trust(project)
            true -> true
          end

        case trust do
          # A provider's environment is the policy's alone then.
          :capped ->
            {[],
             [
               "#{ManagedPolicy.current().organization}'s policy decides the environment " <>
                 "agents run with, so the project's own was not loaded."
             ]}

          true ->
            load(settings, cwd)

          false ->
            {[],
             [
               "The project is not trusted, so mise and direnv were not run. Trust it under Settings › Project to load its environment."
             ]}

          :unknown ->
            {[],
             [
               "The project's trust could not be read, so mise and direnv were not run. The next turn tries again."
             ]}
        end
      else
        {[], []}
      end

    {env, refused} = under(context, env, loaded, unset_by(command))
    # One notice: a run shows no second of a kind.
    if warnings ++ refused != [], do: notice(context, warnings ++ refused)
    env
  end

  # The launch environment, and what to say about the variables left out of it.
  defp under(%{contain: %{} = spec} = context, env, loaded, unset) do
    {carried, refused} =
      loaded
      |> Enum.reject(fn {name, _} -> List.keymember?(env, name, 0) end)
      |> then(&merge([], &1, unset))
      |> HalC2.AgentSandbox.carry(spec)

    warnings =
      for name <- refused,
          do:
            "The project sets #{name} to a folder its sandboxed agent cannot see, so the agent " <>
              "does not get it. To use that folder, set it for the provider under " <>
              "Settings › Providers."

    {merge(env, temp_folder(context), unset) ++ carried, warnings}
  end

  defp under(context, env, loaded, unset),
    do: {merge(env, overlay(temp_folder(context), loaded), unset), []}

  defp temp_folder(%{ids: %{thread: id}}) when is_binary(id), do: HalC2.Scratch.thread_env(id)
  defp temp_folder(%{thread_id: id}) when is_binary(id), do: HalC2.Scratch.thread_env(id)
  defp temp_folder(_context), do: []

  @doc """
  Runs `fun` with every `load/2` in it of the same source and working directory
  reading the first one's result, so a turn's start loads its project environment
  once: for the provider's variables (`for_turn/3`) and for the `${VAR}`s of the
  project's `.mcp.json` (`HalC2.Mcp.ProjectConfig`). Each adapter wraps its turn
  start in it. The loads live in the calling process only while `fun` runs, never
  in a runtime's state, which is saved on hand-over; a nested call shares the
  outer one's.
  """
  def once(fun) do
    if Process.get(@once) do
      fun.()
    else
      Process.put(@once, %{})

      try do
        fun.()
      after
        Process.delete(@once)
      end
    end
  end

  @doc """
  The project environment for `cwd` under the resolved `settings`, as
  `{variables, warnings}`: nothing and no warning when it is off. Inside `once/1`
  a load of the same source and directory is read back, not run again.
  """
  @spec load(map, Path.t()) :: {env, [String.t()]}
  def load(settings, cwd) do
    case Process.get(@once) do
      %{} = loads ->
        key = {source(settings), file(settings), real(cwd)}

        case loads do
          %{^key => loaded} ->
            loaded

          _ ->
            loaded = load_now(settings, cwd)
            Process.put(@once, Map.put(loads, key, loaded))
            loaded
        end

      nil ->
        load_now(settings, cwd)
    end
  end

  # Muse names its working directory by its real path, the thread its checkout.
  defp real(cwd), do: HalC2.Paths.canonical(cwd) || Path.expand(cwd)

  defp load_now(settings, cwd) do
    deadline = System.monotonic_time(:millisecond) + timeout()

    case source(settings) do
      "auto" ->
        place = place(settings, cwd)
        {vars, _} = loaded = add({[], []}, mise(cwd, place, deadline))
        add(loaded, direnv(cwd, vars, place, deadline))

      "dotenv" ->
        case dotenv(cwd, file(settings), place(settings, cwd), deadline) do
          {:ok, env} -> {env, []}
          {:partial, env, warning} -> {env, [warning]}
          {:error, warning} -> {[], [warning]}
        end

      _off ->
        {[], []}
    end
  end

  # Where the project's own configuration runs: nil on the machine, a
  # `t:HalC2.Git.Contained.place/0` in the sandbox, or why it cannot run.
  defp place(settings, cwd) do
    with nil <- Contained.place(cwd),
         tier when tier != "off" <- HalC2.AgentSandbox.tier(settings["agentSandbox"]) do
      {:ok, %{area: [Paths.real(cwd)], hosts: List.wrap(settings["agentSandboxAllowedHosts"])}}
    else
      "off" -> nil
      place -> place
    end
  end

  @doc "The project's `projectEnvironment` setting, `\"off\"` unless it is a known source."
  def source(settings) do
    case settings["projectEnvironment"] do
      source when source in ["auto", "dotenv"] -> source
      _ -> "off"
    end
  end

  defp file(settings) do
    case settings["projectEnvironmentFile"] do
      file when is_binary(file) ->
        if String.trim(file) == "", do: @default_file, else: String.trim(file)

      _ ->
        @default_file
    end
  end

  # Names a checkout's environment may never set for a provider launch:
  # interpreter/loader controls that would run checkout code inside the
  # provider process itself, git's program-picking variables, and the
  # endpoint/proxy/CA variables that would redirect credentials the launch
  # inherited from the MC. Trusting a checkout's variables is not trusting
  # it with any of these.
  @blocked_project_env ~w(
    NODE_OPTIONS LD_PRELOAD LD_AUDIT DYLD_INSERT_LIBRARIES BASH_ENV ENV ZDOTDIR
    PYTHONSTARTUP RUBYOPT PERL5OPT
    GIT_SSH_COMMAND GIT_EXTERNAL_DIFF GIT_PAGER GIT_DIR GIT_WORK_TREE
    GIT_CONFIG GIT_CONFIG_COUNT
    ANTHROPIC_BASE_URL OPENAI_BASE_URL OPENAI_API_BASE OPENAI_API_HOST
    HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
    SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE
    REQUESTS_CA_BUNDLE NODE_TLS_REJECT_UNAUTHORIZED
  )

  @doc """
  `launch` with the `project` variables it does not set under it: each name once,
  the launch's value winning, and never a `HAL_C2_*` name, a blocked name
  (loader, git-program and provider-endpoint controls), or one in `unset`.
  """
  @spec merge(env, env, [String.t()]) :: env
  def merge(launch, project, unset \\ []) do
    taken = MapSet.new(Enum.map(launch, &elem(&1, 0)) ++ unset)

    kept =
      project
      |> Enum.reject(fn {name, _} ->
        MapSet.member?(taken, name) or String.starts_with?(name, "HAL_C2_") or
          name in @blocked_project_env or git_config_key?(name)
      end)
      |> Enum.uniq_by(&elem(&1, 0))

    kept ++ launch
  end

  # `GIT_CONFIG_KEY_0` / `GIT_CONFIG_VALUE_0` and friends inject git config,
  # including program-picking keys, from the environment alone.
  defp git_config_key?(name),
    do:
      String.starts_with?(name, "GIT_CONFIG_KEY_") or
        String.starts_with?(name, "GIT_CONFIG_VALUE_")

  @doc "The names a launch command removes from its environment with `env -u NAME`."
  def unset_by([env | args]) when is_binary(env) do
    if Path.basename(env) == "env", do: unset_names(args), else: []
  end

  def unset_by(_command), do: []

  defp unset_names(["-u", name | rest]), do: [name | unset_names(rest)]
  defp unset_names(["--unset=" <> name | rest]), do: [name | unset_names(rest)]
  defp unset_names(_rest), do: []

  defp add(acc, :skip), do: acc
  defp add({vars, warnings}, {:ok, env}), do: {overlay(vars, env), warnings}
  defp add({vars, warnings}, {:error, warning}), do: {vars, warnings ++ [warning]}

  # `top`'s variables over `base`'s, each name once.
  defp overlay(base, top) do
    names = MapSet.new(top, &elem(&1, 0))
    Enum.reject(base, &MapSet.member?(names, elem(&1, 0))) ++ top
  end

  # --- mise --------------------------------------------------------------------------

  defp mise(cwd, place, deadline) do
    with config when is_binary(config) <- applies(cwd, @mise_files),
         path when is_binary(path) <- executable("mise") do
      case run([path, "env", "--json"], cwd, [], {place, &mise_files/1}, deadline) do
        {:ok, out} ->
          decoded("mise", out, cwd)

        {:failed, _status, err} ->
          if err =~ "not trusted",
            do:
              {:error,
               "mise does not trust #{config}, so its variables were not loaded. Run `mise trust` there to load them."},
            else:
              {:error,
               "mise could not load the environment of #{cwd}. Run `mise env` there to see why."}

        {:error, reason} ->
          {:error, "mise #{said(reason)}, so the project environment was not loaded."}
      end
    else
      _ -> :skip
    end
  end

  # What mise reads outside the project: its record of trusted configs, and those of the
  # folders above. Its own settings and tools the sandbox shows already.
  defp mise_files(cwd) do
    state = System.get_env("MISE_STATE_DIR") || Path.join(xdg("STATE", ".local/state"), "mise")

    for(name <- ~w(trusted-configs ignored-configs), do: Path.join(state, name)) ++
      for(dir <- above(cwd), name <- @mise_files, do: Path.join(dir, name))
  end

  # --- direnv ------------------------------------------------------------------------

  # `base` is mise's variables, which direnv's diff and PATH build on.
  defp direnv(cwd, base, place, deadline) do
    with envrc when is_binary(envrc) <- applies(cwd, [".envrc"]),
         path when is_binary(path) <- executable("direnv") do
      argv =
        case for {name, _} <- System.get_env(), name in @direnv_state, do: name do
          [] ->
            [path, "export", "json"]

          state ->
            [HalC2.Executable.find("env") | Enum.flat_map(state, &["-u", &1])] ++
              [path, "export", "json"]
        end

      # mise's variables reach direnv only as far as they could reach a launch.
      env = [{"DIRENV_LOG_FORMAT", ""}]
      env = if place, do: env ++ hidden(merge(env, base) -- env), else: merge(env, base)

      case run(argv, cwd, env, {place, &direnv_files/1}, deadline) do
        {:ok, out} ->
          decoded("direnv", out, cwd)

        {:failed, _status, err} ->
          if err =~ "is blocked" or err =~ "not allowed",
            do:
              {:error,
               "direnv is not allowed to load #{envrc}, so its variables were not loaded. Run `direnv allow` there to load them."},
            else:
              {:error,
               "direnv could not load the environment of #{cwd}. Run `direnv export json` there to see why."}

        {:error, reason} ->
          {:error, "direnv #{said(reason)}, so the project environment was not loaded."}
      end
    else
      _ -> :skip
    end
  end

  defp hidden(vars), do: HalC2.AgentSandbox.Carried.hide(vars)

  # What direnv reads outside the project: the files the user allowed, its settings, and
  # the `.envrc` it takes from a folder above.
  defp direnv_files(cwd) do
    [
      Path.join(xdg("DATA", ".local/share"), "direnv"),
      Path.join(xdg("CONFIG", ".config"), "direnv")
    ] ++
      List.wrap(applies(cwd, [".envrc"]))
  end

  defp xdg(kind, default),
    do: System.get_env("XDG_#{kind}_HOME") || Path.join(HalC2.Paths.user_home(), default)

  # direnv writes nothing when there is nothing to change. A `null` is a variable
  # direnv unsets, which a launch cannot express over the MC's environment: it is left.
  defp decoded(loader, out, cwd) do
    case String.trim(out) do
      "" ->
        report(loader, cwd, [])

      text ->
        case JSON.decode(text) do
          {:ok, %{} = vars} ->
            report(
              loader,
              cwd,
              for({name, value} when is_binary(value) <- vars, do: {name, value})
            )

          _ ->
            {:error, "#{loader} printed something other than variables, so they were not loaded."}
        end
    end
  end

  defp report(loader, cwd, env) do
    Logger.info("project environment: #{loader} set #{length(env)} variables for #{cwd}")
    {:ok, env}
  end

  # The nearest of `names` in `cwd` or a directory above it.
  defp applies(cwd, names) do
    Enum.find_value(above(cwd), fn dir ->
      Enum.find_value(names, &if(File.regular?(Path.join(dir, &1)), do: Path.join(dir, &1)))
    end)
  end

  # `cwd` and every folder above it.
  defp above(cwd) do
    cwd |> Path.expand() |> Path.split() |> Enum.scan(&Path.join(&2, &1)) |> Enum.reverse()
  end

  # `:project_environment_commands` stands in for a manager (tests).
  defp executable(name) do
    case Application.get_env(:hal_c2, :project_environment_commands, %{})[name] do
      nil -> HalC2.Executable.find(name)
      path -> path
    end
  end

  defp timeout, do: Application.get_env(:hal_c2, :project_environment_timeout_ms, @timeout_ms)

  defp said({:sandbox, reason}),
    do: "could not run in the sandbox (#{String.trim_trailing(reason, ".")})"

  defp said(reason), do: reason

  # Runs `argv` until `deadline` (monotonic ms); one started after it is not run. At a
  # `place` it runs in the sandbox, which shows the files that `reads` says it reads.
  defp run(argv, cwd, env, {place, reads}, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 ->
        case HalC2.Git.within(left, fn -> collect(argv, cwd, env, place, reads) end) do
          {:ok, {:ok, 0, out, _err}} -> {:ok, out}
          {:ok, {:ok, status, _out, err}} -> {:failed, status, err}
          {:ok, {:error, reason}} -> {:error, reason}
          {:exit, _reason} -> {:error, "stopped while loading"}
          :timeout -> {:error, "took longer than #{div(timeout(), 1000)} s"}
        end

      _spent ->
        {:error, "took longer than #{div(timeout(), 1000)} s"}
    end
  end

  # The sandbox's way out to the network closes with the process that asked for it, which
  # is the one `within/2` runs this in.
  defp collect(argv, cwd, env, nil, _reads),
    do: collect(argv, cwd, HalC2.Subprocess.Env.overlay(env))

  defp collect(_argv, _cwd, _env, {:error, reason}, _reads), do: {:error, {:sandbox, reason}}

  defp collect(argv, cwd, env, {:ok, place}, reads) do
    # The agent's own folders the sandbox shows already, and a link in one could name any file.
    outside =
      for path <- reads.(Paths.real(cwd)),
          File.exists?(path),
          not Enum.any?(place.area, &HalC2.AgentSandbox.within?(path, &1)),
          do: path

    case Contained.program(place, cwd, argv, env, outside) do
      {:ok, argv, env} -> collect(argv, cwd, env)
      {:error, reason} -> {:error, {:sandbox, reason}}
    end
  end

  defp collect(argv, cwd, env) do
    argv
    |> Exile.stream(cd: cwd, env: env, stderr: :consume, ignore_epipe: true)
    |> Enum.reduce_while({[], 0, [], nil}, fn
      {:stdout, data}, {out, size, err, status} ->
        size = size + byte_size(data)

        if size > @max_output,
          do: {:halt, :too_much},
          else: {:cont, {[out, data], size, err, status}}

      {:stderr, data}, {out, size, err, status} ->
        {:cont, {out, size, [err, data], status}}

      {:exit, {:status, code}}, {out, size, err, _} ->
        {:cont, {out, size, err, code}}

      {:exit, _signal}, {out, size, err, _} ->
        {:cont, {out, size, err, 1}}
    end)
    |> case do
      :too_much ->
        {:error, "printed too much"}

      {out, _size, err, status} ->
        {:ok, status || 1, IO.iodata_to_binary(out), IO.iodata_to_binary(err)}
    end
  rescue
    _ -> {:error, "could not be started"}
  catch
    :exit, _reason -> {:error, "did not exit"}
  end

  # --- dotenv ------------------------------------------------------------------------

  defp dotenv(cwd, file, place, deadline) do
    path = Path.expand(file, cwd)

    # A name inside the checkout is the checkout's own file: a symlink there
    # must not turn it into a read of some other file's KEY=value lines. An
    # absolute name outside the checkout is the settings author's explicit
    # choice and stands.
    cond do
      Path.type(file) == :absolute and not HalC2.Workspace.within?(Path.expand(cwd), path) ->
        read_dotenv(cwd, file, read(path, cwd, nil, deadline))

      not HalC2.Workspace.within?(HalC2.Workspace.real(cwd), HalC2.Workspace.real(path)) ->
        {:error, "#{file} in #{cwd} resolves outside the checkout, so it was not loaded."}

      true ->
        read_dotenv(cwd, file, read(path, cwd, place, deadline))
    end
  end

  # A sandboxed agent can swap the file for a link after the check above, so its file is
  # read where only the agent's own files are.
  defp read(path, _cwd, nil, _deadline), do: File.read(path)

  defp read(path, cwd, place, deadline) do
    with {:ok, _} <- File.stat(path) do
      case run(["cat", "--", path], cwd, [], {place, fn _ -> [] end}, deadline) do
        {:ok, text} -> {:ok, text}
        {:failed, _status, _err} -> {:error, :eacces}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp read_dotenv(cwd, file, text) do
    case text do
      {:ok, text} ->
        {env, bad} = parse_dotenv(text)
        Logger.info("project environment: #{file} set #{length(env)} variables for #{cwd}")

        if bad == [],
          do: {:ok, env},
          else:
            {:partial, env,
             "#{file} has lines that are not variables (line #{Enum.join(bad, ", ")}); the rest were loaded."}

      {:error, :enoent} ->
        {:error, "#{file} was not found in #{cwd}, so no project environment was loaded."}

      {:error, reason} when is_atom(reason) ->
        {:error, "#{file} in #{cwd} could not be read (#{:file.format_error(reason)})."}

      {:error, reason} ->
        {:error, "Reading #{file} #{said(reason)}, so no project environment was loaded."}
    end
  end

  @doc """
  The variables of a dotenv file and the numbers of the lines that are not one.
  `NAME=value`, optionally after `export`; `#` starts a comment line, or a comment
  after an unquoted value and a space. Single quotes are literal; double quotes take
  `\\n`, `\\r`, `\\t`, `\\"` and `\\\\`; either may span lines. Nothing is expanded.
  """
  @spec parse_dotenv(String.t()) :: {env, [pos_integer]}
  def parse_dotenv(text) do
    text
    |> String.replace("\r\n", "\n")
    |> parse_lines(1, [], [])
  end

  defp parse_lines("", _line, env, bad), do: {Enum.reverse(env) |> dedupe(), Enum.reverse(bad)}

  defp parse_lines(text, line, env, bad) do
    {current, rest} = split_line(text)
    trimmed = String.trim(current)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        parse_lines(rest, line + 1, env, bad)

      match = Regex.run(~r/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/s, trimmed) ->
        [_, name, value] = match

        case value(value, rest) do
          {:ok, value, rest, lines} ->
            parse_lines(rest, line + 1 + lines, [{name, value} | env], bad)

          :error ->
            parse_lines(rest, line + 1, env, [line | bad])
        end

      true ->
        parse_lines(rest, line + 1, env, [line | bad])
    end
  end

  defp split_line(text) do
    case String.split(text, "\n", parts: 2) do
      [current, rest] -> {current, rest}
      [current] -> {current, ""}
    end
  end

  # A value and what is left after it: a quoted one may run on into later lines,
  # counted in `lines`.
  defp value("'" <> quoted, rest), do: quoted(quoted, rest, "'", &Function.identity/1)
  defp value("\"" <> quoted, rest), do: quoted(quoted, rest, "\"", &unescape/1)

  defp value(plain, rest) do
    value = plain |> String.split(~r/\s+#/, parts: 2) |> hd() |> String.trim()
    {:ok, value, rest, 0}
  end

  defp quoted(start, rest, quote, decode) do
    case closing(start, quote) do
      {:ok, inner, tail} ->
        if comment_or_blank?(tail), do: {:ok, decode.(inner), rest, 0}, else: :error

      :open ->
        case rest do
          "" ->
            :error

          _ ->
            {next, after_next} = split_line(rest)

            case quoted(start <> "\n" <> next, after_next, quote, decode) do
              {:ok, value, left, lines} -> {:ok, value, left, lines + 1}
              :error -> :error
            end
        end
    end
  end

  defp comment_or_blank?(tail) do
    tail = String.trim(tail)
    tail == "" or String.starts_with?(tail, "#")
  end

  # The text up to the first unescaped `quote` (escapes only count in double quotes).
  defp closing(text, quote), do: closing(text, quote, "")

  defp closing("", _quote, _acc), do: :open

  defp closing("\\" <> <<c::utf8, rest::binary>>, "\"", acc),
    do: closing(rest, "\"", acc <> "\\" <> <<c::utf8>>)

  defp closing(<<c::utf8, rest::binary>>, quote, acc) when <<c::utf8>> == quote,
    do: {:ok, acc, rest}

  defp closing(<<c::utf8, rest::binary>>, quote, acc),
    do: closing(rest, quote, acc <> <<c::utf8>>)

  defp unescape(text) do
    Regex.replace(~r/\\(.)/s, text, fn _, c ->
      case c do
        "n" -> "\n"
        "r" -> "\r"
        "t" -> "\t"
        other -> other
      end
    end)
  end

  # A name set twice keeps its last value, as a shell sourcing the file would.
  defp dedupe(env) do
    env
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  # --- the notice --------------------------------------------------------------------

  @doc """
  Tells the run launching `label`'s session in an untrusted project that the provider
  has no switch to skip the project's own configuration (its hooks, MCP servers and
  rules), so the session may load it: deferring it is not supported here. HAL-C2's own
  setup and environment gates still apply. `context` is the launch's, as for
  `for_turn/3`.
  """
  def config_not_deferred(context, label) do
    notice(
      context,
      [
        "#{label} has no switch to skip this untrusted project's own configuration " <>
          "(hooks, MCP servers, rules), so it may load it: not supported here. " <>
          "HAL-C2's setup scripts and project environment stay off."
      ],
      "project-config",
      "Project configuration not deferred"
    )
  end

  # One notice per run, on the run whose session was launched; a launch outside a run
  # (a rewind) is only logged.
  defp notice(
         context,
         warnings,
         kind \\ "project-environment",
         title \\ "Project environment not loaded"
       ) do
    message = Enum.join(warnings, " ")
    Logger.warning("#{String.downcase(title)}: #{message}")

    with %{thread: thread, run: run} = ids when is_binary(run) <- Map.get(context, :ids) do
      id = "turn-item:#{kind}:#{run}"

      HalC2.Streams.transact(thread, :thread, fn stream ->
        if StreamState.get(stream, "turn-item")[id] do
          {[], :ok}
        else
          item =
            Entities.turn_item(
              ids,
              id,
              "system_notice",
              Orchestration.next_ordinal(stream),
              "completed",
              Entities.now(),
              %{"title" => title, "message" => message}
            )

          {[Orchestration.create("turn-item", id, item)], :ok}
        end
      end)
    end

    :ok
  rescue
    error ->
      Logger.warning("#{kind} notice not written: #{Exception.message(error)}")
      :ok
  end
end

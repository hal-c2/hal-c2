defmodule HalC2.Triage do
  @moduledoc """
  `hal-c2-service triage` (`mix hal_c2.triage`) and `server.prepareTriage`: hand a
  coding agent what it needs to investigate a misbehaving HAL-C2 on this machine.

  Both write a new folder under `<state>/triage` holding `context.md`, the machine's
  facts (version and release tag, OS, how triage started, whether the MC runs, the
  folders it keeps its files in, its recent logs), and `prompt.md`, which points the
  agent at the context and carries the playbook (`priv/triage/playbook.md`): ask first,
  read the source of the installed tag, change nothing and file nothing without the
  user's yes. Everything written passes `HalC2.Redact`.

      triage [--agent claude|codex] [--model MODEL] [--home-dir DIR | --base-dir DIR]

  The command hands the prompt to the agent CLI the MC would run (`claude`, `codex`;
  their `binaryPath` settings count), interactively in the triage folder, and exits
  with its status. With both installed it asks which on a terminal and otherwise
  wants `--agent`; with none it says where the files are, to paste into any agent.

  `server.prepareTriage` writes the same files for a client that starts triage in a
  thread, telling the agent it runs inside the MC it checks, and fetches the source of
  the MC's version into `<cache>/triage/source/<tag>` in the background. The fetch
  sends `{:hal_c2_triage_source, dir, :ok | {:error, reason}}` to the pid in
  `:triage_source_notify` (a seam for tests); `:triage_source_url` is the repository.
  """

  alias HalC2.{Paths, Redact}

  @repo "https://github.com/hal-c2/hal-c2"
  @agents [
    %{id: "claude", label: "Claude", state_env: "CLAUDE_CONFIG_DIR", state_dir: ".claude"},
    %{id: "codex", label: "Codex", state_env: "CODEX_HOME", state_dir: ".codex"}
  ]
  @usage "usage: hal-c2-service triage [--agent claude|codex] [--model MODEL] [--home-dir <dir> | --base-dir <dir>]"
  @recent_logs 5

  @type agent :: %{id: String.t(), label: String.t(), exe: String.t()}
  @type session :: %{dir: String.t(), context: String.t(), prompt: String.t()}

  # --- the command ---------------------------------------------------------------

  @doc "Runs the command on argv and exits with the agent's status, or 1 on failure."
  def main(args) do
    case command(args) do
      {:ok, 0} ->
        :ok

      {:ok, status} ->
        System.halt(status)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc """
  Runs triage as `{:ok, exit_status}` or `{:error, message}`. Options: `:tty?` whether
  a terminal can ask which agent (whether stdin is one by default), `:ask` given the installed agents and returning one
  (asks on the terminal by default), `:puts` for each line of output, `:launched_as`.
  """
  @spec command([String.t()], keyword) :: {:ok, non_neg_integer} | {:error, String.t()}
  def command(args, opts \\ []) do
    puts = Keyword.get(opts, :puts, &IO.puts/1)

    with {:ok, args} <- Paths.take_home_flags(args),
         {:ok, flags} <- parse(args),
         {:ok, agent} <- select(flags[:agent], installed(), opts),
         {:ok, session} <- write_session({:cli, Keyword.get(opts, :launched_as, launched_as())}) do
      launch(agent, flags[:model], session, puts)
    end
  end

  defp parse(args) do
    case OptionParser.parse(args, strict: [agent: :string, model: :string]) do
      {flags, [], []} ->
        if flags[:agent] in [nil | Enum.map(@agents, & &1.id)],
          do: {:ok, flags},
          else: {:error, "--agent is claude or codex.\n" <> @usage}

      _ ->
        {:error, @usage}
    end
  end

  @doc """
  The agent CLIs installed here, as the MC would run them: Claude's and Codex's
  commands (`HalC2.Claude.Provider.command/1`, `HalC2.Codex.Installation.command/1`) for
  the built-in instances, where they name a program.
  """
  @spec installed() :: [agent]
  def installed do
    commands = %{
      "claude" => HalC2.Claude.Provider.command("claudeAgent"),
      "codex" => HalC2.Codex.Installation.command("codex")
    }

    for agent <- @agents,
        [exe | _] = commands[agent.id],
        path = System.find_executable(exe),
        do: %{id: agent.id, label: agent.label, exe: path}
  end

  defp select(nil, [], _opts), do: {:ok, nil}
  defp select(nil, [agent], _opts), do: {:ok, agent}

  defp select(nil, agents, opts) do
    if Keyword.get_lazy(opts, :tty?, &tty?/0) do
      case Keyword.get(opts, :ask, &ask/1).(agents) do
        nil -> {:error, "No agent chosen."}
        agent -> {:ok, agent}
      end
    else
      names = Enum.map_join(agents, " or ", &"--agent #{&1.id}")

      {:error,
       "#{Enum.map_join(agents, " and ", & &1.label)} are installed and there is no terminal to ask which to use. Run it again with #{names}."}
    end
  end

  defp select(id, agents, _opts) do
    case Enum.find(agents, &(&1.id == id)) do
      nil -> {:error, "#{id} is not installed or was not found on the PATH."}
      agent -> {:ok, agent}
    end
  end

  # Asks until a listed number or name is given; nil once input ends.
  defp ask(agents) do
    menu =
      Enum.with_index(agents, 1) |> Enum.map_join("\n", fn {a, i} -> "  [#{i}] #{a.label}" end)

    case IO.gets("Run triage with:\n#{menu}\n> ") do
      answer when is_binary(answer) ->
        answer = String.downcase(String.trim(answer))

        Enum.find(agents, &(&1.id == answer)) ||
          case Integer.parse(answer) do
            {n, ""} when n in 1..length(agents)//1 -> Enum.at(agents, n - 1)
            _ -> ask(agents)
          end

      _ ->
        nil
    end
  end

  defp launch(nil, _model, session, puts) do
    puts.("No agent CLI (claude, codex) was found on this machine.\n")
    Enum.each(files(session), puts)
    puts.("\nPaste the prompt into an agent of your choice to run triage by hand.")
    {:ok, 0}
  end

  defp launch(agent, model, session, puts) do
    prompt = launch_prompt(session.prompt)
    args = if(model, do: ["--model", model], else: []) ++ [prompt]
    puts.("Starting #{agent.label} in #{session.dir}. It will ask what went wrong.\n")

    case run(agent.exe, args, session.dir) do
      {:ok, 0} ->
        {:ok, 0}

      result ->
        {status, what} =
          case result do
            {:ok, status} -> {status, "#{agent.label} exited with code #{status}."}
            {:error, reason} -> {127, "Could not start #{agent.exe}: #{reason}."}
          end

        state =
          System.get_env(agent_spec(agent).state_env) ||
            Path.join("~", agent_spec(agent).state_dir)

        lines =
          [
            "",
            what,
            "#{agent.label} keeps its state in #{state}; if that drive is full, free some space first.",
            ""
          ] ++
            files(session) ++
            [
              "",
              "To retry, start #{agent.id} yourself, or any coding agent, and give it this prompt:",
              prompt
            ]

        Enum.each(lines, puts)
        {:ok, status}
    end
  end

  defp agent_spec(agent), do: Enum.find(@agents, &(&1.id == agent.id))

  # The agent gets this process's terminal (`:nouse_stdio` leaves fds 0-2 to it) and
  # runs until the operator leaves it.
  defp run(exe, args, dir) do
    env =
      for {name, value} <- HalC2.Subprocess.Env.overlay(),
          do: {to_charlist(name), to_charlist(value)}

    port =
      Port.open(
        {:spawn_executable, exe},
        [:nouse_stdio, :exit_status, args: args, cd: dir, env: env]
      )

    __MODULE__.await_exit(port)
  rescue
    error in ErlangError -> {:error, inspect(error.original)}
  end

  # The session lasts as long as the operator likes, so the wait re-enters by name each
  # minute rather than holding this module's code (`HalC2.Credo.WaitsInChangingCode`).
  @doc false
  def await_exit(port) do
    receive do
      {^port, {:exit_status, status}} -> {:ok, status}
    after
      :timer.minutes(1) -> __MODULE__.await_exit(port)
    end
  end

  defp files(session) do
    [
      "The triage prompt and machine context were written to:",
      "  #{session.prompt}",
      "  #{session.context}"
    ]
  end

  @doc "The one line an agent is started with: the prompt file to read and follow."
  @spec launch_prompt(String.t()) :: String.t()
  def launch_prompt(prompt_path),
    do:
      "Read the file \"#{prompt_path}\" and follow its instructions exactly: it is your HAL-C2 triage playbook, and it starts with asking the user what went wrong."

  defp launched_as do
    if HalC2.Upgrade.release_root(),
      do: "hal-c2-service triage",
      else: "mix hal_c2.triage (from a checkout)"
  end

  defp tty?, do: match?({:ok, %{type: :device}}, File.stat("/dev/stdin"))

  # --- from a client -------------------------------------------------------------

  @doc """
  `server.prepareTriage`: writes the triage files for a thread the client starts, sets
  the source of this MC's version fetching, and answers the composer text that links
  the prompt.
  """
  def prepare(input) do
    client = if is_map(input), do: input["client"], else: nil

    case write_session({:app, client}) do
      {:ok, session} ->
        {:ok, %{"prompt" => "Read #{file_link(session.prompt)} and follow it. "}}

      {:error, reason} ->
        {:error,
         %{
           "_tag" => "ServerPrepareTriageError",
           "message" => "Could not write the triage files: #{reason}"
         }}
    end
  end

  # A composer file link: a Markdown link to the file, which clients show as a chip.
  defp file_link(path), do: "[#{Path.basename(path)}](#{URI.encode(path)})"

  # --- the files -----------------------------------------------------------------

  @doc """
  Writes `context.md` and `prompt.md` into a new folder under `<state>/triage`.
  `entry` is `{:cli, launched_as}` or `{:app, client}`; from a client the source of
  this MC's version starts fetching too.
  """
  # Writes only the two fixed names inside the folder `new_folder/1` just made.
  # sobelow_skip ["Traversal.FileModule"]
  @spec write_session({:cli, String.t()} | {:app, map | nil}) ::
          {:ok, session} | {:error, String.t()}
  def write_session(entry) do
    now = DateTime.utc_now()

    with {:ok, dir} <- new_folder(now) do
      context = Path.join(dir, "context.md")
      prompt = Path.join(dir, "prompt.md")
      source = if match?({:app, _}, entry), do: fetch_source()

      with :ok <- File.write(context, Redact.text(context(entry, now, source))),
           :ok <- File.write(prompt, Redact.text(prompt(entry, context))) do
        {:ok, %{dir: dir, context: context, prompt: prompt}}
      else
        {:error, reason} -> {:error, "#{dir}: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc "Where triage folders are written."
  def reports_dir, do: Path.join(Paths.state_dir(), "triage")

  @doc "Where the source of a version is fetched, one folder per release tag."
  def source_dir, do: Path.join([Paths.cache_dir(), "triage", "source"])

  # The folder is the time, to the microsecond; one taken already gets a suffix. Only
  # under `reports_dir/0`.
  # sobelow_skip ["Traversal.FileModule"]
  defp new_folder(now) do
    base =
      Path.join(reports_dir(), now |> DateTime.to_iso8601() |> String.replace([":", "."], "-"))

    Paths.mkdir_private!(reports_dir())

    Enum.find_value(["" | Enum.map(2..9, &"-#{&1}")], {:error, "#{base} is taken"}, fn suffix ->
      case File.mkdir(base <> suffix) do
        :ok -> {:ok, base <> suffix}
        {:error, :eexist} -> nil
        {:error, reason} -> {:error, "#{base}: #{:file.format_error(reason)}"}
      end
    end)
  rescue
    error in File.Error -> {:error, Exception.message(error)}
  end

  @doc "The release tag of `version`, as releases are tagged."
  def release_tag(version), do: "v" <> version

  # The source of this MC's version, fetched once into `source_dir/0`: `{:cloned, dir}`
  # when it is there, else `{:cloning, dir}` while a background clone runs.
  defp fetch_source do
    tag = release_tag(HalC2.Upgrade.version())
    dir = Path.join(source_dir(), tag)

    if File.dir?(dir) do
      {:cloned, dir, tag}
    else
      notify = Application.get_env(:hal_c2, :triage_source_notify)
      Task.start(fn -> clone(tag, dir, notify) end)
      {:cloning, dir, tag}
    end
  end

  # Clones beside `dir` and renames into place, so the folder appears only whole.
  # `dir` and its temporary sibling are under `source_dir/0`, named by the release tag.
  # sobelow_skip ["Traversal.FileModule"]
  defp clone(tag, dir, notify) do
    url = Application.get_env(:hal_c2, :triage_source_url, @repo)
    tmp = "#{dir}.#{System.unique_integer([:positive])}.tmp"
    Paths.mkdir_private!(Path.dirname(dir))

    result =
      case HalC2.Command.run(
             "git",
             ~w(clone --quiet --depth 1 --filter=blob:none --branch) ++ [tag, url, tmp],
             timeout: :timer.minutes(10)
           ) do
        {:ok, %{code: 0}} ->
          case File.rename(tmp, dir) do
            :ok -> :ok
            # Another triage got there first.
            {:error, _} -> if File.dir?(dir), do: :ok, else: {:error, "could not move the clone"}
          end

        {:ok, %{stderr: stderr}} ->
          {:error, String.trim(stderr)}

        {:error, {_why, message}} ->
          {:error, message}
      end

    File.rm_rf(tmp)
    if notify, do: send(notify, {:hal_c2_triage_source, dir, result})
  end

  defp prompt({kind, _}, context_path) do
    started =
      if kind == :cli,
        do: "started this session with `hal-c2-service triage`",
        else: "started this session from the HAL-C2 app"

    first =
      if kind == :cli,
        do: "Follow the playbook below, starting by asking the user what went wrong.",
        else:
          "Follow the playbook below. The message that sent you here may already describe what went wrong; if it does not, start by asking."

    """
    A HAL-C2 user is having a problem with their install and #{started}.

    Machine facts (version, release tag, OS, folders, whether the MC runs) are in the triage context file:

        #{context_path}

    #{first}

    ---

    #{playbook()}
    """
  end

  @doc "The triage playbook (`priv/triage/playbook.md`)."
  # The release's own priv file.
  # sobelow_skip ["Traversal.FileModule"]
  def playbook, do: File.read!(Application.app_dir(:hal_c2, "priv/triage/playbook.md"))

  defp context(entry, now, source) do
    version = HalC2.Upgrade.version()
    dirs = Paths.dirs()
    logs = Path.join(dirs.state, "logs")

    """
    # HAL-C2 triage context

    Generated by #{generated_by(entry)} at #{DateTime.to_iso8601(now)}.

    - HAL-C2 version: #{version}
    - Release tag: #{release_tag(version)} (read the source at this tag)
    - OS: #{os()}
    #{started(entry)}
    - MC: #{mc_state(entry)}
    - Repository: #{@repo}
    #{in_app(entry)}#{source_section(source)}#{processes(entry)}
    ## Folders

    - Settings (config): #{dirs.config}
    - Data: #{dirs.data}
    - Database (SQLite; read only): #{HalC2.Store.home_path()}
    - State: #{dirs.state}
    - Logs: #{logs}
    - MC log: #{HalC2.LogFile.path()}
    - Trace file (ndjson): #{HalC2.Traces.path()}
    - Provider logs: #{HalC2.ProviderLog.dir()}
    - Cache: #{dirs.cache}
    - Secrets (NEVER read this): #{Path.join(dirs.data, "secrets")}
    - Source checkouts (clone the source here, one folder per tag): #{source_dir()}
    #{recent_logs()}
    """
  end

  defp generated_by({:cli, _}), do: "`hal-c2-service triage`"
  defp generated_by({:app, _}), do: "the HAL-C2 app"

  defp started({:cli, launched_as}), do: "- Launched as: #{launched_as}"

  defp started({:app, client}) do
    client = if is_map(client), do: client, else: %{}

    what =
      [client["label"], client["surface"], client["os"], client["appVersion"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(", ")

    "- Started from: #{if what == "", do: "a client", else: what} (the problem may have happened on another device)"
  end

  defp os do
    {family, name} = :os.type()

    release =
      case :os.version() do
        {a, b, c} -> "#{a}.#{b}.#{c}"
        other -> to_string(other)
      end

    "#{family}/#{name} #{release} #{:erlang.system_info(:system_architecture)}"
  end

  defp mc_state({:app, _}), do: "running (pid #{System.pid()}); this session runs inside it"

  # Reads only the MC's runtime record.
  # sobelow_skip ["Traversal.FileModule"]
  defp mc_state({:cli, _}) do
    path = HalC2.RuntimeRecord.path()

    case File.read(path) do
      {:error, _} ->
        "not running (no #{Path.basename(path)}; it may never have started with these folders)"

      {:ok, text} ->
        case {JSON.decode(text), safe_live(path)} do
          {{:ok, record}, %{} = live} ->
            "running (pid #{live["pid"]}, #{live["origin"]}#{managed(record)})"

          {{:ok, %{"pid" => pid} = record}, nil} ->
            "not running (#{Path.basename(path)} is stale: pid #{pid} is dead; last at #{record["origin"]})"

          _ ->
            "unknown (#{path} cannot be read)"
        end
    end
  end

  defp safe_live(path) do
    HalC2.RuntimeRecord.live(path)
  rescue
    HalC2.RuntimeRecord.Unreadable -> :unreadable
  end

  defp managed(%{"serviceManaged" => true}), do: ", run by the background service"
  defp managed(_), do: ""

  defp in_app({:app, _}) do
    """

    ## This session runs inside the MC it checks

    You are a thread of the MC described here. Stopping, restarting or killing that
    MC, its service or the app that started it ends this session: when a fix needs
    one of those, give the user the exact steps and let them do it. The database is
    in use by that MC: read it, never lock it.
    """
  end

  defp in_app(_), do: ""

  defp source_section({state, dir, tag}) do
    status =
      if state == :cloned,
        do: "The source of #{tag} is checked out at:",
        else: "The MC is fetching the source of #{tag} into:"

    wait =
      if state == :cloning,
        do:
          "\nThe folder appears only once the fetch is complete. Wait for it rather than cloning again; if it has not appeared after a few minutes, clone it as the playbook describes.\n",
        else: ""

    """

    ## Source

    #{status}

        #{dir}
    #{wait}
    Use it when the problem happened on this MC's version; for another version, clone that one.
    """
  end

  defp source_section(nil), do: ""

  defp processes({:app, _}) do
    case HalC2.Diagnostics.processes() do
      {:ok, %{"processes" => [_ | _] = rows}} ->
        lines =
          Enum.map_join(rows, "\n", fn row ->
            "#{String.duplicate("  ", row["depth"])}- #{row["pid"]} #{row["command"]}"
          end)

        "\n## Processes under the MC\n\n#{lines}\n"

      _ ->
        ""
    end
  end

  defp processes(_), do: ""

  # The newest provider logs, the likeliest to hold the problem.
  defp recent_logs do
    dir = HalC2.ProviderLog.dir()

    case File.ls(dir) do
      {:ok, [_ | _] = names} ->
        names
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.flat_map(fn path ->
          case File.stat(path, time: :posix) do
            {:ok, %{type: :regular, mtime: mtime}} -> [{mtime, path}]
            _ -> []
          end
        end)
        |> Enum.sort(:desc)
        |> Enum.take(@recent_logs)
        |> case do
          [] ->
            ""

          recent ->
            "- Recent provider logs:\n" <> Enum.map_join(recent, "\n", &"  - #{elem(&1, 1)}")
        end

      _ ->
        ""
    end
  end
end

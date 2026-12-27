defmodule HalC2.PortableSessions do
  @moduledoc """
  An agent's own session carried with a thread to another machine, so the agent
  picks up where it left off instead of receiving a handoff.

  `export/3` reads the files the provider keeps for the thread's native session;
  `place/4` writes a copy where the destination's instance of that provider looks
  for sessions of the destination project, with every recorded working directory
  rewritten, and returns the `carriedSession` the thread's provider thread keeps
  until its next run branches a new session from the copy (`HalC2.Orchestration.Handoff`).

  Where each provider keeps its sessions:

    * Claude Code: `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<the cwd's real path, every
      other character a dash>/<id>.jsonl`, with sub-agent transcripts and saved tool results
      in `<id>/`. Its file history (`file-history/<id>`) is not carried.
    * Codex: `<CODEX_HOME or ~/.codex>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl`,
      whose `session_meta` and `turn_context` records carry the cwd. Codex compresses an
      old one (`.jsonl.zst`); it is carried unpacked, as the records are rewritten and
      the destination's Codex may be one that reads no compressed rollout.
    * Pi: `<PI_CODING_AGENT_SESSION_DIR or <PI_CODING_AGENT_DIR or ~/.pi/agent>/sessions>
      /--<cwd, slashes as dashes>--/<file>.jsonl`, whose header records the cwd.
    * Gemini CLI (the ACP registry's `gemini`): one chat file per session,
      `<GEMINI_CLI_HOME or ~>/.gemini/tmp/<project>/chats/session-<time>-<id, 8
      characters>.json`, where `<project>` is the SHA-256 of the project's path, or the
      name `projects.json` gives that path. The file records the project it belongs to.
    * OpenCode: a store of its own, read with `opencode export <id>` and written with
      `opencode import <file>` run in the destination project. OpenCode 2 calls them
      `session export` and `session import`, and neither version reads the other's
      export: such a thread gets the handoff. Both run in the project's agent sandbox,
      which shows OpenCode its store, and without an untrusted project's configuration;
      where the sandbox cannot be made they do not run, and the thread gets the handoff
      and a note that says why.
    * A provider plugin that declares `native_sessions` says itself, with its
      `session_files/2` and `place_session/3` (`HalC2.Plugins.ProviderAdapter`).

  A copy never replaces a file already there: the machine keeps the copy it had, and
  since the destination branches a new session, no two sessions share an id. Gemini
  cannot branch a session, it loads one by its id, so where the destination already
  holds that session nothing is placed and the thread gets the handoff.
  """

  require Logger
  alias HalC2.AgentSandbox.Paths
  alias HalC2.AgentSessions
  alias HalC2.StreamState

  @drivers ~w(claudeAgent codex pi)

  @doc "Whether a provider driver's sessions can be carried."
  def carries?(driver),
    do: driver in @drivers or plugin(driver) != nil or gemini?(driver) or opencode?(driver)

  @doc """
  The session a thread carries: `%{driver, instanceId, providerThreadId, nativeId,
  cwd, realCwd, files}` (`realCwd` is `cwd` with links followed, which a Claude
  session records) with each file as `{name, path on this machine}`, `{name, {:data,
  bytes}}` for what a provider's own export printed, or `{name, {:compressed, path}}` for
  one to carry unpacked (`HalC2.AgentSessions.unpack/2`), or nil when the thread's agent
  has no session this machine can carry. `{:refused, note}`, with what to tell the user,
  when it may have one that the agent sandbox of the thread's project kept the MC from
  reading, or has one that is not a single file.
  """
  def export(state, thread, cwd) do
    with %{} = provider_thread <- provider_thread(state, thread),
         driver = provider_thread["driver"],
         instance = provider_thread["providerInstanceId"] || driver,
         {native_id, [{_, main} | _] = found} <-
           session_files(driver, instance, provider_thread, cwd, thread["projectId"]),
         true <- held?(main) do
      %{
        "driver" => driver,
        "instanceId" => instance,
        "providerThreadId" => provider_thread["id"],
        "nativeId" => native_id,
        "cwd" => recorded_cwd(provider_thread, cwd),
        "realCwd" => cwd && AgentSessions.real_path(cwd),
        "files" => Enum.filter(found, fn {_name, source} -> held?(source) end)
      }
    else
      {:refused, _note} = refused -> refused
      _ -> nil
    end
  end

  @doc """
  Places a carried session (decoded: each file's bytes under `"data"`, or the file at
  `"path"` on this machine) for `project` (its id) in `root`, its workspace or a worktree
  of it that no thread may be recorded in yet: `{%{providerThreadId, carriedSession} |
  nil, notes}`.
  """
  def place(%{"driver" => driver, "files" => [_ | _]} = session, root, archive, project) do
    cond do
      module = plugin(driver) ->
        place_plugin(module, session, root, archive)

      driver in @drivers ->
        place_own(session, root, archive)

      gemini?(session["instanceId"] || driver) ->
        place_gemini(session, root, archive)

      opencode?(session["instanceId"] || driver) ->
        place_opencode(session, root, archive, project)

      true ->
        {nil, []}
    end
  end

  def place(_session, _root, _archive, _project), do: {nil, []}

  @doc """
  Takes back what `place/4` wrote (its first element): the files it made and the
  folders it made for them, or the session OpenCode's own import stored. A file the
  machine already had is left as it was, and so are a copy a plugin stored and an
  OpenCode session that is no longer just what the import brought, which is logged.
  Call it in the process that placed the session, whose sandbox closes with it, and
  while the folder it was placed for is still there.

  Always `:ok`: the thread's import failed for a reason of its own, which it reports.
  """
  # The paths are only those `place/4` wrote, each checked by `safe?/1` under the
  # provider's own session folder.
  # sobelow_skip ["Traversal.FileModule"]
  def unplace(%{"placed" => %{"files" => files, "dirs" => dirs}}) do
    Enum.each(files, &File.rm/1)
    # Deepest first, and only while empty.
    dirs |> Enum.sort_by(&String.length/1, :desc) |> Enum.each(&File.rmdir/1)
  end

  def unplace(%{"placed" => %{"opencode" => placed}}) do
    %{instance: instance, dialect: dialect, id: id, root: root, held: held} = placed
    delete = fn -> opencode_delete?(instance, dialect, id, root, &opencode_same?(&1, held)) end

    unless cleaned?(fn -> once_free(id, delete) end) do
      Logger.warning(
        "The import of a thread failed, and its OpenCode session #{id} may be left over on this machine"
      )
    end

    :ok
  end

  def unplace(_placed), do: :ok

  # The folders `File.mkdir_p!(dir)` would make, outermost last.
  defp missing_dirs(dir) do
    if File.exists?(dir), do: [], else: [dir | missing_dirs(Path.dirname(dir))]
  end

  # A session's file is where the provider keeps it, or was handed over by the
  # provider's own export.
  defp held?({:data, data}), do: is_binary(data)
  defp held?({:compressed, path}), do: held?(path)
  defp held?(path), do: is_binary(path) and File.regular?(path)

  # A carried file's bytes, for a session that is placed as a whole.
  defp bytes(%{"data" => data}), do: {:ok, data}
  defp bytes(%{"path" => path}), do: File.read(path)
  defp bytes(_file), do: :error

  # --- OpenCode ----------------------------------------------------------------------

  @opencode_file "opencode-session.json"

  defp opencode?(instance), do: is_binary(instance) and HalC2.Acp.driver(instance) == "opencode"

  # What each version puts before `export` and `import`: OpenCode 1 nothing, OpenCode 2
  # `session`. Each refuses the other's with its usage, so asking is how the MC learns
  # which one a machine runs: a remembered version can be stale, and the program a wrapper.
  @opencode_dialects [[], ["session"]]

  # The instance as the functions below take it, for one export, or for one placement in
  # `cwd` and its taking back: its `id`, the sandbox of `project` it is contained in and
  # whether that project is trusted, decided once for every command. `{:refused, reason}`
  # when the sandbox cannot be made.
  defp opencode_instance(id, cwd, project) do
    project = project || HalC2.Projects.at(cwd)

    case HalC2.AgentSandbox.outside_turn(id, cwd, project) do
      {:ok, contain} ->
        {:ok, %{id: id, contain: contain, trusted: HalC2.Projects.trusted?(project)}}

      {:error, reason} ->
        {:refused, reason}
    end
  end

  # `{session id, [{name, {:data, export}}]}`: what OpenCode's export of it prints.
  defp opencode_source(instance, provider_thread, cwd, project) do
    with id when is_binary(id) <-
           get_in(provider_thread, ["nativeThreadRef", "nativeId"]) ||
             get_in(provider_thread, ["carriedSession", "nativeId"]),
         {:ok, instance} <- opencode_instance(instance, cwd, project),
         {:found, text, _export} <- opencode_export(instance, id, cwd) do
      {id, [{@opencode_file, {:data, text}}]}
    else
      {:refused, reason} ->
        Logger.warning("OpenCode's session was not exported from #{cwd}. #{reason}")
        machine = HalC2.ThreadArchive.label()
        {:refused, "OpenCode's session could not be read on #{machine}. #{reason}"}

      _ ->
        nil
    end
  end

  # What the instance's OpenCode says of session `id`: `{:found, its export as printed,
  # decoded}`, `{:missing, dialect}` when it says it has none, `{:refused, reason}` when its
  # sandbox refuses to start it, or `:unknown`. OpenCode 1 says "not found" for any session it
  # cannot read, so `opencode_lacks/4` has the last word on a missing one.
  defp opencode_export(instance, id, cwd, dialects \\ @opencode_dialects) do
    Enum.reduce_while(dialects, :unknown, fn dialect, unknown ->
      case opencode(instance, dialect ++ ["export", id], cwd) do
        {0, out, _err} ->
          case JSON.decode(out) do
            {:ok, %{"info" => %{"id" => ^id}} = export} -> {:halt, {:found, out, export}}
            _ -> {:cont, unknown}
          end

        {_code, _out, err} ->
          if String.contains?(err, "Session not found: #{id}"),
            do: {:halt, {:missing, dialect}},
            else: {:cont, unknown}

        {:refused, _reason} = refused ->
          {:halt, refused}

        # It cannot be run or does not come back: the other command would not either.
        nil ->
          {:halt, unknown}
      end
    end)
  end

  # Whether it is certain that the machine has no session `id`, so that an import cannot
  # change one of its own. OpenCode 1 needs asking: its import moves a session it already
  # has to this project and adds the messages it lacks. Its store answers with no rows, or
  # fails, where its export calls every failure "not found". OpenCode 2 needs no asking:
  # its import leaves a session it already has as it is. `{:ok, []}` when it is certain.
  defp opencode_lacks(instance, [], id, root), do: opencode_rows(instance, "id", id, root)
  defp opencode_lacks(_instance, ["session"], _id, _root), do: {:ok, []}

  # The sessions in OpenCode 1's store whose `column` is `id`: `{:ok, rows}`, `:error`, or
  # `{:refused, reason}` when its sandbox refuses to start it.
  defp opencode_rows(instance, column, id, root) do
    # The id comes from another machine and is put into a query.
    with true <- id =~ ~r/\A[\w-]+\z/,
         query = "SELECT id FROM session WHERE #{column} = '#{id}'",
         {0, out, _err} <- opencode(instance, ["db", query, "--format", "json"], root) do
      JSON.decode(out)
    else
      {:refused, _reason} = refused -> refused
      _ -> :error
    end
  end

  # OpenCode keeps sessions in a store of its own, so its own import puts the copy
  # there, run in the destination project so the session belongs to it. A session the
  # destination already has is its own copy: it stays, and nothing is carried. Nor is one
  # that another move is bringing at this moment: the thread moves with the handoff
  # instead of waiting for how that ends.
  defp place_opencode(%{"files" => [file | _]} = session, root, archive, project) do
    instance_id = session["instanceId"] || session["driver"]
    id = session["nativeId"]

    with {:ok, data} <- bytes(file),
         {:ok, %{"info" => %{"id" => ^id}} = export} <- JSON.decode(data),
         {:ok, instance} <- opencode_instance(instance_id, root, project),
         export = rehome(export, session["cwd"], root),
         {:ok, dialect, held} <- alone(id, fn -> opencode_bring(instance, export, root) end) do
      {%{
         "providerThreadId" => session["providerThreadId"],
         "carriedSession" => %{
           "driver" => session["driver"],
           "instanceId" => instance_id,
           "nativeId" => id,
           "path" => nil,
           "from" => get_in(archive, ["thread", "machine"])
         },
         "placed" => %{
           "opencode" => %{instance: instance, dialect: dialect, id: id, root: root, held: held}
         }
       }, []}
    else
      {:refused, reason} -> {nil, ["OpenCode's session was not carried. #{reason}"]}
      _ -> {nil, []}
    end
  end

  # `{:ok, dialect, what OpenCode now has of the session}`, `{:refused, reason}` when its
  # sandbox refused to start a command before the import, the import, or the one that asks
  # for what it left, or anything else when it was not brought.
  defp opencode_bring(instance, %{"info" => %{"id" => id}} = export, root) do
    with {:missing, dialect} <- opencode_export(instance, id, root),
         {:ok, []} <- opencode_lacks(instance, dialect, id, root),
         {:ok, held} <- opencode_import(instance, dialect, export, root),
         do: {:ok, dialect, held}
  end

  # Runs `fun`, which asks for session `id`, imports it or cleans it up, while no other
  # move on this machine does: `{:error, :held}` while one does. Another MC with a home of
  # its own, and a person's own `opencode`, take no such lock. The id is another machine's,
  # so the file is not named after it as it is; the file stays, as removing it could let
  # two moves each lock one of that name.
  defp alone(id, fun) do
    name = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower)
    HalC2.HomeLock.with_lock(Path.join([HalC2.Paths.data_dir(), "session-locks", name]), fun)
  end

  # As `alone/2`, waiting for the other move to end. `cleaned?/1` ends the wait.
  defp once_free(id, fun) do
    with {:error, :held} <- alone(id, fun) do
      Process.sleep(200)
      once_free(id, fun)
    end
  end

  # Whether the clean-up `fun` says that nothing is left. It has as long as one command of
  # OpenCode, and one that breaks or takes longer only means "no".
  defp cleaned?(fun) do
    task =
      Task.async(fn ->
        try do
          fun.()
        catch
          kind, reason ->
            Logger.warning(
              "A clean-up of an OpenCode session broke: " <>
                Exception.format(kind, reason, __STACKTRACE__)
            )

            false
        end
      end)

    case Task.yield(task, opencode_limit_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, gone?} -> gone?
      _ -> false
    end
  end

  defp opencode_limit_ms, do: Application.get_env(:hal_c2, :opencode_limit_ms, 30_000)

  # An import that exits 0 may have done nothing (OpenCode 2 answers so for a session
  # that "already exists"), so only one that says it imported this session counts. What a
  # failed one left is removed only where this import certainly made it:
  #
  #   * OpenCode 1 stores a session piece by piece, so a failed import can leave a part.
  #     It is only run where the store had no such session, so the part is the import's.
  #   * OpenCode 2 stores all of it or nothing, and says "Imported session" only of one it
  #     made. When it fails instead, a session found there may be the machine's own, which
  #     its export missed, or this one, stored before the answer was lost: it stays.
  #
  # `{:ok, what OpenCode now has of the session}` once it is there whole.
  defp opencode_import(instance, dialect, %{"info" => %{"id" => id}} = export, root) do
    result = opencode(instance, dialect ++ ["import"], root, JSON.encode!(export))
    said_made? = match?({0, _, _}, result) and elem(result, 1) =~ "Imported session: #{id}"

    cond do
      # It was never started, so there is nothing to take back.
      match?({:refused, _reason}, result) ->
        result

      said_made? ->
        case opencode_arrived(instance, dialect, export, root) do
          {:ok, held} ->
            {:ok, held}

          failed ->
            opencode_take_back(instance, dialect, export, root, true)
            failed
        end

      match?({0, _, _}, result) and dialect != [] ->
        :error

      true ->
        opencode_take_back(instance, dialect, export, root, dialect == [])
    end
  end

  # `{:ok, the session}` when all of it is in the project at `root`, by what OpenCode 2 says
  # of it, or `{:refused, reason}` when its sandbox refuses to start it to say so. OpenCode 1
  # always imports into the folder it runs in, and is not asked again.
  defp opencode_arrived(_instance, [], export, root),
    do: {:ok, put_in(export, ["info", "directory"], root)}

  defp opencode_arrived(instance, dialect, %{"info" => %{"id" => id}} = export, root) do
    with {:found, _text, %{"info" => %{"location" => %{"directory" => dir}}} = held} <-
           opencode_export(instance, id, root, [dialect]),
         true <- is_binary(dir) and Paths.real(dir) == Paths.real(root),
         true <- opencode_messages(held) == opencode_messages(export) do
      {:ok, held}
    else
      {:refused, _reason} = refused -> refused
      _ -> :error
    end
  end

  # Removes what a failed import left of the session if the import `made?` it, and logs
  # whatever stays. One with a message that was not carried has been worked in since: it
  # stays too. Always `:error`, the import's own answer.
  defp opencode_take_back(instance, dialect, %{"info" => %{"id" => id}} = export, root, made?) do
    ours? = &(made? and MapSet.subset?(opencode_messages(&1), opencode_messages(export)))

    unless cleaned?(fn -> opencode_delete?(instance, dialect, id, root, ours?) end) do
      Logger.warning(
        "OpenCode could not import session #{id}. What this machine has of it may be left over"
      )
    end

    :error
  end

  # Deletes session `id` where what OpenCode has of it is `ours?` and no session came from
  # it, as `session delete` takes those along: whether it is certain that none is left.
  defp opencode_delete?(instance, dialect, id, root, ours?) do
    case opencode_export(instance, id, root, [dialect]) do
      {:missing, _dialect} ->
        opencode_lacks(instance, dialect, id, root) == {:ok, []}

      {:found, _text, held} ->
        ours?.(held) and opencode_childless?(instance, dialect, id, root) and
          match?({0, _, _}, opencode(instance, ["session", "delete", id], root))

      {:refused, reason} ->
        Logger.warning("OpenCode's session #{id} was not taken back. #{reason}")
        false

      :unknown ->
        false
    end
  end

  # OpenCode 2's `api` asks the server its `session` commands use, so it answers in a
  # sandbox where they do.
  defp opencode_childless?(instance, [], id, root),
    do: opencode_rows(instance, "parent_id", id, root) == {:ok, []}

  defp opencode_childless?(instance, ["session"], id, root) do
    address = "/api/session?parentID=" <> URI.encode_www_form(id)

    with {0, out, _err} <- opencode(instance, ["api", "get", address], root) do
      match?({:ok, %{"data" => []}}, JSON.decode(out))
    else
      _ -> false
    end
  end

  # Whether the session OpenCode has now is the one the import left. OpenCode 2 said then
  # what it has, with the time of its last change. OpenCode 1 is compared with what it was
  # given, except for what its import sets itself: the project and the folder in it.
  defp opencode_same?(now, then), do: opencode_kept(now) == opencode_kept(then)

  defp opencode_kept(%{"info" => %{"directory" => dir} = info} = export) when is_binary(dir) do
    info = info |> Map.drop(["projectID", "path"]) |> Map.put("directory", Paths.real(dir))
    %{export | "info" => info}
  end

  defp opencode_kept(export), do: export

  defp opencode_messages(export) do
    for message <- List.wrap(export["messages"]), into: MapSet.new() do
      get_in(message, ["info", "id"]) || message["id"]
    end
  end

  # The directories the export records (the session's, and each message's) move with it.
  defp rehome(export, from, to) when is_binary(from) and from != to do
    path = fn
      %{} = path ->
        Map.new(path, fn {key, value} -> {key, moved(value, from, to)} end)

      other ->
        other
    end

    export
    |> update_in(["info"], fn info ->
      info
      |> Map.replace_lazy("directory", &moved(&1, from, to))
      |> Map.replace_lazy("location", path)
    end)
    |> Map.update("messages", [], fn messages ->
      for message <- messages do
        case message do
          %{"info" => %{"path" => _} = info} ->
            %{message | "info" => Map.update!(info, "path", path)}

          other ->
            other
        end
      end
    end)
  end

  defp rehome(export, _from, _to), do: export

  # Runs the instance's `opencode` with `args` in `cwd`, and `input` as a file it is given
  # last: `{status, stdout, stderr}`, `{:refused, reason}` when its agent sandbox refuses to
  # start it, or nil when it cannot be run or does not come back (the thread then moves with
  # the handoff). The conversation is in those files, so they are the owner's alone from the
  # start and gone when this returns.
  # The files are named here, in a new scratch folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp opencode(%{contain: contain} = instance, args, cwd, input \\ nil) do
    command =
      case Application.get_env(:hal_c2, :acp_commands, %{})[instance.id] do
        [_ | _] = command -> command
        _ -> [HalC2.Acp.binary_path(instance.id)]
      end

    HalC2.Scratch.with_dir("hal-c2-opencode", fn dir ->
      [out, err, file] =
        files = for name <- ["out", "err", @opencode_file], do: Path.join(dir, name)

      Enum.each(files, &HalC2.Paths.create_private!/1)
      if input, do: File.write!(file, input)
      args = if input, do: args ++ [file], else: args
      env = HalC2.Acp.instance_env(instance.id)
      env = if instance.trusted, do: env, else: HalC2.Acp.OpenCode.without_project_config(env)

      # Output goes to files: OpenCode 1 exits before a pipe has taken all of a large
      # export, and says 0. With nothing to read, so it never waits for input. The shell
      # opens the files outside the sandbox, which shows only the one given as input: the
      # microVM leaves out a path in the arguments that is outside the home folder.
      contain =
        if contain && input, do: Map.update!(contain, :readable, &[file | &1]), else: contain

      script = ~s(out=$1 err=$2; shift 2; exec "$@" </dev/null >"$out" 2>"$err")
      limit = opencode_limit_ms()

      # An Omarchy dispatcher finds the CLI it runs through its environment.
      env = if contain, do: HalC2.ProviderCli.env(command, env), else: env

      with {:ok, argv, env} <- HalC2.AgentSandbox.launch(command ++ args, env, contain),
           argv = ["-c", script, "sh", out, err | argv],
           {:ok, %{code: code}} <-
             HalC2.Command.run("sh", argv, cd: cwd, env: env, timeout: limit) do
        {code, File.read!(out), File.read!(err)}
      else
        {:error, reason} when is_binary(reason) -> {:refused, reason}
        {:error, _reason} -> nil
      end
    end)
  end

  # --- Gemini CLI --------------------------------------------------------------------

  # An instance of the ACP registry's Gemini CLI.
  defp gemini?(instance) when is_binary(instance) do
    case (HalC2.Settings.settings()["providerInstances"] || %{})[instance] do
      %{"driver" => "acpRegistry", "config" => %{"agentId" => "gemini"}} -> true
      _ -> false
    end
  end

  defp gemini?(_instance), do: false

  @doc "The Gemini CLI home (the folder holding `.gemini`) an instance keeps its chats in."
  def gemini_home(instance),
    do: Path.join(home(instance, "GEMINI_CLI_HOME", ""), ".gemini")

  @doc "Gemini CLI's folder for the chats of the project at `root` under `gemini`."
  def gemini_folder(gemini, root) do
    named =
      with {:ok, text} <- File.read(Path.join(gemini, "projects.json")),
           {:ok, %{"projects" => %{^root => name}}} when is_binary(name) <- JSON.decode(text),
           do: name

    project = if is_binary(named), do: named, else: project_hash(root)
    Path.join([gemini, "tmp", project, "chats"])
  end

  defp project_hash(root), do: :crypto.hash(:sha256, root) |> Base.encode16(case: :lower)

  # `{session id, [{file name, path}]}`: the chat file named after the id that holds it.
  defp gemini_source(instance, provider_thread) do
    with id when is_binary(id) <-
           get_in(provider_thread, ["nativeThreadRef", "nativeId"]) ||
             get_in(provider_thread, ["carriedSession", "nativeId"]),
         [path | _] <-
           gemini_home(instance)
           |> Path.join("tmp/*/chats/session-*-#{String.slice(id, 0, 8)}.json")
           |> Path.wildcard()
           |> Enum.filter(&gemini_chat?(&1, id)) do
      {id, [{Path.basename(path), path}]}
    else
      _ -> nil
    end
  end

  defp gemini_chat?(path, id) do
    with {:ok, text} <- File.read(path), {:ok, %{"sessionId" => ^id}} <- JSON.decode(text) do
      true
    else
      _ -> false
    end
  end

  # Gemini loads a session by its id from the project's chats, so the copy goes there
  # under its own name, saying it belongs to the destination's project. A chat already
  # there is the machine's own copy of that session: it stays, and nothing is carried.
  defp place_gemini(%{"files" => [%{"fileName" => name} = file | _]} = session, root, archive) do
    instance = session["instanceId"] || session["driver"]
    path = Path.join(gemini_folder(gemini_home(instance), root), name)

    with true <- safe?(name) and Path.basename(name) == name,
         false <- File.exists?(path),
         {:ok, data} <- bytes(file),
         {:ok, %{} = chat} <- JSON.decode(data) do
      dirs = missing_dirs(Path.dirname(path))
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(Map.put(chat, "projectHash", project_hash(root))))
      File.chmod(path, 0o600)

      {%{
         "providerThreadId" => session["providerThreadId"],
         "carriedSession" => %{
           "driver" => session["driver"],
           "instanceId" => instance,
           "nativeId" => session["nativeId"],
           "path" => path,
           "from" => get_in(archive, ["thread", "machine"])
         },
         "placed" => %{"files" => [path], "dirs" => dirs}
       }, []}
    else
      _ -> {nil, []}
    end
  end

  defp place_own(%{"driver" => driver, "files" => files} = session, root, archive) do
    instance = session["instanceId"] || driver
    {base, main_name} = target(driver, instance, root, session)
    {from, to} = cwds(driver, session, root)

    {written, placed} = write_own(files, base, driver, from, to)

    case written && List.keyfind(written, main_name, 0) do
      {_, path} ->
        native_id = if driver == "pi", do: path, else: session["nativeId"]

        {%{
           "providerThreadId" => session["providerThreadId"],
           "carriedSession" => %{
             "driver" => driver,
             "instanceId" => instance,
             "nativeId" => native_id,
             "path" => path,
             "from" => get_in(archive, ["thread", "machine"])
           },
           "placed" => placed
         }, []}

      nil ->
        unplace(%{"placed" => placed})
        {nil, []}
    end
  end

  # The working directories the session was recorded under, and the one the copy's
  # records name instead. An agent may record the real path of the folder it is
  # started in: Claude and Pi always do, so their copies name the destination's.
  # A copy carried here before may still hold the project root as spelled.
  defp cwds(driver, session, root) do
    from =
      for key <- ["cwd", "realCwd"], path = session[key], is_binary(path), uniq: true, do: path

    to =
      if driver in ~w(claudeAgent pi), do: AgentSessions.real_path(root), else: root

    {from, to}
  end

  # Writes the session's files under `base`: `{[{name, path}], placed}` for `unplace/1`.
  # One that cannot be written takes back the rest, `{nil, placed}`, and the thread
  # moves with the handoff.
  defp write_own(files, base, driver, from, root) do
    Enum.reduce_while(files, {[], %{"files" => [], "dirs" => []}}, fn
      %{"fileName" => name} = file, {written, placed} ->
        path = Path.join(base, name)

        cond do
          not safe?(name) ->
            {:cont, {written, placed}}

          # The machine keeps a copy it already has: moving back never overwrites it, nor
          # puts another beside one Codex compressed since, which would take its place.
          File.exists?(path) or (driver == "codex" and File.exists?(path <> ".zst")) ->
            {:cont, {[{name, path} | written], placed}}

          true ->
            dirs = missing_dirs(Path.dirname(path))
            placed = %{"files" => [path | placed["files"]], "dirs" => dirs ++ placed["dirs"]}

            try do
              File.mkdir_p!(Path.dirname(path))
              copy(file, path, driver, from, root)
              File.chmod(path, 0o600)
              {:cont, {[{name, path} | written], placed}}
            rescue
              error ->
                Logger.warning(
                  "a carried session could not be written: #{Exception.message(error)}"
                )

                {:halt, {nil, placed}}
            end
        end
    end)
    |> then(fn {written, placed} -> {written && Enum.reverse(written), placed} end)
  end

  # The plugin places the copy itself; the next run continues from the id it answers.
  defp place_plugin(module, %{"driver" => driver} = session, root, archive) do
    files = for %{"fileName" => name} = file <- session["files"], safe?(name), do: file

    placed =
      plugin_call(fn ->
        HalC2.ThreadArchive.files_on_disk(files, &module.place_session(&1, session["cwd"], root))
      end)

    case placed do
      {:ok, native_id} when is_binary(native_id) ->
        {%{
           "providerThreadId" => session["providerThreadId"],
           "carriedSession" => %{
             "driver" => driver,
             "instanceId" => session["instanceId"] || driver,
             "nativeId" => native_id,
             "path" => nil,
             "from" => get_in(archive, ["thread", "machine"])
           }
         }, []}

      _ ->
        {nil, []}
    end
  end

  # A plugin that fails leaves the session behind: the thread still moves, with the handoff.
  defp plugin_call(fun) do
    fun.()
  catch
    kind, reason ->
      Logger.warning(
        "a provider plugin could not carry a session: #{Exception.format_banner(kind, reason)}"
      )

      nil
  end

  # The module of the provider plugin serving `driver` when it declares native sessions
  # and says where they live and how a copy is placed.
  defp plugin(driver) do
    with %{} = provider <- HalC2.Plugins.declared(driver),
         true <- :native_sessions in List.wrap(provider[:capabilities]),
         {:ok, _driver, module} <- HalC2.Plugins.provider(driver),
         true <- function_exported?(module, :session_files, 2),
         true <- function_exported?(module, :place_session, 3) do
      module
    else
      _ -> nil
    end
  end

  # --- source ----------------------------------------------------------------------

  # The provider thread the thread's agent runs on: the active one, else the latest.
  defp provider_thread(state, thread) do
    threads = StreamState.get(state, "provider-thread")

    threads[thread["activeProviderThreadId"]] ||
      threads
      |> Map.values()
      |> Enum.filter(&(&1["appThreadId"] == thread["id"]))
      |> Enum.max_by(&(&1["lastRunOrdinal"] || 0), fn -> nil end)
  end

  # `{native id, [{name, path}]}` with the main file first, or nil.
  defp session_files(driver, instance, provider_thread, cwd, project) do
    cond do
      module = plugin(driver) ->
        with id when is_binary(id) <-
               get_in(provider_thread, ["nativeThreadRef", "nativeId"]) ||
                 get_in(provider_thread, ["carriedSession", "nativeId"]),
             do: {id, plugin_call(fn -> module.session_files(id, cwd) end)}

      driver in @drivers ->
        with {id, main} when is_binary(main) <- source(driver, instance, provider_thread, cwd) do
          if driver == "codex" and codex_rollouts(instance, id <> "_*") != [],
            do: {:refused, rewound_note()},
            else: {id, files(driver, instance, main)}
        end

      gemini?(instance) ->
        gemini_source(instance, provider_thread)

      opencode?(instance) ->
        opencode_source(instance, provider_thread, cwd, project)

      true ->
        nil
    end
  end

  # `{native id, the session's main file}`: the native session the provider thread
  # ran on, or the copy it carried here and has not run on since.
  defp source(driver, instance, provider_thread, cwd) do
    case {get_in(provider_thread, ["nativeThreadRef", "nativeId"]),
          provider_thread["carriedSession"]} do
      {id, _} when is_binary(id) -> {id, locate(driver, instance, id, cwd)}
      {nil, %{"nativeId" => id, "path" => path}} -> {id, carried_copy(driver, instance, id, path)}
      _ -> nil
    end
  end

  # Codex may have compressed or archived the copy since it was placed.
  defp carried_copy("codex", instance, id, path),
    do: if(held?(path), do: path, else: locate("codex", instance, id, nil))

  defp carried_copy(_driver, _instance, _id, path), do: path

  # Codex writes a rewound conversation as a rollout of its own that builds on the one
  # before (`-<session>_<rollout>.jsonl`): the first alone would bring back what the
  # user took out.
  defp rewound_note do
    machine = HalC2.ThreadArchive.label()
    "Codex's session was rewound on #{machine}, which split it over several files."
  end

  # A session a thread moved in with records where it was carried from.
  defp recorded_cwd(_provider_thread, cwd), do: cwd

  defp locate("pi", _instance, file, _cwd), do: file

  defp locate("codex", instance, id, _cwd), do: instance |> codex_rollouts(id) |> List.first()

  defp locate("claudeAgent", instance, id, cwd) do
    projects = Path.join(claude_home(instance, cwd), "projects")
    own = Path.join([projects, claude_folder(cwd), "#{id}.jsonl"])

    if File.regular?(own),
      do: own,
      else: projects |> Path.join("*/#{id}.jsonl") |> Path.wildcard() |> List.first()
  end

  # The rollouts whose name ends in `id`. Codex compresses an old one beside it and then
  # removes it, so the plain ones come first and are looked for first: while both are there,
  # the plain one is the session.
  defp codex_rollouts(instance, id) do
    for ext <- [".jsonl", ".jsonl.zst"],
        folder <- ["sessions/*/*/*", "archived_sessions"],
        path <-
          Path.wildcard(Path.join(codex_home(instance), "#{folder}/rollout-*-#{id}#{ext}")),
        do: path
  end

  # `[{name, path}]`, the main file first; a name is relative to where `place/4` puts it.
  # Codex keeps the sessions it archived in one folder; the copy goes by its day, as one
  # in use does.
  defp files("codex", instance, main) do
    name = main |> Path.relative_to(codex_home(instance)) |> String.trim_trailing(".zst")
    source = if AgentSessions.compressed?(main), do: {:compressed, main}, else: main

    case Path.split(name) do
      [
        "archived_sessions",
        "rollout-" <> <<y::binary-4, "-", m::binary-2, "-", d::binary-2, _::binary>> = name
      ] ->
        [{Path.join(["sessions", y, m, d, name]), source}]

      _ ->
        [{name, source}]
    end
  end

  defp files("pi", _instance, main), do: [{Path.basename(main), main}]

  # A Claude session's sub-agent transcripts and saved tool results live beside it.
  defp files("claudeAgent", _instance, main) do
    folder = Path.dirname(main)
    extra = Path.rootname(main)

    [{Path.basename(main), main}] ++
      for path <- Path.wildcard(Path.join(extra, "**"), match_dot: true),
          File.regular?(path),
          do: {Path.relative_to(path, folder), path}
  end

  # --- destination -----------------------------------------------------------------

  # `{the folder names are relative to, the main file's name}`.
  defp target("codex", instance, _root, session),
    do: {codex_home(instance), main_name(session)}

  defp target("claudeAgent", instance, root, session),
    do:
      {Path.join([claude_home(instance, root), "projects", claude_folder(root)]),
       main_name(session)}

  # Pi names the folder by the real path of the directory it runs in.
  defp target("pi", instance, root, session) do
    folder = pi_folder(AgentSessions.real_path(root))
    {Path.join(pi_sessions(instance), folder), main_name(session)}
  end

  defp main_name(%{"files" => [%{"fileName" => name} | _]}), do: name

  defp safe?(name),
    do: Path.type(name) == :relative and ".." not in Path.split(name) and name != ""

  # Writes a carried file to `path`, every recorded working directory under one of
  # `from` now pointing under `to`. A file on disk is copied a line at a time.
  defp copy(%{"fileName" => name} = file, path, driver, from, to) do
    lines? = String.ends_with?(name, ".jsonl") and from not in [[], [to]]

    case file do
      %{"data" => data} when lines? ->
        File.write!(
          path,
          data |> String.split("\n") |> Enum.map_join("\n", &rewrite_line(driver, &1, from, to))
        )

      %{"data" => data} ->
        File.write!(path, data)

      %{"path" => source} when lines? ->
        source
        |> File.stream!()
        |> Stream.map(&rewrite_line(driver, &1, from, to))
        |> Stream.into(File.stream!(path))
        |> Stream.run()

      %{"path" => source} ->
        File.cp!(source, path)
    end
  end

  # A line keeps the newline it ended with.
  defp rewrite_line(driver, line, from, to) do
    with true <- String.contains?(line, from),
         {:ok, %{} = record} <- JSON.decode(line),
         changed when changed != record <- rewrite_record(driver, record, from, to) do
      JSON.encode!(changed) <> if(String.ends_with?(line, "\n"), do: "\n", else: "")
    else
      _ -> line
    end
  end

  defp rewrite_record("codex", %{"type" => type, "payload" => %{"cwd" => cwd} = p} = r, from, to)
       when type in ~w(session_meta turn_context),
       do: %{r | "payload" => %{p | "cwd" => moved(cwd, from, to)}}

  defp rewrite_record("claudeAgent", %{"cwd" => cwd} = record, from, to),
    do: %{record | "cwd" => moved(cwd, from, to)}

  defp rewrite_record("pi", %{"type" => "session", "cwd" => cwd} = header, from, to),
    do: %{header | "cwd" => moved(cwd, from, to)}

  defp rewrite_record(_driver, record, _from, _to), do: record

  defp moved(path, from, to) when is_binary(path) do
    under? = &(path == &1 or String.starts_with?(path, &1 <> "/"))

    case Enum.find(List.wrap(from), under?) do
      nil -> path
      found -> to <> String.replace_prefix(path, found, "")
    end
  end

  defp moved(path, _from, _to), do: path

  # --- homes -----------------------------------------------------------------------

  @doc """
  The Claude Code home an instance keeps its sessions in, for Claude run in `cwd`:
  the config directory the instance's Claude is given (`HalC2.Claude.Provider.config_dir/3`).
  """
  def claude_home(instance, cwd \\ nil),
    do:
      HalC2.Claude.Provider.config_dir(
        instance,
        cwd,
        Application.get_env(:hal_c2, :agent_sessions_home)
      )

  @doc "The Codex home an instance keeps its sessions in (`HalC2.Codex.Home.sessions_home/2`)."
  def codex_home(instance), do: HalC2.Codex.Home.sessions_home(instance, user_home())

  @doc "The folder a Pi instance keeps its sessions in."
  def pi_sessions(instance) do
    case setting(instance, "PI_CODING_AGENT_SESSION_DIR") do
      nil -> Path.join(pi_agent(instance), "sessions")
      dir -> expand(instance, dir)
    end
  end

  @doc """
  The transcript of the Claude Code session `id` an instance keeps, looked for in the
  folder of sessions run in `cwd` and then in any project's; nil when there is none.
  """
  def claude_transcript(instance, id, cwd), do: locate("claudeAgent", instance, id, cwd)

  @doc """
  Claude Code's folder for sessions run in `cwd`. As Claude does, it names the
  directory `cwd` leads to, links followed, in composed (NFC) characters.
  """
  def claude_folder(cwd) do
    cwd
    |> AgentSessions.real_path()
    |> String.normalize(:nfc)
    # Claude counts UTF-16 units, so a character past the BMP is two dashes.
    |> String.replace(~r/[^A-Za-z0-9]/u, fn
      <<char::utf8>> when char > 0xFFFF -> "--"
      _ -> "-"
    end)
  end

  @doc "Pi's folder for sessions run in `cwd`."
  def pi_folder(cwd),
    do: "--" <> (cwd |> String.trim_leading("/") |> String.replace("/", "-")) <> "--"

  defp pi_agent(instance),
    do: expand(instance, setting(instance, "PI_CODING_AGENT_DIR") || "~/.pi/agent")

  # `~` as the instance's own Pi reads it: under the HOME its settings give it, before
  # the MC's (upstream #34726).
  defp expand(instance, "~" <> rest) when rest == "" or binary_part(rest, 0, 1) == "/" do
    env = HalC2.Settings.instance_env(instance)

    own = Enum.find([env["HOME"], env["USERPROFILE"]], &(is_binary(&1) and String.trim(&1) != ""))
    Path.join(if(own, do: Path.expand(own), else: user_home()), rest)
  end

  defp expand(_instance, dir), do: Path.expand(dir)

  defp home(instance, variable, default) do
    case setting(instance, variable) do
      nil -> Path.join(user_home(), default)
      dir -> Path.expand(dir)
    end
  end

  # The instance's own variable in settings, else the MC's.
  defp setting(instance, variable) do
    [HalC2.Settings.instance_env(instance)[variable], System.get_env(variable)]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp user_home,
    do: Application.get_env(:hal_c2, :agent_sessions_home) || System.user_home!()
end

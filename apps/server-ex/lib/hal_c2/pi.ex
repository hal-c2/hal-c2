defmodule HalC2.Pi do
  @moduledoc """
  Pi in its native RPC mode (`pi --mode rpc`): JSON lines of `{type, id?, ...}`
  commands on stdin, and responses and events on stdout (`HalC2.JsonRpc`'s `:pi`
  dialect). Turns run in `HalC2.Pi.ThreadRuntime`.

  This module holds what the provider entry and the runtime share: the user's
  launch arguments (`providers.pi.launchArgs`) with the ones HAL-C2 owns refused,
  the command line and environment of a Pi process, HAL-C2's Pi extension (HAL-C2's MCP
  tools and the access-mode gate, `priv/pi/hal-c2-mcp-extension.ts`), model and command
  discovery from a throwaway session, and Pi's thinking levels.
  """

  alias HalC2.JsonRpc.Connection

  @reserved ~w(--continue -c --export --fork --help -h --list-models --mode --no-session --print -p --resume -r --session --session-id --version -v)
  @with_value ~w(--api-key --append-system-prompt --exclude-tools -xt --extension -e --model --models --name -n --prompt-template --provider --session-dir --skill --system-prompt --theme --thinking --tools -t --tui-mode --use-theme)
  @without_value ~w(--approve -a --no-approve -na --no-builtin-tools -nbt --no-context-files -nc --no-extensions -ne --no-prompt-templates -np --no-skills -ns --no-themes --no-tools -nt --offline --verbose)

  @levels ~w(off minimal low medium high xhigh max)
  @level_labels %{
    "off" => "Off",
    "minimal" => "Minimal",
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra High",
    "max" => "Max"
  }

  # Pi's RPC `get_commands` leaves out its TUI builtins; HAL-C2 maps /compact to `compact`.
  @compact %{
    "name" => "compact",
    "description" => "Summarize the conversation and reduce context usage",
    "input" => %{"hint" => "Optional instructions"}
  }

  @doc """
  The user's launch arguments, split as a shell would, or why HAL-C2 refuses them:
  `{:ok, args} | {:error, message}`. Arguments that pick Pi's mode or session
  belong to HAL-C2; positional prompts and unknown short flags are refused.
  """
  def resolve_launch_args(text) when text in [nil, "", []], do: {:ok, []}

  def resolve_launch_args(text) when is_binary(text) do
    text |> OptionParser.split() |> resolve_launch_args()
  end

  def resolve_launch_args(args) when is_list(args) do
    args =
      Enum.flat_map(args, fn arg ->
        case String.split(arg, "=", parts: 2) do
          [option, value] when option in @with_value -> [option, value]
          _ -> [arg]
        end
      end)

    check(args, args)
  end

  defp check([], args), do: {:ok, args}

  defp check([arg | rest], args) do
    reserved =
      Enum.find(@reserved, fn reserved ->
        arg == reserved or
          (String.starts_with?(reserved, "--") and String.starts_with?(arg, reserved <> "="))
      end)

    cond do
      reserved ->
        {:error,
         "Pi launch argument '#{reserved}' is controlled by HAL-C2 and cannot be overridden."}

      arg == "--" ->
        {:error, "Pi launch arguments cannot include positional prompts."}

      arg in @with_value ->
        case rest do
          [_value | rest] -> check(rest, args)
          [] -> {:error, "Pi launch argument '#{arg}' requires a value."}
        end

      arg in @without_value or (String.starts_with?(arg, "--") and String.contains?(arg, "=")) ->
        check(rest, args)

      # An extension's own flag takes the next word as its value.
      String.starts_with?(arg, "--") ->
        case rest do
          [value | more] ->
            if String.starts_with?(value, ["-", "@"]),
              do: check(rest, args),
              else: check(more, args)

          [] ->
            check(rest, args)
        end

      String.starts_with?(arg, "-") ->
        {:error, "Pi launch argument '#{arg}' is not supported by HAL-C2."}

      true ->
        {:error, "Pi launch arguments cannot include positional prompt '#{arg}'."}
    end
  end

  @doc false
  def resolve_instance_launch_args(instance) when is_binary(instance) do
    {prepend, append} = HalC2.Acp.route_launch_args(instance)

    with {:ok, base} <- resolve_launch_args(HalC2.Acp.setting(instance, "launchArgs")),
         {:ok, extra_pre} <- resolve_launch_args(prepend),
         {:ok, extra_post} <- resolve_launch_args(append) do
      {:ok, extra_pre ++ base ++ extra_post}
    end
  end

  @doc """
  The command line and environment of a Pi RPC process for `instance`, or
  `{:error, message}` when its launch arguments are refused. Options:
  `:runtime_mode` (the access mode HAL-C2's extension enforces), `:mcp`
  (`HalC2.Mcp.for_agent/2`'s server), `:ephemeral` (no session file), `:bare` (no
  extensions and no tools, for a short-lived process that only copies a session),
  `:trusted` (false disables discovered extensions, MCP and project files while keeping
  HAL-C2's explicit extension, and has Pi ignore project-local files over the user's
  `--approve` and Pi's own remembered trust), `:review` (true leaves out the instance's
  and any plugin route's arguments and variables, which may hold a key: a review sandbox
  gives Pi its own), and `:extra` (arguments after HAL-C2's own).
  """
  def launch(instance, opts \\ []) do
    review? = opts[:review] == true
    settings = HalC2.Settings.settings()
    program = HalC2.Acp.binary_path(instance, settings)

    with {:ok, args} <- if(review?, do: {:ok, []}, else: resolve_instance_launch_args(instance)),
         :ok <-
           if(opts[:trusted] == false,
             do: HalC2.Acp.pi_floor(instance, program, settings),
             else: :ok
           ) do
      bare = Keyword.get(opts, :bare, false)
      ephemeral = Keyword.get(opts, :ephemeral, false)
      extension = not bare and not ephemeral
      args = if bare, do: without_extensions(args), else: args
      untrusted = opts[:trusted] == false
      args = if untrusted, do: without_approve(args), else: args

      # A short-lived Pi (discovery, text generation, a fork copy) runs offline:
      # Pi renews expired logins as it starts, and stopping it mid-renewal can
      # spend a single-use token the user's next Pi turn still needs.
      offline =
        if (ephemeral or bare) and "--offline" not in args, do: ["--offline"], else: []

      argv =
        [program, "--mode", "rpc"] ++
          if(ephemeral, do: ["--no-session"], else: []) ++
          offline ++
          args ++
          if(untrusted,
            do: [
              "--no-approve",
              "--no-extensions",
              "--no-mcp",
              "--no-context-files",
              "--no-prompt-templates",
              "--no-skills"
            ],
            else: []
          ) ++
          if(bare, do: ["--no-extensions", "--no-tools"], else: []) ++
          if(extension, do: ["--extension", extension_path()], else: []) ++
          Keyword.get(opts, :extra, [])

      mcp = if extension, do: opts[:mcp]
      mode = if opts[:runtime_mode] == "auto", do: "approval-required", else: opts[:runtime_mode]

      # A Pi child never reuses HAL-C2 credentials it inherited from the MC.
      env =
        if(review?, do: [], else: HalC2.Acp.instance_env(instance, settings)) ++
          [
            {"HAL_C2_MCP_URL", (mcp && mcp.url) || ""},
            {"HAL_C2_MCP_BEARER_TOKEN",
             (mcp && String.replace_prefix(mcp.authorization, "Bearer ", "")) || ""},
            # A server kept to a plugin's tools (`HalC2.Mcp.kept_to/1`): the agent is told
            # nothing of orchestration.
            {"HAL_C2_MCP_PLUGIN_TOOLS", if(mcp && mcp[:report], do: "1", else: "")}
          ] ++
          if(extension && mode, do: [{"HAL_C2_PI_RUNTIME_MODE", mode}], else: [])

      {:ok, argv, env}
    end
  end

  # The user's `--approve` is dropped for an untrusted project, a flag's value kept.
  defp without_approve(args) do
    {kept, _value?} =
      Enum.reduce(args, {[], false}, fn
        arg, {kept, true} -> {[arg | kept], false}
        arg, {kept, false} when arg in ["--approve", "-a"] -> {kept, false}
        arg, {kept, false} -> {[arg | kept], arg in @with_value}
      end)

    Enum.reverse(kept)
  end

  # Drops the user's extension and tool picks (flags and their values), which
  # the bare process replaces with `--no-extensions --no-tools`.
  defp without_extensions(args) do
    {kept, _skip} =
      Enum.reduce(args, {[], false}, fn
        _arg, {kept, true} -> {kept, false}
        arg, {kept, false} when arg in ["--extension", "-e", "--tools", "-t"] -> {kept, true}
        "--extension=" <> _, acc -> acc
        "--tools=" <> _, acc -> acc
        arg, {kept, false} -> {[arg | kept], false}
      end)

    Enum.reverse(kept)
  end

  @doc "HAL-C2's Pi extension, written to the MC's cache directory where Pi can load it."
  # The path is fixed under the MC's own cache directory; nothing a client sends reaches it.
  # sobelow_skip ["Traversal.FileModule"]
  def extension_path do
    path = Path.join([HalC2.Paths.cache_dir(), "pi", "pi-hal-c2-mcp-extension.ts"])

    # The extension carries the same orchestration instructions every other provider gets.
    source =
      Application.app_dir(:hal_c2, "priv/pi/hal-c2-mcp-extension.ts")
      |> File.read!()
      |> String.replace(~s("__HAL_C2_INSTRUCTIONS__"), JSON.encode!(HalC2.Mcp.instructions()))

    if File.read(path) != {:ok, source} do
      File.mkdir_p!(Path.dirname(path))
      # Written out whole and renamed over the old one, so a Pi session starting
      # during the write loads the extension whole, before or after the write.
      tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, source)
      File.rename!(tmp, path)
    end

    path
  end

  @doc """
  Reads Pi's models, commands and skills from a throwaway session in `cwd`:
  `{:ok, %{models, commands, skills, writes_text}}`, where `models` are Pi's own (without
  "Pi default"), or `{:error, reason}`. A Pi that dies as it starts gives way to another
  installed one (`HalC2.ProviderCli`).

  Text is written by a Pi without extensions, so a model only an extension provides has
  `"supportsTextGeneration" => false`, and `writes_text` is false when that Pi has none.
  """
  def discover(instance, cwd) do
    trusted = HalC2.Projects.trusted?(HalC2.Projects.at(cwd))

    with {:ok, argv, env} <- launch(instance, ephemeral: true, trusted: trusted) do
      writers = Task.async(fn -> text_models(instance, cwd, trusted) end)
      started = HalC2.ProviderCli.starting(instance, argv)
      found = Connection.trapping(fn -> discover({argv, started}, instance, env, cwd) end)

      case with_text_models(found, writers) do
        {:not_started, reason} ->
          if HalC2.ProviderCli.failover(started, reason) == :next,
            do: discover(instance, cwd),
            else: {:error, reason}

        result ->
          result
      end
    end
  end

  # The slugs of the models the Pi that writes text has (`HalC2.TextGeneration`), none when
  # it exits without an answer, as one does whose launch arguments name an extension's
  # provider. `:unknown` when it fails some other way or takes too long: a check that only
  # narrows the pickers holds up no discovery.
  defp text_models(instance, cwd, trusted) do
    with {:ok, argv, env} <- launch(instance, bare: true, ephemeral: true, trusted: trusted) do
      Connection.trapping(fn ->
        with {:ok, conn} <-
               Connection.start_link(
                 cmd: argv,
                 handler: self(),
                 cd: cwd,
                 env: env,
                 dialect: :pi,
                 program: "pi"
               ) do
          try do
            listed(conn)
          after
            Connection.close(conn)
          end
        end
      end)
    end
    |> case do
      {:ok, data} -> MapSet.new(models(data, nil, nil), & &1["slug"])
      {:error, :closed} -> MapSet.new()
      {:error, %{"ended" => true}} -> MapSet.new()
      _ -> :unknown
    end
  catch
    :exit, _ -> :unknown
  end

  defp listed(conn) do
    wait = Application.get_env(:hal_c2, :pi_text_models_ms, 5_000)
    Connection.call(conn, "get_available_models", %{}, wait)
  catch
    :exit, exit -> Connection.gone(conn, exit)
  end

  defp with_text_models({:ok, found}, writers) do
    case Task.await(writers, :infinity) do
      :unknown ->
        {:ok, Map.put(found, :writes_text, true)}

      slugs ->
        models =
          Enum.map(found.models, fn model ->
            if model["slug"] in slugs,
              do: model,
              else: Map.put(model, "supportsTextGeneration", false)
          end)

        {:ok, Map.merge(found, %{models: models, writes_text: MapSet.size(slugs) > 0})}
    end
  end

  defp with_text_models(failed, writers) do
    Task.shutdown(writers, :brutal_kill)
    failed
  end

  defp discover({argv, started}, instance, env, cwd) do
    with {:ok, conn} <-
           Connection.start_link(
             cmd: argv,
             handler: self(),
             cd: cwd,
             env: env,
             cli: started,
             dialect: :pi,
             program: "pi",
             stderr_tail: true,
             stderr_label: "pi model discovery"
           ) do
      try do
        # Discovery waits up to 30 seconds per read: Pi's extensions can load
        # slowly, and their models are part of what discovery finds.
        wait = discovery_ms(instance)

        with {:ok, state} <- first_call(conn, wait),
             :ok = HalC2.ProviderCli.worked(started),
             {:ok, available} <- Connection.call(conn, "get_available_models", %{}, wait) do
          commands =
            case Connection.call(conn, "get_commands", %{}, wait) do
              {:ok, data} -> data
              {:error, _} -> nil
            end

          {slash, skills} = parse_commands(commands)
          state = state || %{}

          current =
            case state["model"] do
              %{"provider" => provider, "id" => id} -> "#{provider}/#{id}"
              _ -> nil
            end

          {:ok,
           %{
             models: models(available, state["thinkingLevel"], current),
             commands: [@compact | Enum.reject(slash, &(&1["name"] == "compact"))],
             skills: skills
           }}
        end
      after
        Connection.close(conn)
      end
    else
      {:error, reason} -> {:not_started, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # A Pi that died as it started has stopped its connection before the call reaches it.
  defp first_call(conn, wait) do
    with {:error, reason} <- Connection.call(conn, "get_state", %{}, wait),
         do: {:not_started, reason}
  catch
    :exit, exit ->
      with {:error, reason} <- Connection.gone(conn, exit), do: {:not_started, reason}
  end

  @doc """
  Reads the commands and skills Pi offers in `cwd` (its `.pi/skills` and
  `.pi/prompts` with the user's own) from a throwaway session there, and keeps them
  as that folder's workspace snapshot on instance `id`'s entry. The session runs in the
  project's agent sandbox. A read that fails
  keeps the snapshot the folder had: `{:error, detail}`.
  """
  def refresh_workspace(id, cwd) do
    case workspace_commands(id, cwd) do
      {:ok, {slash, skills}} ->
        snapshot = %{
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "slashCommands" => [@compact | Enum.reject(slash, &(&1["name"] == "compact"))],
          "skills" => skills
        }

        key = {HalC2.Acp, id, :workspaces}
        HalC2.PersistentTerm.put(key, Map.put(:persistent_term.get(key, %{}), cwd, snapshot))
        HalC2.Settings.notify_providers()
        :ok

      {:uncontained, reason} ->
        {:error, reason}

      {:error, _reason} ->
        {:error, "Could not read Pi's commands and skills for this workspace."}
    end
  end

  @doc "Instance `id`'s workspace snapshots (`refresh_workspace/2`), each with its `cwd`."
  defdelegate workspaces(id), to: HalC2.Acp

  defp discovery_ms(instance) do
    default = Application.get_env(:hal_c2, :pi_discover_ms, 30_000)
    HalC2.ProbeTimeout.ms("pi", instance, default)
  end

  defp workspace_commands(instance, cwd) do
    with {:contain, {:ok, contain}} <-
           {:contain, HalC2.AgentSandbox.outside_turn(instance, cwd)},
         {:ok, argv, env} <-
           launch(instance,
             ephemeral: true,
             trusted: HalC2.Projects.trusted?(HalC2.Projects.at(cwd))
           ),
         {:ok, conn} <-
           Connection.start_link(
             cmd: argv,
             handler: self(),
             cd: cwd,
             env: env,
             contain: contain,
             dialect: :pi
           ) do
      try do
        wait = discovery_ms(instance)

        with {:ok, data} <- Connection.call(conn, "get_commands", %{}, wait),
             do: {:ok, parse_commands(data)}
      after
        Connection.stop(conn)
      end
    else
      {:contain, {:error, reason}} -> {:uncontained, reason}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp models(data, level, current) do
    for %{"provider" => provider, "id" => id} = model <- (data || %{})["models"] || [],
        is_binary(provider) and is_binary(id),
        uniq: true do
      slug = "#{provider}/#{id}"

      %{
        "slug" => slug,
        "name" => text(model["name"]) || slug,
        # A discovered model keeps its underlying provider, so the model
        # picker can show and search it by that name.
        "subProvider" => provider,
        "isCustom" => false,
        # Only the model Pi is set to marks Pi's thinking level as its default.
        "capabilities" => %{
          "optionDescriptors" => thinking(model, if(slug == current, do: level))
        }
      }
    end
  end

  @doc """
  How long Pi has to stop when asked, before it is killed with what its extensions
  started, in milliseconds.
  """
  def stop_ms, do: 1_000

  @doc """
  The `{provider, id}` Pi knows the model `slug` by, or nil when it names none. A
  provider's id can hold a slash as well as a model's ("openrouter/anthropic"), so where
  the slug can be split in more than one place, `available` (Pi's answer to
  `get_available_models`) says which model it is.
  """
  @spec model_ref(String.t(), (-> {:ok, term} | {:error, term})) ::
          {String.t(), String.t()} | nil
  def model_ref(slug, available) do
    case String.split(slug, "/", parts: 2) do
      [provider, id] when provider != "" and id != "" ->
        if String.contains?(id, "/"),
          do: offered(slug, available.()) || {provider, id},
          else: {provider, id}

      _ ->
        nil
    end
  end

  defp offered(slug, {:ok, %{"models" => models}}) when is_list(models) do
    Enum.find_value(models, fn
      %{"provider" => provider, "id" => id} when is_binary(provider) and is_binary(id) ->
        if "#{provider}/#{id}" == slug, do: {provider, id}

      _ ->
        nil
    end)
  end

  defp offered(_slug, _answer), do: nil

  @doc """
  The thinking levels a Pi model offers, as a "thinking" select descriptor: reasoning models get off through high unless their
  `thinkingLevelMap` rules a level out, and Extra High and Max only when it names
  them. `level`, Pi's configured level, is clamped onto them as the default.
  """
  def thinking(model, level) do
    map = if is_map(model["thinkingLevelMap"]), do: model["thinkingLevelMap"], else: %{}

    levels =
      if model["reasoning"] == true do
        Enum.filter(@levels, fn l ->
          case Map.fetch(map, l) do
            {:ok, nil} -> false
            {:ok, _} -> true
            :error -> l not in ["xhigh", "max"]
          end
        end)
      else
        []
      end

    case levels do
      [] ->
        []

      levels ->
        default = clamp(level, levels)

        [
          %{
            "id" => "thinking",
            "label" => "Thinking",
            "type" => "select",
            "options" =>
              for l <- levels do
                %{"id" => l, "label" => @level_labels[l]}
                |> then(&if(l == default, do: Map.put(&1, "isDefault", true), else: &1))
              end
          }
        ]
    end
  end

  defp clamp(level, levels) do
    case Enum.find_index(@levels, &(&1 == level)) do
      nil ->
        nil

      index ->
        higher = Enum.drop(@levels, index)
        lower = @levels |> Enum.take(index) |> Enum.reverse()
        Enum.find(higher ++ lower, &(&1 in levels)) || hd(levels)
    end
  end

  @doc """
  Pi's `get_commands` as HAL-C2's slash commands and skills: a
  `skill`-sourced command is the skill without its `skill:` prefix.
  """
  def parse_commands(data) do
    commands = (is_map(data) && data["commands"]) || []

    Enum.reduce(commands, {[], []}, fn command, {slash, skills} ->
      name = text(command["name"])
      info = if is_map(command["sourceInfo"]), do: command["sourceInfo"], else: %{}

      cond do
        name == nil ->
          {slash, skills}

        command["source"] == "skill" ->
          skill = String.replace_prefix(name, "skill:", "")

          entry =
            %{
              "name" => skill,
              "path" => text(info["path"]) || text(command["path"]) || "pi:skill:#{skill}",
              "enabled" => true
            }
            |> put_text("description", command["description"])
            |> put_text("scope", scope(text(info["scope"]) || text(command["location"])))
            |> put_text("displayName", command["displayName"] || info["displayName"])

          if skill == "", do: {slash, skills}, else: {slash, skills ++ [entry]}

        true ->
          {slash ++ [put_text(%{"name" => name}, "description", command["description"])], skills}
      end
    end)
  end

  @doc """
  The names of the extension commands in Pi's `get_commands` answer: the
  commands an extension may handle without starting the agent (prompt
  templates and skills expand into agent prompts instead).
  """
  def extension_commands(data) do
    for %{"source" => "extension", "name" => name} <-
          (is_map(data) && List.wrap(data["commands"])) || [],
        is_binary(name),
        do: name
  end

  defp scope(nil), do: nil

  defp scope(scope) do
    case String.downcase(scope) do
      s when s in ["global", "personal"] -> "user"
      s when s in ["workspace", "local"] -> "project"
      _ -> scope
    end
  end

  @doc """
  The message Pi is sent for what the user wrote, with `history` handed over ahead of
  it (`HalC2.Orchestration.Handoff.ahead/2`, `nil` when none was). Pi runs `/skill:`
  commands only from the start of a message, so the history follows the commands the
  message leads with, as the rest of their words (#1342). Only the user's words are
  read for `$skill`s: read in the history, they would run a skill an earlier message
  named and flatten the history onto one line.
  """
  def message(text, nil, skills), do: expand_skills(text, skills)

  def message(text, history, skills) do
    said = text |> said(history) |> expand_skills(skills)

    case Regex.run(~r{\A((?:/skill:\S+\s+)*/skill:\S+)\s*(.*)\z}s, said) do
      [_, commands, ""] -> commands <> " " <> history
      [_, commands, words] -> commands <> " " <> history <> "\n\n" <> words
      nil -> history <> "\n\n" <> said
    end
  end

  @doc """
  The user's own words in a turn's `text`, without the handoff (`history`) it starts with.
  """
  def said(text, nil), do: text
  def said(text, history), do: String.replace_prefix(text || "", history <> "\n\n", "")

  @doc """
  Pi expands skills only from leading `/skill:name` commands; HAL-C2 writes skills as
  `$name`. Every known `$name` moves to the front as Pi's command.
  """
  def expand_skills(text, []), do: text

  def expand_skills(text, names) do
    found =
      for [_, name] <- Regex.scan(~r/(?:^|\s)\$(\S+)(?=\s|$)/, text),
          name in names,
          uniq: true,
          do: name

    case found do
      [] ->
        text

      found ->
        body =
          ~r/(^|\s)\$(\S+)(?=\s|$)/
          |> Regex.replace(text, fn whole, space, name ->
            if name in found, do: space, else: whole
          end)
          |> String.split(~r/\s+/, trim: true)
          |> Enum.join(" ")

        prefix = Enum.map_join(found, " ", &"/skill:#{&1}")
        if body == "", do: prefix, else: "#{prefix} #{body}"
    end
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  defp put_text(map, key, value) do
    case text(value) do
      nil -> map
      value -> Map.put(map, key, value)
    end
  end
end

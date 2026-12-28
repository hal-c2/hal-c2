defmodule HalC2.Claude.Skills do
  @moduledoc """
  Claude's skills as the picker offers them and as a `$mention` runs them,
  following upstream's `ClaudeSkills`/`ClaudeSkillDispatch`: skills live in the
  Claude config directory's `skills` folder and the project's `.claude/skills`
  (never `.agents/skills`), a skill is known by its folder's name, and Claude's
  own `skillOverrides` settings — layered user, project, project-local,
  repository-root-local, managed policy — decide which are on.
  """

  alias HalC2.Claude.Provider
  alias HalC2.{Paths, Workspace}

  # What is read of a skill, a command or a settings file: a repository's may be anything.
  @max_file_bytes 1_048_576
  # Claude keeps much more than the account in `.claude.json`.
  @max_account_bytes 67_108_864

  @doc """
  The skills of instance `instance` for a thread in `cwd` (project skills are
  read only when a folder is given), as `ServerProviderSkill` maps, sorted by
  name. A skill the machine's managed policy brings wins over the user's own of the same
  name, and the user's own over a project's, as in Claude Code.
  """
  @spec discover(String.t(), String.t() | nil, String.t() | nil) :: [map]
  def discover(instance \\ "claudeAgent", cwd \\ nil, config_dir \\ nil) do
    config_dir = config_dir || Provider.config_dir(instance, cwd)
    overrides = skill_overrides(config_dir, cwd)

    # Folders the instance's launch arguments add (`--add-dir`) are in Claude's
    # reach, and their `.claude/skills` are offered with the project's. A
    # relative folder is the session folder's, so without one it names nothing
    # here (never the MC process's own folder).
    added =
      case Provider.launch_args(instance) do
        {:ok, args} ->
          for dir <- Provider.add_dirs(args),
              root = if(cwd, do: Path.absname(dir, cwd), else: Path.type(dir) == :absolute && dir),
              root do
            {Path.join([root, ".claude", "skills"]), "project"}
          end

        _ ->
          []
      end

    roots =
      managed_skills() ++
        [{Path.join(config_dir, "skills"), "user"}] ++
        if(cwd, do: [{Path.join([cwd, ".claude", "skills"]), "project"}], else: []) ++
        added

    roots
    |> Enum.flat_map(fn {root, scope} -> read_root(root, scope, overrides) end)
    |> Kernel.++(plugin_skills(instance, config_dir, cwd, overrides))
    |> Enum.uniq_by(& &1["name"])
    |> Enum.sort_by(& &1["name"])
  end

  # The skills folder beside the machine's managed settings.
  defp managed_skills do
    case managed_settings_path() do
      nil -> []
      path -> [{Path.join([Path.dirname(path), ".claude", "skills"]), "user"}]
    end
  end

  @doc """
  The project's own slash commands, the Markdown files under `cwd`'s `.claude/commands`
  (in subfolders too), as the slash menu lists them: a command is known by its file's
  name, described by its header's `description` (else its first line), with the
  header's `argument-hint` as its input hint. A file that cannot be read is left out.
  """
  @spec commands(String.t()) :: [map]
  def commands(cwd) do
    [cwd, ".claude", "commands"]
    |> Path.join()
    |> command_files(3)
    |> Enum.flat_map(&read_command/1)
    |> Enum.uniq_by(& &1["name"])
    |> Enum.sort_by(& &1["name"])
  end

  defp command_files(dir, depth) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          path = Path.join(dir, entry)

          cond do
            Path.extname(entry) == ".md" -> [path]
            depth > 0 and File.dir?(path) -> command_files(path, depth - 1)
            true -> []
          end
        end)

      _ ->
        []
    end
  end

  # Only Markdown files listed under the project's own `.claude/commands` are read, as
  # Claude Code reads them; nothing here comes from a client.
  defp read_command(path) do
    name = Path.basename(path, ".md")

    with true <- name =~ ~r/^[A-Za-z0-9_.:-]+$/,
         {:ok, content} <- Paths.read_regular(path, @max_file_bytes),
         {:ok, frontmatter} <- frontmatter(content) do
      first_line =
        content
        |> String.replace(~r/\A---\r?\n.*?\r?\n---(?:\r?\n|\z)/s, "")
        |> String.split(~r/\r?\n/)
        |> Enum.map(&String.trim/1)
        |> Enum.find(&(&1 != ""))

      %{"name" => name}
      |> put_present("description", description(frontmatter) || first_line)
      |> then(fn command ->
        case frontmatter["argument-hint"] do
          hint when is_binary(hint) and hint != "" -> Map.put(command, "input", %{"hint" => hint})
          _ -> command
        end
      end)
      |> List.wrap()
    else
      _ -> []
    end
  end

  @doc "The skills a `$mention` may run, by name: offered, on, and not kept from the user."
  @spec user_invocable(String.t(), String.t() | nil) :: %{String.t() => map()}
  def user_invocable(instance \\ "claudeAgent", cwd \\ nil) do
    if HalC2.Settings.instance_enabled?(instance, "claudeAgent") do
      instance
      |> discover(cwd)
      |> Enum.filter(&(&1["enabled"] and &1["userInvocable"] != false))
      |> Map.new(&{&1["name"], &1})
    else
      %{}
    end
  end

  # A plugin's own description of itself, within its folder.
  @manifest ".claude-plugin/plugin.json"

  # The skills of each installed plugin that the layered settings' `enabledPlugins`
  # turn on, from its install's `skills` folder, named `<plugin>:<skill>` as Claude
  # offers them (Upstream #15662), then those of the plugins Claude synced from the
  # account's claude.ai. An install for another project is not this one's. A plugin of
  # `CLAUDE_CODE_PLUGIN_DIRS` comes first and takes its name from both.
  # Reads only Claude's own plugin index under its config dir and the install folders
  # Claude recorded there, never a path a client sent.
  # sobelow_skip ["Traversal.FileModule"]
  defp plugin_skills(instance, config_dir, cwd, overrides) do
    enabled =
      Enum.reduce(settings_paths(config_dir, cwd), %{}, &Map.merge(&2, read_enabled(&1)))

    inline = inline_plugins(instance, config_dir, enabled)
    inline_names = MapSet.new(inline, fn {name, _path} -> name_key(name) end)

    installed =
      with {:ok, text} <- File.read(Path.join([config_dir, "plugins", "installed_plugins.json"])),
           {:ok, %{"plugins" => plugins}} when is_map(plugins) <- JSON.decode(text) do
        for {id, installs} <- plugins,
            enabled[id] == true,
            install = Enum.find(List.wrap(installs), &install_here?(&1, cwd)),
            install != nil,
            name = hd(String.split(id, "@")),
            name_key(name) not in inline_names,
            do: {name, install["installPath"]}
      else
        _ -> []
      end

    claimed = MapSet.new(inline ++ installed, fn {name, _path} -> name_key(name) end)

    off =
      for {id, false} <- enabled,
          String.ends_with?(id, "@synced"),
          into: claimed,
          do: id |> String.replace_suffix("@synced", "") |> name_key()

    Enum.flat_map(
      inline ++ installed ++ synced_plugins(instance, config_dir, cwd, off),
      fn {name, path} ->
        read_root(Path.join(path, "skills"), "plugin", overrides, name <> ":")
      end
    )
  end

  @plugin_dirs "CLAUDE_CODE_PLUGIN_DIRS"

  # The plugins Claude loads straight from the folders `CLAUDE_CODE_PLUGIN_DIRS` lists
  # (Upstream #33341). Claude skips a relative folder. `<name>@inline` in the settings
  # turns one on or off, else its manifest's `defaultEnabled` does, and a plugin the
  # managed policy names is never taken from here.
  defp inline_plugins(instance, config_dir, enabled) do
    managed =
      for path <- List.wrap(managed_settings_path()),
          {id, _on} <- read_enabled(path),
          [name, _market] <- [String.split(id, "@", parts: 2)],
          into: MapSet.new(),
          do: name_key(name)

    for entry <- String.split(plugin_dirs(instance, config_dir), path_separator()),
        dir = String.trim(entry),
        String.starts_with?(dir, "~") or Path.type(dir) == :absolute,
        path <- inline_folders(Provider.expand_home(dir)),
        manifest = plugin_manifest(path),
        name = plugin_name(manifest, Path.basename(path)),
        Map.get(enabled, name <> "@inline", manifest["defaultEnabled"] != false),
        name_key(name) not in managed,
        uniq: true,
        do: {name, path}
  end

  # As Claude reads it: the `env` of its settings file over the environment it starts with.
  defp plugin_dirs(instance, config_dir) do
    case read_settings(Path.join(config_dir, "settings.json")) do
      %{"env" => %{@plugin_dirs => dirs}} when is_binary(dirs) -> dirs
      _ -> HalC2.Settings.instance_env(instance)[@plugin_dirs] || System.get_env(@plugin_dirs, "")
    end
  end

  defp path_separator, do: if(match?({:win32, _}, :os.type()), do: ";", else: ":")

  # A plugin's folder itself, else the plugins with a manifest directly inside it. Lists
  # only a folder the user named to Claude, never a path a client sent.
  # sobelow_skip ["Traversal.FileModule"]
  defp inline_folders(dir) do
    if Enum.any?([@manifest, "skills", "SKILL.md"], &File.exists?(Path.join(dir, &1))) do
      [dir]
    else
      case File.ls(dir) do
        {:ok, entries} ->
          for entry <- Enum.sort(entries),
              path = Path.join(dir, entry),
              File.exists?(Path.join(path, @manifest)),
              do: path

        _ ->
          []
      end
    end
  end

  defp plugin_manifest(path), do: read_settings(Path.join(path, @manifest))

  # A plugin is named by its own manifest, else by its folder.
  defp plugin_name(%{"name" => name}, _folder) when is_binary(name) and name != "", do: name
  defp plugin_name(_manifest, folder), do: folder

  # Claude syncs a claude.ai account's plugins into `plugins/synced/<org>_<account>`,
  # listed by that folder's `manifest.json` and in use while `.bucket-<org>_<account>`
  # marks it (Upstream #28633). `taken` are the names an installed plugin holds or a
  # `<name>@synced` setting turns off; of two synced plugins of one name the first wins.
  # Reads only that folder under Claude's config dir: a plugin's name, the one value
  # that names a folder in it, loses its separators and cannot start with a dot.
  # sobelow_skip ["Traversal.FileModule"]
  defp synced_plugins(instance, config_dir, cwd, taken) do
    root = Path.join([config_dir, "plugins", "synced"])

    with true <- File.dir?(root) and not sync_off?(config_dir, cwd),
         bucket when is_binary(bucket) <- synced_bucket(instance),
         true <- File.exists?(Path.join(root, ".bucket-" <> bucket)),
         {:ok, text} <-
           Paths.read_regular(Path.join([root, bucket, "manifest.json"]), @max_file_bytes),
         {:ok, %{"plugins" => rows}} when is_list(rows) <- JSON.decode(text) do
      rows
      |> Enum.flat_map(&synced_plugin(&1, Path.join(root, bucket)))
      |> Enum.uniq_by(fn {name, _path} -> name_key(name) end)
      |> Enum.reject(fn {name, _path} -> MapSet.member?(taken, name_key(name)) end)
    else
      _ -> []
    end
  end

  # A row's folder is its name as Claude spells it on disk, with `~g<n>` from the
  # second generation on.
  defp synced_plugin(%{"name" => name} = row, bucket) when is_binary(name) do
    folder = name |> String.replace(~r/[<>:"|?*\\\/]/, "_") |> String.replace(~r/[. ]+\z/, "")

    if folder == "" or String.starts_with?(folder, ".") do
      []
    else
      generation = row["generation"]

      suffix =
        if is_integer(generation) and generation >= 2, do: "~g#{generation}", else: ""

      path = Path.join(bucket, folder <> suffix)
      [{plugin_name(plugin_manifest(path), folder), path}]
    end
  end

  defp synced_plugin(_row, _bucket), do: []

  # Claude compares plugin names without their case.
  defp name_key(name), do: name |> String.normalize(:nfc) |> String.downcase()

  # Claude ignores the switch in a project's shared settings, and honours only false.
  defp sync_off?(config_dir, cwd) do
    shared = cwd && Path.join([cwd, ".claude", "settings.json"])

    Enum.any?(
      settings_paths(config_dir, cwd) -- [shared],
      &match?(%{"syncClaudeAiPlugins" => false}, read_settings(&1))
    )
  end

  @uuid ~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

  # The signed-in account's `<org>_<account>`. A stored claude.ai login names both;
  # an injected token names the account in the environment, or none ("unbound").
  defp synced_bucket(instance) do
    env = Map.merge(System.get_env(), HalC2.Settings.instance_env(instance))
    account = account(instance)
    org = env["CLAUDE_CODE_ORGANIZATION_UUID"] || account["organizationUuid"]

    id =
      if account && env["CLAUDE_CODE_OAUTH_TOKEN"] in [nil, ""],
        do: account["accountUuid"],
        else: uuid(env["CLAUDE_CODE_ACCOUNT_UUID"]) || "unbound"

    if uuid(org) && (id == "unbound" || uuid(id)), do: String.downcase("#{org}_#{id}")
  end

  @doc "The claude.ai login instance `instance`'s account file stores (`oauthAccount`), or nil."
  @spec account(String.t()) :: map | nil
  def account(instance) do
    case read_settings(Provider.account_file(instance), @max_account_bytes) do
      %{"oauthAccount" => %{} = account} -> account
      _ -> nil
    end
  end

  defp uuid(value), do: if(is_binary(value) and value =~ @uuid, do: value)

  defp install_here?(%{"installPath" => path} = install, cwd) when is_binary(path),
    do: install["projectPath"] in [nil, cwd]

  defp install_here?(_install, _cwd), do: false

  # Reads only Claude's own settings files (`settings_paths/2`), never a client's path.
  defp read_enabled(path) do
    case read_settings(path) do
      %{"enabledPlugins" => enabled} when is_map(enabled) -> enabled
      _ -> %{}
    end
  end

  @doc "The JSON object in a file of Claude's own, else an empty one."
  @spec read_settings(String.t(), pos_integer) :: map
  def read_settings(path, max \\ @max_file_bytes) do
    with {:ok, text} <- Paths.read_regular(path, max),
         {:ok, settings} when is_map(settings) <- decode_lenient(text) do
      settings
    else
      _ -> %{}
    end
  end

  defp read_root(root, scope, overrides, prefix \\ "") do
    case File.ls(root) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.flat_map(&read_skill(Path.join(root, &1), &1, scope, overrides, prefix))

      _ ->
        []
    end
  end

  defp read_skill(dir, entry, scope, overrides, prefix) do
    name = prefix <> String.trim(entry)
    path = Path.join(dir, "SKILL.md")

    with true <- String.trim(entry) != "",
         {:ok, content} <- Paths.read_regular(path, @max_file_bytes),
         {:ok, frontmatter} <- frontmatter(content) do
      override = overrides[name]

      skill =
        %{
          "name" => name,
          "path" => path,
          "scope" => scope,
          "enabled" => override_enabled(override)
        }
        |> put_present("description", description(frontmatter))
        |> put_flag(
          "userInvocationOnly",
          flag(frontmatter, "disable-model-invocation") == true or
            override == "user-invocable-only"
        )
        |> put_flag("userInvocable", flag(frontmatter, "user-invocable") == false, false)

      [skill]
    else
      _ -> []
    end
  end

  defp override_enabled("off"), do: false
  defp override_enabled(_), do: true

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp put_flag(map, key, on, value \\ true),
    do: if(on, do: Map.put(map, key, value), else: map)

  defp description(%{"description" => value}) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp description(_frontmatter), do: nil

  # A frontmatter flag as Claude reads it, including the spellings YAML 1.1
  # booleans take (`yes`, `on`, ...).
  defp flag(frontmatter, key) do
    case frontmatter[key] do
      nil -> nil
      value -> boolean(value)
    end
  end

  defp boolean(value) when is_boolean(value), do: value
  defp boolean(1), do: true
  defp boolean(0), do: false

  defp boolean(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      word when word in ["true", "yes", "on", "y"] -> true
      word when word in ["false", "no", "off", "n"] -> false
      _ -> nil
    end
  end

  defp boolean(_value), do: nil

  # The header between its fences, as the small set of scalar keys a skill's
  # header carries. No header at all is fine; a header that cannot be read as
  # one (a line that is not a key, an unclosed bracket or quote) drops the
  # skill, as a YAML error does for Claude itself. (The MC has no YAML reader;
  # a header with nested lists under other keys reads as those keys absent.)
  @spec frontmatter(String.t()) :: {:ok, map} | :error
  def frontmatter(content) do
    case Regex.run(~r/\A---\r?\n(.*?)\r?\n---(?:\r?\n|\z)/s, content) do
      [_, body] -> parse_frontmatter(body)
      _ -> {:ok, %{}}
    end
  end

  defp parse_frontmatter(body) do
    body
    |> String.split(~r/\r?\n/)
    |> HalC2.YamlBlocks.collect()
    |> Enum.reduce_while({:ok, %{}}, fn
      {0, key, text}, {:ok, acc} -> {:cont, {:ok, Map.put(acc, key, text)}}
      {_nested, _key, _text}, read -> {:cont, read}
      line, {:ok, acc} -> header_line(line, acc)
    end)
  end

  defp header_line(line, acc) do
    cond do
      String.trim(line) == "" or String.starts_with?(String.trim_leading(line), "#") ->
        {:cont, {:ok, acc}}

      String.starts_with?(line, [" ", "\t"]) ->
        {:cont, {:ok, acc}}

      true ->
        case Regex.run(~r/^([A-Za-z0-9_-]+):\s*(.*)$/, line) do
          [_, key, value] ->
            if unreadable?(value),
              do: {:halt, :error},
              else: {:cont, {:ok, Map.put(acc, key, scalar(value))}}

          _ ->
            {:halt, :error}
        end
    end
  end

  defp unreadable?(value) do
    value = String.trim(value)

    (String.starts_with?(value, "[") and not String.ends_with?(value, "]")) or
      (String.starts_with?(value, "{") and not String.ends_with?(value, "}")) or
      (String.starts_with?(value, "\"") and
         not (String.ends_with?(value, "\"") and String.length(value) > 1)) or
      (String.starts_with?(value, "'") and
         not (String.ends_with?(value, "'") and String.length(value) > 1))
  end

  defp scalar(value) do
    value = String.trim(value)

    cond do
      String.starts_with?(value, "\"") -> String.slice(value, 1..-2//1)
      String.starts_with?(value, "'") -> String.slice(value, 1..-2//1)
      value in ["true", "false"] -> value == "true"
      true -> value
    end
  end

  # --- skillOverrides ---------------------------------------------------------

  @overrides ["on", "off", "name-only", "user-invocable-only"]

  # The layered `skillOverrides`, lowest first: the user's settings, the
  # project's, the project's local ones, the repository root's local ones
  # (never its shared ones), and the organisation's managed policy on top —
  # the layering Claude itself reads. A file holding a value Claude cannot
  # read has all its overrides dropped.
  @spec skill_overrides(String.t(), String.t() | nil) :: map
  def skill_overrides(config_dir, cwd) do
    Enum.reduce(settings_paths(config_dir, cwd), %{}, fn path, acc ->
      Map.merge(acc, read_overrides(path))
    end)
  end

  defp settings_paths(config_dir, cwd) do
    {user, project, managed} = settings_layers(config_dir, cwd)
    user ++ project ++ managed
  end

  defp settings_layers(config_dir, cwd) do
    user = [Path.join(config_dir, "settings.json")]

    {project, root_local} =
      if cwd do
        local = Path.join([cwd, ".claude", "settings.local.json"])

        root_local =
          case repository_root(cwd) do
            nil -> []
            root when root == cwd -> []
            root -> [Path.join([root, ".claude", "settings.local.json"])]
          end

        {[Path.join([cwd, ".claude", "settings.json"]), local], root_local}
      else
        {[], []}
      end

    managed =
      case managed_settings_path() do
        nil -> []
        path -> [path]
      end

    {user, project ++ root_local, managed}
  end

  @doc """
  Whether Claude lets a session at `cwd` bypass its permission prompts: `:disabled`
  when a layer of its settings (`skill_overrides/2`'s, with the remote policy Claude
  caches in its home) sets `permissions.disableBypassPermissionsMode` to `"disable"`,
  `:unreadable` when a file that is there cannot be read or parsed, else `:allowed`.
  A missing file is no layer, nor is a blank one, which Claude reads as `{}`. Without a
  config folder only the organisation's managed policy counts, as for a review in the
  built-in sandbox: it has a home of its own, and is told to leave the project's settings.
  """
  @spec bypass_permissions(String.t() | nil, String.t() | nil) ::
          :allowed | :disabled | :unreadable
  def bypass_permissions(config_dir, cwd), do: policy(config_dir, cwd, &bypass_disabled_in?/1)

  @doc """
  Whether Claude lets a session at `cwd` run in Auto mode, read from the same layers
  as `bypass_permissions/2`: `:disabled` when one sets `disableAutoMode` to `"disable"`,
  at its top level or under `permissions`.
  """
  @spec auto_mode(String.t() | nil, String.t() | nil) :: :allowed | :disabled | :unreadable
  def auto_mode(config_dir, cwd), do: policy(config_dir, cwd, &auto_disabled_in?/1)

  @doc """
  The prompt cache lifetime a session at `cwd` gives its subagents
  (`subagentPromptCacheTtl`, "5m" or "1h"), from the highest of the same layers that
  sets one Claude knows, else nil. A file over a mebibyte is no layer, nor is a
  project's that a link leads out of the project.
  """
  @spec subagent_cache_ttl(String.t(), String.t() | nil) :: String.t() | nil
  def subagent_cache_ttl(config_dir, cwd) do
    config_dir
    |> layers(cwd)
    |> Enum.find_value(fn settings ->
      ttl = settings["subagentPromptCacheTtl"]
      if ttl in ["5m", "1h"], do: ttl
    end)
  end

  @doc """
  The settings a session at `cwd` goes by, highest first: the organisation's managed
  policy, the ones it is launched with (`launch`), the project's and the user's. A file
  over a mebibyte is empty, and a project's that a link leads out of the project is left.
  """
  @spec layers(String.t(), String.t() | nil, map) :: [map]
  def layers(config_dir, cwd, launch \\ %{}) do
    {user, project, managed} = settings_layers(config_dir, cwd)
    files = Enum.reverse(user ++ Enum.filter(project, &in_project?(&1, cwd)))

    Enum.map(managed, &read_settings/1) ++ [launch] ++ Enum.map(files, &read_settings/1)
  end

  defp in_project?(path, cwd) do
    root = Workspace.real(repository_root(cwd) || cwd)
    Workspace.within?(root, Workspace.real(path))
  end

  @doc "Whether a decoded Claude settings map turns bypassing permissions off."
  @spec bypass_disabled_in?(term) :: boolean
  def bypass_disabled_in?(settings),
    do: match?(%{"permissions" => %{"disableBypassPermissionsMode" => "disable"}}, settings)

  @doc "Whether a decoded Claude settings map turns Auto mode off."
  @spec auto_disabled_in?(term) :: boolean
  def auto_disabled_in?(settings),
    do:
      match?(%{"disableAutoMode" => "disable"}, settings) or
        match?(%{"permissions" => %{"disableAutoMode" => "disable"}}, settings)

  defp policy(config_dir, cwd, disabled?) do
    paths =
      if config_dir,
        do: settings_paths(config_dir, cwd) ++ [Path.join(config_dir, "remote-settings.json")],
        else: List.wrap(managed_settings_path())

    Enum.reduce_while(paths, :allowed, fn path, verdict ->
      case read_policy(path, disabled?) do
        :disabled -> {:halt, :disabled}
        :unreadable -> {:cont, :unreadable}
        :allowed -> {:cont, verdict}
      end
    end)
  end

  # Reads only Claude's own settings files: fixed names under its config dir and
  # the project's root, never a path a client sent.
  defp read_policy(path, disabled?) do
    with {:ok, text} <- Paths.read_regular(path, @max_file_bytes),
         false <- String.trim(text) == "",
         {:ok, settings} when is_map(settings) <- decode_lenient(text) do
      if disabled?.(settings), do: :disabled, else: :allowed
    else
      {:error, :enoent} -> :allowed
      {:error, :enotdir} -> :allowed
      true -> :allowed
      _ -> :unreadable
    end
  end

  @doc "The repository `cwd` is in, nil outside one."
  @spec repository_root(String.t()) :: String.t() | nil
  def repository_root(cwd) do
    cwd = Path.expand(cwd)

    Stream.unfold(cwd, fn
      "/" -> nil
      dir -> {dir, Path.dirname(dir)}
    end)
    |> Enum.find(fn dir ->
      path = Path.join(dir, ".git")
      File.dir?(path) or File.regular?(path)
    end)
  end

  @doc "The managed policy's file, or nil when this system names none."
  @spec managed_settings_path() :: String.t() | nil
  def managed_settings_path do
    Application.get_env(:hal_c2, :claude_managed_settings_path) ||
      default_managed_path(Application.get_env(:hal_c2, :os_type, :os.type()))
  end

  @doc "Where the organisation's managed Claude settings live on a system."
  @spec default_managed_path(:os.type()) :: String.t() | nil
  def default_managed_path({:unix, :darwin}),
    do: "/Library/Application Support/ClaudeCode/managed-settings.json"

  def default_managed_path({:win32, _}) do
    case System.get_env("PROGRAMDATA") do
      nil -> nil
      "" -> nil
      dir -> Path.join([String.trim(dir), "ClaudeCode", "managed-settings.json"])
    end
  end

  def default_managed_path(_os), do: "/etc/claude-code/managed-settings.json"

  defp read_overrides(path) do
    with {:ok, text} <- Paths.read_regular(path, @max_file_bytes),
         {:ok, %{"skillOverrides" => overrides}} when is_map(overrides) <-
           decode_lenient(text),
         true <- Enum.all?(overrides, fn {_, value} -> value in @overrides end) do
      overrides
    else
      _ -> %{}
    end
  end

  # Claude's settings are JSON with comments and trailing commas allowed, and one
  # byte-order mark at the start. Text that is not UTF-8 is no JSON.
  @spec decode_lenient(binary) :: {:ok, term} | :error
  def decode_lenient(text) do
    with true <- String.valid?(text),
         json = text |> HalC2.TextJSON.drop_bom() |> strip_comments() |> strip_trailing_commas(),
         {:ok, value} <- JSON.decode(json) do
      {:ok, value}
    else
      _ -> :error
    end
  end

  # Comments outside strings; string literals pass through word for word.
  defp strip_comments(text), do: strip_comments(text, [])

  defp strip_comments("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp strip_comments("\"" <> rest, acc) do
    {string, rest} = take_string(rest)
    strip_comments(rest, ["\"" <> string | acc])
  end

  defp strip_comments("//" <> rest, acc) do
    strip_comments(drop_line(rest), acc)
  end

  defp strip_comments("/*" <> rest, acc) do
    strip_comments(drop_block(rest), acc)
  end

  defp strip_comments(<<char::utf8, rest::binary>>, acc),
    do: strip_comments(rest, [<<char::utf8>> | acc])

  defp take_string(text), do: take_string(text, [])

  defp take_string("", acc), do: {finish(acc), ""}
  defp take_string("\"" <> rest, acc), do: {finish(["\"" | acc]), rest}

  defp take_string("\\" <> <<char::utf8, rest::binary>>, acc),
    do: take_string(rest, [<<char::utf8>>, "\\" | acc])

  defp take_string(<<char::utf8, rest::binary>>, acc),
    do: take_string(rest, [<<char::utf8>> | acc])

  defp finish(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  # A line comment ends at a newline or a lone carriage return, whichever comes
  # first; the break itself stays as whitespace.
  defp drop_line(text) do
    case :binary.matches(text, ["\n", "\r"]) do
      [{at, _} | _] -> binary_part(text, at, byte_size(text) - at)
      [] -> ""
    end
  end

  defp drop_block(text) do
    case :binary.split(text, "*/") do
      [_block, rest] -> rest
      [_block] -> ""
    end
  end

  defp strip_trailing_commas(text), do: strip_trailing_commas(text, [])

  defp strip_trailing_commas("", acc), do: finish(acc)

  defp strip_trailing_commas("\"" <> rest, acc) do
    {string, rest} = take_string(rest)
    strip_trailing_commas(rest, ["\"" <> string | acc])
  end

  defp strip_trailing_commas(text, acc) do
    case Regex.run(~r/\A,\s*([}\]])/, text) do
      [whole, closing] ->
        rest = binary_part(text, byte_size(whole), byte_size(text) - byte_size(whole))
        strip_trailing_commas(closing <> rest, acc)

      _ ->
        <<char::utf8, rest::binary>> = text
        strip_trailing_commas(rest, [<<char::utf8>> | acc])
    end
  end

  # --- $mention dispatch --------------------------------------------------------

  # A currency sign at the start or after a space, a name with a letter in it
  # ending at a space or the end — but not an amount of money.
  @mention ~S/(^|\s)\p{Sc}(?![0-9][0-9_]*(?:[kKmMbBtT]|[eE][0-9]+)?(?:\s|$))(?=[a-zA-Z0-9:_-]*[a-zA-Z])([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?=\s|$)/

  @doc """
  Plans a message's skill dispatch: the last known `$mention` runs as Claude's
  own `/skill` command (the last text block, where Claude expands it), earlier
  known mentions are rewritten to `/name` in the leading text, and everything
  else stays as typed. `nil` when the message runs no skill.

  `skills` are `user_invocable/2`'s. Claude's Skill tool refuses an earlier skill
  only the user may invoke, so the first mention of each such skill also names
  its instructions (Upstream #19485).

  Claude sets a goal only from a prompt that opens with `/goal`, so such a message
  stays one text, with every mention rewritten where it stands (Upstream #34818).
  """
  @spec dispatch(String.t(), %{String.t() => map()}) :: {String.t() | nil, String.t()} | nil
  def dispatch(text, skills) do
    known =
      text
      |> mentions()
      |> Enum.filter(fn {_at, _length, _currency_at, name} -> Map.has_key?(skills, name) end)

    case List.last(known) do
      nil ->
        nil

      {at, length, _currency_at, name} ->
        # The mentions rewritten in place, in the text they stand in; `noted` is the skills
        # that need no instructions named.
        {mentions, noted, within} =
          if text =~ ~r/\A\s*\/goal\s/u,
            do: {known, [], text},
            else: {Enum.drop(known, -1), [name], binary_part(text, 0, at)}

        {earlier, _} =
          Enum.map_reduce(mentions, MapSet.new(noted), fn {_, _, _, m_name} = mention, noted ->
            skill = skills[m_name]

            if skill["userInvocationOnly"] == true and not MapSet.member?(noted, m_name),
              do: {{mention, skill["path"]}, MapSet.put(noted, m_name)},
              else: {{mention, nil}, noted}
          end)

        leading =
          earlier
          |> Enum.reverse()
          |> Enum.reduce(within, fn {{m_at, m_length, m_currency, m_name}, path}, acc ->
            # Right to left, so an earlier mention's offsets still hold after
            # a later one (whose currency sign may be wider than `/`) is rewritten.
            replace_mention(acc, m_at, m_length, m_currency, invoked(m_name, path))
          end)

        command = "/" <> name <> binary_part(text, at + length, byte_size(text) - at - length)
        {leading, command} = if within == text, do: {"", leading}, else: {leading, command}

        leading = String.trim_trailing(leading)
        {if(leading == "", do: nil, else: leading), String.trim(command)}
    end
  end

  defp invoked(name, nil), do: name

  defp invoked(name, path),
    do: "#{name} [The user invoked this skill. Follow the instructions at: #{path}]"

  defp replace_mention(leading, at, length, currency_at, name) do
    head = binary_part(leading, 0, currency_at)
    tail = binary_part(leading, at + length, byte_size(leading) - at - length)
    head <> "/" <> name <> tail
  end

  # {match start, match byte length, byte offset of the currency sign, name}
  defp mentions(text) do
    {:ok, pattern} = :re.compile(@mention, [:unicode, :ucp])

    case :re.run(text, pattern, [:global, {:capture, :all, :index}]) do
      {:match, matches} ->
        for [{at, length}, {_space_at, space_length}, {name_at, name_length}] <- matches do
          {at, length, at + max(space_length, 0), binary_part(text, name_at, name_length)}
        end

      _ ->
        []
    end
  end
end

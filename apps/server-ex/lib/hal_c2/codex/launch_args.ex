defmodule HalC2.Codex.LaunchArgs do
  @moduledoc """
  Codex's launch arguments as its `app-server` takes them (#3919).

  `codex exec` has `--oss`, `--local-provider` and `--profile` (`-p`); `app-server`, which
  runs HAL-C2's threads, refuses all three and ends. `app_server/2` says the same with the
  `-c` overrides both take: every other argument is kept as it is, and the overrides come
  after them.

    * `--profile NAME` becomes what Codex's `NAME.config.toml` sets, or the
      `[profiles.NAME]` of its `config.toml`, but for what the user's own overrides set:
      Codex lets those win over a profile.
    * `--oss` and `--local-provider NAME` become the provider and its model, which win
      over the user's own overrides, as in Codex.

  One that cannot be said that way is an error that names the argument. Left out, it would
  have the thread run on another model, and send a prompt meant for this machine to OpenAI.
  """

  alias HalC2.Codex.Toml

  # The options of `app-server` that take the next argument, whatever it looks like.
  @takes_value ~w(-c --config --enable --disable --forced-login-method --log-dir
                  --startup-client-info --cloud-skills-snapshot --code-mode-host --listen
                  --ws-auth --ws-token-file --ws-token-sha256 --ws-shared-secret-file
                  --ws-issuer --ws-audience --ws-max-clock-skew-seconds)

  # The model Codex runs on each local provider when none is named.
  @local_models %{"ollama" => "gpt-oss:20b", "lmstudio" => "openai/gpt-oss-20b"}

  # Settings Codex reads as paths: a file's are relative to its folder, an override's to the
  # folder Codex is started in.
  @paths [
    ~w(model_instructions_file),
    ~w(model_catalog_json),
    ~w(experimental_compact_prompt_file),
    ~w(js_repl_node_path),
    ~w(js_repl_node_module_dirs),
    ~w(sqlite_home),
    ~w(log_dir),
    ~w(agents * config_file),
    ~w(sandbox_workspace_write writable_roots),
    ~w(skills config path),
    ~w(otel * * tls *)
  ]

  # A process's arguments are readable by every user of the machine, so a setting that holds
  # a key or a token itself never becomes one. These hold them under names of the user's own
  # or a server's; every other one is known by its name (`secret_name?/1`).
  @secrets [
    ~w(mcp_servers * env),
    ~w(mcp_servers * http_headers),
    ~w(model_providers * http_headers),
    ~w(model_providers * query_params key),
    ~w(shell_environment_policy set),
    ~w(otel * * headers)
  ]

  # The names here are those of headers, and each value names an environment variable.
  @env_names [~w(mcp_servers * env_http_headers)]

  @secret_names ~w(secret token password passwd passphrase apikey api_key private_key
                   access_key credential authorization bearer cookie)

  @doc """
  `args` as `codex app-server` takes them. `home` gives the Codex home the instance runs in,
  and is asked for only when a profile or the configuration has to be read.
  """
  @spec app_server([String.t()], (-> {:ok, String.t()} | {:error, String.t()})) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def app_server(args, home) do
    with {:ok, kept, asked} <- split(args, [], %{}) do
      if asked == %{}, do: {:ok, args}, else: translate(kept, asked, home)
    end
  end

  @doc """
  What the `-c`, `--enable` and `--disable` of `args` set, as one table: a later override
  of a key replaces an earlier one's.
  """
  @spec overrides([String.t()]) :: %{String.t() => Toml.value()}
  def overrides(args) do
    {options, _rest} = Enum.split_while(args, &(&1 != "--"))
    {features, config} = options |> settings() |> Enum.split_with(&match?({:feature, _, _}, &1))

    # Codex adds the feature switches after the overrides.
    Enum.reduce(config ++ features, %{}, fn
      {:feature, name, on?}, table -> put(table, ["features", name], on?)
      {:config, path, value}, table -> put(table, path, value)
    end)
  end

  # --- reading the arguments --------------------------------------------------------------

  # The arguments without the three, and what those ask for.
  defp split(["--" | _] = rest, kept, asked), do: {:ok, {Enum.reverse(kept), rest}, asked}
  defp split([], kept, asked), do: {:ok, {Enum.reverse(kept), []}, asked}

  defp split([option, value | rest], kept, asked) when option in @takes_value,
    do: split(rest, [value, option | kept], asked)

  defp split(["--oss" | rest], kept, asked), do: split(rest, kept, Map.put(asked, :oss, "--oss"))

  defp split([option | rest], kept, asked) when option in ~w(--profile -p --local-provider) do
    case rest do
      [value | rest] when value != "" and binary_part(value, 0, 1) != "-" ->
        ask(option, value, rest, kept, asked)

      _ ->
        {:error, "the launch argument `#{option}` needs a name after it"}
    end
  end

  defp split(["--profile=" <> value | rest], kept, asked),
    do: ask("--profile", value, rest, kept, asked)

  defp split(["--local-provider=" <> value | rest], kept, asked),
    do: ask("--local-provider", value, rest, kept, asked)

  defp split(["-p" <> value | rest], kept, asked),
    do: ask("-p", String.replace_prefix(value, "=", ""), rest, kept, asked)

  defp split([arg | rest], kept, asked), do: split(rest, [arg | kept], asked)

  defp ask(option, value, rest, kept, asked) do
    name = if option == "--local-provider", do: :provider, else: :profile

    cond do
      value == "" ->
        {:error, "the launch argument `#{option}` needs a name after it"}

      is_map_key(asked, name) ->
        {:error, "the launch argument `#{option}` is given more than once: keep one of them"}

      true ->
        split(rest, kept, Map.put(asked, name, {"#{option} #{value}", value}))
    end
  end

  defp settings([option, value | rest]) when option in ~w(-c --config),
    do: setting(value) ++ settings(rest)

  defp settings([option, value | rest]) when option in ~w(--enable --disable),
    do: [{:feature, value, option == "--enable"} | settings(rest)]

  defp settings([option, _value | rest]) when option in @takes_value, do: settings(rest)
  defp settings(["--config=" <> value | rest]), do: setting(value) ++ settings(rest)
  defp settings(["--enable=" <> name | rest]), do: [{:feature, name, true} | settings(rest)]
  defp settings(["--disable=" <> name | rest]), do: [{:feature, name, false} | settings(rest)]

  defp settings(["-c" <> value | rest]) when value != "",
    do: setting(String.replace_prefix(value, "=", "")) ++ settings(rest)

  defp settings([_arg | rest]), do: settings(rest)
  defp settings([]), do: []

  # Codex splits an override at its first `=` and its key at every dot, and takes a value
  # that is no TOML as text. It refuses one with no key or no `=` itself.
  defp setting(text) do
    with [key, value] <- String.split(text, "=", parts: 2),
         key when key != "" <- String.trim(key) do
      value = String.trim(value)

      value =
        case Toml.value(value) do
          {:ok, value} -> value
          :error -> String.trim(value, "\"") |> String.trim("'")
        end

      [{:config, String.split(key, "."), value}]
    else
      _ -> []
    end
  end

  defp put(_table, [], value), do: value

  defp put(%{} = table, [key | path], value),
    do: Map.put(table, key, put(table[key], path, value))

  defp put(_scalar, path, value), do: put(%{}, path, value)

  # --- the overrides that say the same -----------------------------------------------------

  defp translate({kept, rest}, asked, home) do
    own = overrides(kept)

    with {:ok, home} <- home.(),
         {:ok, profile} <- profile(asked[:profile], home),
         {:ok, local} <- local(asked, own, profile, home) do
      # The local provider's settings come last, so they win over the profile's too.
      # No setting of Codex's has a name that needs quotes, so it ignores one that does.
      profile = Map.filter(profile, fn {key, _value} -> Toml.bare?(key) end)
      added = for {path, value} <- added(profile, own, []) ++ local, do: override(path, value)
      {:ok, kept ++ Enum.flat_map(added, &["-c", &1]) ++ rest}
    end
  end

  defp override(path, value), do: "#{Enum.join(path, ".")}=#{Toml.encode(value)}"

  # Each setting of the profile the user's own overrides (`own`) leave alone. One under a
  # name an override's key cannot hold is set with its whole table, the user's part in it.
  defp added(table, own, path) do
    if Enum.all?(Map.keys(table), &Toml.bare?/1) do
      table |> Enum.sort() |> Enum.flat_map(fn {key, value} -> added(value, own, key, path) end)
    else
      [{path, merge(table, own)}]
    end
  end

  defp added(%{} = value, own, key, path) when map_size(value) > 0 do
    case Map.get(own, key, %{}) do
      %{} = own -> added(value, own, path ++ [key])
      _set -> []
    end
  end

  defp added(value, own, key, path),
    do: if(is_map_key(own, key), do: [], else: [{path ++ [key], value}])

  defp merge(%{} = under, %{} = over), do: Map.merge(under, over, fn _, a, b -> merge(a, b) end)
  defp merge(_under, over), do: over

  # --- the profile -------------------------------------------------------------------------

  defp profile(nil, _home), do: {:ok, %{}}

  defp profile({argument, name}, home) do
    file = Path.join(home, "#{name}.config.toml")

    with {:name, true} <- {:name, Toml.bare?(name)},
         {:ok, profile} <- profile_table(file, name, home) do
      case secret(profile, []) do
        nil ->
          {:ok, absolute(profile, [], home)}

        path ->
          {:error,
           "the launch argument `#{argument}` names a profile that sets #{Enum.join(path, ".")}, which would show in this machine's process list: move it to #{Path.join(home, "config.toml")}, or name an environment variable that holds it"}
      end
    else
      {:name, false} ->
        {:error,
         "the launch argument `#{argument}` is no profile name: Codex takes letters, digits, `-` and `_`"}

      :missing ->
        {:error,
         "the launch argument `#{argument}` names a profile Codex does not have: create #{file}, or take the argument out"}

      {:unread, file, why} ->
        {:error,
         "the launch argument `#{argument}` names a profile that cannot be read: #{file} #{why}"}
    end
  end

  # The profile's own file, or the table older versions of Codex keep it in.
  defp profile_table(file, name, home) do
    with :missing <- read(file),
         {:ok, config} <- read(Path.join(home, "config.toml")) do
      case config do
        %{"profiles" => %{^name => %{} = profile}} -> {:ok, profile}
        _ -> :missing
      end
    end
  end

  # A file of the Codex home the instance's settings name.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(file) do
    with {:ok, text} <- File.read(file),
         {:ok, table} <- Toml.decode(text) do
      {:ok, table}
    else
      {:error, :enoent} -> :missing
      {:error, {:line, line}} -> {:unread, file, "is not valid TOML at line #{line}"}
      {:error, reason} -> {:unread, file, "(#{:file.format_error(reason)})"}
    end
  end

  # The path of the first setting that holds a secret, if any. One in a list has the list's.
  defp secret(%{} = table, path) do
    Enum.find_value(table, fn {key, value} ->
      path = path ++ [key]

      cond do
        matches?(path, @env_names) -> nil
        matches?(path, @secrets) and text?(value) -> path
        true -> secret(value, path)
      end
    end)
  end

  defp secret(list, path) when is_list(list), do: Enum.find_value(list, &secret(&1, path))

  defp secret(value, path) when is_binary(value) and value != "" do
    named? = secret_name?(List.last(path)) and not matches?(path, @paths)
    if named? or secret_url?(value), do: path
  end

  defp secret(_value, _path), do: nil

  # Whether any text is set in it.
  defp text?(%{} = table), do: table |> Map.values() |> text?()
  defp text?(list) when is_list(list), do: Enum.any?(list, &text?/1)
  defp text?(value), do: is_binary(value) and value != ""

  # Whether a setting's name says its text is a secret, one a later Codex adds included.
  # Those that say where one is kept (`bearer_token_env_var`, `credential_file`) end otherwise.
  defp secret_name?(name) do
    name =
      name
      |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
      |> String.replace("-", "_")
      |> String.downcase()
      |> String.trim_trailing("s")

    String.ends_with?(name, @secret_names)
  end

  # An address with a password, or with a key in its query. A web address's user name alone
  # is a token as often as a name.
  defp secret_url?(value) do
    case URI.new(value) do
      {:ok, %URI{host: host} = uri} when is_binary(host) ->
        (uri.userinfo || "") =~ ~r/:./ or
          (uri.scheme in ~w(http https) and uri.userinfo not in [nil, ""]) or
          Enum.any?(URI.query_decoder(uri.query || ""), fn {name, value} ->
            value != "" and (secret_name?(name) or name == "key")
          end)

      _ ->
        false
    end
  end

  # A path in a list has the list's own.
  defp absolute(%{} = table, path, home),
    do: Map.new(table, fn {key, value} -> {key, absolute(value, path ++ [key], home)} end)

  defp absolute(list, path, home) when is_list(list),
    do: Enum.map(list, &absolute(&1, path, home))

  defp absolute("~" <> _ = value, _path, _home), do: value

  defp absolute(value, path, home) when is_binary(value),
    do: if(matches?(path, @paths), do: Path.expand(value, home), else: value)

  defp absolute(value, _path, _home), do: value

  defp matches?(path, patterns) do
    Enum.any?(patterns, fn pattern ->
      length(pattern) == length(path) and
        Enum.zip_with(pattern, path, &(&1 in ["*", &2])) |> Enum.all?()
    end)
  end

  # --- the local provider -----------------------------------------------------------------

  defp local(asked, _own, _profile, _home)
       when not is_map_key(asked, :oss) and not is_map_key(asked, :provider),
       do: {:ok, []}

  defp local(asked, own, profile, home) do
    config =
      case read(Path.join(home, "config.toml")) do
        {:ok, config} -> config
        _ -> %{}
      end

    set = config |> merge(profile) |> merge(own)

    case asked[:provider] || {nil, set["oss_provider"]} do
      {_argument, provider} when is_binary(provider) and provider != "" ->
        model = @local_models[provider]

        # Codex shows a local model's reasoning, unless its configuration says not to.
        {:ok,
         [{["model_provider"], provider}] ++
           if(model, do: [{["model"], model}], else: []) ++
           if(is_map_key(set, "show_raw_agent_reasoning"),
             do: [],
             else: [{["show_raw_agent_reasoning"], true}]
           )}

      _ ->
        {:error,
         "the launch argument `--oss` needs a local provider: add `--local-provider ollama` or `--local-provider lmstudio` after it, or set oss_provider in #{Path.join(home, "config.toml")}"}
    end
  end
end

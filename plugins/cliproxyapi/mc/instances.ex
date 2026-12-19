defmodule HalC2Plugins.CliProxyApi.Instances do
  @moduledoc """
  Provider routing through CLIProxyAPI, as plain functions.

  Standalone instances keep the user's name, colour, enabled state and unrelated
  environment and launch arguments. Only the fields that point the provider at the
  proxy belong to the plugin. A user-deleted instance stays dismissed; one removed
  because its local provider is taken over is suspended instead, so disabling
  takeover puts it back without treating the plugin's own removal as the user's.

  Takeover routes use the host's runtime route shape. They never set Claude's
  `homePath`: the local provider keeps the user's ordinary Claude account and files.
  """

  @names ["claude", "codex"]
  @providers ~w(claude codex gemini opencode pi kimi qwen)
  @labels %{
    "claude" => "Claude via CLIProxyAPI",
    "codex" => "Codex via CLIProxyAPI",
    "gemini" => "Gemini via CLIProxyAPI",
    "opencode" => "OpenCode via CLIProxyAPI",
    "pi" => "Pi via CLIProxyAPI",
    "kimi" => "Kimi via CLIProxyAPI",
    "qwen" => "Qwen via CLIProxyAPI"
  }
  @drivers %{
    "claude" => "claudeAgent",
    "codex" => "codex",
    "gemini" => "acpRegistry",
    "opencode" => "opencode",
    "pi" => "pi",
    "kimi" => "acpRegistry",
    "qwen" => "acpRegistry"
  }
  @agents %{"gemini" => "gemini", "kimi" => "kimi", "qwen" => "qwen-code"}
  @key_variable "CLIPROXYAPI_API_KEY"

  def names, do: @names
  def providers, do: @providers
  def label(name), do: @labels[name] || name

  @doc "Names managed in standalone mode: the defaults and any explicitly added extras."
  def standalone_names(ledger) when is_map(ledger),
    do: Enum.uniq(@names ++ Enum.filter(Map.keys(ledger), &(&1 in @providers)))

  @doc "A standalone provider instance routed through the proxy."
  def desired(name, base, key, claude_home) when name in @providers do
    route = route(name, base, key)

    %{
      "driver" => @drivers[name],
      "displayName" => label(name),
      "enabled" => true,
      "environment" =>
        Enum.map(route["env"], fn {name, value} ->
          variable(name, value, sensitive?(name))
        end),
      "config" => standalone_config(name, route, claude_home)
    }
  end

  defp standalone_config("claude", _route, home), do: %{"homePath" => home}

  defp standalone_config("codex", route, _home),
    do: %{"launchArgs" => Enum.join(route["prependLaunchArgs"], " ")}

  defp standalone_config(name, _route, _home) when is_map_key(@agents, name),
    do: %{"agentId" => @agents[name]}

  defp standalone_config(_name, _route, _home), do: %{}

  @doc "The runtime route for a local provider, keyed by its provider name."
  def route(name, base, key) when name in @providers do
    base = String.trim_trailing(base, "/")

    %{
      "env" => route_env(name, base, key),
      "prependLaunchArgs" => if(name == "codex", do: codex_launch_args(base), else: []),
      "appendLaunchArgs" => [],
      "label" => "CLIProxyAPI",
      "proxyBase" => base
    }
  end

  defp route_env("claude", base, key),
    do: %{
      "ANTHROPIC_BASE_URL" => base,
      "ANTHROPIC_AUTH_TOKEN" => key,
      "ANTHROPIC_API_KEY" => ""
    }

  defp route_env("codex", _base, key), do: %{@key_variable => key}

  defp route_env(name, base, key) when name in ["opencode", "pi"],
    do: %{
      "OPENAI_BASE_URL" => base <> "/v1",
      "OPENAI_API_KEY" => key,
      "ANTHROPIC_BASE_URL" => base,
      "ANTHROPIC_AUTH_TOKEN" => key,
      "ANTHROPIC_API_KEY" => "",
      "GEMINI_API_KEY" => key,
      "GOOGLE_GEMINI_BASE_URL" => base
    }

  defp route_env("gemini", base, key),
    do: %{"GOOGLE_GEMINI_BASE_URL" => base, "GEMINI_API_KEY" => key}

  defp route_env("kimi", base, key),
    do: %{
      "KIMI_BASE_URL" => base <> "/v1",
      "KIMI_API_KEY" => key,
      "OPENAI_BASE_URL" => base <> "/v1",
      "OPENAI_API_KEY" => key
    }

  defp route_env("qwen", base, key),
    do: %{"OPENAI_BASE_URL" => base <> "/v1", "OPENAI_API_KEY" => key}

  @doc "Whether a host target is the local provider `name` that takeover routes."
  def target?(name, %{"driver" => driver, "instanceId" => id})
      when name in ["claude", "codex", "opencode", "pi"],
      do: driver == @drivers[name] and id == local_id(name)

  def target?(name, %{"driver" => "acpRegistry", "agentId" => agent})
      when name in ["gemini", "kimi", "qwen"],
      do: agent in acp_agents(name)

  def target?(_name, _target), do: false

  defp local_id("claude"), do: "claudeAgent"
  defp local_id(name), do: name

  defp acp_agents("gemini"), do: ["gemini", "gemini-cli"]
  defp acp_agents("kimi"), do: ["kimi", "kimi-cli"]
  defp acp_agents("qwen"), do: ["qwen-code", "qwen"]

  @doc "Codex's provider table as individual launch arguments."
  def codex_launch_args(base) do
    [
      "model_provider=cliproxyapi",
      "model_providers.cliproxyapi.name=CLIProxyAPI",
      "model_providers.cliproxyapi.base_url=#{String.trim_trailing(base, "/")}/v1",
      "model_providers.cliproxyapi.env_key=#{@key_variable}",
      "model_providers.cliproxyapi.wire_api=responses"
    ]
    |> Enum.flat_map(&["-c", &1])
  end

  @doc "Codex's own provider table, given on its command line as TOML values."
  def codex_args(base), do: base |> codex_launch_args() |> Enum.join(" ")

  @doc "The digest of what the plugin owns in `instance`."
  def digest(instance) do
    owned = Map.take(instance, ["driver", "environment", "config"])
    :crypto.hash(:sha256, :erlang.term_to_binary(owned)) |> Base.encode16(case: :lower)
  end

  @doc "What to do about a standalone instance."
  def decide(entry, current, desired, released?) do
    digest = digest(desired)

    case {entry, current} do
      {%{"state" => "dismissed"}, _} ->
        :keep

      {%{"state" => state, "saved" => %{} = saved}, nil}
      when state in ["suspended", "suspending"] ->
        {:put, merge(saved, desired)}

      {%{"state" => state}, nil} when state in ["suspended", "suspending"] ->
        {:put, desired}

      {%{"state" => state}, current} when state in ["suspended", "suspending"] ->
        {:put, merge(current, desired)}

      {nil, nil} ->
        {:put, desired}

      {nil, current} ->
        {:put, merge(current, desired)}

      {%{"state" => "created"}, nil} when released? ->
        {:put, desired}

      {%{"state" => "created"}, nil} ->
        :dismiss

      {%{"digest" => ^digest}, _current} ->
        :keep

      {_entry, current} ->
        {:put, merge(current, desired)}
    end
  end

  @doc "The desired routing over the user's other instance settings."
  def merge(current, desired) do
    current = current || %{}
    ours = MapSet.new(desired["environment"] || [], & &1["name"])

    theirs =
      Enum.reject(current["environment"] || [], &MapSet.member?(ours, &1["name"]))

    config = Map.merge(current["config"] || %{}, desired["config"] || %{})
    config = merge_codex_args(config, current, desired)

    current
    |> Map.merge(Map.take(desired, ["driver"]))
    |> Map.put("environment", (desired["environment"] || []) ++ theirs)
    |> Map.put("config", config)
  end

  # Only the arguments this plugin wrote are replaced. The rest of the user's string,
  # quoting included, is kept verbatim and follows the plugin's fresh `-c` pairs.
  defp merge_codex_args(config, current, %{"driver" => "codex"} = desired) do
    theirs = strip_codex_args(get_in(current, ["config", "launchArgs"]) || "")
    mine = desired["config"]["launchArgs"]
    Map.put(config, "launchArgs", Enum.join([mine, theirs], " ") |> String.trim())
  end

  defp merge_codex_args(config, _current, _desired), do: config

  defp strip_codex_args(args) do
    args
    |> String.replace(
      ~r/(?:^|\s)-c\s+(?:model_provider=cliproxyapi|model_providers\.cliproxyapi\.[^\s]+)(?=\s|$)/,
      " "
    )
    |> String.trim()
  end

  defp variable(name, value, sensitive),
    do: %{"name" => name, "value" => value, "sensitive" => sensitive}

  defp sensitive?("ANTHROPIC_API_KEY"), do: false

  defp sensitive?(name),
    do: name == @key_variable or String.ends_with?(name, ["_API_KEY", "_AUTH_TOKEN"])
end

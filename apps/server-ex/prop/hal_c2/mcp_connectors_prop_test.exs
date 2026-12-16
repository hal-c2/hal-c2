defmodule HalC2.McpConnectorsPropTest do
  @moduledoc """
  One MCP connector's sensitive env value (`HalC2.Mcp.Connectors`) against a
  model of the secret store, through the real `HalC2.Settings` writes a
  client makes: type a token, save the redacted document back, clear it,
  make it plain, or remove the connector, and any of those refused because
  settings.json cannot be written. Whatever happens, the document never holds
  the token while it is sensitive, and the connector a session gets reads the
  stored token back: a refused save changes no secret.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Mcp.Connectors
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @tokens ["tok-1", "tok 2"]

  property "a connector's sensitive values live in the secret store and read back",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("mcp-connectors")
            HalC2.Prop.start_services([Settings])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # present: the connector is in the document. token: the value a session
  # must read (nil when absent or cleared). sensitive: the entry is sealed,
  # so the document itself must never contain the token.
  def initial_state, do: %{present: false, token: nil, sensitive: true}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :save, [edit()]}},
      {1, {:call, __MODULE__, :refused_save, [edit()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp edit,
    do:
      oneof([
        :as_read,
        {:type, oneof(@tokens)},
        :blank,
        {:plain, oneof(@tokens)},
        :remove
      ])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :restart, []}), do: state
  def next_state(state, _result, {:call, _, :refused_save, [_edit]}), do: state
  def next_state(state, _result, {:call, _, :save, [:as_read]}), do: state

  def next_state(_state, _result, {:call, _, :save, [{:type, token}]}),
    do: %{present: true, token: token, sensitive: true}

  def next_state(_state, _result, {:call, _, :save, [:blank]}),
    do: %{present: true, token: nil, sensitive: true}

  def next_state(_state, _result, {:call, _, :save, [{:plain, token}]}),
    do: %{present: true, token: token, sensitive: false}

  def next_state(_state, _result, {:call, _, :save, [:remove]}),
    do: %{present: false, token: nil, sensitive: true}

  def postcondition(_state, {:call, _, :refused_save, _}, result) when result != :refused,
    do: false

  def postcondition(state, call, _result) do
    state = next_state(state, nil, call)
    {settings, _version} = Settings.get()

    document =
      case File.read(Path.join(HalC2.Paths.config_dir(), "settings.json")) do
        {:ok, text} -> text
        _ -> ""
      end

    sealed_clean =
      not state.sensitive or state.token == nil or
        not String.contains?(document, state.token)

    reads_back =
      case {state.present, Connectors.enabled(settings)} do
        {false, []} ->
          true

        {true, [connector]} ->
          List.keyfind(connector.env, "TOKEN", 0) == {"TOKEN", state.token || ""}

        _ ->
          false
      end

    sealed_clean and reads_back
  end

  # --- commands ---------------------------------------------------------------

  # A client's save: the document it read, with the connector edited.
  def save(edit) do
    {:ok, _} = put(edit)
    :ok
  end

  # The same save while settings.json's directory cannot be written to.
  def refused_save(edit) do
    config = HalC2.Paths.config_dir()
    File.mkdir_p!(config)
    File.chmod!(config, 0o500)

    try do
      case put(edit) do
        {:error, _} -> :refused
        other -> other
      end
    after
      File.chmod!(config, 0o700)
    end
  end

  defp put(edit) do
    {settings, version} = Settings.get()

    connectors =
      case edit do
        :as_read -> settings["mcpConnectors"] || []
        :remove -> []
        {:type, token} -> [connector(%{"value" => token})]
        :blank -> [connector(%{"value" => ""})]
        {:plain, token} -> [connector(%{"value" => token}, sensitive: false)]
      end

    Settings.put(Map.put(settings, "mcpConnectors", connectors), version)
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    :ok
  end

  defp connector(entry, opts \\ []) do
    entry =
      if Keyword.get(opts, :sensitive, true),
        do: Map.put_new(entry, "sensitive", true),
        else: entry

    %{
      "id" => "c1",
      "name" => "github",
      "transport" => "stdio",
      "command" => "github-mcp",
      "env" => [Map.put_new(entry, "name", "TOKEN")]
    }
  end
end

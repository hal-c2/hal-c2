defmodule HalC2.ProviderSecretsPropTest do
  @moduledoc """
  One provider instance's sensitive variable and one OpenCode server
  password (`HalC2.ProviderSecrets`) against a model of the secret files,
  through the real `HalC2.Settings` writes a client makes: type both, save
  the redacted document back, add an empty row of the variable's name, clear
  them, make the variable plain, or drop them, and any of those refused because settings.json cannot be written.
  Whatever happens, the document holds neither while it redacts them, and
  both read back as the model says: a refused save changes no secret
  (hal-c2/hal-c2#1905).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderSecrets
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @tokens ["sk-1", "sk 2"]
  @instance "inst"

  property "provider secrets live in the secret files and read back",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("provider-secrets")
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

  # present: the instance and the OpenCode provider settings are in the
  # document. token/password: what must read back (nil when absent or
  # cleared). sensitive: the variable is sealed, so the document itself
  # must never contain its value; a password is always sealed.
  def initial_state, do: %{present: false, token: nil, sensitive: true, password: nil}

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
        :duplicate,
        {:type, oneof(@tokens)},
        :blank,
        {:plain, oneof(@tokens)},
        :remove
      ])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :restart, []}), do: state
  def next_state(state, _result, {:call, _, :refused_save, [_edit]}), do: state
  def next_state(state, _result, {:call, _, :save, [:as_read]}), do: state
  def next_state(state, _result, {:call, _, :save, [:duplicate]}), do: state

  def next_state(_state, _result, {:call, _, :save, [{:type, token}]}),
    do: %{present: true, token: token, sensitive: true, password: "pw-" <> token}

  def next_state(_state, _result, {:call, _, :save, [:blank]}),
    do: %{present: true, token: nil, sensitive: true, password: nil}

  def next_state(_state, _result, {:call, _, :save, [{:plain, token}]}),
    do: %{present: true, token: token, sensitive: false, password: "pw-" <> token}

  def next_state(_state, _result, {:call, _, :save, [:remove]}),
    do: %{present: false, token: nil, sensitive: true, password: nil}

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
      (not state.sensitive or state.token == nil or
         not String.contains?(document, state.token)) and
        (state.password == nil or not String.contains?(document, state.password))

    env = if state.present, do: Settings.instance_env(@instance), else: %{}
    token_reads = (env["TOKEN"] || "") == (state.token || "")

    held = get_in(settings, ["providers", "opencode", "serverPassword"])

    password_reads =
      ProviderSecrets.setting({:provider, "opencode"}, "serverPassword", held) == state.password

    sealed_clean and token_reads and password_reads
  end

  # --- commands ---------------------------------------------------------------

  # A client's save: the document it read, with the instance and the
  # OpenCode provider settings edited.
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

    settings =
      case edit do
        :as_read ->
          settings

        # An empty row of a name another row holds changes nothing.
        :duplicate ->
          if settings["providerInstances"][@instance],
            do:
              update_in(
                settings,
                ["providerInstances", @instance, "environment"],
                &(&1 ++ [%{"name" => "TOKEN", "value" => "", "sensitive" => true}])
              ),
            else: settings

        :remove ->
          settings |> Map.delete("providerInstances") |> Map.delete("providers")

        {:type, token} ->
          put_both(settings, %{"name" => "TOKEN", "value" => token, "sensitive" => true}, token)

        :blank ->
          put_both(settings, %{"name" => "TOKEN", "value" => "", "sensitive" => true}, nil)

        {:plain, token} ->
          put_both(settings, %{"name" => "TOKEN", "value" => token}, token)
      end

    Settings.put(settings, version)
  end

  defp put_both(settings, variable, token) do
    password = if token, do: %{"serverPassword" => "pw-" <> token}, else: %{}

    settings
    |> Map.put("providerInstances", %{
      @instance => %{"driver" => "claudeAgent", "environment" => [variable]}
    })
    |> Map.put("providers", %{"opencode" => password})
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    :ok
  end
end

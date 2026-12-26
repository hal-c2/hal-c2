defmodule HalC2.ProviderSecretsPropTest do
  @moduledoc """
  One provider instance's sensitive variable and one OpenCode server
  password (`HalC2.ProviderSecrets`) against a model of the secret files,
  through the real `HalC2.Settings` writes a client makes: type both, save
  the redacted document back, clear them, make the variable plain, or drop
  them, and any of those refused because settings.json cannot be written.
  Whatever happens, the document holds neither while it redacts them, and
  both read back as the model says: a refused save changes no secret
  (hal-c2/hal-c2#1905).

  Beside them is an instance's own setting that only its provider's plugin says is a
  secret, while that plugin comes, goes and changes its mind, and while the secret store
  takes no change: a secret cannot be stored then, nor deleted. A save that would need
  either is refused, one that would not is not; a setting that turned out to be a secret
  is stored by the next try that can. A secret is never in the document once a try or a
  save succeeded, never in what a client is sent, and a client that writes back what it
  read changes no value.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderSecrets
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @tokens ["sk-1", "sk 2"]
  @phrases ["ph-1", "ph 2"]
  @instance "inst"
  @work "work"

  encode = &Base.url_encode64(&1, padding: false)

  # The files of the three secrets.
  @secret_files [
    "provider-env-#{encode.(@instance)}-#{encode.("TOKEN")}.bin",
    "server-password-#{encode.("provider-opencode")}.bin",
    "provider-setting-#{encode.("instance-" <> @work)}.#{encode.("phrase")}.bin"
  ]

  defmodule Secret do
    @moduledoc false
    def manifest, do: HalC2.ProviderSecretsPropTest.acme("secret")
  end

  defmodule Plain do
    @moduledoc false
    def manifest, do: HalC2.ProviderSecretsPropTest.acme("text")
  end

  # The plugin of the "acme" provider, whose name for the setting does not tell.
  def acme(type) do
    fields = [%{key: "phrase", type: type}]
    %{id: "acme", provider: %{driver: "acme", instance_settings: fields}}
  end

  property "provider secrets live in the secret files and read back",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("provider-secrets")
            HalC2.Prop.put_env(:bundled_plugins, [])
            # A try comes only with a command.
            HalC2.Prop.put_env(:seal_retry_ms, {3_600_000, 3_600_000})
            HalC2.Prop.start_services([Settings])
            {history, state, result} = run_commands(__MODULE__, cmds)
            store(:open)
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
  #
  # phrase: what the setting must read back as, and held: whether it is in the secret
  # store or in the document as :text. plugin: what describes it now, as a :secret or
  # :plain, or nil. store: whether the secret store takes changes. retry: the MC has a
  # try to come.
  def initial_state do
    %{
      present: false,
      token: nil,
      sensitive: true,
      password: nil,
      phrase: nil,
      held: :store,
      plugin: nil,
      store: :open,
      retry: false
    }
  end

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :save, [edit()]}},
      {5, {:call, __MODULE__, :save, [{:phrase, phrase_edit()}]}},
      {3, {:call, __MODULE__, :write_back, [between()]}},
      {4, {:call, __MODULE__, :plugin, [plugin()]}},
      {4, {:call, __MODULE__, :store, [store()]}},
      {3, {:call, __MODULE__, :retry, []}},
      {1, {:call, __MODULE__, :refused_save, [oneof([edit(), {:phrase, phrase_edit()}])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp phrase_edit, do: oneof([{:type, oneof(@phrases)}, :blank, :drop, :remove])
  defp plugin, do: oneof([:secret, :secret, :plain, nil])
  defp store, do: oneof([:open, :shut])

  # What happens between a client's read and its write.
  defp between, do: oneof([:nothing, {:plugin, plugin()}, {:store, store()}])

  defp edit,
    do:
      oneof([
        :as_read,
        {:type, oneof(@tokens)},
        :blank,
        {:plain, oneof(@tokens)},
        :remove
      ])

  # A start that has a secret to store and cannot fails, as it always has.
  def precondition(state, {:call, _, :restart, []}),
    do: state.store == :open or sealed(state) == state

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: state |> outcome(call) |> elem(1)

  # What a command answers, and the state it leaves.
  defp outcome(state, {:call, _, :store, [store]}), do: {:ok, %{state | store: store}}
  defp outcome(state, {:call, _, :refused_save, [_edit]}), do: {:refused, state}

  defp outcome(state, {:call, _, :restart, []}),
    do: {:ok, %{sealed(state) | retry: false}}

  defp outcome(state, {:call, _, :plugin, [plugin]}), do: try_seal(%{state | plugin: plugin})
  defp outcome(state, {:call, _, :retry, []}), do: try_seal(state)
  defp outcome(state, {:call, _, :save, [edit]}), do: saved(state, sealed(edited(state, edit)))

  defp outcome(state, {:call, _, :write_back, [between]}) do
    now =
      case between do
        :nothing -> state
        {:plugin, plugin} -> %{state | plugin: plugin}
        {:store, store} -> %{state | store: store}
      end

    # The client was shown a mark for it, which nothing now says is no secret.
    marked? = state.plugin == :secret and now.plugin == nil and now.phrase != nil
    saved(now, if(marked?, do: %{now | held: :store}, else: sealed(now)))
  end

  # A save is refused when the secret store must change and cannot.
  defp saved(before, next) do
    if before.store == :shut and stored(before) != stored(next),
      do: {:refused, before},
      else: {:ok, next}
  end

  # A try says whether it changed anything, and leaves another to come if it failed.
  defp try_seal(state) do
    case saved(state, sealed(state)) do
      {:refused, state} -> {:unchanged, %{state | retry: true}}
      {:ok, ^state} -> {:unchanged, %{state | retry: false}}
      {:ok, next} -> {:changed, %{next | retry: false}}
    end
  end

  # The setting in the secret store, if its provider now says it goes there.
  defp sealed(%{plugin: :secret} = state), do: %{state | held: :store}
  defp sealed(state), do: state

  # The values the secret store holds.
  defp stored(state) do
    {if(state.sensitive, do: state.token), state.password,
     if(state.held == :store, do: state.phrase)}
  end

  defp edited(state, :as_read), do: state

  defp edited(state, {:type, token}),
    do: %{state | present: true, token: token, sensitive: true, password: "pw-" <> token}

  defp edited(state, :blank),
    do: %{state | present: true, token: nil, sensitive: true, password: nil}

  defp edited(state, {:plain, token}),
    do: %{state | present: true, token: token, sensitive: false, password: "pw-" <> token}

  defp edited(state, :remove),
    do: %{state | present: false, token: nil, sensitive: true, password: nil}

  # One in the secret store stays there whatever replaces it, unless its provider says it
  # is no secret; one that never was is text until its provider says it is.
  defp edited(state, {:phrase, {:type, phrase}}) do
    secret? = state.phrase != nil and state.held == :store and state.plugin != :plain
    %{state | phrase: phrase, held: if(secret?, do: :store, else: :text)}
  end

  defp edited(state, {:phrase, _gone}), do: %{state | phrase: nil, held: :store}

  def postcondition(state, call, result) do
    {answer, state} = outcome(state, call)

    checks = [
      answer: result == answer,
      document: hidden?(document(), secrets(state, :document)),
      client_view: Enum.all?(client_views(), &hidden?(&1, secrets(state, :client))),
      token: (env(state)["TOKEN"] || "") == (state.token || ""),
      password: password() == state.password,
      phrase: Settings.instance_setting(@work, "phrase") == state.phrase,
      retry: Map.has_key?(:sys.get_state(Settings), :seal_retry) == state.retry
    ]

    case for {name, false} <- checks, do: name do
      [] ->
        true

      failed ->
        IO.puts(
          "#{inspect(call)} answered #{inspect(result)}, not as the model: " <> inspect(failed)
        )

        false
    end
  end

  # The values that must not be in the document, or in what a client is sent. Text the
  # document still holds is kept from a client from when its provider says it is a secret.
  defp secrets(state, where) do
    phrase? = state.held == :store or (where == :client and state.plugin == :secret)

    [if(state.sensitive, do: state.token), state.password, if(phrase?, do: state.phrase)]
    |> Enum.reject(&is_nil/1)
  end

  defp hidden?(text, secrets), do: not Enum.any?(secrets, &String.contains?(text, &1))

  defp document do
    case File.read(Path.join(HalC2.Paths.config_dir(), "settings.json")) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  # What a client reads, and what one that follows the settings is sent.
  defp client_views do
    {read, _version} = client_read()
    Enum.map([read, HalC2.SecretProviders.client_view(Settings.settings())], &JSON.encode!/1)
  end

  defp env(state), do: if(state.present, do: Settings.instance_env(@instance), else: %{})

  defp password do
    held = get_in(Settings.settings(), ["providers", "opencode", "serverPassword"])
    ProviderSecrets.setting({:provider, "opencode"}, "serverPassword", held)
  end

  # --- commands ---------------------------------------------------------------

  # A save of the document the MC holds, with the instance and the OpenCode provider
  # settings edited, or the other instance's own setting.
  def save(edit) do
    shut()
    edit |> put() |> answer()
  end

  # A client's save of what it read, unedited.
  def write_back(between) do
    shut()
    {settings, version} = client_read()

    case between do
      :nothing -> :ok
      # The MC has not looked at its settings again yet.
      {:plugin, plugin} -> describe(plugin)
      {:store, store} -> store(store)
    end

    "hal-c2.writeSettings"
    |> HalC2.Rpc.handle(%{"settings" => settings, "version" => version})
    |> answer()
  end

  # No message says what the secret was.
  defp answer({:ok, _}), do: :ok

  defp answer({:error, error}),
    do: if(hidden?(inspect(error), ["sk-1", "sk 2" | @phrases]), do: :refused, else: error)

  defp client_read do
    {:ok, %{"settings" => settings, "version" => version}} =
      HalC2.Rpc.handle("hal-c2.readSettings", %{})

    {settings, version}
  end

  # The plugin comes, goes or changes, and the plugin host tells the settings.
  def plugin(plugin) do
    describe(plugin)
    changed(&Settings.seal_provider_settings/0)
  end

  defp describe(plugin) do
    module = %{secret: Secret, plain: Plain}[plugin]
    Application.put_env(:hal_c2, :bundled_plugins, List.wrap(module))
  end

  # The time of the next try comes.
  def retry, do: changed(fn -> send(Settings, :seal_provider_settings) end)

  defp changed(try_seal) do
    shut()
    {_, before} = Settings.get()
    try_seal.()
    :sys.get_state(Settings)
    if elem(Settings.get(), 1) == before, do: :unchanged, else: :changed
  end

  # A store that is shut can be read, and nothing in it written or deleted.
  def store(store) do
    Process.put(:shut, store == :shut)
    shut()
  end

  # A write opens the folder again before it fails, so a command starts with this. A
  # folder where a secret is written before it is moved into place keeps it from being.
  defp shut do
    secrets = Path.join(HalC2.Paths.data_dir(), "secrets")
    File.mkdir_p!(secrets)
    File.chmod!(secrets, 0o700)

    for name <- @secret_files, dir = Path.join(secrets, name <> ".tmp") do
      if Process.get(:shut), do: File.mkdir_p!(dir), else: File.rm_rf!(dir)
    end

    if Process.get(:shut), do: File.chmod!(secrets, 0o500)
    :ok
  end

  # The same save while settings.json's directory cannot be written to.
  def refused_save(edit) do
    shut()
    config = HalC2.Paths.config_dir()
    File.mkdir_p!(config)
    File.chmod!(config, 0o500)

    try do
      edit |> put() |> answer()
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

        :remove ->
          settings |> put_instance(@instance, nil) |> Map.delete("providers")

        {:type, token} ->
          put_both(settings, %{"name" => "TOKEN", "value" => token, "sensitive" => true}, token)

        :blank ->
          put_both(settings, %{"name" => "TOKEN", "value" => "", "sensitive" => true}, nil)

        {:plain, token} ->
          put_both(settings, %{"name" => "TOKEN", "value" => token}, token)

        {:phrase, edit} ->
          config =
            case edit do
              {:type, phrase} -> %{"phrase" => phrase}
              :blank -> %{"phrase" => ""}
              _ -> %{}
            end

          work = %{"driver" => "acme", "config" => Map.put(config, "region", "eu")}
          put_instance(settings, @work, if(edit != :remove, do: work))
      end

    Settings.put(settings, version)
  end

  defp put_both(settings, variable, token) do
    password = if token, do: %{"serverPassword" => "pw-" <> token}, else: %{}

    settings
    |> put_instance(@instance, %{"driver" => "claudeAgent", "environment" => [variable]})
    |> Map.put("providers", %{"opencode" => password})
  end

  defp put_instance(settings, id, instance) do
    instances = Map.delete(settings["providerInstances"] || %{}, id)
    instances = if instance, do: Map.put(instances, id, instance), else: instances
    Map.put(settings, "providerInstances", instances)
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    :ok
  end
end

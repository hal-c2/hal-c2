defmodule HalC2.ProviderSecretsPropTest do
  @moduledoc """
  One provider instance's sensitive variable and one OpenCode server
  password (`HalC2.ProviderSecrets`) against a model of the secret files,
  through the real `HalC2.Settings` writes a client makes: type both, save
  the redacted document back, add an empty row of the variable's name, clear
  them, make the variable plain, drop them, or mark every one of them as
  stored, by a client or by hand, and any of those refused because
  settings.json cannot be written. Whatever happens,
  the document holds neither while it redacts them, and both read back as the
  model says: a refused save changes no secret (hal-c2/hal-c2#1905), and a
  mark where the settings held none is an empty one, whatever file is left.

  Beside them is an instance's own setting that only its provider's plugin says is a
  secret, while that plugin comes, goes and changes its mind, and while the secret store
  takes no change: a secret cannot be stored then, nor deleted. A save that would need to
  store one is refused, and no other is: one that could not be deleted goes with the next
  try that can, as a setting that turned out to be a secret is stored by it. A secret is
  never in the document once a try or a save succeeded, never in what a client is sent, and
  a client that writes back what it read changes no value.

  A save can also meet one or two failures of the store, at any of its steps, or the MC can
  stop there. Once the store works again, a try or a start is enough: every secret is the
  one the document on disk is of, and no other file is left (`broken_save/3`).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderSecrets
  alias HalC2.Settings

  @moduletag timeout: :infinity, capture_log: true

  @tokens ["sk-1", "sk 2"]
  @phrases ["ph-1", "ph 2"]
  @instance "inst"
  @work "work"

  encode = &Base.url_encode64(&1, padding: false)

  # The files of the three secrets.
  @secret_files %{
    token: "provider-env-#{encode.(@instance)}-#{encode.("TOKEN")}.bin",
    password: "server-password-#{encode.("provider-opencode")}.bin",
    phrase: "provider-setting-#{encode.("instance-" <> @work)}.#{encode.("phrase")}.bin"
  }

  # The steps of a save, as the store's hook and the document's (`:stored` before it is
  # written, `:written` and `:published` after) name them.
  @store_steps [:read, :move_aside, :write, :put_back, :delete, :empty]
  @marker "••••••"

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
            HalC2.Prop.put_env(:provider_secrets_hook, nil)
            HalC2.Prop.put_env(:host_tokens_hook, nil)
            # Until an MC has had a document, no settings say what a mark in the first means.
            File.mkdir_p!(HalC2.Paths.config_dir())
            File.write!(document_path(), "{}")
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
  #
  # phrase: what the setting must read back as, and held: whether it is in the secret
  # store or in the document as :text. plugin: what describes it now, as a :secret or
  # :plain, or nil. store: whether the secret store takes changes. left: the secrets no
  # longer named whose file is still there. retry: the MC has a try to come.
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
      left: [],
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
      {1, {:call, __MODULE__, :refused_save, [any_edit()]}},
      {2, {:call, __MODULE__, :hand_marked, []}},
      {5, {:call, __MODULE__, :broken_save, [any_edit(), faults(), oneof([:retry, :restart])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp any_edit, do: oneof([edit(), {:phrase, phrase_edit()}])
  defp phrase_edit, do: oneof([{:type, oneof(@phrases)}, :blank, :drop, :remove])
  defp plugin, do: oneof([:secret, :secret, :plain, nil])
  defp store, do: oneof([:open, :shut])

  # What happens between a client's read and its write.
  defp between, do: oneof([:nothing, {:plugin, plugin()}, {:store, store()}])

  defp edit,
    do:
      oneof([
        :as_read,
        :marked,
        :duplicate,
        {:type, oneof(@tokens)},
        :blank,
        {:plain, oneof(@tokens)},
        :remove
      ])

  # One failure or two, each from the step's first or second time on, or the MC stops there.
  defp faults, do: oneof([[fault()], [fault(), fault()]])

  defp fault do
    oneof([
      {oneof([:stored | @store_steps]), oneof([0, 1]), :fail},
      {oneof([:stored, :written, :published | @store_steps]), oneof([0, 1]), :stop}
    ])
  end

  # A start that has a secret to store and cannot fails, as it always has.
  def precondition(state, {:call, _, :restart, []}),
    do: state.store == :open or sealed(state) == state

  # A hand edit is not taken up until its secrets can be stored.
  def precondition(state, {:call, _, :hand_marked, []}),
    do: state.store == :open or writes(state, sealed(edited(state, :marked))) == []

  def precondition(state, {:call, _, :broken_save, _}), do: state.store == :open

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: state |> outcome(call) |> elem(1)

  # What a command answers, and the state it leaves.
  defp outcome(state, {:call, _, :store, [store]}), do: {:ok, %{state | store: store}}

  # What a refused save wrote, and could take out again, leaves no older file there.
  defp outcome(state, {:call, _, :refused_save, [edit]}) do
    gone = if state.store == :open, do: writes(state, sealed(edited(state, edit))), else: []
    {:refused, %{state | left: state.left -- gone, retry: true}}
  end

  defp outcome(state, {:call, _, :restart, []}) do
    left = if state.store == :open, do: [], else: state.left
    {:ok, %{sealed(state) | left: left, retry: left != []}}
  end

  defp outcome(state, {:call, _, :hand_marked, []}),
    do: saved(state, sealed(edited(state, :marked)))

  # It ends with the same save made again, after the store was mended: what it answers is
  # `recovered/3`'s to check.
  defp outcome(state, {:call, _, :broken_save, [edit, _faults, _by]}),
    do: {:any, %{sealed(edited(state, edit)) | left: [], retry: false}}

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

  # A save is refused when it has a secret to store and cannot. One it only has to delete
  # stays for the next try.
  defp saved(%{store: :open} = before, next), do: {:ok, %{next | left: [], retry: before.retry}}

  defp saved(before, next) do
    if writes(before, next) == [] do
      gone = for {name, value} <- stored(before), value && !stored(next)[name], do: name
      left = Enum.uniq(before.left ++ gone)
      {:ok, %{next | left: left, retry: before.retry or left != []}}
    else
      {:refused, %{before | retry: true}}
    end
  end

  # The secrets `next` has that are not in the store as `before` leaves it.
  defp writes(before, next),
    do: for({name, value} <- stored(next), value && value != stored(before)[name], do: name)

  # A try says whether it changed anything, and leaves another to come if anything is left.
  defp try_seal(state) do
    sealed = sealed(state)

    case saved(state, sealed) do
      {:refused, state} -> {:unchanged, state}
      {:ok, next} when sealed == state -> {:unchanged, %{next | retry: next.left != []}}
      {:ok, next} -> {:changed, %{next | retry: next.left != []}}
    end
  end

  # The setting in the secret store, if its provider now says it goes there.
  defp sealed(%{plugin: :secret} = state), do: %{state | held: :store}
  defp sealed(state), do: state

  # The values the secret store holds.
  defp stored(state) do
    %{
      token: if(state.sensitive, do: state.token),
      password: state.password,
      phrase: if(state.held == :store, do: state.phrase)
    }
  end

  # The files it holds them in.
  defp files(state) do
    kept = for {name, value} <- stored(state), value, do: name
    Enum.sort(for name <- Enum.uniq(kept ++ state.left), do: @secret_files[name])
  end

  # An empty row of a name another row holds changes nothing.
  defp edited(state, edit) when edit in [:as_read, :duplicate], do: state

  # Each is what it was. Text a mark stands for goes to the store, unless its provider says
  # it is no secret.
  defp edited(state, :marked) do
    held = if state.plugin == :plain, do: state.held, else: :store
    %{state | present: true, sensitive: true, held: held}
  end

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

  def postcondition(before, call, result) do
    {answer, state} = outcome(before, call)

    checks = [
      answer: if(answer == :any, do: recovered(before, call, result), else: result == answer),
      document: hidden?(document(), secrets(state, :document)),
      client_view: Enum.all?(client_views(), &hidden?(&1, secrets(state, :client))),
      token: (env(state)["TOKEN"] || "") == (state.token || ""),
      password: password() == state.password,
      phrase: Settings.instance_setting(@work, "phrase") == state.phrase,
      marks: marks() == Enum.sort(for {name, value} <- stored(state), value, do: name),
      files: secret_files() == files(state),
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

  # What a save that met `faults` answered, whether the document on disk is its own, and what
  # the MC had once the store worked again: all of that document's, and nothing else.
  defp recovered(before, {:call, _, _, [edit, faults, _by]}, {answer, written?, values, files}) do
    next = sealed(edited(before, edit))

    # Text that a save was moving to the store may be there already, and stays there.
    moved = if edit == :marked, do: [%{before | held: next.held}], else: []
    had = for state <- if(written?, do: [next], else: [before | moved]), do: sealed(state)
    failing = for {step, _from, :fail} <- faults, do: step

    # Only what must be stored, or the document, can refuse one.
    to_store = if :read in failing, do: Map.values(stored(next)), else: writes(before, next)

    may_refuse? =
      :stored in failing or
        (Enum.any?(to_store) and Enum.any?([:move_aside, :write], &(&1 in failing)))

    must_refuse? =
      Enum.any?(faults, &match?({:stored, 0, :fail}, &1)) or
        (writes(before, next) != [] and Enum.any?(faults, &match?({:write, 0, :fail}, &1)))

    answered? =
      case answer do
        :ok -> written? and not must_refuse?
        :refused -> not written? and may_refuse?
        :stopped -> Enum.any?(faults, &match?({_step, _from, :stop}, &1))
        _ -> false
      end

    answered? and
      Enum.any?(had, fn is ->
        values == {is.token || "", is.password, is.phrase} and files == files(%{is | left: []})
      end)
  end

  # The secrets the settings say are stored.
  defp marks do
    settings = Settings.settings()
    variables = get_in(settings, ["providerInstances", @instance, "environment"]) || []

    [
      password: get_in(settings, ["providers", "opencode", "serverPassword"]) == @marker,
      phrase: get_in(settings, ["providerInstances", @work, "config", "phrase"]) == @marker,
      token: Enum.any?(variables, &(&1["valueRedacted"] == true))
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Keyword.keys()
    |> Enum.sort()
  end

  defp secret_files do
    case File.ls(Path.join(HalC2.Paths.data_dir(), "secrets")) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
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
    case File.read(document_path()) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  defp document_path, do: Path.join(HalC2.Paths.config_dir(), "settings.json")

  # What a client reads, and what one that follows the settings is sent.
  defp client_views do
    {read, _version} = client_read()
    Enum.map([read, HalC2.SecretProviders.client_view(Settings.settings())], &JSON.encode!/1)
  end

  defp env(state), do: if(state.present, do: Settings.instance_env(@instance), else: %{})
  defp token, do: Settings.instance_env(@instance)["TOKEN"] || ""

  defp password do
    held = get_in(Settings.settings(), ["providers", "opencode", "serverPassword"])
    ProviderSecrets.setting({:provider, "opencode"}, "serverPassword", held)
  end

  # --- commands ---------------------------------------------------------------

  # A save of the document the MC holds, with the instance and the OpenCode provider
  # settings edited, or the other instance's own setting.
  def save(edit), do: edit |> put() |> answer()

  # A client's save of what it read, unedited.
  def write_back(between) do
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
    {_, before} = Settings.get()
    try_seal.()
    :sys.get_state(Settings)
    if elem(Settings.get(), 1) == before, do: :unchanged, else: :changed
  end

  # A store that is shut can be read, and nothing in it written, moved or deleted.
  def store(store) do
    hook = if store == :shut, do: {__MODULE__, :shut, []}
    Application.put_env(:hal_c2, :provider_secrets_hook, hook)
  end

  def shut(step, _path) when step in [:read, :empty], do: :ok
  def shut(step, path), do: failed(step, path)

  # A file that is not there is not one that cannot be deleted.
  defp failed(:delete, path), do: if(File.exists?(path), do: {:error, :eacces}, else: :ok)
  defp failed(_step, _path), do: {:error, :eacces}

  # settings.json edited by hand to say every secret is stored, as the MC's next look at it
  # finds it.
  def hand_marked do
    {settings, before} = Settings.get()
    # Never a text it had.
    settings = Map.put(edited_document(settings, :marked), "byHand", System.unique_integer())
    File.mkdir_p!(HalC2.Paths.config_dir())
    File.write!(document_path(), JSON.encode!(settings))
    send(Settings, :check)
    :sys.get_state(Settings)
    if elem(Settings.get(), 1) == before, do: :unchanged, else: :ok
  end

  # A save that meets `faults`. Once the store works again the MC tries by itself, or starts
  # again, and then the same save is made. Answers what the first did, whether the document
  # is the one it wrote, and what the MC had before the second (`recovered/3`).
  def broken_save(edit, faults, by) do
    seen = :counters.new(length(faults), [])
    hook = {__MODULE__, :meet, [self(), Enum.with_index(faults, 1), seen]}
    for key <- [:provider_secrets_hook, :host_tokens_hook], do: put_hook(key, hook)
    before = inode()
    test = self()
    {client, down} = spawn_monitor(fn -> send(test, {:answer, edit |> put() |> answer()}) end)

    answer =
      receive do
        {:answer, answer} -> answer
        :stopped -> :stopped
        {:DOWN, ^down, _, _, reason} -> reason
      after
        60_000 -> :no_answer
      end

    Process.exit(client, :kill)
    Process.demonitor(down, [:flush])
    written? = inode() != before

    if by == :restart or answer == :stopped do
      HalC2.Prop.restart_service(Settings, &mend/0)
    else
      mend()
      retry()
    end

    had = {token(), password(), Settings.instance_setting(@work, "phrase")}
    result = {answer, written?, had, secret_files()}
    :ok = save(edit)
    result
  end

  defp mend,
    do: for(key <- [:provider_secrets_hook, :host_tokens_hook], do: put_hook(key, nil))

  defp put_hook(key, hook), do: Application.put_env(:hal_c2, key, hook)

  # The document is always another file once one was written: it is moved over the old one.
  defp inode do
    with {:ok, %{inode: inode}} <- File.stat(document_path()), do: inode
  end

  # The hook of both: fails the step, or stays there until the MC is stopped.
  def meet(test, faults, seen, step, path \\ nil) do
    met =
      for {{^step, from, how}, at} <- faults, self() == Process.whereis(Settings) do
        :ok = :counters.add(seen, at, 1)
        if :counters.get(seen, at) > from, do: how
      end

    cond do
      :stop in met ->
        send(test, :stopped)
        Process.sleep(60_000)

      :fail not in met ->
        :ok

      step == :stored ->
        raise File.Error, reason: :enospc, action: "write", path: "settings.json"

      true ->
        failed(step, path)
    end
  end

  # The same save while settings.json's directory cannot be written to.
  def refused_save(edit) do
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
    settings |> edited_document(edit) |> Settings.put(version)
  end

  defp edited_document(settings, edit) do
    case edit do
      :as_read ->
        settings

      :duplicate ->
        row = %{"name" => "TOKEN", "value" => "", "sensitive" => true}

        if get_in(settings, ["providerInstances", @instance]),
          do:
            update_in(settings, ["providerInstances", @instance, "environment"], &(&1 ++ [row])),
          else: settings

      :marked ->
        variable = %{"name" => "TOKEN", "value" => "", "sensitive" => true}

        settings
        |> put_both(Map.put(variable, "valueRedacted", true), @marker)
        |> put_instance(@work, work(%{"phrase" => @marker}))

      :remove ->
        settings |> put_instance(@instance, nil) |> Map.delete("providers")

      {:type, token} ->
        variable = %{"name" => "TOKEN", "value" => token, "sensitive" => true}
        put_both(settings, variable, "pw-" <> token)

      :blank ->
        put_both(settings, %{"name" => "TOKEN", "value" => "", "sensitive" => true}, nil)

      {:plain, token} ->
        put_both(settings, %{"name" => "TOKEN", "value" => token}, "pw-" <> token)

      {:phrase, :remove} ->
        put_instance(settings, @work, nil)

      {:phrase, {:type, phrase}} ->
        put_instance(settings, @work, work(%{"phrase" => phrase}))

      {:phrase, :blank} ->
        put_instance(settings, @work, work(%{"phrase" => ""}))

      {:phrase, :drop} ->
        put_instance(settings, @work, work(%{}))
    end
  end

  defp work(config), do: %{"driver" => "acme", "config" => Map.put(config, "region", "eu")}

  defp put_both(settings, variable, password) do
    password = if password, do: %{"serverPassword" => password}, else: %{}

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

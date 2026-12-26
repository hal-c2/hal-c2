defmodule HalC2.ServerPasswordPropTest do
  @moduledoc """
  The secrets among the providers' settings against a model of the secret store: what
  each holds, if anything. They are OpenCode's server password and Antigravity's API key,
  which their manifests call secrets, in `providers.<driver>` and in an instance's
  `config`, and an instance of a provider that is not there, whose setting is one by its
  name. Clients save the document as they read it, so an untouched secret comes back as
  the marker; they also type a new one, clear it, drop the key or the instance, and an
  older MC leaves one in plain text in settings.json while this one is stopped. Whatever
  happens, the document never holds a secret, shows the marker exactly where one is
  stored, and reads back the stored one.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderSecrets
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @marker "••••••"
  # Each setting: its scope, its key and its provider.
  @fields [
    {{:provider, "opencode"}, "serverPassword", "opencode"},
    {{:provider, "antigravity"}, "apiKey", "antigravity"},
    {{:instance, "opencode-work"}, "serverPassword", "opencode"},
    {{:instance, "antigravity-work"}, "apiKey", "antigravity"},
    {{:instance, "gone-work"}, "accessToken", "gone"}
  ]
  @instances for {{:instance, id}, _key, _driver} <- @fields, do: id

  property "providers' secret settings live in the secret store and read back",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("server-password")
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

  # stored: each field's secret in the secret store. instances: those that exist.
  def initial_state, do: %{stored: %{}, instances: []}

  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :save, [edits()]}},
      {2, {:call, __MODULE__, :drop_instance, [oneof(@instances)]}},
      {2, {:call, __MODULE__, :restart_plain, [oneof(@fields), secret()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  # What a client does to some of the fields: leaves one as read, types a secret, clears
  # it, or drops the key.
  defp edits, do: list({oneof(@fields), edit()})
  defp edit, do: oneof([:as_read, {:plain, secret()}, :blank, :absent])
  defp secret, do: oneof(["p1", "p2", "pass word"])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :save, [edits]}) do
    Enum.reduce(edits, state, fn {field, edit}, state ->
      state |> placed(field) |> edited(field, edit)
    end)
  end

  def next_state(state, _result, {:call, _, :drop_instance, [id]}) do
    stored = Map.reject(state.stored, fn {{scope, _, _}, _} -> scope == {:instance, id} end)
    %{state | instances: List.delete(state.instances, id), stored: stored}
  end

  def next_state(state, _result, {:call, _, :restart_plain, [field, secret]}),
    do: state |> placed(field) |> edited(field, {:plain, secret})

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  defp edited(state, _field, :as_read), do: state

  defp edited(state, field, {:plain, secret}),
    do: %{state | stored: Map.put(state.stored, field, secret)}

  defp edited(state, field, _cleared), do: %{state | stored: Map.delete(state.stored, field)}

  # Editing an instance's field brings the instance back.
  defp placed(state, {{:instance, id}, _, _}),
    do: %{state | instances: Enum.uniq([id | state.instances])}

  defp placed(state, _field), do: state

  def postcondition(state, call, _result) do
    state = next_state(state, nil, call)
    {settings, _version} = Settings.get()

    file =
      case File.read(settings_path()) do
        {:ok, text} -> text
        _ -> ""
      end

    # Beside the document, one file per secret held and none that nothing names.
    files =
      Path.wildcard(
        Path.join(HalC2.Paths.data_dir(), "secrets/{server-password,provider-setting}-*")
      )

    Enum.all?(@fields, fn {scope, key, _driver} = field ->
      value = get_in(settings, keys(field))
      stored = state.stored[field]

      ProviderSecrets.setting(scope, key, value) == stored and
        value == @marker == (stored != nil) and
        (stored == nil or not String.contains?(file, stored))
    end) and length(files) == map_size(state.stored) and
      Enum.sort(Map.keys(settings["providerInstances"] || %{})) == Enum.sort(state.instances)
  end

  # --- commands ---------------------------------------------------------------

  # A client's save: the document it read, with some fields edited.
  def save(edits) do
    {settings, version} = Settings.get()

    settings =
      Enum.reduce(edits, settings, fn {field, edit}, settings ->
        settings |> place(field) |> edit(keys(field), edit)
      end)

    {:ok, _} = Settings.put(settings, version)
    :ok
  end

  def drop_instance(id) do
    {settings, version} = Settings.get()
    instances = Map.delete(settings["providerInstances"] || %{}, id)
    {:ok, _} = Settings.put(Map.put(settings, "providerInstances", instances), version)
    :ok
  end

  # An older MC wrote `secret` in plain text while this one was stopped.
  def restart_plain(field, secret) do
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, Settings)

    settings =
      case File.read(settings_path()) do
        {:ok, text} -> JSON.decode!(text)
        _ -> %{}
      end

    settings = settings |> place(field) |> put_in(keys(field), secret)
    File.mkdir_p!(Path.dirname(settings_path()))
    File.write!(settings_path(), JSON.encode!(settings))
    {:ok, _} = Supervisor.restart_child(sup, Settings)
    :ok
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    :ok
  end

  # The settings with somewhere for `field` to go.
  defp place(settings, {{:provider, driver}, _key, _driver}) do
    settings
    |> Map.put_new("providers", %{})
    |> update_in(["providers"], &Map.put_new(&1, driver, %{}))
  end

  defp place(settings, {{:instance, id}, _key, driver}) do
    instance = %{"driver" => driver, "config" => %{}}

    settings
    |> Map.put_new("providerInstances", %{})
    |> update_in(["providerInstances"], &Map.put_new(&1, id, instance))
  end

  defp edit(settings, _keys, :as_read), do: settings
  defp edit(settings, keys, {:plain, secret}), do: put_in(settings, keys, secret)
  defp edit(settings, keys, :blank), do: put_in(settings, keys, "")

  defp edit(settings, keys, :absent) do
    {parent, [key]} = Enum.split(keys, -1)
    update_in(settings, parent, &Map.delete(&1, key))
  end

  defp keys({{:provider, driver}, key, _driver}), do: ["providers", driver, key]
  defp keys({{:instance, id}, key, _driver}), do: ["providerInstances", id, "config", key]

  defp settings_path, do: Path.join(HalC2.Paths.config_dir(), "settings.json")
end

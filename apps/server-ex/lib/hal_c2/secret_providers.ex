defmodule HalC2.SecretProviders do
  @moduledoc """
  The secret providers a setting can read a credential from instead of holding it,
  kept in settings as `secretProviders`: id => `%{"kind", "label", "config"}`. A
  setting that reads from one holds a reference, `%{"provider" => id, "reference" =>
  "op://vault/item/field"}`, which is not itself a secret and is stored as written:

    * a provider instance's environment variable, as `"secret"` next to an empty
      `"value"` (always sensitive);
    * a credential field of an instance's `config` or a driver's `providers` entry,
      such as Antigravity's `apiKey` or OpenCode's `serverPassword`, in place of the
      value;
    * a credential a plugin keeps through `HalC2.Plugins.Host.secret_references/3`, by
      the plugin's own name for it, in its entry's `secretReferences`;
    * the token of a source control host or a device host, as its `"secret"`
      (`HalC2.SourceControl.HostTokens`, `HalC2.Devices.HostTokens`).

  `HalC2.SecretResolver` reads the references; this module only checks and shapes the
  settings document. Only kinds this MC knows can be saved, and a kind it does not know
  (from a newer MC) keeps its config from clients (`client_view/1`), which get it back
  on their next write (`store/2`).
  """

  alias HalC2.SourceControl.HostTokens

  @kinds %{"one_password" => "1Password"}
  @id ~r/^[a-zA-Z0-9][a-zA-Z0-9_-]*$/
  @account ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/
  @name "[A-Za-z0-9._-](?:[A-Za-z0-9 ._-]*[A-Za-z0-9._-])?"
  @op_reference Regex.compile!("^op://#{@name}(?:/#{@name}){2,3}(?:\\?[a-z-]+=[A-Za-z0-9_-]+)?$")

  @type secret_reference :: %{required(String.t()) => String.t()}

  @doc "Whether `value` is a secret reference: `%{\"provider\", \"reference\"}`, both strings."
  def reference?(%{"provider" => provider, "reference" => reference})
      when is_binary(provider) and is_binary(reference),
      do: true

  def reference?(_value), do: false

  @doc """
  Every secret reference `settings` holds, as `{instance id, reference}`: an
  instance's variables and config fields, and a driver's `providers` fields for its
  built-in instance (whose id is the driver's). One a plugin keeps is
  `{{:plugin, plugin id}, reference}`, left out while the plugin is turned off, so
  nothing asks a vault for what nobody reads. A source control host's is
  `{{:source_control, host}, reference}`, and a device host's `{{:device, id}, reference}`.
  """
  @spec references(map) :: [
          {String.t() | {:plugin | :source_control | :device, String.t()}, secret_reference}
        ]
  def references(settings) do
    instances =
      for {id, %{} = instance} <- map(settings["providerInstances"]),
          ref <- instance_references(instance),
          do: {id, ref}

    drivers =
      for {driver, %{} = entry} <- map(settings["providers"]),
          {_key, value} <- entry,
          reference?(value),
          do: {driver, value}

    plugins =
      for {id, %{} = config} <- map(settings["plugins"]),
          config["enabled"] != false,
          {_name, value} <- map(config["secretReferences"]),
          reference?(value),
          do: {{:plugin, id}, value}

    hosts = HostTokens.references(settings) ++ HalC2.Devices.HostTokens.references(settings)
    Enum.uniq(instances ++ drivers ++ plugins ++ hosts)
  end

  @doc """
  The provider instances that read one of `refs`: those whose variables or config name
  one, and for a driver's setting (`providers.<driver>`) its built-in instance and each
  instance added for the driver that does not set that field itself.
  """
  @spec readers(map, [secret_reference]) :: [String.t()]
  def readers(settings, refs) do
    keys = MapSet.new(refs, &Map.take(&1, ["provider", "reference"]))
    reads? = &(reference?(&1) and Map.take(&1, ["provider", "reference"]) in keys)
    instances = map(settings["providerInstances"])

    own =
      for {id, %{} = instance} <- instances,
          Enum.any?(instance_references(instance), reads?),
          do: id

    inherited =
      for {driver, %{} = entry} <- map(settings["providers"]),
          {field, value} <- entry,
          reads?.(value),
          id <- Enum.uniq([driver | Map.keys(instances)]),
          id == driver or match?(%{"driver" => ^driver}, instances[id]),
          not Map.has_key?(map(get_in(instances, [id, "config"])), field),
          do: id

    Enum.uniq(own ++ inherited)
  end

  defp instance_references(instance) do
    variables =
      for %{"secret" => ref} <- List.wrap(instance["environment"]), reference?(ref), do: ref

    fields = for {_key, value} <- map(instance["config"]), reference?(value), do: value
    variables ++ fields
  end

  @doc "A secret provider's name as the user gave it, else its id."
  def label(settings, provider) do
    case map(settings["secretProviders"])[provider] do
      %{"label" => label} when is_binary(label) and label != "" -> String.trim(label)
      _ -> provider
    end
  end

  @doc """
  Why `reference` cannot be read as written, or nil when it can: it is not a reference,
  its provider is gone or of a kind this MC cannot read, or the reference is not one
  that kind takes. For a reference the user gives outside settings, which `validate/1`
  never sees (a secret card answered with one, `HalC2.Orchestration.SecretRequests`).
  """
  @spec reference_issue(map, term) :: String.t() | nil
  def reference_issue(settings, reference) do
    providers = map(settings["secretProviders"])

    cond do
      not reference?(reference) ->
        "A secret reference needs the provider to read it from and the reference itself."

      error = reference_error(providers, reference) ->
        error

      source(settings, reference) == nil ->
        "The secret provider \"#{label(settings, reference["provider"])}\" is of a kind " <>
          "this MC cannot read."

      true ->
        nil
    end
  end

  @doc """
  What `reference` is read with: its provider's kind and config, or nil when the
  provider is gone or of a kind this MC cannot read.
  """
  def source(settings, %{"provider" => provider}) do
    case map(settings["secretProviders"])[provider] do
      %{"kind" => kind, "config" => %{} = config} when is_map_key(@kinds, kind) ->
        %{"kind" => kind, "config" => config}

      _ ->
        nil
    end
  end

  @doc """
  The settings a client sees: a provider of a kind this MC does not know keeps its
  config here, and a variable that reads from a secret provider is sensitive whatever
  the file says, so its row offers the reference rather than a blank value. Of a source
  control or device host's token it says only that one is saved, or its reference, and of a
  provider's secret setting the same (`HalC2.ProviderSecrets.client_view/1`).
  """
  def client_view(settings) when is_map(settings) do
    settings
    |> update_map("secretProviders", fn providers ->
      Map.new(providers, fn
        {id, %{"kind" => kind} = entry} when not is_map_key(@kinds, kind) ->
          {id, Map.delete(entry, "config")}

        pair ->
          pair
      end)
    end)
    |> sensitive_references()
    |> HostTokens.client_view()
    |> HalC2.Devices.HostTokens.client_view()
    |> HalC2.ProviderSecrets.client_view()
  end

  def client_view(settings), do: settings

  @doc """
  The settings to store for a write of `next` over the stored `current`: a provider of
  an unknown kind that came back without its config (`client_view/1` kept it) gets it
  back, a reference variable is made sensitive, and the fields that read from a provider
  the write removes are cleared: a variable is dropped, a config field unset, a plugin's
  reference forgotten. A source control or device host keeps its reference and says it cannot be
  read: without it the host would go on with whichever other login there is.
  """
  def store(next, current) do
    next
    |> restore_configs(current)
    |> sensitive_references()
    |> clear_removed(current)
  end

  @doc "`next` with what `client_view/1` kept from it taken from `current`."
  def restore(next, current),
    do: next |> restore_configs(current) |> HalC2.ProviderSecrets.restore(current)

  defp restore_configs(next, current) do
    held = map(current["secretProviders"])

    update_map(next, "secretProviders", fn providers ->
      Map.new(providers, fn
        {id, %{"kind" => kind} = entry} = pair ->
          case held[id] do
            %{"kind" => ^kind, "config" => config} when not is_map_key(entry, "config") ->
              {id, Map.put(entry, "config", config)}

            _ ->
              pair
          end

        pair ->
          pair
      end)
    end)
  end

  defp sensitive_references(settings) do
    update_map(settings, "providerInstances", fn instances ->
      Map.new(instances, fn
        {id, %{"environment" => variables} = instance} when is_list(variables) ->
          variables =
            Enum.map(variables, fn
              %{"secret" => ref} = variable ->
                if reference?(ref), do: Map.put(variable, "sensitive", true), else: variable

              variable ->
                variable
            end)

          {id, Map.put(instance, "environment", variables)}

        pair ->
          pair
      end)
    end)
  end

  defp clear_removed(next, current) do
    removed =
      MapSet.new(
        Map.keys(map(current["secretProviders"])) -- Map.keys(map(next["secretProviders"]))
      )

    if MapSet.size(removed) == 0 do
      next
    else
      gone? = &(reference?(&1) and MapSet.member?(removed, &1["provider"]))

      next
      |> update_map("providerInstances", fn instances ->
        Map.new(instances, fn
          {id, %{} = instance} ->
            instance =
              instance
              |> update_list("environment", &Enum.reject(&1, fn v -> gone?.(v["secret"]) end))
              |> update_map("config", &Map.reject(&1, fn {_k, v} -> gone?.(v) end))

            {id, instance}

          pair ->
            pair
        end)
      end)
      |> update_map("providers", fn providers ->
        Map.new(providers, fn
          {driver, %{} = entry} -> {driver, Map.reject(entry, fn {_k, v} -> gone?.(v) end)}
          pair -> pair
        end)
      end)
      |> update_map("plugins", fn plugins ->
        Map.new(plugins, fn {id, config} ->
          {id,
           update_map(config, "secretReferences", &Map.reject(&1, fn {_k, v} -> gone?.(v) end))}
        end)
      end)
    end
  end

  @doc """
  Checks what a write changes: each secret provider it adds or edits must be of a kind
  this MC knows, with a name and a config that kind accepts, and each reference it adds
  must name a provider the settings keep, in that provider's syntax. Settings the MC
  already holds are not held against the write. `next` is as `store/2` makes it.
  """
  def validate(next, current) do
    held = map(current["secretProviders"])
    providers = map(next["secretProviders"])

    changed =
      for {id, entry} <- Enum.sort(providers), held[id] != entry, do: {id, entry}

    held_refs = MapSet.new(references(current))

    added_refs =
      for {_instance, ref} = pair <- references(next),
          not MapSet.member?(held_refs, pair),
          do: ref

    with :ok <- find_error(changed, &provider_error/1),
         do: find_error(added_refs, &reference_error(providers, &1))
  end

  defp find_error(items, check) do
    Enum.find_value(items, :ok, fn item ->
      case check.(item) do
        nil -> nil
        message -> {:error, message}
      end
    end)
  end

  defp provider_error({id, entry}) do
    cond do
      not (is_binary(id) and id =~ @id and String.length(id) <= 64) ->
        "\"#{id}\" is not a valid secret provider id: use letters, digits, \"-\" and \"_\"."

      not is_map(entry) ->
        "The secret provider \"#{id}\" has no settings."

      not is_map_key(@kinds, entry["kind"]) ->
        "The secret provider \"#{id}\" is of a kind this MC does not know: " <>
          "#{inspect(entry["kind"])}. Update HAL-C2 on this machine to use it."

      not (is_binary(entry["label"]) and String.trim(entry["label"]) != "" and
               String.length(String.trim(entry["label"])) <= 64) ->
        "The secret provider \"#{id}\" needs a name of at most 64 characters."

      true ->
        config_error(entry["kind"], entry["config"], String.trim(entry["label"]))
    end
  end

  defp config_error("one_password", %{"account" => account}, label) when is_binary(account) do
    if account =~ @account and String.length(account) <= 253,
      do: nil,
      else:
        "The 1Password account of \"#{label}\" must be a shorthand, sign-in address, " <>
          "or ID with no spaces."
  end

  defp config_error("one_password", _config, label),
    do: "The secret provider \"#{label}\" needs its 1Password account."

  defp reference_error(providers, %{"provider" => provider, "reference" => reference}) do
    case providers[provider] do
      %{"kind" => "one_password"} ->
        if String.length(reference) <= 1024 and reference =~ @op_reference,
          do: nil,
          else: "Use a 1Password reference like op://vault/item/field."

      %{} ->
        nil

      # Never the reference: it may be part of a secret card's answer, which is recorded
      # nowhere, and a refusal is traced.
      _ ->
        "No secret provider \"#{provider}\" is set up to read this reference from."
    end
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp update_map(container, key, fun) do
    case container do
      %{^key => %{} = value} -> Map.put(container, key, fun.(value))
      _ -> container
    end
  end

  defp update_list(container, key, fun) do
    case container do
      %{^key => value} when is_list(value) -> Map.put(container, key, fun.(value))
      _ -> container
    end
  end
end

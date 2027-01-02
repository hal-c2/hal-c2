defmodule HalC2.Plugins.Host do
  @moduledoc """
  What a plugin may ask of the MC, each call naming the plugin. A call that needs a
  permission the user did not grant the plugin is refused with
  `{:error, message}` and recorded on the plugin (`denied` in its listing). A call
  from a plugin's own processes must name that plugin: one naming another is refused
  and recorded on the plugin that made it.

  The permissions gate this API, not the plugin's code: an MC part is Elixir in the
  MC's own VM, which is why the consent says so (`runsCode`).
  """

  alias HalC2.Orchestration.SideChat
  alias HalC2.Plugins
  alias HalC2.Plugins.Host.ThreadRelay

  # Pull request methods that change something on the host.
  @writes ~w(runAction update comment updateComment submitReview replyToThread
             setThreadResolution setReaction setFilesViewed requestReviewers setLabels)

  @doc """
  Tells every client watching `topic` of plugin `id` its new `value`; a client that
  starts watching later gets the last one at once.
  """
  def publish(id, topic, value), do: Plugins.publish(id, topic, value)

  @doc """
  The phones registered for push on this MC (`HalC2.Push.registrations/0`), by the
  client session that registered each: `%{session => registration}`, a registration
  being what the phone sent (`endpoint`, `keys`, `distributor`, `liveActivity`,
  `mutedThreads`, `quietHours`). Needs `push:deliver`: a registration's keys are
  what its messages are encrypted with, so only a channel the user granted delivery
  to reads them. The MC keeps the registrations themselves — a phone registers with
  the MC it is paired with, whichever channel then carries its alerts.
  """
  def push_subscriptions(id) do
    with :ok <- permit(id, "push:deliver") do
      if Process.whereis(HalC2.Push),
        do: {:ok, HalC2.Push.registrations()},
        else: {:ok, %{}}
    end
  end

  @doc """
  Drops the push registration of client session `session`, as when its endpoint
  answers that it is gone. Needs `push:deliver`. A session with no registration is
  left as it is.
  """
  def drop_push_subscription(id, session) when is_binary(session) do
    with :ok <- permit(id, "push:deliver") do
      if Process.whereis(HalC2.Push), do: HalC2.Push.unregister(session), else: {:ok, %{}}
      :ok
    end
  end

  @doc """
  The visible nodes of the flow plugin `id` ships as `flow_id`
  (`HalC2.Flows.Shipped.nodes/1`), as the user left them, by node id; an error while
  the MC has not made the flow yet.
  """
  def flow_nodes(id, flow_id), do: HalC2.Flows.Shipped.nodes(HalC2.Flows.Shipped.id(id, flow_id))

  @doc """
  Changes the flow plugin `id` ships as `flow_id` as the user would on its canvas, for a
  page of the plugin's own showing the same nodes (`HalC2.Flows.Shipped.edit/2`). Each
  change is the user's override of the plugin's flow; a node it adds is of one of the
  plugin's own node types. `edits` may be a function of the flow's nodes, as
  `flow_nodes/2` gives them, answering the edits in the same write.
  """
  def edit_flow(id, flow_id, edits) when is_list(edits),
    do: edit_flow(id, flow_id, fn _nodes -> edits end)

  def edit_flow(id, flow_id, fun) when is_function(fun, 1) do
    HalC2.Flows.Shipped.edit(HalC2.Flows.Shipped.id(id, flow_id), fn nodes ->
      case fun.(nodes) do
        edits when is_list(edits) ->
          if Enum.all?(edits, &own_type?(id, &1)),
            do: edits,
            else: {:error, "A plugin adds only nodes of its own types to its flows."}

        error ->
          error
      end
    end)
  end

  @doc """
  Sends the caller `{:hal_c2_stream, "flow:plugin:<id>:<flowId>", {:changed, seq}}`
  after every write to the flow plugin `id` ships as `flow_id`, the one that first
  makes it included, whether the plugin, the canvas or the plugin's own page wrote it
  (`HalC2.Streams.watch/2`, which sends `{:live, seq}` first). Watch first, then read
  `flow_nodes/2`: a change in between comes again. Returns `{:ok, ref}`, a monitor of
  the flow's stream: the watch ends with the stream, and its `:DOWN` is the cue to
  watch again.
  """
  def watch_flow(id, flow_id) do
    stream = HalC2.Flows.stream_id(HalC2.Flows.Shipped.id(id, flow_id))

    HalC2.Streams.with_server(stream, fn server ->
      # A stream that stopped in between is watched again on the monitor's `:DOWN`.
      :ok = HalC2.Streams.watch(stream, self())
      {:ok, Process.monitor(server)}
    end)
  end

  defp own_type?(id, {:add, %{"type" => type}}), do: String.starts_with?(type, id <> ".")
  defp own_type?(_id, _edit), do: true

  @doc "A directory that is the plugin's own, kept across restarts and updates."
  def data_dir(id) do
    dir = Path.join([HalC2.Paths.data_dir(), "plugin-data", id])
    File.mkdir_p!(dir)
    dir
  end

  @doc """
  One provider account's usage `reading` as `ServerProviderUsageLimits`, mapped
  the way that provider's own limits are (`HalC2.ProviderUsageLimits`), so a
  usage limit source's account pools with the same account read natively.
  `driver` is `"codex"` or `"claudeAgent"`; `reading` is the shape that
  provider's own probe answers (Codex's `account/rateLimits/read`, Claude's
  `get_usage`). A driver the MC does not map answers `{:error, message}`.
  """
  def provider_usage_limits(driver, reading, checked_at) do
    case driver do
      "codex" ->
        {:ok, HalC2.ProviderUsageLimits.Codex.limits(reading, checked_at)}

      "claudeAgent" ->
        {limits, _overage} = HalC2.ProviderUsageLimits.Claude.limits(reading, checked_at)
        {:ok, limits}

      _ ->
        {:error, "The MC does not map #{driver} usage readings."}
    end
  end

  @doc "Limits that could not be read, as a source's account reports them."
  def usage_limits_unavailable(checked_at, reason, message \\ nil),
    do: HalC2.ProviderUsageLimits.unavailable(checked_at, reason, message)

  @doc "The plan label the account's own provider gives `plan`, or nil."
  def provider_plan_label("codex", plan),
    do: HalC2.ProviderUsageLimits.Codex.plan_label(plan)

  def provider_plan_label(_driver, _plan), do: nil

  @doc """
  The `workspaceId` of a usage limit source's account in the provider's own workspace
  `id` (Codex's `chatgpt_account_id`), as the same account signed in here has it.
  """
  def workspace_id(id), do: HalC2.ProviderUsageLimits.workspace_id(id)

  @doc """
  The sources plugin `id` reports changed outside a limits read (the user
  edited them on its page): read every plugin's sources again soon
  (`HalC2.UsageLimitSources`).
  """
  def usage_limit_sources_changed(_id) do
    if Process.whereis(HalC2.UsageLimitSources),
      do: HalC2.UsageLimitSources.refresh_async()

    :ok
  end

  @doc """
  This MC's projects that have a git remote:
  `%{"id", "title", "root", "host", "repository", "kind"}`.
  """
  def projects(id) do
    with :ok <- permit(id, "projects:read") do
      {:ok,
       for project <- HalC2.PullRequests.projects() do
         %{
           "id" => project.id,
           "title" => project.title,
           "root" => project.root,
           "host" => project.host,
           "repository" => project.repository,
           "kind" => project.kind
         }
       end}
    end
  end

  @doc """
  This MC's projects, with a git remote or without: `%{"id", "title", "root"}`,
  sorted by title, for a plugin that works on a project's files rather than its
  repository (`projects/1` has only those with a remote). Needs `projects:read`.
  """
  def workspaces(id) do
    with :ok <- permit(id, "projects:read") do
      {:ok,
       for {{_mc, key}, {"project", %{"workspaceRoot" => root} = project}} <-
             HalC2.Shell.query(mc: :local, kind: "project", present: "workspaceRoot"),
           is_binary(root) and project["deletedAt"] == nil do
         %{
           "id" => project["id"] || key,
           "title" => project["title"] || Path.basename(root),
           "root" => root
         }
       end
       |> Enum.sort_by(&{String.downcase(&1["title"]), &1["id"]})}
    end
  end

  @doc """
  The agents threads can run on, as clients list them (`HalC2.Environment.providers/0`,
  so `name` is the one the user gave the instance), for a plugin that starts threads
  to pick from:
  `%{"instanceId", "name", "driverKind", "enabled", "installed", "status",
  "availability", "auth" => %{"status"}, "sandboxable", "sandboxRefusal", "models" => [%{"slug",
  "name", "isDefault", "options"}]}`.

  `driverKind` is the driver behind the instance (`"codex"`, `"claudeAgent"`,
  `"opencode"`, `"acpRegistry"` for an agent from the ACP registry, a provider
  plugin's driver), the same one `orchestrator_capabilities` names, so a plugin can
  tell what kind of agent a user-named instance is. `enabled`, `installed`, `status`
  (`ready`, `warning`, `error`, `disabled`), `availability` (`available`,
  `unavailable`) and `auth.status` (`authenticated`, `unauthenticated`, `unknown`)
  are the instance's provider status, for a plugin that offers only the instances
  that can run a thread now. `sandboxable` is whether its agent can run in an
  OpenShell review sandbox (`HalC2.OpenShell.Review.supported?/1`), and
  `sandboxRefusal` why a sandboxed review on it would still fail for want of a way to
  its model (`HalC2.OpenShell.Review.route/1`: no API key, a proxy the sandbox cannot
  reach), else nil. An instance's settings and messages are left out.

  A model's `options` are its option descriptors (`%{"id", "label", "type",
  "options"}`) — reasoning effort among them — for a plugin that picks a model for
  its threads to pick among too.
  """
  def providers(_id) do
    {:ok,
     for provider <- HalC2.Environment.providers() do
       %{
         "instanceId" => provider["instanceId"],
         "name" => provider["displayName"] || provider["instanceId"],
         "driverKind" => provider["driver"],
         "enabled" => provider["enabled"] != false,
         "installed" => provider["installed"] != false,
         "status" => provider["status"],
         # A snapshot without one is available (`ServerProvider.availability`).
         "availability" => provider["availability"] || "available",
         "auth" => %{"status" => get_in(provider, ["auth", "status"]) || "unknown"},
         "sandboxable" => HalC2.OpenShell.Review.supported?(provider["driver"]),
         "agentSandboxable" => HalC2.ReviewSandbox.supported?(provider["driver"]),
         "sandboxRefusal" => sandbox_refusal(provider),
         "models" =>
           for model <- provider["models"] || [] do
             %{
               "slug" => model["slug"],
               "name" => model["name"],
               "isDefault" => model["isDefault"] == true,
               "options" =>
                 for descriptor <- get_in(model, ["capabilities", "optionDescriptors"]) || [] do
                   %{
                     "id" => descriptor["id"],
                     "label" => descriptor["label"],
                     "type" => descriptor["type"],
                     "options" =>
                       for option <- descriptor["options"] || [] do
                         %{
                           "id" => option["id"],
                           "label" => option["label"],
                           "isDefault" => option["isDefault"] == true
                         }
                       end
                   }
                 end
             }
           end
       }
     end}
  end

  defp sandbox_refusal(%{"instanceId" => instance, "driver" => driver}) do
    with true <- HalC2.OpenShell.Review.supported?(driver),
         {:error, message} <- HalC2.OpenShell.Review.route(instance) do
      message
    else
      _ -> nil
    end
  end

  defp sandbox_refusal(_provider), do: nil

  @doc """
  The provider instances plugin `id` added, each an ordinary `providerInstances` entry
  of the settings document (`ProviderInstanceConfig`) under the instance id
  `plugin_<id>_<name>`. The host records the ids it added for the plugin in the
  plugin's own config (`plugins.<id>.providerInstances`), in the same save as the
  instance, and that record, not the id's shape, is what the plugin reaches: an
  instance of the user's is never listed, replaced or removed, whatever its id. Needs
  `providers:configure`.

    * `"list"` → `%{"instances" => [%{"name", "instanceId", "instance"}]}`, sorted by
      name, each entry as the document holds it (a sensitive variable's value is
      sealed: `""` with `"valueRedacted": true`, which kept as it is in a `"put"`
      keeps the stored value).
    * `"put"` `%{"name", "instance"}` → `%{"instanceId"}`: adds the instance or
      replaces it whole, and refuses when the user has an instance of that id. A
      plugin that keeps what the user changed reads it first.
    * `"remove"` `%{"name"}` → `%{"removed" => boolean}`, whether an instance was
      removed. A name `list` gives as released is no longer, either way.

  A `name` is lowercase letters, digits and dashes. The instances last only while the
  plugin is installed, on and granted `providers:configure`: the plugin host takes
  them out of the document when it is turned off, removed, or updated to stop asking
  (`HalC2.Plugins`), and the plugin adds them again once it is back on. `list` names
  those the host took out (`"released"`) until the plugin puts or removes them, or the
  user adds an instance of their own under that id, so a plugin starting up can tell
  them from ones the user deleted while it was down.
  """
  def provider_instances(id, "list", _input) do
    with :ok <- permit(id, "providers:configure") do
      settings = HalC2.Settings.settings()
      all = settings["providerInstances"] || %{}

      instances =
        for instance_id <- Enum.sort(added_instances(settings, id)),
            %{} = instance <- [all[instance_id]],
            do: %{
              "name" => String.replace_prefix(instance_id, "plugin_#{id}_", ""),
              "instanceId" => instance_id,
              "instance" => instance
            }

      released =
        for instance_id <- Enum.sort(released_instances(settings, id)),
            do: String.replace_prefix(instance_id, "plugin_#{id}_", "")

      {:ok, %{"instances" => instances, "released" => released}}
    end
  end

  def provider_instances(id, "put", %{"name" => name, "instance" => %{} = instance}) do
    with :ok <- permit(id, "providers:configure"),
         {:ok, instance_id} <- instance_id(id, name),
         :ok <- driver(instance),
         :ok <- not_users(HalC2.Settings.settings(), id, instance_id),
         put = &put_instance(&1, id, instance_id, instance),
         stored = HalC2.Settings.settings(),
         :ok <- valid(HalC2.Settings.validate(put.(stored), stored)),
         :ok <- saved(HalC2.Settings.update(put)),
         # An instance of the user's that came in before the save is kept by it.
         :ok <- not_users(HalC2.Settings.settings(), id, instance_id) do
      reprobe_instances([instance_id])
      {:ok, %{"instanceId" => instance_id}}
    end
  end

  def provider_instances(id, "remove", %{"name" => name}) do
    with :ok <- permit(id, "providers:configure"),
         {:ok, instance_id} <- instance_id(id, name) do
      settings = HalC2.Settings.settings()
      added? = instance_id in added_instances(settings, id)

      if added? or instance_id in released_instances(settings, id) do
        drop = fn settings ->
          settings = unrelease(settings, id, instance_id)

          if instance_id in added_instances(settings, id) do
            settings
            |> Map.update("providerInstances", %{}, &Map.delete(&1, instance_id))
            |> record(id, &List.delete(&1, instance_id))
          else
            settings
          end
        end

        with :ok <- saved(HalC2.Settings.update(drop)), do: {:ok, %{"removed" => added?}}
      else
        {:ok, %{"removed" => false}}
      end
    end
  end

  def provider_instances(_id, method, _input),
    do: {:error, "providerInstances has no method #{inspect(method)} taking that input."}

  @doc """
  The credentials plugin `id` reads from the user's secret providers
  (`HalC2.SecretProviders`) instead of keeping them itself, each by a name of the
  plugin's own. The reference, `%{"provider", "reference"}`, is kept in the plugin's own
  config (`plugins.<id>.secretReferences`), where clients see it as written, and is
  dropped when the user removes its provider. Needs `providers:configure`.

    * `"put"` `%{"name", "reference"}` → `%{}`: keeps the reference, in place of the one
      the name had. Refused, changing nothing, when its provider is not set up or the
      reference is not written as that provider writes them. It is not read here: whether
      there is anything to read shows at `"read"`.
    * `"keep"` `%{"names"}` → `%{}`: forgets every reference but those.
    * `"read"` `%{"name"}` → `%{"value"}`: what `HalC2.SecretResolver` holds for it, or
      an error fit for the user while it is being read or when it could not be. The
      value is the plugin's to use, never to show, log or store.
  """
  def secret_references(id, "put", %{"name" => name, "reference" => reference})
      when is_binary(name) do
    reference = if is_map(reference), do: Map.take(reference, ["provider", "reference"])

    # Checked against the settings it goes into: the user can remove the provider as this
    # is asked. By itself, since one already held under another name would not be checked.
    # What raises here is answered as the error, and changes nothing.
    put = fn settings ->
      providers = Map.take(settings, ["secretProviders"])
      alone = update_references(providers, id, fn _ -> %{name => reference} end)

      case HalC2.SecretProviders.validate(alone, providers) do
        :ok -> update_references(settings, id, &Map.put(&1, name, reference))
        {:error, message} -> raise ArgumentError, message
      end
    end

    with :ok <- permit(id, "providers:configure"),
         true <-
           HalC2.SecretProviders.reference?(reference) || {:error, "Not a secret reference."},
         :ok <- saved(HalC2.Settings.update(put)),
         do: {:ok, %{}}
  end

  def secret_references(id, "keep", %{"names" => names}) when is_list(names) do
    with :ok <- permit(id, "providers:configure") do
      kept = get_in(HalC2.Settings.settings(), ["plugins", id, "secretReferences"]) || %{}
      keep = fn settings -> update_references(settings, id, &Map.take(&1, names)) end

      if Map.take(kept, names) == kept,
        do: {:ok, %{}},
        else: with(:ok <- saved(HalC2.Settings.update(keep)), do: {:ok, %{}})
    end
  end

  def secret_references(id, "read", %{"name" => name}) do
    with :ok <- permit(id, "providers:configure") do
      settings = HalC2.Settings.settings()

      case get_in(settings, ["plugins", id, "secretReferences", name]) do
        nil ->
          {:error, "The secret provider this credential was read from was removed."}

        reference ->
          case HalC2.SecretResolver.status(reference, settings) do
            {:ok, value} ->
              {:ok, %{"value" => value}}

            {:error, message} ->
              {:error, message}

            _ ->
              label = HalC2.SecretProviders.label(settings, reference["provider"])
              {:error, "Still reading the credential from the secret provider \"#{label}\"."}
          end
      end
    end
  end

  def secret_references(_id, method, _input),
    do: {:error, "secretReferences has no method #{inspect(method)} taking that input."}

  defp update_references(settings, id, fun) do
    plugins = settings["plugins"] || %{}
    config = plugins[id] || %{}
    config = Map.put(config, "secretReferences", fun.(config["secretReferences"] || %{}))
    Map.put(settings, "plugins", Map.put(plugins, id, config))
  end

  @doc """
  Ephemeral in-memory routing overrides plugin `id` attaches to existing local or
  user-owned provider instances (`HalC2.Plugins.ProviderRoutes`). Never writes to
  `settings.json`, and vanishes immediately when the plugin stops, is disabled,
  uninstalled, crashes out, or loses `providers:configure`. Needs
  `providers:configure`.

    * `"list"` → `%{"routes" => %{instanceId => route}}` owned by `id`.
    * `"put"` `%{"routes" => %{instanceId => route}}` →
      `%{"routed" => [instanceId], "conflicts" => %{instanceId => reason}}`.
    * `"clear"` → `%{"cleared" => [instanceId]}`.
    * `"targets"` → `%{"targets" => [%{...}]}` listing non-plugin local provider
      targets on this MC (`instanceId`, `driver`, `agentId`, `installed`,
      `enabled`, `displayName`).
    * `"putModels"` `%{"models" => %{instanceId => %{"models" => [%{"slug", "name",
      "isLegacy"}], "env" => %{name => value}}}}` → `%{"listed" => [instanceId]}`:
      the models the plugin's proxy serves, in place of those it gave before
      (`HalC2.Plugins.ProviderRoutes.put_models/2`). The picker of a Claude or Codex
      instance lists them beside what its CLI does. An instance the plugin neither
      added nor routes is left out.
  """
  def provider_routes(id, method, input \\ %{})

  def provider_routes(id, "list", _input) do
    with :ok <- permit(id, "providers:configure") do
      {:ok, %{"routes" => HalC2.Plugins.ProviderRoutes.list(id)}}
    end
  end

  def provider_routes(id, "put", %{"routes" => %{} = routes}) do
    with :ok <- permit(id, "providers:configure"),
         :ok <- HalC2.Plugins.ProviderRoutes.ensure_active(id),
         :ok <- reject_plugin_owned_targets(routes),
         {:ok, result, changed_ids} <- HalC2.Plugins.ProviderRoutes.put(id, routes) do
      if changed_ids != [] do
        reprobe_instances(changed_ids)
        HalC2.Settings.notify_providers()
      end

      {:ok, result}
    end
  end

  def provider_routes(id, "clear", _input) do
    with :ok <- permit(id, "providers:configure"),
         {:ok, %{"cleared" => cleared} = result} <- HalC2.Plugins.ProviderRoutes.clear(id) do
      if cleared != [] do
        reprobe_instances(cleared)
        HalC2.Settings.notify_providers()
      end

      {:ok, result}
    end
  end

  def provider_routes(id, "targets", _input) do
    with :ok <- permit(id, "providers:configure") do
      {:ok, %{"targets" => provider_route_targets()}}
    end
  end

  def provider_routes(id, "putProxy", %{"base" => base, "key" => key}) do
    with :ok <- permit(id, "providers:configure"),
         :ok <- HalC2.Plugins.ProviderRoutes.ensure_active(id),
         :ok <- HalC2.Plugins.ProviderRoutes.put_proxy(id, %{base: base, key: key}) do
      {:ok, %{"registered" => true}}
    end
  end

  # Whether the plugin's endpoint is still registered: the routes service loses it when
  # it restarts, so a plugin that published it once asks again before it skips a put.
  def provider_routes(id, "proxy", _input) do
    with :ok <- permit(id, "providers:configure") do
      {:ok, %{"registered" => HalC2.Plugins.ProviderRoutes.proxy(id) != nil}}
    end
  end

  def provider_routes(id, "clearProxy", _input) do
    with :ok <- permit(id, "providers:configure"),
         :ok <- HalC2.Plugins.ProviderRoutes.clear_proxy(id) do
      {:ok, %{"registered" => false}}
    end
  end

  def provider_routes(id, "putModels", %{"models" => %{} = models}) do
    added = added_instances(HalC2.Settings.settings() || %{}, id)

    models =
      Map.filter(models, fn {instance_id, _served} ->
        instance_id in added or HalC2.Plugins.ProviderRoutes.routed_by?(instance_id, id)
      end)

    with :ok <- permit(id, "providers:configure"),
         :ok <- HalC2.Plugins.ProviderRoutes.ensure_active(id),
         {:ok, changed} <- HalC2.Plugins.ProviderRoutes.put_models(id, models) do
      # What an alias runs is the CLI's to say, so it is asked again with the new ones.
      reprobe_instances(changed.env)
      if changed.models != [], do: HalC2.Settings.notify_providers()
      {:ok, %{"listed" => Enum.sort(Map.keys(models))}}
    end
  end

  def provider_routes(_id, method, _input),
    do: {:error, "providerRoutes has no method #{inspect(method)} taking that input."}

  @doc """
  Temporary cluster-wide loopback OAuth callback listeners (`HalC2.OAuthCallback`),
  so a browser redirect to `http://localhost:<port><path>` on any connected MC in
  the cluster is delivered back to the plugin that started the sign-in. Needs
  `providers:configure`.

    * `"start"` `%{"url" => auth_url, "state" => state}` (or explicit `port` /
      `path` / `host` + `state`) → `{:ok, %{ref, nodes, port}}` or
      `{:error, reason}`. The calling process receives
      `{:hal_c2_oauth_callback, ref, callback_url}` on the first matching
      callback and must answer via `"reply"`.
    * `"reply"` `%{"ref" => ref, "result" => :ok | {:error, message}}` → `:ok`
      (only accepted from the process that started `ref`).
    * `"stop"` `%{"ref" => ref}` → `:ok` (only accepted from the process that
      started `ref`).
  """
  def oauth_callback(id, method, input \\ %{})

  def oauth_callback(id, "start", %{} = input) do
    with :ok <- permit(id, "providers:configure") do
      input
      |> Map.drop([:owner, "owner"])
      |> Map.put(:owner, self())
      |> HalC2.OAuthCallback.start()
    end
  end

  def oauth_callback(id, "reply", %{"ref" => ref, "result" => result}) when is_reference(ref) do
    with :ok <- permit(id, "providers:configure") do
      HalC2.OAuthCallback.reply(ref, result)
    end
  end

  def oauth_callback(id, "stop", %{"ref" => ref}) when is_reference(ref) do
    with :ok <- permit(id, "providers:configure") do
      HalC2.OAuthCallback.stop(ref)
    end
  end

  def oauth_callback(_id, method, _input),
    do: {:error, "oauthCallback has no method #{inspect(method)} taking that input."}

  @doc false
  # Non-blocking re-probe of provider instances whose configuration or ephemeral
  # route changed, so model catalogs and auth status refresh without waiting for the
  # background timer.
  def reprobe_instances(ids) when is_list(ids) do
    ids = Enum.uniq(ids)

    if ids != [] do
      settings = HalC2.Settings.settings() || %{}
      pairs = Enum.map(ids, &{&1, target_driver(settings, &1)})

      claude_ids = for {inst_id, "claudeAgent"} <- pairs, do: inst_id

      if claude_ids != [] do
        try do
          HalC2.Claude.Provider.forget_auth(claude_ids)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end

      Task.start(fn ->
        for {inst_id, driver} <- pairs do
          reprobe_instance(inst_id, driver)
        end
      end)
    end

    :ok
  end

  defp reprobe_instance(id, "claudeAgent") do
    HalC2.Claude.Provider.load([id])
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp reprobe_instance(id, "codex") do
    if HalC2.Codex.Provider.installed?(id) do
      HalC2.Codex.Provider.load(id)
      HalC2.Settings.notify_providers()
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp reprobe_instance(id, _driver) do
    if HalC2.Acp.installed?(id) do
      HalC2.Acp.reload(id)
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp target_driver(settings, id) do
    case get_in(settings, ["providerInstances", id, "driver"]) do
      driver when is_binary(driver) and driver != "" -> driver
      _ -> id
    end
  end

  defp reject_plugin_owned_targets(routes) do
    settings = HalC2.Settings.settings() || %{}

    plugin_owned =
      for {plugin_id, _config} <- settings["plugins"] || %{},
          inst_id <- added_instances(settings, plugin_id),
          into: MapSet.new(),
          do: inst_id

    case Enum.find(Map.keys(routes), &MapSet.member?(plugin_owned, &1)) do
      nil ->
        :ok

      inst_id ->
        {:error,
         "Route target #{inspect(inst_id)} is a plugin instance: providerRoutes only targets local or user-owned instances."}
    end
  end

  defp provider_route_targets do
    settings = HalC2.Settings.settings() || %{}

    plugin_owned =
      for {plugin_id, _config} <- settings["plugins"] || %{},
          inst_id <- added_instances(settings, plugin_id),
          into: MapSet.new(),
          do: inst_id

    instances = settings["providerInstances"] || %{}

    builtin_ids = [
      {"claudeAgent", "claudeAgent"},
      {"codex", "codex"},
      {"opencode", "opencode"},
      {"pi", "pi"}
    ]

    extra_builtins =
      for driver <- ~w(grok muse cursor antigravity),
          HalC2.Acp.installed?(driver) or HalC2.Settings.switch(settings, driver) == true,
          do: {driver, driver}

    builtin_map =
      for {id, driver} <- builtin_ids ++ extra_builtins, into: %{} do
        entry = if is_map(instances[id]), do: instances[id], else: %{}
        {id, build_route_target(id, driver, entry)}
      end

    ordered_builtins =
      for {id, _driver} <- builtin_ids ++ extra_builtins, uniq: true, do: builtin_map[id]

    ordered_users =
      for {id, %{"driver" => driver} = entry} <- instances,
          is_binary(driver),
          not Map.has_key?(builtin_map, id),
          not MapSet.member?(plugin_owned, id),
          not String.starts_with?(id, "plugin_") do
        {id, build_route_target(id, driver, entry)}
      end
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    ordered_builtins ++ ordered_users
  end

  defp build_route_target(id, driver, entry) do
    agent_id =
      case get_in(entry, ["config", "agentId"]) do
        val when is_binary(val) and val != "" -> val
        _ -> nil
      end

    display_name =
      case entry["displayName"] do
        val when is_binary(val) ->
          case String.trim(val) do
            "" -> nil
            trimmed -> trimmed
          end

        _ ->
          nil
      end

    %{
      "instanceId" => id,
      "driver" => driver,
      "agentId" => agent_id,
      "installed" => target_installed?(id, driver),
      "enabled" => target_enabled?(id, driver),
      "displayName" => display_name
    }
  end

  defp target_installed?(id, "claudeAgent"), do: HalC2.Claude.Provider.installed?(id)
  defp target_installed?(id, "codex"), do: HalC2.Codex.Provider.installed?(id)
  defp target_installed?(id, _driver), do: HalC2.Acp.installed?(id)

  defp target_enabled?(id, "claudeAgent"), do: HalC2.Settings.instance_enabled?(id, "claudeAgent")
  defp target_enabled?(id, "codex"), do: HalC2.Settings.instance_enabled?(id, "codex")
  defp target_enabled?(id, _driver), do: HalC2.Acp.enabled?(id)

  @doc """
  The ids of the provider instances the host recorded adding for plugin `id` in
  `settings` (`provider_instances/3`). The save that deletes one of them drops its id
  from the record (`seal_records/3`), so one the user adds later under that id is theirs.
  """
  def added_instances(settings, id), do: ids(settings, id, "providerInstances")

  @doc """
  The ids of the provider instances of plugin `id` the host took out of `settings` as
  the plugin stopped being installed, on and granted (`HalC2.Plugins`), and the plugin
  has not put or removed since. The save that gives the user an instance under one of
  them drops it (`seal_records/3`): that id is the user's now, not the plugin's to put.
  """
  def released_instances(settings, id), do: ids(settings, id, "releasedInstances")

  defp ids(settings, id, key) do
    case get_in(settings, ["plugins", id, key]) do
      ids when is_list(ids) -> Enum.filter(ids, &is_binary/1)
      _ -> []
    end
  end

  @doc """
  Keeps the records of `added_instances/2` the host's as `HalC2.Settings` saves
  `settings` over `current`. A document a client wrote (`client?`) gets the whole
  `plugins` key from `current`: whether a plugin is on, what it was granted, its settings
  and its records (`added_instances/2`, `released_instances/2`) change only through
  `HalC2.Plugins` (`plugins.enable`, `plugins.disable`, `plugins.saveSettings`), which
  check the scopes and consent each needs; a copy the client held, or edited, cannot move
  them. Every saved document keeps only the recorded ids whose instance it still holds,
  so the save that deletes a plugin's instance ends the plugin's hold on that id before
  anything reconciles; and only the released ids it holds no instance under, so one the
  user takes is not the plugin's.
  """
  def seal_records(settings, current, client?) do
    settings = if client?, do: plugins_from(settings, current), else: settings

    case settings do
      %{"plugins" => %{} = plugins} ->
        held = settings["providerInstances"]
        held = if is_map(held), do: held, else: %{}

        plugins =
          Map.new(plugins, fn
            {id, %{} = config} ->
              {id,
               config
               |> filter_record("providerInstances", &Map.has_key?(held, &1))
               |> filter_record("releasedInstances", &(not Map.has_key?(held, &1)))}

            other ->
              other
          end)

        %{settings | "plugins" => plugins}

      _ ->
        settings
    end
  end

  defp filter_record(config, key, keep?) do
    case config do
      %{^key => ids} when is_list(ids) -> %{config | key => Enum.filter(ids, keep?)}
      _ -> config
    end
  end

  defp plugins_from(client, current) do
    case Map.fetch(current, "plugins") do
      {:ok, plugins} -> Map.put(client, "plugins", plugins)
      :error -> Map.delete(client, "plugins")
    end
  end

  defp record(settings, id, fun) do
    plugins = settings["plugins"] || %{}
    config = plugins[id] || %{}
    ids = fun.(added_instances(settings, id))
    Map.put(settings, "plugins", Map.put(plugins, id, Map.put(config, "providerInstances", ids)))
  end

  defp put_instance(settings, id, instance_id, instance) do
    if users?(settings, id, instance_id) do
      settings
    else
      settings
      |> Map.put(
        "providerInstances",
        Map.put(settings["providerInstances"] || %{}, instance_id, instance)
      )
      |> record(id, &Enum.uniq(&1 ++ [instance_id]))
      |> unrelease(id, instance_id)
    end
  end

  defp unrelease(settings, id, instance_id) do
    case released_instances(settings, id) do
      [] -> settings
      ids -> put_in(settings, ["plugins", id, "releasedInstances"], List.delete(ids, instance_id))
    end
  end

  # Whether `settings` holds an instance under that id the plugin did not add.
  defp users?(settings, id, instance_id),
    do:
      Map.has_key?(settings["providerInstances"] || %{}, instance_id) and
        instance_id not in added_instances(settings, id)

  defp not_users(settings, id, instance_id) do
    if users?(settings, id, instance_id),
      do:
        {:error,
         "#{instance_id} is a provider instance of the user's: a plugin reaches only the ones it added."},
      else: :ok
  end

  # Instance ids are slugs of at most 64 characters (`ProviderInstanceId`); the
  # plugin's id is part of it, so an id a slug cannot hold is refused too.
  defp instance_id(id, name) when is_binary(name) do
    instance_id = "plugin_#{id}_#{name}"

    if name =~ ~r/^[a-z0-9][a-z0-9-]*$/ and instance_id =~ ~r/^[a-zA-Z][a-zA-Z0-9_-]*$/ and
         String.length(instance_id) <= 64,
       do: {:ok, instance_id},
       else:
         {:error,
          "#{inspect(name)} cannot name a provider instance: use lowercase letters, digits and dashes, and keep plugin_#{id}_<name> to 64 letters, digits, dashes and underscores."}
  end

  defp instance_id(_id, name), do: {:error, "#{inspect(name)} cannot name a provider instance."}

  defp driver(%{"driver" => driver}) when is_binary(driver) do
    if driver =~ ~r/^[a-zA-Z][a-zA-Z0-9_-]*$/,
      do: :ok,
      else: {:error, "#{inspect(driver)} is not a provider driver."}
  end

  defp driver(_instance), do: {:error, "A provider instance names its driver (\"driver\")."}

  defp valid(:ok), do: :ok
  defp valid({:error, %{"message" => message}}), do: {:error, message}

  # Without a running settings server `HalC2.Settings.update/1` edits the file and says `:ok`.
  defp saved({:ok, _version}), do: :ok
  defp saved(:ok), do: :ok
  defp saved({:error, message}), do: {:error, message}

  @doc """
  The user's browser profiles and the cookies written into them
  (`HalC2.BrowserProfiles`). Needs `browserProfiles:writeCookies`, the listing
  included: a plugin lists the profiles to offer them as destinations, and no
  other read is offered — a profile's cookies are its signed-in sessions, and
  writing is the whole of what a plugin may do with them. Where the machine's policy
  turns the import off, both are refused, naming the organization; clearing is not.

    * `"list"` → `%{"profiles" => [%{"id", "name", "kind"}], "defaultProfileId"}`,
      the resolved profiles, built-ins first; the incognito one's `kind` says
      cookies cannot be kept there.
    * `"putCookies"` `%{"profileId", "cookies"}` →
      `%{"imported", "skipped", "skippedDomains"}`. A cookie is `%{"name",
      "value", "domain", "path" ("/" when left out), "secure", "httpOnly",
      "hostOnly", "sameSite" ("lax", "strict" or "none"; absent leaves the
      browser's own default), "expiresAt" (an ISO 8601 time; absent ends with
      the session)}`. A leading dot in the domain makes it a domain cookie, as
      the source kept it. One written again under the same name, domain and path
      replaces it; one already expired, or that does not hold, is skipped and
      its domain named, up to a cap. The write is refused whole when the profile
      is not there, is incognito, or carries more than one write may.
    * `"clearCookies"` `%{"profileId"}` → `%{"cleared" => true}`: the cookies
      the MC holds for the profile go, held or not; the profile stays.
  """
  def browser_profiles(id, "list", _input) do
    with :ok <- permit(id, "browserProfiles:writeCookies") do
      settings = HalC2.Settings.settings()

      if refusal = HalC2.BrowserProfiles.import_refusal(),
        do: {:error, refusal},
        else:
          {:ok,
           %{
             "profiles" => HalC2.BrowserProfiles.resolved(settings),
             "defaultProfileId" => HalC2.BrowserProfiles.default_profile_id(settings)
           }}
    end
  end

  def browser_profiles(id, "putCookies", %{"profileId" => profile_id, "cookies" => cookies})
      when is_binary(profile_id) do
    with :ok <- permit(id, "browserProfiles:writeCookies"),
         do: HalC2.BrowserProfiles.put_cookies(profile_id, cookies)
  end

  def browser_profiles(id, "clearCookies", %{"profileId" => profile_id})
      when is_binary(profile_id) do
    with :ok <- permit(id, "browserProfiles:writeCookies"),
         :ok <- HalC2.BrowserProfiles.clear_cookies(profile_id),
         do: {:ok, %{"cleared" => true}}
  end

  def browser_profiles(_id, method, _input),
    do: {:error, "browserProfiles has no method #{inspect(method)} taking that input."}

  @doc """
  `pullRequests.<method>` as a client calls it (`HalC2.PullRequests.handle/2`), and on
  Forgejo the reads and the review post a reviewer needs
  (`HalC2.PullRequests.plugin_handle/2`).
  """
  def pull_requests(id, method, input) do
    permission = if method in @writes, do: "pullRequests:write", else: "pullRequests:read"
    with :ok <- permit(id, permission), do: HalC2.PullRequests.plugin_handle(method, input)
  end

  @doc """
  How the plugin's own clone fetches the Forgejo repository of pull request `ref`
  over HTTP: `{:ok, %{"url", "username", "token"}}`, with the token the MC signs in to
  that server with (nil when it has none to give). A token is git's to send, never to
  log or show. Needs `pullRequests:write`: the token can do whatever the MC's login
  can, writes included, so reading pull requests is not enough to be handed it.
  """
  def pull_request_fetch(id, ref) do
    with :ok <- permit(id, "pullRequests:write"), do: HalC2.PullRequests.fetch_access(ref)
  end

  @doc """
  Who opened a pull request and who asked for its review, with the standing GitHub
  or Forgejo gives each (`HalC2.PullRequests.trust/1`). Needs `pullRequests:read`.
  """
  def pull_request_trust(id, ref) do
    with :ok <- permit(id, "pullRequests:read"), do: HalC2.PullRequests.trust(ref)
  end

  @doc """
  What each of `ref`'s `actors`, authors of comments on the pull request, can do in its
  repository, by account id (`HalC2.PullRequests.roles/1`). Needs `pullRequests:read`.
  """
  def pull_request_roles(id, ref) do
    with :ok <- permit(id, "pullRequests:read"), do: HalC2.PullRequests.roles(ref)
  end

  @doc """
  The account holding `ref`'s `login` on its project's host now, with its immutable
  id (`HalC2.PullRequests.login_account/1`), for a plugin that trusts accounts by
  the logins its settings name. Needs `pullRequests:read`.
  """
  def pull_request_account(id, ref) do
    with :ok <- permit(id, "pullRequests:read"), do: HalC2.PullRequests.login_account(ref)
  end

  @doc """
  Opens a pull request of `cwd`'s checkout with `gh pr create` from `fields`:
  `repository`, `base`, `head`, `title` and `body`. Needs `pullRequests:write`. It is
  something asked for, so it goes through a rate limit pause (`HalC2.GitHub.asked/1`). `{:ok, stdout}`, which names the new pull request,
  or `{:error, detail}`.
  """
  def open_pull_request(id, cwd, fields) do
    args =
      ["pr", "create", "--repo", fields["repository"], "--base", fields["base"]] ++
        ["--head", fields["head"], "--title", fields["title"], "--body-file", "-"]

    opened = fn -> HalC2.GitHub.gh(cwd, args, input: fields["body"] || "", timeout: 120_000) end

    with :ok <- permit(id, "pullRequests:write"),
         {:error, {_, detail}} <- HalC2.GitHub.asked(opened),
         do: {:error, detail}
  end

  @doc """
  A repository's issues, milestones, sub-issues and dependencies, and the boards
  they sit on (`HalC2.Issues.handle/2`). Changes need `issues:write`, and answer
  with the whole issue or milestone only when `issues:read` is granted too.
  """
  def issues(id, method, input) do
    if HalC2.Issues.write?(method) do
      with :ok <- permit(id, "issues:write"),
           {:ok, result} <- HalC2.Issues.handle(method, input),
           do: {:ok, written(id, result)}
    else
      with :ok <- permit(id, "issues:read"), do: HalC2.Issues.handle(method, input)
    end
  end

  # A change answers with what it changed only to a plugin that may also read it;
  # otherwise `issues:write` would read any issue through an empty update.
  defp written(id, result) do
    if granted?(id, "issues:read"),
      do: result,
      else: Map.take(result, ~w(ok repository number url itemId))
  end

  @doc "A thread's sidebar row (`OrchestrationV2ThreadShell`), or nil."
  def thread(id, thread_id) do
    with :ok <- permit(id, "threads:read") do
      case HalC2.Shell.row(node(), thread_id) do
        {"thread", row} -> {:ok, row}
        _ -> {:ok, nil}
      end
    end
  end

  @doc """
  This MC's thread sidebar rows (`OrchestrationV2ThreadShell`), deleted ones and side
  chats left out,
  each with its project's title as `"projectTitle"` (nil when the project is unknown).
  Threads on other machines of the cluster are theirs to show.
  """
  def threads(id) do
    with :ok <- permit(id, "threads:read") do
      {:ok,
       for(
         {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
         row["deletedAt"] == nil and not SideChat.side_chat?(row),
         do: row
       )
       |> ThreadRelay.with_project_titles()}
    end
  end

  @doc """
  Sends the caller `{:hal_c2_threads, rows}` whenever rows of this MC's threads change:
  the changed rows only, shaped as `threads/1`'s, a deleted one with its `"deletedAt"`
  so the plugin can let it go. A project whose row changes sends its threads again,
  so a renamed project's `"projectTitle"` follows. Watch first, then read `threads/1`:
  a change in between comes again. The rows come from a process of the host's
  (`ThreadRelay`, returned as `{:ok, pid}`), linked to the caller and gone with it.
  """
  def watch_threads(id) do
    with :ok <- permit(id, "threads:read") do
      relay = ThreadRelay.start_link(self())
      :ok = HalC2.Shell.subscribe(relay)
      {:ok, relay}
    end
  end

  @doc """
  Starts a thread as `orchestration.launchThread` does (`input` in its shape),
  marked as a `kind` thread of the plugin. `listed: false` keeps it out of the
  thread list. `sandboxed: true` runs its agent in the sandbox `open_sandbox/3`
  made for it, and never on this machine; the plugin must have opened that sandbox
  itself. `tools: :plugin` gives its agent only the tools the plugin offers agents
  (`agentTools`), never the rest of HAL-C2's (`HalC2.Mcp.for_agent/2`).
  `unattended: instead` says nobody watches the thread: a question its agent asks the
  user is refused at once with "Nobody is here to answer." and `instead`, what the agent
  is to do instead, unless the user wrote into the run it works on. Approvals are asked
  as `runtimeMode` has them. A plugin
  whose manifest has `threadsStay` (`HalC2.Plugins.threads_stay?/1`,
  which asks the version that runs first) has its threads marked `"stays"`: its sandbox,
  credentials and checkout for them do not travel, so a moved thread would run without
  them, and moves and exports of them are refused (`HalC2.ThreadArchive.stays/1`), as
  they are of a sandboxed thread. Created by the system, from the server.
  """
  def launch_thread(id, kind, input, opts \\ []) do
    with :ok <- permit(id, "threads:create"),
         :ok <- if(opts[:sandboxed], do: own_sandbox(id, input["threadId"]), else: :ok) do
      mark = %{"id" => id, "kind" => kind, "listed" => Keyword.get(opts, :listed, true)}

      mark =
        if opts[:sandboxed] do
          mark = Map.put(mark, "sandboxed", true)

          if HalC2.ReviewSandbox.opener(input["threadId"]) == id,
            do: Map.put(mark, "sandboxBackend", "agent"),
            else: mark
        else
          mark
        end

      # A built-in review sandbox's agent reads untrusted code: it gets its plugin's tools
      # alone, never the user's connectors and their credentials (`HalC2.Mcp.kept_to/1`).
      mark =
        if opts[:tools] == :plugin or mark["sandboxBackend"] == "agent",
          do: Map.put(mark, "tools", "plugin"),
          else: mark

      mark = if Plugins.threads_stay?(id), do: Map.put(mark, "stays", true), else: mark
      instead = opts[:unattended]
      mark = if is_binary(instead), do: Map.put(mark, "unattended", instead), else: mark

      input
      |> Map.merge(%{"createdBy" => "system", "creationSource" => "server"})
      |> Map.put_new("commandId", "plugin:#{id}:#{HalC2.Environment.uuid4()}")
      |> HalC2.Orchestration.launch_thread(plugin: mark)
    end
  end

  @doc """
  Settles or unsettles a thread the plugin started and shows or hides it in the
  thread list, as `changes` (`"settled"`/`"listed"` booleans) asks
  (`HalC2.Orchestration.organize_plugin_thread/3`).
  """
  def organize_thread(id, thread_id, changes) do
    with :ok <- permit(id, "threads:organize"),
         do: HalC2.Orchestration.organize_plugin_thread(thread_id, id, changes)
  end

  @doc """
  Makes the sandbox thread `thread_id` will review in, before the thread is launched
  with `sandboxed: true`: `HalC2.ReviewSandbox.open/1` for the `"os"` and `"microvm"`
  tiers, whose checkout and clone must be in the plugin's `data_dir/1`, else
  `HalC2.OpenShell.Review.open/1` (`spec` is theirs without `:thread_id`).
  `{:ok, %{sandbox, deadline}}` or `{:error, message}`, the message of an OpenShell
  sandbox that was made and then lost as `%{"message" => message, "lost" => true}`: the
  review may get through in a new one, on a thread of its own.
  """
  def open_sandbox(id, thread_id, spec) do
    args = Map.merge(spec, %{thread_id: thread_id, owner: id})
    tier = Map.get(args, :tier) || Map.get(args, "tier") || "openshell"
    agent = HalC2.ReviewSandbox.tier?(tier)

    with :ok <- permit(id, "threads:create"),
         :ok <-
           if(agent,
             do: own_paths(id, [args[:checkout] || args[:workspace], args[:clone]]),
             else: :ok
           ),
         :ok <- own_thread(id, thread_id) do
      if agent,
        do: HalC2.ReviewSandbox.open(Map.put(args, :tier, tier)),
        else: HalC2.OpenShell.Review.open(args)
    end
  end

  # A built-in tier mounts the checkout and the clone into the sandbox, so a plugin
  # names only folders of its own: real paths inside its `data_dir/1`.
  defp own_paths(id, paths) do
    with {:ok, own} <- HalC2.Paths.real(data_dir(id)) do
      if Enum.all?(paths, &(&1 == nil or own_path?(&1, own))),
        do: :ok,
        else: {:error, "A review sandbox mounts only folders in its plugin's own data."}
    end
  end

  defp own_path?(path, own) when is_binary(path) do
    case HalC2.Paths.real(path) do
      {:ok, real} -> real == own or String.starts_with?(real, own <> "/")
      _ -> false
    end
  end

  defp own_path?(_path, _own), do: false

  @doc """
  Whether this machine can open the plugin's sandboxes for `tier` (`"os"`, `"microvm"`,
  or `"openshell"`), asked each time.
  """
  def sandboxes_ready?(id, tier \\ "openshell") do
    if permit(id, "threads:create") == :ok do
      if HalC2.ReviewSandbox.tier?(tier),
        do: HalC2.ReviewSandbox.ready?(tier),
        else: HalC2.OpenShell.Review.ready?()
    else
      false
    end
  end

  @doc """
  Why no OpenShell review sandbox could run provider instance `instance`'s agent now
  (`HalC2.OpenShell.Review.route/1`: no API key, a proxy the sandbox cannot reach), or
  nil. An MC without OpenShell has no such sandbox to say it of (`sandboxes_ready?/2`).
  A `providers.changed` event says when to ask again.
  """
  def sandbox_refusal(id, instance) do
    with :ok <- permit(id, "threads:create"),
         false <- HalC2.OpenShell.endpoint() == {:error, :not_installed},
         {:error, message} <- HalC2.OpenShell.Review.route(instance) do
      message
    else
      _ -> nil
    end
  end

  @doc """
  Machine readiness for every review sandbox backend (`"os"`, `"microvm"`, `"openshell"`),
  for plugin settings UIs: `%{"ready" => boolean}` each, with the `"reason"` of one that
  is not ready.
  """
  def sandbox_machines(id) do
    if permit(id, "threads:create") == :ok do
      %{
        "os" => HalC2.ReviewSandbox.machine_status("os"),
        "microvm" => HalC2.ReviewSandbox.machine_status("microvm"),
        "openshell" => HalC2.OpenShell.Review.machine_status()
      }
    else
      %{}
    end
  end

  @doc """
  Closes/deletes the sandbox of thread `thread_id`, if it has one: its agent can run no
  more. `reason` says why for `sandbox_ended/2`.
  """
  def close_sandbox(id, thread_id, reason \\ nil) do
    with :ok <- permit(id, "threads:organize"),
         :ok <- own_thread(id, thread_id) do
      review_opener = HalC2.ReviewSandbox.opener(thread_id)
      openshell_opener = HalC2.OpenShell.Review.opener(thread_id)

      cond do
        review_opener != nil ->
          HalC2.ReviewSandbox.close(thread_id, reason, id)

        openshell_opener != nil ->
          HalC2.OpenShell.Review.close(thread_id, reason, id)

        true ->
          _ = HalC2.ReviewSandbox.close(thread_id, reason, id)
          HalC2.OpenShell.Review.close(thread_id, reason, id)
      end
    end
  end

  @doc """
  Why the sandbox of thread `thread_id` went before its agent was done, as a
  sentence (a time, output, token or storage limit, storage that could not be measured, a
  disk almost full, a lease that was lost, or that the sandbox server could not tell), or
  nil.
  """
  def sandbox_ended(id, thread_id) do
    with :ok <- permit(id, "threads:create") do
      cond do
        HalC2.ReviewSandbox.opener(thread_id) == id ->
          case HalC2.ReviewSandbox.ended_settled(thread_id) do
            reason when reason in ~w(time tokens storage unmeasured disk restart) ->
              HalC2.ReviewSandbox.ended_text(reason)

            :unsettled ->
              "The review's sandbox server was too busy to say whether it hit a limit."

            _ ->
              nil
          end

        HalC2.OpenShell.Review.opener(thread_id) in [nil, id] ->
          case HalC2.OpenShell.Review.ended_settled(thread_id) do
            reason when reason in ~w(time output tokens) ->
              HalC2.OpenShell.Review.ended_text(reason)

            :unsettled ->
              "The review's sandbox server was too busy to say whether it hit a limit."

            _ ->
              nil
          end

        true ->
          nil
      end
    end
  end

  # A sandbox is its plugin's: one for a thread another plugin started, or that
  # another plugin opened or closed first (`HalC2.OpenShell.Review.opener/1`), is not.
  # The thread's own mark outlives the review process's table across a restart.
  defp own_thread(id, thread_id) do
    case HalC2.Streams.get(thread_id, "thread", thread_id) do
      %{"plugin" => %{"id" => ^id}} -> :ok
      nil -> :ok
      _ -> {:error, "Thread #{thread_id} was not started by #{id}."}
    end
  end

  defp own_sandbox(id, thread_id) do
    if is_binary(thread_id) and
         (HalC2.ReviewSandbox.opener(thread_id) == id or
            HalC2.OpenShell.Review.opener(thread_id) == id),
       do: :ok,
       else: {:error, "A sandboxed thread runs only in a sandbox its plugin opened for it."}
  end

  @doc """
  Stops a thread the plugin started, waiting for its agent to be gone
  (`HalC2.Orchestration.stop_plugin_thread/3`).
  """
  def stop_thread(id, thread_id) do
    with :ok <- permit(id, "threads:organize"),
         do: HalC2.Orchestration.stop_plugin_thread(thread_id, id)
  end

  @doc """
  Whether a thread the plugin started has a run under way on this MC, so its agent can
  still finish what it was asked. A plugin that restarted learns here which of its
  threads worked on without it: the end of a turn that came meanwhile is not told again
  (`thread_run/2` says how it ended). Needs `threads:organize`; without it, or for
  another's thread, false.
  """
  def thread_running?(id, thread_id) do
    with :ok <- permit(id, "threads:organize"),
         :ok <- own_thread(id, thread_id) do
      HalC2.Streams.read(thread_id, fn stream ->
        stream
        |> HalC2.StreamState.list("run")
        |> Enum.any?(&HalC2.Orchestration.run_under_way?/1)
      end)
    else
      _ -> false
    end
  end

  @doc """
  How the latest run of a thread the plugin started went, for a plugin that may have
  missed its `turn.finished` event: `:running` while one is under way, else
  `{:ended, ended}` in that event's words, with `"status"`, `"endedAt"`, and for a
  failure `"error"`, `"errorClass"` and `"resetAt"` as far as they are known. A run the
  MC cut off as it stopped or started again, which no event tells of, has `"cutOffBy"`
  (`"shutdown"` or `"restart"`) too. The end is here before its event is sent, so a
  plugin that acts on both must act on one of them alone. Nil when no run of the thread
  left the queue. Needs `threads:organize`; without it, or for another's thread, nil.
  """
  def thread_run(id, thread_id) do
    with :ok <- permit(id, "threads:organize"),
         :ok <- own_thread(id, thread_id) do
      HalC2.Streams.read(thread_id, fn stream ->
        runs = HalC2.StreamState.list(stream, "run")

        if Enum.any?(runs, &HalC2.Orchestration.run_under_way?/1),
          do: :running,
          else: ended_run(stream, runs)
      end)
    else
      _ -> nil
    end
  end

  @doc """
  The MCP servers of the live agent session of a thread the plugin started, and what
  state the agent says each is in, for a log: `{:ok, [%{"name" => name, "state" =>
  state}]}`, never an address, header, argument or error. `{:error, why}` without a live
  session, for an agent that does not say, or one that does not answer within seconds
  (`HalC2.Orchestration.McpServers`). Needs `threads:organize`.
  """
  def mcp_servers(id, thread_id) do
    with :ok <- permit(id, "threads:organize"),
         :ok <- own_thread(id, thread_id),
         do: HalC2.Orchestration.McpServers.states(thread_id)
  end

  # One still queued, or cancelled in the queue, never ran; one that failed before its
  # provider started did end.
  defp ended_run(stream, runs) do
    ended? = fn run ->
      run["completedAt"] != nil and (run["status"] != "cancelled" or run["startedAt"] != nil)
    end

    if run = runs |> Enum.filter(ended?) |> HalC2.Projection.Shell.latest_run() do
      items = HalC2.StreamState.list(stream, "turn-item")

      failure =
        HalC2.Projection.ThreadError.latest_root_provider_failure(run, items) || run["failure"]

      ended = %{"status" => run["status"], "endedAt" => run["completedAt"]}
      cut_off = Map.reject(%{"cutOffBy" => run["cutOffBy"]}, fn {_, by} -> by == nil end)
      {:ended, ended |> Map.merge(cut_off) |> Map.merge(HalC2.Plugins.failure_event(failure))}
    end
  end

  @doc """
  Calls `function` of the plugin's MC part with `args` on every other machine of
  the cluster connected now, all at once:
  `[%{"machine" => label, "node" => node, "result" => result}]`. One that does not
  run the plugin, or runs a version without `function`, answers `:none`. One out of
  reach, or that runs a version without this call, is left out, so a plugin that
  defers to its peers keeps working alone. One still connected that does not answer
  within `timeout`, or fails to, answers `:unanswered`: it may hold anything, so a
  plugin that defers to it waits for it as for one that cannot say.
  """
  def peers(id, function, args, timeout \\ 5_000) do
    nodes = Node.list()
    results = :erpc.multicall(nodes, __MODULE__, :peer, [id, function, args], timeout)

    answers =
      for {node, result} <- Enum.zip(nodes, results),
          answer = answer(result),
          do: Map.put(answer, "node", to_string(node))

    if Enum.any?(answers, &(&1["result"] == :unanswered)) do
      labels = cluster_machines(id)

      Enum.map(answers, fn
        %{"result" => :unanswered, "node" => node} = answer ->
          Map.put(answer, "machine", labels[node] || node)

        answer ->
          answer
      end)
    else
      answers
    end
  end

  @doc """
  Calls `function` of the plugin's MC part with `args` on the machine `node` (as
  `peers/4` names it) alone, answering as `peers/4` does for it:
  `%{"machine" => label, "node" => node, "result" => result}`, where the result is
  `:none` when that machine does not run the plugin or a version with `function`,
  and `:unanswered` when it is out of reach or does not answer within `timeout`.
  """
  def peer_call(id, node, function, args, timeout \\ 30_000) do
    answer =
      try do
        :erpc.call(
          String.to_existing_atom(node),
          __MODULE__,
          :peer,
          [id, function, args],
          timeout
        )
      catch
        _, _ -> :unanswered
      end

    case answer do
      {:ok, %{"result" => _} = answer} -> Map.put(answer, "node", node)
      _ -> %{"machine" => node, "node" => node, "result" => :unanswered}
    end
  end

  defp answer({:ok, {:ok, %{} = answer}}), do: answer
  # An MC from before `peer/3` named its machine says only `:none` for a plugin it
  # does not run, or a function that plugin lacks.
  defp answer({:ok, :none}), do: %{"result" => :none}
  defp answer({:ok, _other}), do: nil
  defp answer({:error, {:erpc, :noconnection}}), do: nil
  defp answer({:error, {:exception, :undef, [{__MODULE__, :peer, _, _} | _]}}), do: nil
  defp answer(_silent), do: %{"result" => :unanswered}

  @doc false
  def peer(id, function, args) do
    with {:ok, module, _context} <- GenServer.call(Plugins, {:context, id}),
         true <- function_exported?(module, function, length(args)) do
      {:ok, %{"machine" => HalC2.Environment.label(), "result" => apply(module, function, args)}}
    else
      _ -> {:ok, %{"machine" => HalC2.Environment.label(), "result" => :none}}
    end
  end

  @doc """
  Whether the machine `node` (as `peers/4` names it) is no longer one this machine
  is clustered with: removed, switched off, or this MC's cluster is off. False when
  the cluster does not run here, or the node is not an MC's.
  """
  def left_cluster?(_id, node) do
    with ["hal_c2", host] <- node |> to_string() |> String.split("@", parts: 2),
         pid when pid != nil <- Process.whereis(HalC2.Cluster) do
      member = String.replace_suffix(host, ".hal-c2", "")

      case HalC2.Cluster.status() do
        %{"clustered" => true, "members" => members} ->
          not Enum.any?(members, &(&1["id"] == member and not &1["off"]))

        _ ->
          true
      end
    else
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  @doc """
  The other machines of this machine's cluster, by node as `peers/4` names it, with
  their labels: every member not switched off, whether it is in reach now or has
  never been. Empty when the cluster does not run here or is off.
  """
  def cluster_machines(_id) do
    case Process.whereis(HalC2.Cluster) && HalC2.Cluster.status() do
      %{"clustered" => true, "members" => members} ->
        for %{"id" => member} = entry <- members,
            not entry["off"],
            into: %{},
            do: {to_string(HalC2.Cluster.mc_name(member)), entry["label"] || member}

      _ ->
        %{}
    end
  catch
    :exit, _ -> %{}
  end

  @doc """
  Steers run `run_id` of `thread_id` with `text`, as a user's steer does, and only it:
  a run that has ended, is being stopped, or whose provider cannot take a message while
  it works refuses it, and the message is neither queued nor kept (`steerOnly`). Needs
  `threads:steer`. `{:ok, receipt}` once the message was handed to the provider, or
  `{:error, message}`, also when `run_id` names no run of the thread. The receipt's
  `"confirmed"` is false when the provider's runtime did not answer in time: it still
  holds the message and may hand it on, but nobody heard it taken. Its `"ordinal"` is the
  thread's last place then: an item heard with a higher one (`observe/2`'s
  `"ordinal"`) started after the provider took the message, and any other may have
  been under way before the agent was sent it.
  """
  def steer(id, thread_id, run_id, text) when is_binary(text) and text != "" do
    with :ok <- permit(id, "threads:steer"),
         :ok <- run_of(thread_id, run_id) do
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "plugin:#{id}:#{HalC2.Environment.uuid4()}",
        "threadId" => thread_id,
        "text" => text,
        "attachments" => [],
        "createdBy" => "system",
        "creationSource" => "server",
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run_id},
        "steerOnly" => true
      })
      |> case do
        {:ok, receipt} ->
          last = HalC2.Streams.read(thread_id, &(HalC2.Orchestration.next_ordinal(&1) - 1))
          {:ok, Map.put(receipt, "ordinal", last)}

        refused ->
          refused
      end
    end
  end

  # A steer naming no run is refused as the orchestration refuses any steer meant only
  # for its run that names none.
  defp run_of(thread_id, run_id) when is_binary(run_id) and run_id != "" do
    if HalC2.Streams.get(thread_id, "run", run_id),
      do: :ok,
      else: {:error, "Thread #{thread_id} has no run #{run_id}."}
  end

  defp run_of(_thread_id, _run_id), do: :ok

  @doc """
  Shows `message` in `thread_id`'s timeline, in run `run_id`, as a notice from the
  plugin (`system_notice`, with its `pluginId`). `opts`: `title` (the message when
  left out) and `interrupt: true`, which offers a button that stops the run while it
  works. Needs `threads:notice`. `{:ok, item_id}`, or `{:error, message}` when the
  thread has no such run.
  """
  def notice(id, thread_id, run_id, message, opts \\ []) when is_binary(message) do
    alias HalC2.Orchestration.Entities

    with :ok <- permit(id, "threads:notice") do
      item_id = "turn-item:plugin:#{id}:#{HalC2.Environment.uuid4()}"
      title = Keyword.get(opts, :title) || message

      fields =
        %{"title" => title, "message" => message, "pluginId" => id}
        |> then(&if(opts[:interrupt], do: Map.put(&1, "actions", ["interrupt"]), else: &1))

      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        case HalC2.StreamState.get(stream, "run")[run_id] do
          %{} = run ->
            ids = %{
              thread: thread_id,
              run: run_id,
              root_node: run["rootNodeId"],
              provider_thread: run["providerThreadId"]
            }

            item =
              Entities.turn_item(
                ids,
                item_id,
                "system_notice",
                HalC2.Orchestration.next_ordinal(stream),
                "completed",
                Entities.now(),
                fields
              )

            {[HalC2.Orchestration.create("turn-item", item_id, item)], {:ok, item_id}}

          nil ->
            {[], {:error, "Thread #{thread_id} has no run #{run_id}."}}
        end
      end)
    end
  end

  @doc """
  Asks the user's text generation model (`HalC2.TextGeneration.for_plugin/2`) for an
  object with the `schema`'s keys (`%{"key" => "string" | "boolean"}`), in an empty
  directory: `{:ok, object, usage}`, where `usage` is `%{"instanceId", "model",
  "inputTokens", "cachedInputTokens", "outputTokens", "costUsd", "estimated"}`
  (`estimated` when the provider reports none, from the lengths of the prompt and the
  answer), or `{:error, message}`. Needs `textGeneration`.
  """
  def generate(id, prompt, schema) when is_binary(prompt) and is_map(schema) do
    with :ok <- permit(id, "textGeneration"),
         {:ok, schema} <- generation_schema(schema) do
      case HalC2.TextGeneration.for_plugin(prompt, schema) do
        {:ok, out, usage} -> {:ok, out, usage}
        {:error, {:unavailable, message}} -> {:error, message}
        {:error, message} when is_binary(message) -> {:error, message}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  defp generation_schema(schema) do
    Enum.reduce_while(schema, {:ok, %{}}, fn
      {key, type}, {:ok, acc} when is_binary(key) and type in ["string", "boolean"] ->
        {:cont, {:ok, Map.put(acc, key, String.to_existing_atom(type))}}

      {key, _type}, _acc ->
        {:halt, {:error, "#{inspect(key)} is not a key with type \"string\" or \"boolean\"."}}
    end)
  end

  @ended ~w(completed interrupted failed cancelled)
  # What a plugin reads of an item in a turn a rewind dropped: which call it was.
  @named ~w(itemId itemType tool status ordinal)

  @doc """
  The turns `thread_id` ran, oldest first, the newest `limit` (50 when left out) of
  those that ended: `%{"runId", "ordinal", "status", "provider", "instanceId", "model",
  "startedAt", "completedAt", "tokenUsage", "items"}`, each item as plugins hear it
  (`HalC2.Orchestration.TurnWriter.observed_item/1`), in the turn's order. What a
  plugin that hears turns missed while it was not running. Needs `turns:observe`.
  `{:error, {:gone, message}}` when there is no such thread or it was deleted: its
  turns will never be read. `{:error, {:away, message}}` while it is on another MC,
  which keeps its turns until it moves back here (`HalC2.ThreadMove`).

  `"subagents"` says whether a provider's own subagent worked during the turn, started
  in it or before: plugins hear a subagent's calls as its parent turn's
  (`HalC2.Orchestration.NativeSubagent.observe/2`), but its child thread keeps them,
  so the turn's `"items"` do not have them.

  A Claude web search or fetch has no output here, only what was asked for; the plugin
  that hears the turn as it runs does get the result.

  `"provider"` is the driver the turn ran on (`"claudeAgent"`, `"codex"`, ...), kept
  with the thread, so it is known after the instance the turn ran on is deleted and
  `providers/0` no longer lists it.

  `before: run_id` keeps only the turns that ended before run `run_id` started (a lower
  ordinal), whether that run ended or not, and takes `limit` of those: a plugin that
  hears of a turn late, after more turns ended, still gets the turns before it. A run
  the thread does not have cuts nothing off.

  `after: run_id` keeps only the turns that started after run `run_id` (a higher
  ordinal) and takes the oldest `limit` of those, `after: nil` the oldest `limit` of
  all: a plugin reads a thread's whole history forwards a page at a time, each page
  after the last turn of the one before. A run the thread does not have cuts nothing
  off.

  `dropped: true` reads, instead of those turns, the ones a rewind dropped from this
  thread's conversation (`"status"` `"rolled_back"`), which the MC keeps: what they
  brought in may have reached another thread before, by a fork merged back or by
  delegating. Their items say which calls they were (`"itemId"`, `"itemType"`, `"tool"`,
  `"status"`, `"ordinal"`) and nothing of what those were asked or answered, which the
  user took out of the conversation. A fork has its source's dropped turns too, but
  leaves out those dropped before it was taken, which its own conversation never had.
  """
  def history(id, thread_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    {ran?, heard} =
      if opts[:dropped],
        do: {&dropped?/1, &Map.take(&1, @named)},
        else: {&(&1["status"] in @ended), & &1}

    cut =
      if Keyword.has_key?(opts, :after),
        do: {:after, opts[:after]},
        else: {:before, opts[:before]}

    with :ok <- permit(id, "turns:observe") do
      HalC2.Streams.read(thread_id, fn stream ->
        case HalC2.StreamState.get(stream, "thread")[thread_id] do
          nil -> {:error, {:gone, "There is no thread #{thread_id}."}}
          %{"deletedAt" => at} when at != nil -> {:error, {:gone, "#{thread_id} was deleted."}}
          %{"movedTo" => %{}} -> {:error, {:away, "#{thread_id} is on another machine."}}
          _thread -> {:ok, turns(stream, limit, cut, ran?, heard)}
        end
      end)
    end
  end

  @doc """
  The answer run `run_id` of `thread_id` ended with: its last assistant message's
  text, `""` for a run with none or one the thread does not have. For a flow node
  that reads the turn itself rather than have the run keep its text among the
  outputs (`trigger.turn`'s `includeText`). Needs `turns:observe`. Like `history/3`,
  `{:error, {:gone, message}}` when there is no such thread or it was deleted, and
  `{:error, {:away, message}}` while it is on another MC. A run a rewind dropped is gone
  too: the user took what it answered out of the conversation.
  """
  def turn_answer(id, thread_id, run_id) do
    with :ok <- permit(id, "turns:observe") do
      HalC2.Streams.read(thread_id, fn stream ->
        case HalC2.StreamState.get(stream, "thread")[thread_id] do
          nil -> {:error, {:gone, "There is no thread #{thread_id}."}}
          %{"deletedAt" => at} when at != nil -> {:error, {:gone, "#{thread_id} was deleted."}}
          %{"movedTo" => %{}} -> {:error, {:away, "#{thread_id} is on another machine."}}
          _thread -> kept_answer(stream, run_id)
        end
      end)
    end
  end

  defp kept_answer(stream, run_id) do
    case HalC2.StreamState.get(stream, "run")[run_id] do
      %{"status" => "rolled_back"} -> {:error, {:gone, "The turn was rewound."}}
      _run -> {:ok, HalC2.Flows.turn_answer(stream, run_id)}
    end
  end

  @doc """
  The threads of project `project_id` on this MC that are not deleted, oldest first:
  `%{"id", "createdAt", "updatedAt", "latestUserMessageAt", "latestRunCompletedAt"}`,
  `latestUserMessageAt` nil for a thread never sent a message. For a plugin that learns
  from a project's earlier turns (`history/3` reads each thread's). A thread moved to
  another machine is that machine's. Needs `turns:observe`.
  """
  def project_threads(id, project_id) do
    with :ok <- permit(id, "turns:observe") do
      {:ok,
       for(
         {{_mc, _}, {"thread", row}} <-
           HalC2.Shell.query(mc: :local, kind: "thread", where: %{"projectId" => project_id}),
         row["deletedAt"] == nil and not SideChat.side_chat?(row),
         do:
           Map.take(
             row,
             ~w(id createdAt updatedAt latestUserMessageAt latestRunCompletedAt)
           )
       )
       |> Enum.sort_by(&{&1["createdAt"] || "", &1["id"]})}
    end
  end

  @doc """
  Whether run `run_id` of `thread_id` is under way on this MC. Not once it ended, nor a
  run or thread this MC does not have: a plugin that never heard a turn end learns here
  that it will not. Needs `turns:observe`; without it, false.
  """
  def run_active?(id, thread_id, run_id) do
    granted?(id, "turns:observe") and
      HalC2.Orchestration.run_under_way?(HalC2.Streams.get(thread_id, "run", run_id))
  end

  @doc """
  The thread that delegated `thread_id` (`delegate_task`, or a provider's own subagent),
  from its stream: `{:ok, parent id}`, or `{:ok, nil}` for a thread no thread delegated
  or one this MC does not have. Needs `turns:observe`.

  `lineage/2` says this and more. This one stays for the memory plugin's versions up to
  the one that reads `lineage/2`: an upgrade of the MC in place loads this module while
  that version still runs, and a copy in the plugins folder may be such a version.
  """
  def delegated_by(id, thread_id) do
    with {:ok, lineage} <- lineage(id, thread_id),
         do: {:ok, if(lineage["relationship"] == "subagent", do: lineage["parent"])}
  end

  @doc """
  Where `thread_id`'s conversation came from, from its stream: `{:ok, %{"parent",
  "relationship", "at", "merged", "imported", "here", "running"}}`.

  `"relationship"` is `"subagent"` for a thread `"parent"` delegated and `"fork"` for one
  forked from it, `"at"` the ordinal of the run it was forked at; they are nil for any
  other. `"merged"` lists the forks merged back into it that its runs took, `%{"thread",
  "runId", "ordinal", "dropped"}`: the fork, the run that was handed its work, and
  whether a rewind dropped that run since, and the work with it. `"imported"` says
  whether it goes on from a history no run of it has, which `history/3` leaves out. All
  are kept once the thread is deleted or moved away; `"here"` is false then, and for a
  thread this MC never had. `"running"` says whether a run of it is under way, which
  `history/3` leaves out too. Needs `turns:observe`.
  """
  def lineage(id, thread_id) do
    with :ok <- permit(id, "turns:observe") do
      HalC2.Streams.read(thread_id, fn stream ->
        thread = HalC2.StreamState.get(stream, "thread")[thread_id]
        runs = HalC2.StreamState.get(stream, "run")

        {parent, relationship} =
          case thread do
            %{"lineage" => %{"relationshipToParent" => relationship, "parentThreadId" => parent}}
            when relationship in ["subagent", "fork"] and is_binary(parent) ->
              {parent, relationship}

            _thread ->
              {nil, nil}
          end

        merged =
          for %{"type" => "merge_back", "status" => "consumed"} = transfer <-
                HalC2.StreamState.list(stream, "context-transfer") do
            run_id = transfer["targetRunId"]

            %{
              "thread" => transfer["sourceThreadId"],
              "runId" => run_id,
              "ordinal" => runs[run_id]["ordinal"],
              "dropped" => runs[run_id]["status"] == "rolled_back"
            }
          end

        {:ok,
         %{
           "parent" => parent,
           "relationship" => relationship,
           "at" => if(relationship == "fork", do: runs[thread["forkedFrom"]["runId"]]["ordinal"]),
           "merged" => merged,
           "imported" => thread["historyOrigin"] == "v1_import",
           "here" =>
             thread != nil and thread["deletedAt"] == nil and not is_map(thread["movedTo"]),
           "running" => runs |> Map.values() |> Enum.any?(&HalC2.Orchestration.run_under_way?/1)
         }}
      end)
    end
  end

  @doc """
  The project a thread is in, from its stream: `{:ok, project id}`, kept once the
  thread is deleted or moved away. When its record names none, `{:error, {:gone,
  message}}` for a thread deleted or never here, `{:error, {:away, message}}` for one
  on another machine and `{:error, {:unknown, message}}` otherwise. Needs
  `turns:observe`.
  """
  def thread_project(id, thread_id) do
    with :ok <- permit(id, "turns:observe") do
      HalC2.Streams.read(thread_id, fn stream ->
        case HalC2.StreamState.get(stream, "thread")[thread_id] do
          nil -> {:error, {:gone, "There is no thread #{thread_id}."}}
          %{"projectId" => project_id} when is_binary(project_id) -> {:ok, project_id}
          %{"deletedAt" => at} when at != nil -> {:error, {:gone, "#{thread_id} was deleted."}}
          %{"movedTo" => %{}} -> {:error, {:away, "#{thread_id} is on another machine."}}
          _thread -> {:error, {:unknown, "#{thread_id} names no project."}}
        end
      end)
    end
  end

  @doc """
  How many turn events plugin `id`'s feed may still deliver: 0 when it has no feed. A
  plugin process restarted while its feed ran has lost what it knew of the events
  before: any of these may have been sent before events it missed, and a report of
  missed events may have reached the process that went down. Besides those the feed
  holds, each feed may be blocked delivering one more, its call already in the
  restarted process's mailbox, so each counts one more.
  """
  def feed_backlog(id) do
    Enum.sum(
      for {pid, %{id: ^id}} <- Plugins.Feed.lookup(:observe),
          {:message_queue_len, n} <- [Process.info(pid, :message_queue_len)],
          do: n + 1
    )
  end

  @doc """
  Waits until plugin `id`'s feed has delivered every turn event sent to it before this
  call: `:ok`, or `:busy` when it has not within `timeout` ms. For a plugin whose agent
  tools answer by what it heard of the calling thread's turn (a tool call the turn made
  just before), so it never answers from a feed that lags. Call it from the agent tool's
  own process, never the plugin's: the feed delivers each event by calling the plugin.
  """
  def await_feed(id, timeout \\ 5_000) do
    feeds = for {pid, %{id: ^id}} <- Plugins.Feed.lookup(:observe), do: pid

    if Enum.all?(feeds, &delivered?(&1, timeout)), do: :ok, else: :busy
  end

  # A system message is handled after the events queued before it.
  defp delivered?(pid, timeout) do
    _ = :sys.get_state(pid, timeout)
    true
  catch
    :exit, _ -> false
  end

  # `HalC2.Orchestration.Fork` marks the copied run of a turn its source had dropped.
  defp dropped?(run), do: run["status"] == "rolled_back" and run["droppedBeforeFork"] != true

  defp turns(stream, limit, cut, ran?, heard) do
    alias HalC2.StreamState

    attempts = StreamState.get(stream, "run-attempt")
    provider_turns = StreamState.get(stream, "provider-turn")
    provider_threads = StreamState.get(stream, "provider-thread")
    runs = StreamState.get(stream, "run")

    subagents =
      for {_id, %{"origin" => "provider_native"} = sub} <- StreamState.get(stream, "subagent"),
          do: sub

    cutoff =
      case {cut, runs[elem(cut, 1)]} do
        {{:before, _}, %{"ordinal" => ordinal}} -> &(&1["ordinal"] < ordinal)
        {{:after, _}, %{"ordinal" => ordinal}} -> &(&1["ordinal"] > ordinal)
        _ -> fn _run -> true end
      end

    selected =
      runs
      |> Map.values()
      |> Enum.filter(&(ran?.(&1) and cutoff.(&1)))
      |> Enum.sort_by(& &1["ordinal"])
      |> Enum.take(if(elem(cut, 0) == :after, do: limit, else: -limit))

    # The items of those runs alone, an older run's read back from the store once it
    # has gone cold (`HalC2.StreamState`, "Hot and cold").
    items =
      for {"turn-item", _id, item} <- StreamState.run_rows(stream, Enum.map(selected, & &1["id"])),
          reduce: %{} do
        acc -> Map.update(acc, item["runId"], [item], &[item | &1])
      end

    Enum.map(selected, fn run ->
      provider_turn = (attempts[run["activeAttemptId"]] || %{})["providerTurnId"]

      %{
        "runId" => run["id"],
        "ordinal" => run["ordinal"],
        "status" => run["status"],
        "provider" => (provider_threads[run["providerThreadId"]] || %{})["driver"],
        "instanceId" => run["providerInstanceId"],
        "model" => get_in(run, ["modelSelection", "model"]),
        "startedAt" => run["startedAt"],
        "completedAt" => run["completedAt"],
        "tokenUsage" => (provider_turns[provider_turn] || %{})["tokenUsage"],
        "items" =>
          (items[run["id"]] || [])
          |> Enum.sort_by(& &1["ordinal"])
          |> Enum.map(&heard.(HalC2.Orchestration.TurnWriter.observed_item(&1))),
        # A thread it delegated to (`"app_owned"`) makes its calls in turns of its own.
        "subagents" =>
          Enum.any?(
            items[run["id"]] || [],
            &(&1["type"] == "subagent" and &1["origin"] == "provider_native")
          ) or Enum.any?(subagents, &worked_in?(&1, run))
      }
    end)
  end

  # A subagent worked during `run` if it started in it, or one of the spans it worked
  # overlaps it: each before it was resumed (`HalC2.Orchestration.NativeSubagent.resume/3`),
  # and the last, from its start or latest resume, still open while it runs.
  defp worked_in?(sub, run) do
    spans =
      (sub["workedSpans"] || []) ++
        [%{"from" => sub["resumedAt"] || sub["startedAt"], "to" => sub["completedAt"]}]

    sub["runId"] == run["id"] or Enum.any?(spans, &overlaps?(&1, run))
  end

  defp overlaps?(%{"from" => from, "to" => to}, run) do
    is_binary(from) and is_binary(run["completedAt"]) and from <= run["completedAt"] and
      (to == nil or to >= (run["startedAt"] || ""))
  end

  # --- diagnostics --------------------------------------------------------------------

  @doc """
  The latest resource sample of everything this MC runs
  (`ResourceTelemetrySnapshot` from `HalC2.Diagnostics`), or an empty one before
  the first sample. Needs `diagnostics:read`.
  """
  def resource_snapshot(id) do
    with :ok <- permit(id, "diagnostics:read"), do: {:ok, HalC2.Diagnostics.snapshot()}
  end

  @doc """
  The MC's resource history over `window_ms` in buckets of `bucket_ms`
  (`HalC2.Diagnostics.telemetry_history/1`, held to what the MC keeps). Needs
  `diagnostics:read`.
  """
  def resource_history(id, window_ms, bucket_ms)
      when is_integer(window_ms) and is_integer(bucket_ms) do
    with :ok <- permit(id, "diagnostics:read"),
         do:
           HalC2.Diagnostics.telemetry_history(%{
             "windowMs" => window_ms,
             "bucketMs" => bucket_ms
           })
  end

  def resource_history(_id, _window_ms, _bucket_ms),
    do: {:error, "A resource history window and bucket are whole milliseconds."}

  @doc """
  Takes a resource sample now and answers it (`HalC2.Diagnostics.retry/1`).
  Needs `diagnostics:read`.
  """
  def retry_resources(id) do
    with :ok <- permit(id, "diagnostics:read"), do: HalC2.Diagnostics.retry()
  end

  @doc """
  This MC's trace diagnostics over its local trace file
  (`HalC2.Diagnostics.traces/1`). Needs `diagnostics:read`.
  """
  def trace_diagnostics(id) do
    with :ok <- permit(id, "diagnostics:read"), do: HalC2.Diagnostics.traces()
  end

  @doc "Whether plugin `id` was granted `permission`."
  def granted?(id, permission), do: permission in Plugins.granted(id)

  # A plugin's own process (`HalC2.Plugins.Run.plugin_of/0`) acts only as that plugin:
  # naming another is refused, and the denial is recorded on the plugin that called.
  # The MC's own processes act for the plugin they name (an RPC, a flow, a relay).
  defp permit(id, permission) do
    caller = HalC2.Plugins.Run.plugin_of()

    cond do
      caller != nil and caller != id ->
        Plugins.denied(caller, permission)

        {:error,
         "#{caller} cannot act as #{id}: a plugin's calls use its own permissions (#{permission})."}

      granted?(id, permission) ->
        :ok

      true ->
        Plugins.denied(id, permission)

        {:error,
         "#{id} was not granted the permission to #{String.downcase(HalC2.Plugins.Package.permission_label(permission))} (#{permission})."}
    end
  end

  @doc """
  The MC's Slack connection (`HalC2.Slack`), as the bot. Reads need `slack:read`:
  `"status"` → `%{"connected", "team", "bot", "botUserId"}`, `"channels"` →
  `%{"channels" => [%{"id", "name", "private"}]}` (the bot's), `"replies"`
  `%{channel, ts}` → `%{"messages" => [message]}` (the parent and every reply), `"user"` `%{user}` →
  `%{"id", "name", "realName"}`. Writes need `slack:write`: `"post"` `%{channel, text,
  threadTs?, blocks?}` and `"update"` `%{channel, ts, text, blocks?}` →
  `%{"channel", "ts"}`, `"respond"` `%{responseUrl, text}` (seen only by who ran the
  slash command) and `"react"` `%{channel, ts, name}` → `%{"ok" => true}`. A channel is an
  id or `"#name"`; a message is `%{"channel", "ts", "threadTs", "user", "userName",
  "text", "botId"}`. Errors: `"Slack is not connected on this MC."` and
  `"Slack refused it: <Slack's error>"`.
  """
  def slack(id, method, input) do
    permission = if HalC2.Slack.write?(method), do: "slack:write", else: "slack:read"
    with :ok <- permit(id, permission), do: HalC2.Slack.call(method, input)
  end
end

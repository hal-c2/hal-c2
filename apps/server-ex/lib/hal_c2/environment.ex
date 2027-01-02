defmodule HalC2.Environment do
  @moduledoc """
  This MC's identity as a client-facing environment.

  The environment id is generated once and kept in the HAL-C2 home directory, so it
  survives restarts, address changes, and cluster membership. Clients key their
  caches and settings by it.
  """

  require Logger

  @protocol 3

  @doc "The orchestration protocol this build speaks, as its descriptor says."
  def protocol, do: @protocol

  @doc """
  The descriptor served at `/.well-known/hal-c2/environment`, without the machine's
  id: the endpoint is not signed in.
  """
  @spec public_descriptor() :: map
  def public_descriptor,
    do: Map.update!(descriptor(), "platform", &Map.delete(&1, "machineId"))

  @doc "This MC's environment as signed-in clients see it."
  @spec descriptor() :: map
  def descriptor do
    base = %{
      "environmentId" => id(),
      "label" => label(),
      "platform" => platform(),
      "serverVersion" => version(),
      "installation" => HalC2.Upgrade.installation(),
      "orchestrationProtocolVersion" => @protocol,
      # Commands are resolved against the thread on the MC, so clients need not
      # read the projection before sending.
      "capabilities" => %{
        # Projects carry their checkout's repository (`HalC2.Projects.repository_identity/1`).
        "repositoryIdentity" => true,
        "serverResolvedCommandContext" => true,
        # GitHub pull requests through `gh` (`HalC2.PullRequests`), diff over HTTP.
        "pullRequests" => true,
        "pullRequestChecks" => true,
        # Threads link many pull requests, kept in sync with the host
        # (`HalC2.PullRequests.Sync`, `HalC2.PullRequests.Discovery`), and settle on their own
        # (`HalC2.Orchestration.Settlement`). Stack actions are not served.
        "threadPullRequests" => true,
        # A message can start a fresh session in its thread
        # (`HalC2.Orchestration.Handoff.fresh_session/6`).
        "threadFreshSessions" => true,
        # A fork can open beside its thread, in no list (`HalC2.Orchestration.SideChat`).
        "sideChats" => true,
        # Stacks merge and rebase as a whole (`HalC2.PullRequests.GitHubStack`).
        "pullRequestStackActions" => true,
        "threadPullRequestLinking" => true,
        "threadAutoSettlement" => true,
        # Files besides images upload to `HalC2.Attachments` too.
        "attachmentUploads" => true,
        "fileAttachments" => %{"maxUploadBytes" => 50 * 1024 * 1024},
        "questionAttachments" => true,
        # Context links become markers plus an envelope (`HalC2.ComposerContext`).
        "inlineMessageContext" => true,
        # A worktree that cannot be made fails its run; it never falls back to the root.
        "requiredWorktreeBootstrap" => true,
        "usagePriceOverrides" => true,
        # The icon setting persists, and `platform.machine` is detected.
        "environmentIcon" => true,
        # Project-scoped settings resolve per project (`HalC2.Settings.for_project/1`).
        "projectSettingsOverrides" => true,
        # Worktrees and browser artifacts are cleaned up by the rules (`HalC2.StorageCleanup`).
        # Turns a restart cut off go on when asked (`HalC2.Orchestration.Recovery`).
        "threadRestartContinuation" => true,
        # Themes in `<home>/themes` reach clients (`HalC2.EnvironmentThemes`).
        "environmentThemes" => true,
        # Quota plugins report as usage limit sources (`HalC2.UsageLimitSources`).
        "usageLimitSources" => true,
        "storageCleanup" => true,
        # `hal-c2.threadDirectories` (`HalC2.DirectorySizes`).
        "threadDirectories" => true,
        # Releases move to a new version in place, or restart into it (`HalC2.Upgrade`).
        "serverSelfUpdateProgress" => HalC2.Upgrade.capability() != nil,
        "projectWorktreeCleanup" => true,
        # Thread commands `HalC2.Orchestration` understands (`@thread_updates`).
        "threadSettlement" => true,
        # Reads the settled threads a `settledLimit` left out (`HalC2.Shell.settled/1`).
        "settledThreads" => true,
        "threadSnooze" => true,
        "threadPinning" => true,
        "threadPinReorder" => true,
        "threadActiveReorder" => true,
        "threadAutoSettleOptOut" => true,
        "threadTags" => true,
        "threadVisitedTracking" => true,
        "threadTitleRegeneration" => true,
        "projectCloneTracking" => true,
        # Projects keep `pinned` and `archived` (`HalC2.Projects`).
        "projectOrganization" => true,
        "ignoredFileListing" => true,
        "ignoredFileSearch" => true,
        # Settings keep secret providers and read credentials from them
        # (`HalC2.SecretProviders`, `HalC2.SecretResolver`).
        "secretProviderSettings" => true,
        "secretReferences" => true,
        # Tokens of source control hosts are kept out of `settings.json`
        # (`HalC2.SourceControl.HostTokens`).
        "sourceControlHostTokens" => true,
        # `server.refreshProviders` knows `modelCatalogOnly`.
        "modelCatalogRefresh" => true,
        # `server.refreshProviders` knows `latestVersionsOnly`.
        "providerVersionCheck" => true,
        # `review.getBranchCommits`, `getCommitDiff` and `getCommitLink` (`HalC2.Review`).
        "commitDiffs" => true
      }
    }

    # Only a release can install a version; a checkout omits the capability.
    base =
      case HalC2.Upgrade.capability() do
        nil -> base
        method -> put_in(base, ["capabilities", "serverSelfUpdate"], method)
      end

    # The desktop app that started this MC updates when asked, where it can and the
    # machine's policy lets it.
    if HalC2.Upgrade.capability() == "desktop-managed" and HalC2.DesktopUpdate.installs?(),
      do: put_in(base, ["capabilities", "desktopAppUpdate"], true),
      else: base
  end

  @doc """
  `server.refreshProviders`: probes the providers again, for one instance or all,
  reading their secret references again first when `reloadSecrets` asks (only a
  user's refresh does, since unlocking a vault can prompt on the host; the instances
  whose values changed start again, `restart/1`),
  and announces the new list to every client, then returns it. Each ACP agent is started again to read its
  version, sign-in and models; `refreshModels` also reads Codex's and Claude's model
  lists again.
  Subscription quota is read again too (`HalC2.ProviderUsageLimits`), and an untargeted
  refresh re-reads the usage-limit sources,
  and a refresh of one ACP instance reads its agent again; a workspace refresh
  (with a `cwd`) leaves quota and probes alone.

  `modelCatalogOnly` is a client opening its model picker: only the model manifest is
  checked (`HalC2.ModelManifest.check/1`), and providers are read again only when it
  changed, as they are on a schedule. It answers no providers: a changed list reaches
  every client as any other change does.

  `latestVersionsOnly` is a client's check for updates: the newest release of every
  provider is read again, whatever was read within the hour, and no provider is probed.
  It answers once they are read. Checks asked for while one runs share it, and its answer.
  """
  def refresh_providers(%{"latestVersionsOnly" => true}) do
    read = fn ->
      HalC2.ProviderUpdates.reread_latest()
      HalC2.Settings.notify_providers()
      {:ok, %{"providers" => providers()}}
    end

    case HalC2.SkillScans.run(:latest_versions, read) do
      {:stopped, _detail} -> {:error, "Could not check for provider updates."}
      answer -> answer
    end
  end

  def refresh_providers(%{"modelCatalogOnly" => true}) do
    read_changed(HalC2.ModelManifest.check(&HalC2.ProviderUpdates.reread_latest/0))
    {:ok, %{"providers" => []}}
  end

  def refresh_providers(input) do
    # A user's refresh reads the instance's secrets again first, so what is probed
    # runs with them.
    if input["reloadSecrets"] == true,
      do:
        HalC2.SecretResolver.reload(
          if(is_binary(input["instanceId"]), do: [input["instanceId"]], else: :all)
        )
        |> restart()

    case refresh(input) do
      :ok -> {:ok, %{"providers" => providers()}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Keeps the model manifest up to date as the MC runs (`HalC2.ModelManifest.keep/1`): what
  a client opening its model picker does, on the manifest's own schedule.
  """
  @spec keep_manifest() :: :ok
  def keep_manifest,
    do: read_changed(HalC2.ModelManifest.keep(&HalC2.ProviderUpdates.reread_latest/0))

  # The providers' lists are built from the manifest, so another one has them read again.
  defp read_changed(:unchanged), do: :ok

  defp read_changed(:changed) do
    HalC2.ProviderUpdates.reread_versions(
      HalC2.Claude.Provider.instances() ++ ["codex" | HalC2.Settings.instances_of("codex")]
    )

    HalC2.ModelRefresh.read_all()
    HalC2.Settings.notify_providers()
  end

  @doc """
  `server.checkSecretSource`: reads a secret reference fresh, as Settings' check does,
  and answers whether it resolved or why not, never with its value. When it resolved,
  the instances that read it are refreshed: those whose value changed start again
  (`restart/1`), and each is probed again as a refresh of it would.
  """
  def check_secret_source(source) do
    case HalC2.SecretResolver.check(source) do
      {:ok, changed} ->
        restart(changed)
        settings = HalC2.Settings.settings() || %{}

        Enum.each(
          HalC2.SecretProviders.readers(settings, [source]),
          &refresh(%{"instanceId" => &1})
        )

        {:ok, %{"_tag" => "Resolved"}}

      {:error, detail} ->
        {:ok, %{"_tag" => "Failed", "detail" => detail}}
    end
  end

  # Instances whose secrets changed start again: each thread's session on one stops,
  # and its next message starts the provider with the value now held.
  defp restart([]), do: :ok

  defp restart(instances) do
    HalC2.Orchestration.release_instances(instances, "Its secrets changed.")
    :ok
  end

  # One provider's skills for the folder `cwd` (`HalC2.SkillScans`).
  defp scan_workspace(id, cwd) do
    cond do
      # A client asks for this by itself as the thread is opened, and Pi and OpenCode
      # run what the folder's configuration names.
      HalC2.Projects.sandboxed_review?(cwd) ->
        :ok

      HalC2.Acp.driver(id) == "cursor" ->
        case HalC2.Acp.CursorSkills.refresh_workspace(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error, refresh_error(id, detail)}
        end

      HalC2.Acp.driver(id) == "grok" ->
        case HalC2.Acp.GrokSkills.refresh_workspace(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error, refresh_error(id, detail)}
        end

      HalC2.Acp.driver(id) == "antigravity" ->
        case HalC2.Acp.Antigravity.refresh_workspace(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error,
             %{
               "_tag" => "ProviderSetupError",
               "instanceId" => id,
               "operation" => "refresh",
               "detail" => "Could not read Antigravity workspace skills.",
               "message" => "Could not read Antigravity workspace skills.",
               "cause" => detail
             }}
        end

      id in HalC2.Claude.Provider.instances() ->
        HalC2.Claude.Provider.refresh_workspace(id, cwd)

      HalC2.Acp.driver(id) == "pi" ->
        case HalC2.Pi.refresh_workspace(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error, refresh_error(id, detail)}
        end

      HalC2.Acp.driver(id) == "opencode" ->
        case HalC2.Acp.OpenCodeWorkspace.refresh(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error, refresh_error(id, detail)}
        end

      HalC2.Settings.known_instance?(id, "codex") ->
        case HalC2.Codex.Provider.refresh_workspace(id, cwd) do
          :ok ->
            :ok

          {:error, detail} ->
            {:error, refresh_error(id, detail)}
        end

      true ->
        :ok
    end
  end

  defp refresh_error(id, detail) do
    %{
      "_tag" => "ProviderSetupError",
      "instanceId" => id,
      "operation" => "refresh",
      "detail" => detail,
      "message" => detail
    }
  end

  defp refresh(input) do
    case input do
      # Antigravity's and Claude's skills come from the workspace's folders
      # (`HalC2.Acp.Antigravity.skills/2`, `HalC2.Claude.Skills`), Codex's from
      # its app-server for that folder (`HalC2.Codex.Provider.refresh_workspace/2`),
      # Pi's from a Pi session there (`HalC2.Pi.refresh_workspace/2`), OpenCode's from
      # one of its own (`HalC2.Acp.OpenCodeWorkspace.refresh/2`), and Grok's from its
      # CLI there (`HalC2.Acp.GrokSkills`).
      %{"cwd" => cwd, "instanceId" => id} when is_binary(cwd) and is_binary(id) ->
        case HalC2.SkillScans.run({id, cwd}, fn -> scan_workspace(id, cwd) end) do
          {:stopped, detail} -> {:error, refresh_error(id, detail)}
          result -> result
        end

      %{"cwd" => cwd} when is_binary(cwd) ->
        :ok

      %{"instanceId" => id} when is_binary(id) ->
        HalC2.ProviderUsageLimits.refresh([id])

        # A model refresh on a signed-in Antigravity instance reads its
        # account's models in a disposable session, and its failure is the
        # caller's. Without an account there is nothing to refresh, and the
        # ordinary read says to sign in.
        if input["refreshModels"] == true and HalC2.Acp.driver(id) == "antigravity" and
             HalC2.Acp.Antigravity.account(id) != nil do
          case HalC2.Acp.Antigravity.refresh_models(id) do
            :ok ->
              :ok

            {:error, detail} ->
              {:error,
               %{
                 "_tag" => "ProviderSetupError",
                 "instanceId" => id,
                 "operation" => "refresh-models",
                 "detail" => detail,
                 "message" => detail
               }}
          end
        else
          # Its installer may have a newer release than the hour's answer says.
          HalC2.ProviderUpdates.reread_installers([id])
          probe([id], input["refreshModels"] == true)
          :ok
        end

      _ ->
        # A client asks for the models too when its user refreshes.
        if input["refreshModels"] == true, do: HalC2.ProviderUpdates.reread_installers(:all)
        # Newer models, defaults and compatibility policies, when there are any.
        HalC2.ModelManifest.refresh(&HalC2.ProviderUpdates.reread_latest/0)
        HalC2.ProviderUsageLimits.refresh()
        HalC2.UsageLimitSources.refresh()

        probe(
          ["codex" | HalC2.Settings.instances_of("codex")] ++
            HalC2.Claude.Provider.instances() ++ HalC2.Acp.instances(),
          input["refreshModels"] == true
        )

        :ok
    end
  end

  @doc """
  The providers of project `project_id` (`HalC2.Settings.providers_for/1`) for work given
  to `targets`, each the `target` of an agent's tool: a `providerInstanceId`, else a
  `driverKind`, else the caller's own instance `inherited`. A failed provider they name is
  probed once more first, since the user may have mended it after the probe it is known
  by. A target a working provider takes probes nothing, unless it names a `model` the
  provider does not list: its models are then read again, once whatever the number of
  targets, as the provider may have added the model since (upstream #33426).
  """
  def providers_for_targets(project_id, targets, inherited) do
    targets = Enum.map(targets, &(&1 || %{}))
    providers = HalC2.Settings.providers_for(project_id)
    failed = Enum.uniq(Enum.flat_map(targets, &failed(providers, &1, inherited)))

    providers =
      if failed == [] do
        providers
      else
        codex = Enum.filter(failed, &HalC2.Settings.known_instance?(&1, "codex"))
        # Before Codex's check too: its CLI may be one that was passed over.
        HalC2.ProviderCli.forget()
        if codex != [], do: HalC2.Codex.Provider.load(codex)
        probe(failed -- codex, false)
        HalC2.Settings.providers_for(project_id)
      end

    # The probe above read the models too, but for Claude's and an Antigravity account's.
    read =
      Enum.reject(failed, &(&1 in HalC2.Claude.Provider.instances() or antigravity_account?(&1)))

    case Enum.uniq(Enum.flat_map(targets, &unlisted(providers, &1, inherited))) -- read do
      [] ->
        providers

      ids ->
        reread_models(ids)
        HalC2.Settings.providers_for(project_id)
    end
  end

  defp failed(providers, target, inherited) do
    named = named(providers, target, inherited)
    if Enum.all?(named, &failed?/1), do: Enum.map(named, & &1["instanceId"]), else: []
  end

  defp named(providers, target, inherited) do
    case target do
      %{"providerInstanceId" => id} when is_binary(id) ->
        Enum.filter(providers, &(&1["instanceId"] == id))

      %{"driverKind" => driver} when is_binary(driver) ->
        Enum.filter(providers, &(&1["driver"] == driver and &1["enabled"] != false))

      _ ->
        Enum.filter(providers, &(&1["instanceId"] == inherited))
    end
  end

  # Not one that is switched off or signed out: a probe mends neither.
  defp failed?(provider) do
    provider["enabled"] != false and
      get_in(provider, ["auth", "status"]) != "unauthenticated" and
      (provider["installed"] == false or provider["status"] == "error" or
         HalC2.Acp.failed?(provider["instanceId"]))
  end

  # The provider that would take `target`, when it can run and does not list the model.
  defp unlisted(providers, %{"model" => model} = target, inherited) when is_binary(model) do
    able =
      for provider <- named(providers, target, inherited),
          provider["enabled"] != false and provider["installed"] != false and
            provider["status"] not in ["error", "disabled"] and
            get_in(provider, ["auth", "status"]) != "unauthenticated",
          do: provider

    with %{"instanceId" => id} = provider <-
           Enum.find(able, List.first(able), &(&1["instanceId"] == inherited)),
         {:error, _, _} <-
           HalC2.Orchestration.Delegation.model_advertised(provider["models"] || [], id, model) do
      [id]
    else
      _ -> []
    end
  end

  defp unlisted(_providers, _target, _inherited), do: []

  # Reads the models of `ids` again and waits for that, though not for a slow CLI: past the
  # limit the call goes on with the models known, and the read ends by itself.
  defp reread_models(ids) do
    tag = make_ref()
    reads = for id <- ids, do: Process.monitor(model_read(id), tag: tag)
    limit = Application.get_env(:hal_c2, :model_reread_ms, 20_000)
    until = System.monotonic_time(:millisecond) + limit
    HalC2.Pump.run(__MODULE__, {:model_reads, tag, length(reads), until})
    Enum.each(reads, &Process.demonitor(&1, [:flush]))
  end

  # The process reading an instance's models for `reread_models/1`. Calls that come while
  # one reads share it: of two reads of an ACP agent only the later publishes, so the call
  # behind the earlier would go on with the old list.
  defp model_read(id) do
    key = {__MODULE__, :model_read, id}

    :global.trans(
      {key, self()},
      fn ->
        reader = :persistent_term.get(key, nil)

        if reader && Process.alive?(reader) do
          reader
        else
          reader = spawn(__MODULE__, :read_models, [id])
          HalC2.PersistentTerm.put(key, reader)
          reader
        end
      end,
      [node()]
    )
  end

  # The wait for `left` model reads, run by `HalC2.Pump`.
  @doc false
  def step({:model_reads, tag, _left, until} = state, :start) do
    ms = max(until - System.monotonic_time(:millisecond), 0)
    {:receive, %{tag => true}, ms, state}
  end

  def step({:model_reads, tag, left, until}, {:message, _ended}) when left > 1,
    do: step({:model_reads, tag, left - 1, until}, :start)

  def step({:model_reads, _, _, _}, _last_ended_or_timeout), do: {:done, :ok}

  # Read as `HalC2.ModelRefresh` reads them: a read that fails keeps the models known and
  # leaves the provider ready.
  @doc false
  def read_models(id) do
    HalC2.Plugins.provider_models([id])

    cond do
      HalC2.Settings.known_instance?(id, "codex") -> HalC2.Codex.Provider.periodic_check([id])
      id in HalC2.Claude.Provider.instances() -> HalC2.Claude.Provider.load(id)
      antigravity_account?(id) -> read_agent(id, true)
      HalC2.Acp.agent?(id) -> HalC2.Acp.periodic_check([id])
      true -> :ok
    end

    HalC2.Settings.notify_providers()
  end

  # Agents are probed apart, so one slow agent does not hold up the others.
  defp probe(ids, models?) do
    # A CLI that was passed over may have been mended since.
    HalC2.ProviderCli.forget()
    HalC2.ProviderUpdates.reread_versions(ids)

    # A plugin reads what its proxy serves (`HalC2.Plugins.Host.provider_routes/3`).
    if models?, do: HalC2.Plugins.provider_models(ids)

    if models? and Enum.any?(ids, &HalC2.Settings.known_instance?(&1, "codex")),
      do: HalC2.Codex.Provider.load()

    claude = Enum.filter(ids, &(&1 in HalC2.Claude.Provider.instances()))
    if claude != [], do: HalC2.Claude.Provider.forget_auth(claude)
    if models? and claude != [], do: HalC2.Claude.Provider.load(claude)

    agents = Enum.filter(ids, &HalC2.Acp.agent?/1)

    agents
    |> Task.async_stream(&read_agent(&1, models?), timeout: :infinity, max_concurrency: 4)
    |> Stream.run()

    # A sign-in a client has open lists the agent's methods anew.
    Enum.each(agents, &HalC2.ProviderAuth.refresh/1)

    HalC2.ProviderUpdates.retire_ended(ids)
    HalC2.Settings.notify_providers()
  end

  # Antigravity's plain read only starts its runtime, so a model refresh of a
  # signed-in instance reads the account's models in a disposable session, as
  # a refresh of that one instance does. A failure keeps the earlier models.
  defp read_agent(id, true = _models?) do
    if antigravity_account?(id) do
      with {:error, detail} <- HalC2.Acp.Antigravity.refresh_models(id),
           do: Logger.warning("refreshing Antigravity models (#{id}) failed: #{detail}")
    else
      HalC2.Acp.refresh(id)
    end
  end

  defp read_agent(id, false), do: HalC2.Acp.refresh(id)

  defp antigravity_account?(id) do
    HalC2.Acp.driver(id) == "antigravity" and HalC2.Acp.enabled?(id) and
      HalC2.Acp.Antigravity.account(id) != nil
  end

  @doc """
  The client's `ServerConfig` for this MC. Only what an MC serves today is
  filled in: Codex and Claude when installed, the user's keybinding rules, the installed editors, and
  the stored settings (`HalC2.Settings`), which decode to their defaults.

  The editors and SSH names are what `HalC2.HostDiscovery` found: `:read` runs it again
  in the background, `:cached` (a config pushed after a run) does not.

  `serverTime` is this machine's clock as it answers, so a client whose own clock is off
  can still count a running turn from the times this MC recorded.
  """
  @spec server_config(:read | :cached) :: map
  def server_config(discovery \\ :read) do
    found = HalC2.HostDiscovery.found(discovery)
    keybindings = HalC2.Keybindings.config()

    %{
      "environment" => descriptor(),
      "auth" => auth(),
      "cwd" => File.cwd!(),
      "keybindingsConfigPath" => Path.join(HalC2.Paths.config_dir(), "keybindings.json"),
      # Clients compile the rules with the defaults into `keybindings`.
      "keybindings" => [],
      "keybindingRules" => keybindings.rules,
      "issues" => keybindings.issues,
      "providers" => providers(),
      "availableEditors" => found["availableEditors"],
      "remoteOpenTargets" => found["remoteOpenTargets"],
      "directEndpoints" => HalC2.Web.direct_endpoints(),
      "lowDrives" => HalC2.Drives.low(),
      # Export is a plugin's job: what the running trace exporters say of
      # themselves (`HalC2.Plugins.trace_export_status/0`), or no export at all.
      "observability" =>
        %{
          "logsDirectoryPath" => Path.join(HalC2.Paths.state_dir(), "logs"),
          "localTracingEnabled" => HalC2.Traces.enabled?()
        }
        |> then(fn base ->
          status = HalC2.Plugins.trace_export_status()

          base
          |> Map.put("otlpTracesEnabled", status["tracesEnabled"])
          |> Map.put("otlpMetricsEnabled", status["metricsEnabled"])
          |> Map.put("otlpLogsEnabled", status["logsEnabled"])
          |> put_url("otlpTracesUrl", status["tracesUrl"])
          |> put_url("otlpMetricsUrl", status["metricsUrl"])
          |> put_url("otlpLogsUrl", status["logsUrl"])
        end),
      "settings" => HalC2.SecretProviders.client_view(HalC2.Settings.settings()),
      "serverTime" => DateTime.to_iso8601(DateTime.utc_now(:millisecond))
    }
    |> put_freeze(HalC2.Freezes.latest())
  end

  defp put_freeze(config, nil), do: config
  defp put_freeze(config, freeze), do: Map.put(config, "lastFreeze", freeze)

  # An export URL only when an exporter named one (already redacted by it).
  defp put_url(config, _key, url) when url in [nil, ""], do: config
  defp put_url(config, key, url) when is_binary(url), do: Map.put(config, key, url)
  defp put_url(config, _key, _url), do: config

  @doc "`ServerConfig.auth`: how a client signs in here."
  def auth do
    %{
      "policy" => "loopback-browser",
      "bootstrapMethods" => ["one-time-token"],
      "sessionMethods" => ["bearer-access-token"],
      "sessionCookieName" => "hal_c2_session"
    }
  end

  @doc "`ServerConfig.providers`: the agents this MC can run."
  def providers do
    # Read once for every entry: settings are a call to `HalC2.Settings`.
    settings = HalC2.Settings.settings() || %{}

    (HalC2.Plugins.providers() || builtin_providers())
    |> with_invalid(settings)
    |> Enum.map(
      &(&1
        |> with_identity(settings)
        |> with_custom_models()
        |> HalC2.ProviderCompatibility.put()
        |> HalC2.ProviderUsageLimits.put()
        |> with_binary()
        |> with_secrets(settings)
        |> with_problem(settings)
        |> with_policy(settings)
        |> without_secrets(settings)
        |> with_resume()
        |> with_idle_compaction(settings)
        |> with_route())
    )
  end

  # Whether Resume continues a stopped turn of this provider without a new message
  # (`HalC2.Orchestration.Entities.resumes?/2`).
  defp with_resume(%{"driver" => driver} = entry),
    do:
      Map.put(
        entry,
        "resumesStoppedTurns",
        HalC2.Orchestration.Entities.resumes?(driver, entry["version"])
      )

  # When a long idle thread of this Claude instance compacts, which decides whether a
  # client offers it before a send (`HalC2.Claude.IdleCompaction`).
  defp with_idle_compaction(%{"driver" => "claudeAgent", "instanceId" => id} = entry, settings),
    do: Map.put(entry, "idleCompaction", HalC2.Claude.IdleCompaction.mode(settings, id))

  defp with_idle_compaction(entry, _settings), do: entry

  # A configured instance its driver leaves out, as one not installed here is, is still
  # listed when what is wrong is its configuration: the user has to see it to fix it.
  defp with_invalid(entries, settings) do
    listed = MapSet.new(entries, & &1["instanceId"])

    invalid =
      for {id, %{"driver" => driver} = instance} <-
            Enum.sort(settings["providerInstances"] || %{}),
          not MapSet.member?(listed, id),
          reason = HalC2.Settings.config_problem(settings, id),
          do:
            id
            |> HalC2.Plugins.unavailable(driver, instance, reason)
            |> Map.put("enabled", HalC2.Settings.switch(settings, id) != false)

    entries ++ invalid
  end

  # An instance whose configuration is invalid runs nothing until it is corrected
  # (`HalC2.Settings.config_problem/2`), whatever its last check found.
  defp with_problem(%{"instanceId" => id} = entry, settings) do
    case HalC2.Settings.config_problem(settings, id) do
      nil ->
        entry

      reason ->
        entry
        |> Map.merge(%{"availability" => "unavailable", "unavailableReason" => reason})
        |> then(
          &if(entry["enabled"] == false,
            do: &1,
            else: Map.merge(&1, %{"status" => "error", "message" => reason})
          )
        )
    end
  end

  defp with_problem(entry, _settings), do: entry

  # One the machine's policy does not allow says so where a provider that is off does.
  defp with_policy(%{"instanceId" => id} = entry, settings) do
    case HalC2.Settings.provider_disallowed(settings, id) do
      nil ->
        entry

      message ->
        Map.merge(entry, %{"enabled" => false, "status" => "disabled", "message" => message})
    end
  end

  defp with_policy(entry, _settings), do: entry

  # Why an instance does not work often quotes what its CLI or its plugin said, which
  # can hold a key the instance gave it.
  defp without_secrets(%{"instanceId" => id} = entry, settings) do
    if entry["status"] in ["error", "warning"] or entry["availability"] == "unavailable" do
      for {key, text} when is_binary(text) <- Map.take(entry, ~w(message unavailableReason)),
          reduce: entry do
        entry ->
          hidden = text |> HalC2.ProviderSecrets.hide(id, settings) |> HalC2.Redact.text()
          Map.put(entry, key, hidden)
      end
    else
      entry
    end
  end

  defp without_secrets(entry, _settings), do: entry

  # Which installed copy of its CLI an instance runs, and why any ahead of it does not.
  # Without one that works, the reason of each is what the entry says.
  defp with_binary(%{"enabled" => false} = entry), do: entry

  defp with_binary(%{"instanceId" => id, "driver" => driver} = entry) do
    case binary(driver, id) do
      {:ok, binary} ->
        Map.put(entry, "binary", binary)

      {:error, message} ->
        Map.merge(entry, %{"status" => "error", "message" => message})

      nil ->
        entry
    end
  end

  defp with_binary(entry), do: entry

  defp binary("codex", id),
    do: HalC2.ProviderCli.status(id, HalC2.Codex.Installation.command(id))

  defp binary("claudeAgent", id),
    do: HalC2.ProviderCli.status(id, HalC2.Claude.Provider.command(id))

  defp binary("antigravity", id) do
    binary = HalC2.Acp.Antigravity.binary(id)
    binary && {:ok, binary}
  end

  defp binary(driver, id) when driver in ~w(grok opencode pi muse),
    do: HalC2.ProviderCli.status(id, [HalC2.Acp.binary_path(id)])

  # Cursor runs HAL-C2's own script, and a registry agent the copy it was installed as.
  defp binary(_driver, _id), do: nil

  # An instance whose credentials come from a secret provider cannot run until they
  # are read (`HalC2.SecretResolver`): it shows as unavailable while they are, and
  # with the reason when they could not be.
  defp with_secrets(%{"instanceId" => id} = entry, settings) do
    case HalC2.SecretResolver.instance_issue(id, settings) do
      {_status, message} ->
        Map.merge(entry, %{"availability" => "unavailable", "unavailableReason" => message})

      nil ->
        entry
    end
  end

  defp with_secrets(entry, _settings), do: entry

  # Non-sensitive metadata when an active plugin route redirects this instance
  # (`HalC2.Plugins.ProviderRoutes`). Never exposes env or launchArgs.
  defp with_route(%{"instanceId" => id} = entry) do
    case HalC2.Plugins.ProviderRoutes.get(id) do
      %{plugin_id: plugin_id, route: route} ->
        meta =
          %{"pluginId" => plugin_id}
          |> then(
            &if(is_binary(route["label"]) and route["label"] != "",
              do: Map.put(&1, "label", route["label"]),
              else: &1
            )
          )
          |> then(
            &if(is_binary(route["proxyBase"]) and route["proxyBase"] != "",
              do: Map.put(&1, "proxyBase", route["proxyBase"]),
              else: &1
            )
          )

        Map.put(entry, "routedBy", meta)

      nil ->
        entry
    end
  end

  defp with_route(entry), do: entry

  # The name and accent colour the user gave an instance in settings, which every
  # picker shows it by.
  defp with_identity(%{"instanceId" => id} = entry, settings) do
    instance = (settings["providerInstances"] || %{})[id]

    for key <- ["displayName", "accentColor"],
        is_map(instance),
        is_binary(instance[key]) and String.trim(instance[key]) != "",
        reduce: entry,
        do: (entry -> Map.put(entry, key, String.trim(instance[key])))
  end

  defp with_identity(entry, _settings), do: entry

  # Until the plugin host has scanned, the bundled plugins (on by default) are
  # what offers providers, so a driver whose bundled plugin this MC lacks, such
  # as Grok without `HalC2.Plugins.Bundled.Grok`, is not listed.
  defp builtin_providers do
    entries =
      Enum.group_by(
        HalC2.Codex.Provider.entries() ++
          HalC2.Claude.Provider.entries() ++ HalC2.Acp.entries(),
        & &1["driver"]
      )

    for module <- HalC2.Plugins.Bundled.modules(),
        entry <- Map.get(entries, to_string(module.manifest()[:provider][:driver]), []) do
      entry
      |> HalC2.ProviderUpdates.put_state()
      |> with_instance_settings()
    end
  end

  # As `HalC2.Plugins.providers/0` does when the host runs: the fields the
  # driver's manifest declares ride on its entry.
  defp with_instance_settings(%{"driver" => driver} = entry) do
    case {entry["instanceSettings"], HalC2.Plugins.instance_settings(driver)} do
      {[_ | _], _} -> entry
      {_, [_ | _] = fields} -> Map.put(entry, "instanceSettings", fields)
      _ -> entry
    end
  end

  defp with_instance_settings(entry), do: entry

  # The model ids the user added in settings (`customModels`: bare slugs or
  # `{slug, name, capabilities}`) follow the provider's own models; one it already
  # lists only gives that model its name. Codex's and Claude's are their instance's `config`, else the
  # driver's `providers` entry, as for an ACP agent. One without options of its own
  # takes Codex's first model's, as Codex reads them for any model, Muse's usual
  # efforts, as Muse describes each model apart, or Claude's manifest capabilities
  # (by exact or prefix match, else only the CLI effort levels `launch/3` honors).
  defp with_custom_models(%{"instanceId" => id, "driver" => driver} = entry) do
    settings = HalC2.Settings.settings()

    custom =
      if driver in ["codex", "claudeAgent"],
        do:
          HalC2.Settings.instance_config(settings, id)["customModels"] ||
            get_in(settings, ["providers", driver, "customModels"]),
        else: HalC2.Acp.setting(id, "customModels")

    models = entry["models"] || []

    fallback =
      case driver do
        "codex" ->
          models
          |> Enum.find_value(&(is_map(&1["capabilities"]) && &1["capabilities"]))
          |> without_cyber_access()

        "muse" ->
          HalC2.Muse.capabilities()

        _ ->
          nil
      end

    added =
      for setting <- List.wrap(custom),
          %{"slug" => slug} = model <- [custom_model(setting, driver, fallback)],
          reduce: [] do
        added ->
          if Enum.any?(models ++ added, &(&1["slug"] == slug)), do: added, else: added ++ [model]
      end

    models = if driver == "claudeAgent", do: renamed_aliases(models, custom, id), else: models
    models = Enum.map(models, &renamed(&1, List.wrap(custom)))
    if models ++ added == [], do: entry, else: Map.put(entry, "models", models ++ added)
  end

  defp with_custom_models(entry), do: entry

  # Only Codex's catalog says which models have cyber access programs, so a custom model
  # borrows a catalog model's other options without them.
  defp without_cyber_access(%{"optionDescriptors" => descriptors} = capabilities)
       when is_list(descriptors),
       do: %{
         capabilities
         | "optionDescriptors" => Enum.reject(descriptors, &(&1["id"] == "cyberAccessProgram"))
       }

  defp without_cyber_access(capabilities), do: capabilities

  # `model` under the name the user saved its id with, if any. The short name was the old one's.
  defp renamed(model, custom) do
    Enum.find_value(custom, model, fn setting ->
      with %{"slug" => slug, "name" => name} when name != slug <-
             custom_model(setting, nil, nil),
           true <- slug == model["slug"] do
        model |> Map.put("name", name) |> Map.delete("shortName")
      else
        _ -> nil
      end
    end)
  end

  # A row Claude Code lists for an alias the user gave a model of their own
  # (`HalC2.Claude.Provider.custom_alias?/2`) shows that model, which is what it runs.
  # Every other row stays as it is, one without a slug too.
  defp renamed_aliases(models, custom, id) do
    for row <- models do
      with %{"slug" => slug} <- row,
           true <- HalC2.Claude.Provider.custom_alias?(slug, id),
           %{} = model <-
             Enum.find_value(List.wrap(custom), fn setting ->
               with %{"slug" => ^slug} = model <- custom_model(setting, "claudeAgent", nil),
                    do: model,
                    else: (_ -> nil)
             end) do
        row
        |> Map.delete("resolvedModel")
        |> Map.merge(model)
        |> Map.update("aliases", [], &Enum.filter(&1, fn name -> name == "default" end))
      else
        _ -> row
      end
    end
  end

  defp custom_model(slug, driver, fallback) when is_binary(slug),
    do: custom_model(%{"slug" => slug}, driver, fallback)

  defp custom_model(%{"slug" => slug} = setting, driver, fallback) when is_binary(slug) do
    case String.trim(slug) do
      "" ->
        nil

      slug ->
        name = if is_binary(setting["name"]), do: String.trim(setting["name"]), else: ""

        manifest_caps =
          if driver == "claudeAgent",
            do: HalC2.Claude.Provider.custom_model_capabilities(slug),
            else: nil

        %{
          "slug" => slug,
          "name" => if(name == "", do: slug, else: name),
          "isCustom" => true,
          "capabilities" =>
            setting["capabilities"] || manifest_caps || fallback || %{"optionDescriptors" => []}
        }
    end
  end

  defp custom_model(_, _, _), do: nil

  @doc "The id clients pair with, made the first time and the same for the home's life."
  @spec id() :: String.t()
  def id do
    case :persistent_term.get({__MODULE__, :id}, nil) do
      nil ->
        id = stored_id(Path.join(HalC2.Paths.data_dir(), "environment-id"))
        HalC2.PersistentTerm.put({__MODULE__, :id}, id)
        id

      id ->
        id
    end
  end

  # Whoever finds no id gets the first one stored, whatever process of this machine made
  # it: it is written whole beside the file and linked into place. An empty file is a
  # write that was cut short, never an id (`HalC2.Secrets.replace_empty/2`).
  # `path` is a fixed name in the MC's own directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp stored_id(path) do
    case File.read(path) do
      {:ok, ""} ->
        :ok = HalC2.Secrets.replace_empty(path, uuid4())
        stored_id(path)

      {:ok, id} ->
        String.trim(id)

      {:error, :enoent} ->
        id = uuid4()
        beside = "#{path}.#{id}"
        File.mkdir_p!(Path.dirname(path))
        :ok = HalC2.Paths.write_replace(beside, id, 0o600)
        linked = File.ln(beside, path)
        File.rm(beside)

        case linked do
          :ok -> id
          {:error, :eexist} -> stored_id(not_dangling(path))
          {:error, reason} -> raise File.Error, reason: reason, action: "link", path: path
        end
    end
  end

  # A link to nothing reads as no file and still takes the name, for good.
  defp not_dangling(path) do
    with {:ok, target} <- File.read_link(path), false <- File.exists?(path) do
      raise "The environment id #{path} links to #{target}, which does not exist. " <>
              "Put that file back, or remove the link to get a new id and pair again."
    end

    path
  end

  @doc """
  The name this machine goes by: `HAL_C2_LABEL`, else under WSL its Windows host and
  distro (`HalC2.Wsl.label/0`), else its hostname.
  """
  def label do
    case System.get_env("HAL_C2_LABEL") do
      nil ->
        HalC2.Wsl.label() ||
          (
            {:ok, host} = :inet.gethostname()
            List.to_string(host)
          )

      label ->
        label
    end
  end

  defp platform do
    # `machineId` tells a client whether it runs on this machine: only then may it
    # start an editor or a file manager here (`HalC2.Editors`).
    for {key, value} <- [
          {"machine", HalC2.Environment.Machine.kind()},
          {"machineId", HalC2.Environment.Machine.id()},
          {"wsl", if(HalC2.Wsl.wsl?(), do: true)}
        ],
        value != nil,
        into: %{"os" => os(), "arch" => arch()},
        do: {key, value}
  end

  defp os do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {:unix, :linux} -> "linux"
      {:win32, _} -> "win32"
      {_, other} -> Atom.to_string(other)
    end
  end

  defp arch do
    arch = :erlang.system_info(:system_architecture) |> List.to_string()

    cond do
      arch =~ ~r/aarch64|arm64/ -> "arm64"
      arch =~ ~r/x86_64|amd64/ -> "x64"
      true -> arch
    end
  end

  defp version, do: HalC2.Upgrade.version()

  @doc "A random (v4) UUID."
  def uuid4 do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<a::48, 4::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      Enum.join(
        [
          binary_part(hex, 0, 8),
          binary_part(hex, 8, 4),
          binary_part(hex, 12, 4),
          binary_part(hex, 16, 4),
          binary_part(hex, 20, 12)
        ],
        "-"
      )
    end)
  end
end

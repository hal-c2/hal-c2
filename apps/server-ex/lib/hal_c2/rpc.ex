defmodule HalC2.Rpc do
  @moduledoc """
  Client RPCs an MC serves, by the method names of `packages/contracts/src/rpc.ts`.
  Run on the MC that owns the environment (`HalC2.Web.Socket` routes them).
  """

  # Methods that answer for the calling session (`handle/3`).
  @session_methods ~w(
    hal-c2.clients hal-c2.revokeClient hal-c2.revokeOtherClients hal-c2.registerPush
    hal-c2.unregisterPush
  )

  # How many rows a page of `hal-c2.threadRows` holds at most (`:thread_rows_page`).
  @thread_rows 1_000

  @doc "Methods the socket runs with its session, through `handle/3`."
  def session_methods, do: @session_methods

  @doc """
  Handles one RPC. An error is a message, or a map with a `"message"` plus the
  contract error's `"_tag"` and fields, which the client decodes.
  """
  @spec handle(String.t(), term) :: {:ok, term} | {:error, String.t() | map}
  def handle("orchestration." <> _ = method, payload),
    do: HalC2.Orchestration.handle(method, payload)

  def handle("projects.mutate", mutation), do: HalC2.Projects.mutate_for_client(mutation)
  def handle("projects.createNew", input), do: HalC2.NewProjects.create(input)

  def handle("server.getSettings", _input),
    do: {:ok, client_settings(HalC2.Settings.settings())}

  # A client applies settings patches itself and writes the whole document back
  # with the version it read (see `HalC2.Settings`). What it reads carries a probe that
  # tells what it knows, so a key newer than the client survives its write
  # (`HalC2.Settings.KnownKeys`).
  def handle("hal-c2.readSettings", _input) do
    {settings, version} = HalC2.Settings.get()

    document = %{
      "settings" => settings |> client_settings() |> HalC2.Settings.KnownKeys.client_view(),
      "version" => version,
      "shared" => HalC2.Settings.Shared.units()
    }

    case HalC2.ManagedPolicy.summary() do
      nil -> {:ok, document}
      policy -> {:ok, Map.put(document, "managedPolicy", policy)}
    end
  end

  def handle("hal-c2.writeSettings", %{"settings" => %{} = settings, "version" => version}) do
    {stored, held} = HalC2.Settings.get()

    settings =
      settings
      |> HalC2.Settings.KnownKeys.written(stored)
      |> HalC2.Claude.IdleCompaction.written(stored)
      |> HalC2.Settings.ModelPreferences.forget_removed(stored)

    # A client that read an older version is told to read again, never that its settings
    # are wrong: they may only be so over what another client saved since.
    with :ok <- if(version == held, do: :ok, else: {:error, :stale}),
         :ok <- HalC2.Settings.validate(settings, stored),
         {:ok, version} <- HalC2.Settings.put(settings, version) do
      {:ok, %{"version" => version}}
    else
      {:error, :stale} -> {:error, stale_settings()}
      {:error, %{} = invalid} -> {:error, invalid}
    end
  end

  # One instance added by the MC's rules: its id derived from its label or checked as
  # given, numbered past a clash, and refused if another write took it first.
  def handle("hal-c2.addProviderInstance", %{} = input), do: HalC2.ProviderInstanceIds.add(input)

  # Favourite, hidden and ordered models, one model at a time, so two clients changing
  # different models at once both keep theirs (`HalC2.Settings.ModelPreferences`).
  # Subscribers see the result in the next `config.settings` push.
  def handle("hal-c2.updateModelPreferences", %{"changes" => changes}) do
    alias HalC2.Settings.ModelPreferences

    with {:ok, changes} <- ModelPreferences.parse(changes),
         {:ok, version} <-
           HalC2.Settings.update(&ModelPreferences.apply_changes(&1, changes)) do
      {:ok, %{"version" => version}}
    end
  end

  # One thread's entities, for a client that needs its projection without subscribing
  # (a socket holds one subscription per stream): a page of at most `limit` at a time,
  # each as of its `offset`. `next` is the `after` to ask for the next page, nil after
  # the last. A client sends `after` (null for the first page) to page; one from before
  # paging sends none and is answered the whole thread in one reply, as it was, rather
  # than a first page it would take for all of it.
  def handle("hal-c2.threadRows", %{"threadId" => thread_id} = input) do
    page = Application.get_env(:hal_c2, :thread_rows_page, @thread_rows)

    limit =
      case input["limit"] do
        _ when not is_map_key(input, "after") -> nil
        limit when is_integer(limit) and limit > 0 -> min(limit, page)
        _ -> page
      end

    cursor =
      case input["after"] do
        [seq, kind, id] when is_integer(seq) and is_binary(kind) and is_binary(id) ->
          {seq, kind, id}

        _ ->
          nil
      end

    HalC2.Streams.read(thread_id, fn state ->
      {rows, next} =
        if limit,
          do: HalC2.StreamState.rows_page(state, cursor, limit),
          else: {HalC2.StreamState.rows(state), nil}

      {:ok,
       %{
         "rows" =>
           for({kind, id, entity} <- rows, do: [kind, id, HalC2.Web.Wire.entity(kind, entity)]),
         "next" => next && Tuple.to_list(next),
         "offset" => state.seq,
         "at" => state.updated_at
       }}
    end)
  end

  # A thread's history in bounded pages (`HalC2.Projection.History`): the newest user
  # turns, or the page before the `cursor` an earlier answer gave.
  def handle("hal-c2.threadHistory", %{"threadId" => thread_id} = input) do
    HalC2.Streams.read(thread_id, fn state ->
      if input["cursor"] == nil,
        do: {:ok, HalC2.Projection.History.snapshot(state)},
        else: HalC2.Projection.History.page(state, input["cursor"])
    end)
  end

  # A thread's family as shell rows (`HalC2.Shell.family/1`): what a client whose
  # shell snapshot left out idle subagents reads when the thread is opened.
  def handle("hal-c2.threadFamily", %{"threadId" => thread_id}) do
    rows =
      for {mc, id, kind, row} <- HalC2.Shell.family(thread_id),
          do: [Atom.to_string(mc), id, kind, row]

    {:ok, %{"rows" => rows}}
  end

  # The settled threads a client with a `settledLimit` was not sent (`HalC2.Shell.settled/1`),
  # as shell rows: the next of the shelf, those a search finds, or named ones. A shelf is
  # `[projectId, started by a plugin?, settledAt, threadId]`, past that thread or, with
  # nulls, from its start.
  def handle("hal-c2.settledThreads", input) do
    ask =
      case input do
        %{"shelves" => shelves, "limit" => limit} when is_integer(limit) and limit > 0 ->
          {:page,
           Map.new(shelves, fn [project, plugin?, at, id] ->
             {if(plugin?, do: {:plugin, project}, else: project), id && {at, id}}
           end), limit}

        %{"query" => query} when is_binary(query) ->
          {:search, query}

        %{"threadIds" => ids} when is_list(ids) ->
          {:threads, ids}
      end

    {rows, left_out} = HalC2.Shell.settled(ask)
    {threads, plugins} = HalC2.Shell.Settled.by_starter(left_out)

    {:ok,
     %{
       "rows" => for({mc, id, kind, row} <- rows, do: [Atom.to_string(mc), id, kind, row]),
       "settledLeftOut" => threads,
       "settledPluginLeftOut" => plugins
     }}
  end

  # Moving a thread to another machine of the cluster (`HalC2.ThreadMove`), and finding
  # one that moved.
  def handle("hal-c2.moveThread", %{"threadId" => id, "machine" => machine} = input),
    do:
      HalC2.ThreadMove.move(id, machine,
        project: input["projectId"],
        confirmed: input["confirmed"] == true
      )

  def handle("hal-c2.moveDestinations", %{"threadId" => id}),
    do: HalC2.ThreadMove.destinations(id)

  def handle("hal-c2.locateThread", %{"threadId" => id}), do: HalC2.ThreadMove.locate(id)

  # Which machine of the cluster a new thread starts on (`HalC2.LoadBalancing`).
  def handle("hal-c2.placeThread", %{"environmentId" => _, "projectId" => _} = input),
    do: HalC2.LoadBalancing.place(input)

  def handle("hal-c2.pairingLinks", _input), do: {:ok, HalC2.Auth.pairing_links()}

  def handle("hal-c2.revokePairingLink", %{"id" => id}),
    do: revoked("revoked", HalC2.Auth.revoke_pairing_link(id))

  def handle("hal-c2.revokePairingLink", _input), do: {:error, "a pairing link id is required"}

  def handle(method, payload) when method in @session_methods, do: handle(method, payload, nil)

  def handle("server.updateServer", input), do: HalC2.Upgrade.update(input)

  # The desktop app's socket reports to its own MC (`HalC2.Web.Socket`); any other
  # caller is refused here.
  def handle("server.reportDesktopUpdateStatus", _input),
    do:
      {:error,
       %{
         "_tag" => "ServerSelfUpdateError",
         "reason" => "Only the desktop app that started this MC can report its updates."
       }}

  def handle("server.acceptAcpRegistryUrlAuth", input), do: HalC2.Acp.UrlAuth.accept(input)
  def handle("server.prepareTriage", input), do: HalC2.Triage.prepare(input)

  def handle("provider.uploadFeedback", input),
    do: HalC2.Orchestration.handle("provider.uploadFeedback", input)

  def handle("filesystem.browse", input), do: HalC2.Projects.browse(input)
  def handle("shell.openInEditor", input), do: HalC2.Editors.open(input)
  def handle("files.localPath", input), do: HalC2.MachineFiles.handle_rpc(input)
  def handle("server.discoverSourceControl", input), do: HalC2.SourceControl.discover(input)
  def handle("sourceControl.lookupRepository", input), do: HalC2.SourceControl.lookup(input)
  def handle("sourceControl.cloneRepository", input), do: HalC2.SourceControl.clone(input)
  def handle("sourceControl.publishRepository", input), do: HalC2.SourceControl.publish(input)
  def handle("projectClone.start", input), do: HalC2.ProjectClones.start(input)
  def handle("projectClone.retry", input), do: HalC2.ProjectClones.retry(input)
  def handle("projectClone.cancel", input), do: HalC2.ProjectClones.cancel(input)
  def handle("server.getProcessDiagnostics", input), do: HalC2.Diagnostics.processes(input)
  def handle("server.getOpenShellStatus", _input), do: HalC2.OpenShell.Command.settings_status()
  def handle("server.runOpenShellOperation", input), do: HalC2.OpenShell.Operations.run(input)
  def handle("server.signalProcess", input), do: HalC2.Diagnostics.signal(input)
  def handle("server.getTraceDiagnostics", input), do: HalC2.Diagnostics.traces(input)
  def handle("server.getHostResources", input), do: HalC2.Diagnostics.host(input)
  def handle("server.getProcessResourceHistory", input), do: HalC2.Diagnostics.history(input)

  def handle("server.getResourceTelemetryHistory", input),
    do: HalC2.Diagnostics.telemetry_history(input)

  def handle("server.retryResourceTelemetry", input), do: HalC2.Diagnostics.retry(input)
  def handle("server.getBackgroundPolicy", _input), do: {:ok, HalC2.BackgroundPolicy.snapshot()}

  def handle("server.reportHostPowerState", snapshot) do
    :ok = HalC2.BackgroundPolicy.report_host_power(snapshot)
    {:ok, nil}
  end

  def handle("server.getUsageSummary", input), do: HalC2.Usage.summary(input)
  def handle("server.refreshUsageRates", input), do: HalC2.Usage.refresh_rates(input)
  def handle("preview.open", input), do: HalC2.Preview.open(input)
  def handle("preview.navigate", input), do: HalC2.Preview.navigate(input)
  def handle("preview.reportStatus", input), do: HalC2.Preview.report_status(input)
  def handle("preview.resize", input), do: HalC2.Preview.resize(input)
  def handle("preview.refresh", input), do: HalC2.Preview.refresh(input)
  def handle("preview.close", input), do: HalC2.Preview.close(input)
  def handle("preview.list", input), do: HalC2.Preview.list(input)
  def handle("preview.forward", input), do: HalC2.PreviewForward.request(input)
  def handle("preview.stopLocalServer", input), do: HalC2.LocalServers.Stop.request(input)

  def handle("previewAutomation.respond", input) do
    :ok = HalC2.PreviewAutomation.respond(input)
    {:ok, nil}
  end

  def handle("previewAutomation.focusHost", input) do
    :ok = HalC2.PreviewAutomation.focus_host(input)
    {:ok, nil}
  end

  def handle("device.list", input), do: HalC2.Devices.list(input)
  def handle("device.configure", input), do: HalC2.Devices.configure(input)
  def handle("device.testHost", input), do: HalC2.Devices.test_host(input)
  def handle("device.easAccount", input), do: HalC2.Devices.Expo.account(input)
  def handle("device.simlockIdentity", input), do: HalC2.Devices.Simlock.identity(input)
  def handle("device.open", input), do: HalC2.Devices.open(input)
  def handle("device.close", input), do: HalC2.Devices.close(input)
  def handle("device.shutdown", input), do: HalC2.Devices.shutdown(input)
  def handle("device.detail", input), do: HalC2.Devices.detail(input)
  def handle("device.action", input), do: HalC2.Devices.action(input)
  def handle("slack." <> method, input), do: HalC2.Slack.handle(method, input)
  def handle("integrations.aws." <> method, input), do: HalC2.Aws.handle(method, input)
  def handle("space." <> method, input), do: HalC2.Space.Rpc.handle(method, input)
  def handle("flow." <> method, input), do: HalC2.Flows.Rpc.handle(method, input)
  def handle("mermaid.render", input), do: HalC2.Mermaid.handle(input)
  def handle("scheduledTasks.list", input), do: HalC2.ScheduledTasks.list(input)
  def handle("scheduledTasks.upsert", input), do: HalC2.ScheduledTasks.upsert(input)
  def handle("scheduledTasks.delete", input), do: HalC2.ScheduledTasks.delete(input)
  def handle("scheduledTasks.setEnabled", input), do: HalC2.ScheduledTasks.set_enabled(input)
  def handle("scheduledTasks.runNow", input), do: HalC2.ScheduledTasks.run_now(input)

  def handle("scheduledTasks.listWebhookDeliveries", input),
    do: HalC2.ScheduledTasks.webhook_deliveries(input)

  def handle("scheduledTasks.webhookUrl", input), do: HalC2.ScheduledTasks.webhook_url(input)

  def handle("scheduledTasks.rotateWebhookToken", input),
    do: HalC2.ScheduledTasks.rotate_webhook_token(input)

  def handle("server.refreshProviders", input), do: HalC2.Environment.refresh_providers(input)

  # Settings' check of a secret reference: read fresh, never returned.
  def handle("server.checkSecretSource", %{"source" => source}) do
    if HalC2.SecretProviders.reference?(source) do
      HalC2.Environment.check_secret_source(source)
    else
      {:error, "a secret reference names its provider and reference"}
    end
  end

  def handle("server.updateProvider", input), do: HalC2.ProviderUpdates.update(input)

  def handle("provider.consumeResetCredit", input),
    do: HalC2.ProviderUsageLimits.consume_reset_credit(input)

  def handle("hal-c2.upsertKeybinding", input), do: HalC2.Keybindings.upsert(input)
  def handle("hal-c2.removeKeybinding", input), do: HalC2.Keybindings.remove(input)
  # The contract names take the same payload; the client adapter resolves `rules`.
  def handle("server.upsertKeybinding", input), do: HalC2.Keybindings.upsert(input)
  def handle("server.removeKeybinding", input), do: HalC2.Keybindings.remove(input)
  def handle("projects.searchEntries", input), do: HalC2.Workspace.search_entries(input)
  def handle("attachments.createUploadUrl", input), do: HalC2.Attachments.create_upload_url(input)
  def handle("attachments.delete", input), do: HalC2.Attachments.delete(input)
  def handle("assets.createUrl", input), do: HalC2.Attachments.create_url(input)
  def handle("mcpApps.callTool", input), do: HalC2.McpApps.call_tool(input)
  def handle("mcpApps.toolInfo", input), do: HalC2.McpApps.tool_info(input)
  def handle("mcpApps.readResource", input), do: HalC2.McpApps.read_resource(input)
  def handle("mcpApps.updateModelContext", input), do: HalC2.McpApps.update_model_context(input)
  def handle("worktreeSetup.cancel", input), do: HalC2.WorktreeSetup.cancel(input)
  def handle("worktreeSetup.retry", input), do: HalC2.WorktreeSetup.retry(input)
  def handle("assets.persistChatAttachments", input), do: HalC2.Attachments.persist(input)
  def handle("projects.listEntries", input), do: HalC2.Workspace.list_entries(input)

  def handle("projects.listIgnoredFiles", input),
    do: HalC2.Workspace.list_ignored_files(input)

  def handle("projects.readFile", input), do: HalC2.Workspace.read_file(input)
  def handle("projects.writeFile", input), do: HalC2.Workspace.write_file(input)
  def handle("projects.searchContents", input), do: HalC2.Workspace.search_contents(input)
  def handle("server.searchAcpRegistry", input), do: HalC2.Acp.Catalog.search(input)
  def handle("server.prepareAcpRegistryAgent", input), do: HalC2.Acp.Catalog.prepare(input)

  def handle("server.uninstallAcpRegistryManagedBinary", input),
    do: HalC2.Acp.Catalog.uninstall(input)

  def handle("server.listAcpRegistrySessions", input), do: HalC2.Acp.Sessions.list(input)
  def handle("server.importAcpRegistrySession", input), do: HalC2.Acp.Sessions.import(input)
  def handle("server.deleteAcpRegistrySession", input), do: HalC2.Acp.Sessions.delete(input)
  def handle("server.listAcpRegistryProviders", input), do: HalC2.Acp.Sessions.providers(input)
  def handle("server.setAcpRegistryProvider", input), do: HalC2.Acp.Sessions.set_provider(input)

  def handle("server.disableAcpRegistryProvider", input),
    do: HalC2.Acp.Sessions.disable_provider(input)

  def handle("server.logoutAcpRegistry", input), do: HalC2.Acp.Sessions.logout(input)
  def handle("provider.auth.start", input), do: HalC2.ProviderAuth.start(input)
  def handle("provider.auth.respond", input), do: HalC2.ProviderAuth.respond(input)
  def handle("provider.auth.cancel", input), do: HalC2.ProviderAuth.cancel(input)
  def handle("provider.auth.logout", input), do: HalC2.ProviderAuth.logout(input)
  def handle("provider.auth.complete", input), do: HalC2.ProviderAuth.complete(input)
  def handle("provider.chatgpt.move", input), do: HalC2.Codex.ChatGpt.move(input)
  def handle("provider.install.start", input), do: installer(input).start(input)
  def handle("provider.install.cancel", input), do: installer(input).cancel(input)
  def handle("provider.install.remove", input), do: installer(input).remove(input)

  def handle("agentSessions.scan", input), do: HalC2.AgentSessions.scan(input)
  def handle("agentSessions.import", input), do: HalC2.AgentSessions.import_project(input)
  def handle("review.getDiffPreview", input), do: HalC2.Review.diff_preview(input)
  def handle("review.getDiffFileContents", input), do: HalC2.Review.file_contents(input)
  def handle("review.getBranchCommits", input), do: HalC2.Review.branch_commits(input)
  def handle("review.getCommitDiff", input), do: HalC2.Review.commit_diff(input)
  def handle("review.getCommitLink", input), do: HalC2.Review.commit_link(input)
  def handle("pullRequests." <> method, input), do: HalC2.PullRequests.handle(method, input)
  def handle("plugins." <> method, input), do: HalC2.Plugins.handle(method, input)
  def handle("templates." <> method, input), do: HalC2.Templates.handle(method, input)

  # Settings → MCP connectors: each project's own `.mcp.json`, read only for a
  # trusted project (`HalC2.Mcp.ProjectConfig.status/2`), never with a value.
  def handle("mcpConnectors.projectConfigs", _input),
    do: {:ok, %{"projects" => HalC2.Mcp.ProjectConfig.status()}}

  # A speech backend is a plugin kind (`HalC2.Plugins.SpeechBackend`): the
  # composer lists this environment's running backends and sends a finished
  # recording to the one the user chose on that device. With none running the
  # list is empty and the composer offers no dictation here.
  def handle("speech.backends", _input),
    do: {:ok, %{"backends" => HalC2.Plugins.speech_backends()}}

  def handle("speech.transcribe", %{"backend" => backend} = input)
      when is_binary(backend) do
    recording = Map.take(input, ~w(audio format language))
    HalC2.Plugins.transcribe(backend, recording)
  end

  def handle("speech.transcribe", _input),
    do: {:error, "speech.transcribe needs the backend the recording goes to."}

  def handle("git.resolvePullRequest", input), do: HalC2.PullRequests.Checkout.resolve(input)

  def handle("git.preparePullRequestThread", input),
    do: HalC2.PullRequests.Checkout.prepare(input)

  def handle("vcs.refreshStatus", input), do: HalC2.Vcs.refresh_status(input)
  # Opening the branch list (no search yet) reads the checkout's status again too: a
  # branch switched in a terminal shows on the thread, not only in the list.
  def handle("vcs.listRefs", input) do
    if input["query"] in [nil, ""] and is_binary(input["cwd"]),
      do: HalC2.Vcs.Watch.refresh(input["cwd"])

    HalC2.Vcs.list_refs(input)
  end

  def handle("vcs.switchRef", input), do: HalC2.Vcs.switch_ref(input)
  def handle("vcs.createRef", input), do: HalC2.Vcs.create_ref(input)
  def handle("vcs.init", input), do: HalC2.Vcs.init(input)
  def handle("vcs.pull", input), do: HalC2.Vcs.pull(input)
  def handle("vcs.createWorktree", input), do: HalC2.Vcs.create_worktree(input)
  def handle("vcs.removeWorktree", input), do: HalC2.Vcs.remove_worktree(input)
  def handle("terminal.open", input), do: HalC2.Terminal.open(input)
  def handle("terminal.write", input), do: HalC2.Terminal.write(input)
  def handle("terminal.resize", input), do: HalC2.Terminal.resize(input)
  def handle("terminal.clear", input), do: HalC2.Terminal.clear(input)
  def handle("terminal.restart", input), do: HalC2.Terminal.restart(input)
  def handle("terminal.close", input), do: HalC2.Terminal.close(input)
  def handle("terminal.list", input), do: HalC2.Terminal.list(input)
  # This machine's cluster (`HalC2.Cluster`); a client joins it to another with an invite.
  def handle("cluster.status", _input), do: {:ok, HalC2.Cluster.status()}
  def handle("cluster.invite", input), do: cluster(HalC2.Cluster.invite(input || %{}))

  def handle("cluster.join", %{"link" => link}) when is_binary(link),
    do: cluster(HalC2.Cluster.join(link))

  def handle("cluster.remove", %{"id" => id}) when is_binary(id) do
    case HalC2.Cluster.remove(id) do
      :ok -> {:ok, HalC2.Cluster.status()}
      error -> cluster(error)
    end
  end

  def handle("cluster.switch", %{"id" => id, "on" => on}) when is_binary(id) and is_boolean(on) do
    case HalC2.Cluster.switch(id, on) do
      :ok -> {:ok, HalC2.Cluster.status()}
      error -> cluster(error)
    end
  end

  def handle("cluster.reconnect", %{"id" => id}) when is_binary(id) do
    case HalC2.Cluster.reconnect(id) do
      :ok -> {:ok, HalC2.Cluster.status()}
      error -> cluster(error)
    end
  end

  def handle("cluster.update", _input) do
    case HalC2.Upgrade.update_members() do
      {:ok, version, updates} -> {:ok, %{"version" => version, "members" => members_of(updates)}}
      error -> cluster(error)
    end
  end

  def handle("hal-c2.deleteStorageNow", _input) do
    if Process.whereis(HalC2.StorageCleanup),
      do: {:ok, HalC2.StorageCleanup.delete_now()},
      else: {:error, "storage cleanup is not running on this MC"}
  end

  def handle("hal-c2.threadDirectories", input) do
    if Process.whereis(HalC2.DirectorySizes),
      do: HalC2.DirectorySizes.read(input),
      else: {:error, "directories are not measured on this MC"}
  end

  # Restarts the MC, as an update does; its service starts it again.
  def handle("server.reclaimStoreSpace", _input) do
    if Process.whereis(HalC2.StoreSpace),
      do: HalC2.StoreSpace.reclaim(),
      else: {:error, "this MC does not report its store's space"}
  end

  def handle("server.dismissStoreReclaim", _input) do
    if Process.whereis(HalC2.StoreSpace),
      do: {:ok, %{"status" => HalC2.StoreSpace.dismiss()}},
      else: {:error, "this MC does not report its store's space"}
  end

  def handle(method, _payload), do: {:error, "#{method} is not served by this MC yet"}

  @scoped_methods ~w(
    projects.writeFile hal-c2.writeSettings hal-c2.addProviderInstance plugins.saveSettings
    plugins.call
  )

  @doc """
  Methods whose scopes depend on the environment's MC (its projects, settings or
  plugins), which `handle_with_scopes/3` checks there; the socket checks only the
  scope every call of the method needs.
  """
  def scoped_methods, do: @scoped_methods

  @doc """
  Handles one of `scoped_methods/0` with the caller's scopes on the environment's MC.
  A plugin's own settings and calls are checked by `HalC2.Plugins`, in the step that
  saves or calls.
  """
  @spec handle_with_scopes(String.t(), term(), [String.t()] | :all) ::
          {:ok, term()} | {:error, String.t() | map()}
  def handle_with_scopes("plugins." <> method, payload, scopes)
      when method in ~w(saveSettings call),
      do: HalC2.Plugins.handle(method, payload, scopes)

  # What a settings write needs depends on what is saved now, so one over another version
  # is told to read again, as `handle/2` tells it, before it is refused for settings it has
  # not seen. The scopes and the version are judged from the same settings, and
  # `handle/2` decides the version again with the write.
  def handle_with_scopes("hal-c2.writeSettings" = method, %{"version" => _} = payload, scopes) do
    {current, version} = HalC2.Settings.get()
    missing = missing_scope(scopes, fn -> settings_write_scopes(payload["settings"], current) end)

    cond do
      missing == "settings:write" -> {:error, HalC2.Auth.Scopes.required_error(missing)}
      payload["version"] != version -> {:error, stale_settings()}
      missing != nil -> {:error, HalC2.Auth.Scopes.required_error(missing)}
      true -> handle(method, payload)
    end
  end

  def handle_with_scopes(method, payload, scopes) when method in @scoped_methods do
    case missing_scope(scopes, fn -> required_scopes(method, payload) end) do
      nil -> handle(method, payload)
      scope -> {:error, HalC2.Auth.Scopes.required_error(scope)}
    end
  end

  defp missing_scope(:all, _required), do: nil

  defp missing_scope(scopes, required) do
    # A peer MC from before the scope split sends the grant as written: expanded here.
    granted = HalC2.Auth.Scopes.effective(scopes)
    Enum.find(required.(), &(&1 not in granted))
  end

  defp stale_settings, do: %{"_tag" => "StaleSettings", "message" => "settings changed"}

  @doc """
  Handles one of `session_methods/0` for `session`, the caller's session id (`nil` for
  the MC's own token, which is no paired client): the twins of `/api/auth/clients*`.
  """
  @spec handle(String.t(), term, String.t() | nil) :: {:ok, term} | {:error, map}
  def handle("hal-c2.clients", _input, session),
    do: {:ok, for(c <- HalC2.Auth.clients(), do: %{c | "current" => c["sessionId"] == session})}

  def handle("hal-c2.revokeClient", %{"sessionId" => id}, session) when id == session,
    do:
      {:error,
       %{
         "_tag" => "EnvironmentOperationForbiddenError",
         "code" => "operation_forbidden",
         "reason" => "current_session_revoke_not_allowed",
         "message" => "the current session cannot be revoked"
       }}

  def handle("hal-c2.revokeClient", %{"sessionId" => id}, _session),
    do: revoked("revoked", HalC2.Auth.revoke_client(id))

  def handle("hal-c2.revokeOtherClients", _input, session),
    do: revoked("revokedCount", HalC2.Auth.revoke_other_clients(session))

  def handle("hal-c2.revokeClient", _input, _session), do: {:error, "a sessionId is required"}

  # Push goes to the phone that registered, so it belongs to the client's session.
  def handle("hal-c2.registerPush", input, session), do: HalC2.Push.register(session, input)
  def handle("hal-c2.unregisterPush", _input, session), do: HalC2.Push.unregister(session)

  # Settings → Review sandboxes: the status, and whether the caller may run the
  # operations it offers (`HalC2.OpenShell.Operations.manage/1`).
  def handle("server.getOpenShellStatus", input, scopes) do
    with {:ok, status} <- handle("server.getOpenShellStatus", input),
         do: {:ok, Map.merge(status, HalC2.OpenShell.Operations.manage(scopes))}
  end

  # Settings → Connections: the twin of `/api/auth/pairing-token`, with the caller's
  # verified scopes. The MC asked may be another member, whose address the client has
  # no way to know. No link is made when that address cannot be had.
  def handle("hal-c2.createPairingLink", input, creator_scopes) do
    with {:ok, reached} <- HalC2.Web.address(input),
         {:ok, link} <-
           HalC2.Auth.create_pairing_link(Map.take(input, ~w(label scopes)), creator_scopes) do
      {:ok, Map.merge(link, reached)}
    else
      {:error, :invalid_scope} -> {:error, "invalid pairing link scopes"}
      {:error, :busy} -> {:error, HalC2.Auth.describe(:busy)}
      {:error, {why, message}} when why in [:tailscale, :policy] -> {:error, message}
    end
  end

  defp revoked(_key, {:error, reason}), do: {:error, HalC2.Auth.describe(reason)}
  defp revoked(key, answer), do: {:ok, %{key => answer}}

  # The managed installer of the instance's driver.
  defp installer(%{"instanceId" => instance}) do
    if HalC2.Codex.Installation.instance?(instance),
      do: HalC2.Codex.Installation,
      else: HalC2.Acp.Antigravity.Installation
  end

  defp installer(_input), do: HalC2.Acp.Antigravity.Installation

  defp cluster({:ok, _} = ok), do: ok

  defp cluster({:error, reason}),
    do:
      {:error,
       %{
         "_tag" => "ClusterError",
         "reason" => HalC2.Cluster.reason(reason),
         "message" => HalC2.Cluster.describe(reason)
       }}

  # Each member's update with the id and label the cluster knows it by.
  defp members_of(updates) do
    known =
      try do
        HalC2.Cluster.status()["members"] || []
      catch
        :exit, _ -> []
      end
      |> Map.new(&{Atom.to_string(HalC2.Cluster.mc_name(&1["id"])), &1})

    for %{"mc" => mc} = update <- updates do
      member = known[mc] || %{}

      update
      |> Map.delete("mc")
      |> Map.merge(%{"id" => member["id"], "label" => member["label"] || mc})
    end
  end

  # Methods a session with `orchestration:read` alone may call; every other method
  # changes something.
  @reads ~w(
    orchestration.getWorkflowScript orchestration.getTurnDiff orchestration.getFullThreadDiff
    orchestration.getCommandOutput orchestration.getFileChangeDiff
    orchestration.searchThreads orchestration.searchThread orchestration.getArchivedShellSnapshot
    orchestration.getThreadProjection server.getSettings hal-c2.readSettings hal-c2.threadRows
    hal-c2.threadHistory hal-c2.threadFamily hal-c2.settledThreads
    hal-c2.threadDirectories
    hal-c2.placeThread hal-c2.registerPush hal-c2.unregisterPush
    server.getConfig server.probe server.discoverSourceControl server.getTraceDiagnostics
    server.getProcessDiagnostics server.getOpenShellStatus server.getHostResources server.getProcessResourceHistory
    server.getResourceTelemetryHistory server.getUsageSummary server.refreshUsageRates
    server.reportClientActivity server.getBackgroundPolicy server.searchAcpRegistry
    server.listAcpRegistrySessions server.listAcpRegistryProviders scheduledTasks.list
    scheduledTasks.listWebhookDeliveries
    sourceControl.lookupRepository projects.listEntries projects.listIgnoredFiles projects.readFile
    projects.searchContents projects.searchEntries filesystem.browse files.localPath
    agentSessions.scan
    assets.createUrl mcpApps.toolInfo mcpApps.readResource vcs.refreshStatus vcs.listRefs preview.list device.list device.detail
    slack.status slack.manifest integrations.aws.status space.list space.files.list space.page.exportMarkdown space.page.history
    space.page.version space.image.providers space.presence.update mermaid.render
    flow.nodeTypes flow.run.value flow.mermaid speech.backends mcpConnectors.projectConfigs
    templates.list templates.file
  )
  @pull_request_writes ~w(
    runAction update comment updateComment submitReview replyToThread setThreadResolution
    setReaction setFilesViewed requestReviewers setLabels
  )

  # The sensitive actions split from orchestration and terminal scopes, each needing its
  # own (`HalC2.Auth.Scopes`); a grant in the legacy vocabulary still holds them all.
  @narrow %{
    "settings:write" => ~w(hal-c2.writeSettings hal-c2.upsertKeybinding hal-c2.removeKeybinding
         server.upsertKeybinding server.removeKeybinding),
    "providers:manage" => ~w(hal-c2.addProviderInstance provider.auth.start provider.auth.respond
         provider.auth.cancel provider.auth.logout provider.auth.complete provider.install.start
         provider.install.cancel provider.install.remove provider.consumeResetCredit
         provider.chatgpt.move server.updateProvider server.prepareAcpRegistryAgent
         server.uninstallAcpRegistryManagedBinary server.acceptAcpRegistryUrlAuth
         server.setAcpRegistryProvider server.disableAcpRegistryProvider
         server.logoutAcpRegistry),
    "environment:maintain" => ~w(server.signalProcess),
    "source-control:write" =>
      ~w(sourceControl.cloneRepository sourceControl.publishRepository vcs.pull vcs.switchRef
         vcs.createRef vcs.createWorktree vcs.removeWorktree vcs.init
         git.preparePullRequestThread),
    "filesystem:read" => ~w(projects.listEntries projects.listIgnoredFiles projects.readFile
         projects.searchContents projects.searchEntries filesystem.browse files.localPath),
    "filesystem:write" => ~w(projects.writeFile),
    "preview:operate" =>
      ~w(preview.open preview.navigate preview.refresh preview.resize preview.close
         preview.forward preview.reportStatus previewAutomation.respond
         previewAutomation.focusHost),
    "diagnostics:read" => ~w(server.getTraceDiagnostics server.getProcessDiagnostics
         server.getProcessResourceHistory server.getResourceTelemetryHistory
         server.retryResourceTelemetry server.getUsageSummary server.refreshUsageRates)
  }
  @narrow_scope for {scope, methods} <- @narrow, method <- methods, into: %{}, do: {method, scope}

  @doc "Every session scope a client needs to call `method` with `payload`."
  @spec required_scopes(String.t(), term()) :: [String.t()]
  def required_scopes("cluster." <> method, _payload)
      when method in ~w(invite join remove switch update),
      do: ["access:write", "terminal:operate"]

  # Turning a plugin off revokes what it was granted, as turning it on grants it.
  def required_scopes("plugins." <> method, _payload)
      when method in ~w(rescan enable disable restart compile install),
      do: ["access:write", "terminal:operate"]

  def required_scopes("templates." <> method, _payload)
      when method in ~w(rescan install uninstall),
      do: ["access:write", "terminal:operate"]

  # Scaffolding an app writes a new repo, registers a workspace root, and may run mise setup.
  def required_scopes("templates.createApp", _payload),
    do: ["orchestration:operate", "terminal:operate", "source-control:write"]

  def required_scopes("server." <> method, _payload)
      when method in ~w(updateServer updateServerWithProgress reclaimStoreSpace),
      do: ["access:write", "terminal:operate", "environment:maintain"]

  # Installs software and the user's services on the MC's machine.
  def required_scopes("server.runOpenShellOperation", _payload),
    do: HalC2.OpenShell.Operations.scopes()

  # Registering or moving a workspace root points file writes at a new part of
  # the host, as a shell could: `terminal:operate` on top of operate.
  # Cloning registers its destination as a workspace root on completion.
  def required_scopes("projectClone." <> method, _payload)
      when method in ~w(start retry),
      do: ["orchestration:operate", "terminal:operate", "source-control:write"]

  # The MC picks the folder, in its own data directory, and commits there.
  def required_scopes("projects.createNew", _payload),
    do: ["orchestration:operate", "source-control:write"]

  # A project's scripts run on the host when a client starts them, as settings do: a
  # project made with some, or an update naming them, needs `settings:write`.
  def required_scopes("projects.mutate", %{"type" => "project.create"} = payload) do
    ["orchestration:operate", "terminal:operate"] ++
      if(payload["scripts"] in [nil, []], do: [], else: ["settings:write"])
  end

  def required_scopes("projects.mutate", %{"type" => "project.update"} = payload) do
    if(Map.has_key?(payload, "workspaceRoot") or Map.has_key?(payload, "trusted"),
      do: ["orchestration:operate", "terminal:operate"],
      else: ["orchestration:operate"]
    ) ++ if(Map.has_key?(payload, "scripts"), do: ["settings:write"], else: [])
  end

  # A signed URL to a file on the host reads that file, as `projects.readFile` does.
  def required_scopes("assets.createUrl", %{"resource" => %{"_tag" => tag}})
      when tag in ~w(workspace-file draft-workspace-file media-file),
      do: ["orchestration:read", "filesystem:read"]

  def required_scopes("hal-c2.writeSettings", %{"settings" => settings}),
    do: settings_write_scopes(settings, current_settings())

  # A new instance names a driver to run, as a settings write adding one does.
  def required_scopes("hal-c2.addProviderInstance", _payload),
    do: ["providers:manage", "terminal:operate"]

  # Runs the secret provider's CLI with the user's sign-in on the MC's machine.
  def required_scopes("server.checkSecretSource", _payload),
    do: ["orchestration:operate", "terminal:operate"]

  # A secret card answered with a secret provider's reference runs that CLI too, where a
  # typed value (or any other command) only operates the thread.
  def required_scopes(
        "orchestration.dispatchCommand" = method,
        %{"type" => "runtime-request.respond", "answers" => answers}
      ) do
    if HalC2.Orchestration.SecretRequests.reference?(answers),
      do: [required_scope(method), "terminal:operate"],
      else: [required_scope(method)]
  end

  # Sends a token of the user's from the MC's machine, to a gateway the caller names.
  def required_scopes(method, _payload)
      when method in ~w(device.easAccount device.simlockIdentity),
      do: ["orchestration:operate", "terminal:operate"]

  def required_scopes(method, payload), do: [required_scope(method, payload)]

  # A settings write that changes what the MC executes (a provider binary, its
  # environment or launch args, a usage-limit source) needs the shell's scope, and
  # one changing what a provider runs also `providers:manage`, as adding one does; one
  # that leaves those fields as they are over `current` stays a settings write.
  defp settings_write_scopes(%{} = settings, current) do
    was = exec_settings(current)
    settings = HalC2.Settings.KnownKeys.written(settings, current)
    will = exec_settings(HalC2.SecretProviders.restore(settings, current))
    providers = ~w(providers providerInstances)

    cond do
      will == was ->
        ["settings:write"]

      Map.take(will, providers) == Map.take(was, providers) ->
        ["settings:write", "terminal:operate"]

      true ->
        ["settings:write", "terminal:operate", "providers:manage"]
    end
  end

  defp settings_write_scopes(_settings, _current), do: ["settings:write"]

  # The settings as clients read them.
  defp client_settings(settings),
    do:
      settings
      |> HalC2.SecretProviders.client_view()
      |> HalC2.Claude.IdleCompaction.client_view()

  defp current_settings do
    HalC2.Settings.settings()
  catch
    :exit, _ -> %{}
  end

  # Provider settings that only show or hide things. Every other key, in a
  # driver's `providers` entry or an instance's `config`, can name what runs or
  # where its credentials go (binaryPath, launchArgs, homePath, serverUrl,
  # apiEndpoint, an ACP agent or its distribution, ...), so a key added to the
  # schema needs the shell's scope until it is listed here.
  @plain_provider_keys ~w(enabled customModels autoCompactWindow idleCompaction displayName
                          accentColor)

  # The parts of the settings document that name code or credentials to run: every
  # provider key but the ones that only show, hide or label it. An entry left with
  # nothing that runs counts as absent, so enabling a provider is not a change.
  defp exec_settings(settings) do
    exec = fn
      %{} = entry -> Map.drop(entry, @plain_provider_keys)
      other -> other
    end

    instances =
      for {id, %{} = entry} <- settings["providerInstances"] || %{},
          entry = entry |> exec.() |> Map.update("config", nil, exec),
          entry = if(entry["config"] in [nil, %{}], do: Map.delete(entry, "config"), else: entry),
          entry != %{},
          into: %{},
          do: {id, entry}

    providers =
      for {driver, entry} <- settings["providers"] || %{},
          entry = exec.(entry),
          entry != %{},
          into: %{},
          do: {driver, entry}

    %{
      "providerInstances" => instances,
      "providers" => providers,
      # A leftover hub from before they moved to the cliproxyapi plugin: its
      # URL is where the plugin's adoption would send the sealed key.
      "usageLimitSources" => settings["usageLimitSources"],
      # Where credentials are read from, and with which account.
      "secretProviders" => settings["secretProviders"] || %{},
      # Whom the MC is to a source control host.
      "sourceControlHosts" => settings["sourceControlHosts"] || %{},
      # Whom it is to Expo, and to which gateway it sends a token.
      "deviceHosts" => Map.take(settings, HalC2.Devices.HostTokens.keys())
    }
  end

  # What a terminal's subscription names to watch it, without changing it.
  @terminal_watch ~w(threadId terminalId resume maxHistoryBytes)

  @doc """
  What a session holding `scopes` (`:all` for the MC's own token) attaches with when it
  subscribes to a terminal with `input`: `{:ok, input}`, or `{:error, scope}` naming the
  scope it lacks. Watching shows the terminal's history and output, `terminal:read`.
  The rest of an attach (open the terminal in a `cwd`, run a `command`, restart it, set
  its size, start a provider's environment) is what `terminal.open` and
  `terminal.resize` do, so without `terminal:operate` it is left out and the session
  only watches.
  """
  @spec terminal_watch(map, :all | [String.t()]) :: {:ok, map} | {:error, String.t()}
  def terminal_watch(input, :all), do: {:ok, input}

  def terminal_watch(input, scopes) do
    # A socket from before the scope split holds its grant as written.
    may = HalC2.Auth.Scopes.effective(scopes)

    cond do
      "terminal:read" not in may -> {:error, "terminal:read"}
      "terminal:operate" in may -> {:ok, input}
      true -> {:ok, Map.take(input, @terminal_watch)}
    end
  end

  @doc """
  The session scope a client needs to call `method` with `payload`. A
  `projects.writeFile` by an absolute path overwrites a file anywhere on the host the
  MC can write (`HalC2.Workspace.write_file/1`), as a shell in a terminal can, so it
  needs `terminal:operate`; so does one under `~/`, the MC's home. A relative path gets
  the same scope when its canonical `cwd` is not a registered project or worktree root.
  Every other call needs what its method does (`required_scope/1`).
  """
  @spec required_scope(String.t(), term()) :: String.t()
  def required_scope("projects.writeFile", %{"relativePath" => path} = input)
      when is_binary(path) do
    if Path.type(HalC2.Workspace.home_path(path)) == :absolute or
         not HalC2.Workspace.project_root?(input["cwd"]),
       do: "terminal:operate",
       else: required_scope("projects.writeFile")
  end

  # Publishing over Tailscale opens the whole MC to the tailnet, as a pairing link there does.
  def required_scope(method, %{"tailscale" => true})
      when method in ~w(space.page.publish space.deck.publish),
      do: "access:write"

  def required_scope(method, _payload), do: required_scope(method)

  @doc "The session scope a client needs to call `method`, whatever it passes."
  @spec required_scope(String.t()) :: String.t()
  # Which terminals a thread has, as watching them shows; every other terminal call
  # changes one (`terminal_watch/2` for a terminal's subscription).
  def required_scope("terminal.list"), do: "terminal:read"
  def required_scope("terminal." <> _), do: "terminal:operate"
  # What it stops was started in a terminal, or could have been.
  def required_scope("preview.stopLocalServer"), do: "terminal:operate"
  # Launching a host program (an editor) is shell work, not orchestration.
  def required_scope("shell.openInEditor"), do: "terminal:operate"
  def required_scope("review." <> _), do: "review:write"
  # The access list, as `/api/auth/*` guards it.
  def required_scope("hal-c2." <> m) when m in ~w(pairingLinks clients), do: "access:read"

  def required_scope("hal-c2." <> m)
      when m in ~w(createPairingLink revokePairingLink revokeClient revokeOtherClients),
      do: "access:write"

  def required_scope("cluster.status"), do: "access:read"
  def required_scope("cluster." <> _), do: "access:write"

  def required_scope("pullRequests." <> method),
    do: if(method in @pull_request_writes, do: "source-control:write", else: "orchestration:read")

  def required_scope(method) when is_map_key(@narrow_scope, method),
    do: Map.fetch!(@narrow_scope, method)

  def required_scope(method) when method in @reads, do: "orchestration:read"
  def required_scope(_method), do: "orchestration:operate"
end

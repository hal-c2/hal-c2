defmodule HalC2.Application do
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # Before anything logs or serves a request: no log line or trace keeps a credential
    # from an address (`HalC2.Redact`), and requests are traced while tracing is on.
    :ok = observe()
    # Owned by the application, so a crashed proxy's connections can still be closed.
    :ok = HalC2.AgentSandbox.Proxy.connections_table()

    children =
      if Application.fetch_env!(:hal_c2, :start_mc) do
        :ok = HalC2.Desktop.configure()
        # Before anything reads HOME or starts a program: what a launcher left out.
        :ok = HalC2.LoginShell.install()
        :ok = lock_home()
        :ok = prepare_files()
        # A failure to open the file leaves the console log as it was.
        _ = HalC2.LogFile.install()
        :ok = load_policy()
        :ok = check_store()
        children = Enum.map(children(), &Supervisor.child_spec(&1, []))
        :ok = answer_while_migrating(children)
        children
      else
        []
      end

    # The services are independent, so one stall that times several out at once (a
    # machine deep in swap) must not spend the default budget of 3 and stop the MC.
    Supervisor.start_link(children,
      strategy: :one_for_one,
      name: HalC2.Supervisor,
      max_restarts: 20,
      max_seconds: 10
    )
  end

  # A reclaim Settings asked for (`HalC2.StoreSpace.reclaim/0`) runs here, once the
  # supervision tree has stopped and closed the store, with the home's lock still held.
  @impl true
  def stop(_state) do
    if Application.get_env(:hal_c2, :start_mc),
      do: HalC2.StoreSpace.run_requested(HalC2.Store.home_path())

    :ok
  end

  @doc "Installs the log redaction filter and the request tracer; idempotent."
  def observe do
    :ok = HalC2.Redact.install()
    :ok = HalC2.Traces.attach()
  end

  @doc """
  The MC's services in start order. A release upgrade brings the running tree in
  line with them (`HalC2.Upgrade.Tree`): a service new here starts, one gone stops,
  and one whose spec changed restarts, so a spec must compare equal across versions
  when nothing changed (name functions, `&Mod.fun/0`, never closures).
  """
  def children do
    [
      # First, so everything that starts a program finds it here.
      HalC2.Executable,
      # Boot took the home's lock (`lock_home/0`); an MC updated in place takes it here.
      HalC2.HomeLock,
      # Distribution starts here, before anything reads `node()`.
      HalC2.Cluster,
      # Before anything starts or resumes a provider: kills the programs an MC
      # that died left running, so no thread gets a second agent, and records
      # every program started from here on. It needs only its files, which
      # `prepare_files/0` already made.
      HalC2.Subprocess.Orphans,
      # What durable programs' dirs have not taken yet; outlives the runtimes' last saves.
      HalC2.Subprocess.Durable,
      {HalC2.Store, path: HalC2.Store.home_path()},
      HalC2.Auth,
      # Holds Settings' tables through a restart of its supervisor, which takes its own heir.
      HalC2.Heir,
      HalC2.Settings,
      # Reads the secret references settings hold, in the background, so a locked
      # vault never holds up the start.
      HalC2.SecretResolver,
      # Removes the private files of secrets that are due, an earlier MC's first.
      HalC2.SecretFiles,
      # Before any agent starts: the sandboxed agents' only way out, listening again
      # for those an earlier MC left running.
      HalC2.AgentSandbox.Proxy,
      # Removes the folders of microVM launches that are over, an earlier MC's first.
      {HalC2.AgentSandbox.MicroVM.RunDirs, []},
      # Turns for the git and `gh` commands, so asking at once does not flood the machine.
      HalC2.CommandTurns,
      # Turns for the streams migrating an older MC's long snapshot, one at a time.
      HalC2.Streams.Migrations,
      HalC2.Streams,
      HalC2.Shell,
      # What an older version left to be put in the settings, before a provider starts.
      %{id: :settings_carry_over, start: {HalC2.Settings.CarryOver, :start_link, []}},
      # The other members' files, as folders on this machine.
      HalC2.MachineFiles,
      # Turns this MC was running when it stopped end as interrupted.
      %{id: :recovery, start: {HalC2.Orchestration.Recovery, :start_link, []}},
      # Stopped after the runtimes: a clean stop settles the turns they leave.
      HalC2.Orchestration.Recovery.Shutdown,
      HalC2.Orchestration.TurnWatch,
      # What running commands have printed lately; never written to a thread's log.
      HalC2.Orchestration.CommandTail,
      # The checkouts rollbacks are restoring files in, which starting turns wait on.
      HalC2.Checkpoint.Restores,
      # Removes the private indexes and object folders killed MCs left in the
      # repositories captures reach.
      HalC2.Checkpoint.IndexFiles,
      # The recorded side effects of accepted commands, replayed or cancelled
      # for what the last boot left unfinished.
      HalC2.Orchestration.Effects,
      # Wakes threads for work their provider finished in the background.
      HalC2.Orchestration.Wake,
      # Named by the column that says what is read, so a release upgrade that reads every
      # thread again does it at once.
      Supervisor.child_spec({Task, &HalC2.Search.backfill/0},
        id: {:search_backfill, :searched}
      ),
      {Registry, keys: :duplicate, name: HalC2.Traces.Registry},
      # Again here, so a release upgrade that brings them installs them too (`observe/0`).
      Supervisor.child_spec({Task, &__MODULE__.observe/0}, id: :observe),
      {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
      # The programs started for each thread (`HalC2.Subprocess.kill_thread/1`).
      {Registry, keys: :duplicate, name: HalC2.Subprocess.Threads},
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      # Owns the table of Claude's sign-in reads.
      HalC2.Claude.AuthCache,
      # Before the provider runtimes and the plugin host they run under, so it stops after
      # them: their last saves read the credentials their agents hold.
      HalC2.Mcp,
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      # Terminals starting and storage cleanup removing a worktree take turns on its folder.
      HalC2.WorkspaceLease,
      {Registry, keys: :unique, name: HalC2.Terminal.Registry},
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
      HalC2.Terminal.Hub,
      # The files the moves leaving this MC carry, which their destinations may read.
      {Registry, keys: :duplicate, name: HalC2.ThreadMove.Offers},
      # Moves a restart or a lost machine cut off are settled.
      HalC2.ThreadMove,
      {Registry, keys: :unique, name: HalC2.Vcs.Registry},
      HalC2.Workspace,
      # Keeps the application icons it found for work log entries.
      HalC2.Attachments.AppIcon,
      HalC2.WorktreeSetup,
      HalC2.Space.Presence,
      # Draws Mermaid diagrams for every client, and keeps what it drew.
      HalC2.Mermaid,
      HalC2.ScheduledTasks,
      # Pages that are project files follow them, from what changed while it was stopped.
      HalC2.Space.Files,
      HalC2.ProjectClones,
      HalC2.Templates,
      HalC2.Preview,
      # Dev servers on another MC, reached from this machine's browser.
      HalC2.PreviewForward,
      # Loopback OAuth callback listeners across the cluster for plugin sign-ins.
      HalC2.OAuthCallback,
      HalC2.PreviewAutomation,
      HalC2.LocalServers,
      # What server configs find on the host, kept so a client's config does not wait on it.
      HalC2.HostDiscovery,
      HalC2.LoginShell.Refresh,
      HalC2.Devices,
      # After it, and so stopped first: it hands the devices of the pools over to it.
      HalC2.Devices.Simlock,
      HalC2.Diagnostics,
      # Marks the threads whose agent keeps using a lot of the machine.
      HalC2.RunUse,
      HalC2.ProviderLog.Retention,
      HalC2.PullRequests.Refreshes,
      HalC2.GitHub.Limits,
      HalC2.SourceControl.HostGate,
      HalC2.SourceControl.RecentTools,
      HalC2.PullRequests.Held,
      HalC2.PullRequests.Reads,
      HalC2.PullRequests.Branches,
      HalC2.PullRequests.Discovery,
      HalC2.PullRequests.Sync,
      HalC2.Orchestration.Settlement,
      # A delegated task's item in its parent says what its child waits on.
      HalC2.Orchestration.SubagentWaits,
      # What a caller could not take reaches it once it can.
      HalC2.Orchestration.OwedResults,
      # Agent alerts: registrations and which are due; delivery is a channel plugin's.
      HalC2.Push,
      # Long idle Claude threads compact before their prompt cache expires, where set to.
      HalC2.Claude.IdleCompaction,
      HalC2.Usage,
      # The sandboxes untrusted code reviews run in; deletes those an earlier MC left.
      HalC2.OpenShell.Review,
      # Built-in AgentSandbox (OS / microVM) review leases for any built-in agent.
      HalC2.ReviewSandbox,
      # The OpenShell installs and checks Settings runs, one at a time.
      HalC2.OpenShell.Operations,
      # Each plugin's sandbox for its pure node code, by plugin id (`HalC2.Plugins.Sandbox`).
      {Registry, keys: :unique, name: HalC2.Plugins.Sandbox.Registry},
      # Ephemeral in-memory provider routing overrides owned by running plugins.
      HalC2.Plugins.ProviderRoutes,
      HalC2.Plugins,
      # After the plugin host: a pull request whose host's plugin is off wakes nothing.
      HalC2.PullRequests.Wakes,
      # Threads stopped on a usage limit resume at the reset, where the user asked. After the
      # plugin host: a resume refused for want of its provider's plugin is given up.
      HalC2.Orchestration.LimitRecovery,
      # A restart's continuation that failed before its agent took it is tried again. After
      # the plugin host for the same reason.
      HalC2.Orchestration.ContinuationRetry,
      # The Slack connection plugins borrow, made again from the stored tokens.
      HalC2.Slack,
      # The AWS connections the aws.billing flow node signs in with.
      HalC2.Aws,
      # Flows the user built, their triggers and runs; ends runs a stop cut off.
      HalC2.Flows.Supervisor,
      HalC2.Upgrade,
      HalC2.DesktopUpdate,
      HalC2.BackgroundPolicy,
      # Holds off idle sleep while agents work.
      HalC2.KeepAwake,
      # Tells clients that lost their connection when the machine froze.
      HalC2.Freezes,
      HalC2.EnvironmentThemes,
      # Before the checks at boot, so a login that changes under one is seen to.
      HalC2.Codex.LoginWatch,
      HalC2.ProviderUsageLimits,
      HalC2.UsageLimitSources,
      HalC2.StorageCleanup,
      HalC2.Drives,
      HalC2.DirectorySizes,
      HalC2.StoreSpace,
      HalC2.Store.Compactor,
      HalC2.Orchestration.IdleSessions,
      {Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one},
      # Background fetches for branch status, shared per repository.
      HalC2.Vcs.Fetches,
      # The reads of a status refresh, shared per checkout.
      HalC2.Vcs.Refreshes,
      # One scan of a folder's skills at a time, shared by the composers asking.
      HalC2.SkillScans,
      # Checkouts whose untracked files failed to list, so status does not list them again.
      HalC2.Vcs.UntrackedFailures,
      # One git action or branch change at a time per checkout.
      HalC2.Vcs.CheckoutLock,
      {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
      HalC2.Codex.Installation,
      Supervisor.child_spec({Task, &HalC2.Codex.Provider.boot/0}, id: :codex_models),
      Supervisor.child_spec({Task, &HalC2.Claude.Provider.load/0}, id: :claude_models),
      Supervisor.child_spec({Task, &HalC2.ModelManifest.keep/0}, id: :model_manifest),
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.Pi.Registry},
      {Registry, keys: :unique, name: HalC2.Muse.Registry},
      HalC2.Acp.UrlAuth,
      HalC2.Acp.Antigravity.Installation,
      # Owns the table of live Antigravity runtime temp directories.
      HalC2.Acp.Antigravity.SessionFiles,
      Supervisor.child_spec({Task, &HalC2.Acp.load/0}, id: :acp_models),
      # The lists boot reads go stale as providers ship models; this reads them again.
      HalC2.ModelRefresh,
      # Before the listener, so an update a client asks for is not taken for a cut off one.
      %{id: :cut_off_updates, start: {HalC2.ProviderUpdates, :start_cut_off, []}},
      # Before the listener: a message reaching a thread first would start a second program.
      %{id: :reattach, start: {HalC2.Orchestration.Recovery, :start_reattach, []}},
      # What told clients that the store was migrating leaves the address to the listener.
      %{id: :starting, start: {HalC2.Web.Starting, :close, []}},
      HalC2.Web,
      # server-runtime.json, once the listener is bound; removed first on the way down.
      HalC2.RuntimeRecord,
      # The unit that runs the MC calls it up only now (`HalC2.Service.Notify`).
      Supervisor.child_spec({Task, &HalC2.Service.Notify.ready/0}, id: :service_ready),
      # Threads an older MC left a long snapshot of are migrated, once clients can connect.
      Supervisor.child_spec({Task, &HalC2.Streams.Migrations.migrate_all/0},
        id: :stream_migrations
      ),
      # Gigabytes a killed MC's Antigravity left, once its running runtimes are taken over.
      Supervisor.child_spec(
        {Task, &HalC2.Acp.Antigravity.SessionFiles.sweep_leftovers/0},
        id: :antigravity_leftovers
      ),
      # Turns the restart cut off go on, where the user asked for that.
      Supervisor.child_spec({Task, &HalC2.Orchestration.Recovery.continue/0}, id: :continue),
      # Overrides a project removed with the MC stopped left behind are dropped.
      Supervisor.child_spec({Task, &HalC2.Projects.drop_deleted_overrides/0},
        id: :drop_deleted_overrides
      ),
      # Pictures a publish cut off by a stop copied, and no site shows.
      Supervisor.child_spec({Task, &HalC2.Space.Sites.remove_leftovers/0},
        id: :site_leftovers
      ),
      # Projects that ask for it are brought up to date.
      Supervisor.child_spec({Task, &HalC2.Projects.auto_pull/0}, id: :auto_pull),
      # Checkpoints an older version made lose this MC's own files.
      Supervisor.child_spec({Task, &HalC2.Checkpoint.OldSecrets.run/0},
        id: :old_checkpoint_secrets
      ),
      # Members of this machine's cluster are connected once everything is up.
      HalC2.Cluster.Discovery
    ]
  end

  # The exit status of an MC that found its HAL-C2 home in use. The desktop app's host
  # (the desktop's launcher, apps/desktop's mc_launcher) then uses the MC already running there.
  @home_in_use 73

  # One MC per home (`HalC2.HomeLock`). A background service waits its turn, since
  # its supervisor would only start it again; anything else stops at once
  # (`HalC2.Service.claim_launch/0`).
  defp lock_home do
    :ok = HalC2.Service.Notify.claim()
    wait = HalC2.Service.claim_launch().managed
    HalC2.Paths.mkdir_private!(HalC2.Paths.data_dir())

    case HalC2.HomeLock.acquire(wait: wait) do
      :ok ->
        :ok

      {:error, :held} ->
        IO.puts(:stderr, home_in_use_message(Application.get_env(:hal_c2, :home)))

        System.halt(@home_in_use)
    end
  end

  @doc """
  What an MC refused `home` prints: who holds it, and the command that pairs a client
  with the MC that does (`HalC2.Pair.command_line/1`).
  """
  def home_in_use_message(home) do
    "Another MC, or the doctor repairing its store, is using #{HalC2.Paths.data_dir()}. " <>
      "To pair a client with the MC there, run `#{HalC2.Pair.command_line(home)}`."
  end

  # The exit status of an MC whose state database is damaged (EX_DATAERR). Starting it
  # again fails the same way until the user moves the file aside or restores it.
  @store_damaged 65

  # The first read of the state database, before any service opens it: a damaged file
  # stops the start with one message, in the log file and on the console, rather than
  # an SQLite error in the store's crash reports.
  defp check_store do
    case HalC2.Store.check_file(HalC2.Store.home_path()) do
      :ok ->
        :ok

      {:error, message} ->
        refuse(message, @store_damaged)
    end
  end

  # The listener is up only once the store is ready, so while a store has migrations to run
  # another says at its address that the MC is starting (`HalC2.Web.Starting`).
  defp answer_while_migrating(children) do
    if HalC2.Store.pending_migrations(HalC2.Store.home_path()) == [],
      do: :ok,
      else: children |> Enum.find(&(&1.id == HalC2.Web)) |> HalC2.Web.Starting.open()
  end

  # The exit status of an MC whose managed policy cannot be enforced (EX_NOPERM). It fails
  # the same way until an administrator fixes the policy.
  @policy_refused 77

  # Before any service starts, so nothing runs without the limits the policy sets.
  defp load_policy do
    with {:error, message} <- HalC2.ManagedPolicy.load(), do: refuse(message, @policy_refused)
  end

  # Ends a start with one message, in the log file and on the console.
  @spec refuse(String.t(), pos_integer) :: no_return
  defp refuse(message, status) do
    Logger.error(message)
    # The handlers write from processes of their own, which the halt would cut off.
    for %{id: id, module: module} <- :logger.get_handler_config(),
        module in [:logger_std_h, HalC2.LogOutput],
        do: module.filesync(id)

    System.halt(status)
  end

  @doc """
  Readies the MC's directories before anything opens a file in them: migrates from
  an old home the first time (`HalC2.Migration`), unless `:migrate` is false (a
  checkout) or the MC keeps everything in one directory (tests), then creates the
  directories that are missing. `opts` go to `HalC2.Migration.run/1`.
  """
  def prepare_files(opts \\ []) do
    if Application.get_env(:hal_c2, :migrate, true) and
         not is_binary(Application.get_env(:hal_c2, :home)),
       do: HalC2.Migration.run(opts)

    HalC2.Paths.ensure!()
    HalC2.Claude.McpConfig.sweep()
    # The tokens of the environments an MC linked to outside its cluster, before MCs
    # connected only by clustering.
    HalC2.Secrets.delete("environment-links")
    forget_connect()
  end

  # HAL-C2 Connect, the relay MCs once linked to, is gone. A linked MC left its
  # credentials, replay guards and sign-in behind, every one a `cloud-*` secret, and
  # its relay client (cloudflared) in the cache.
  defp forget_connect do
    HalC2.Secrets.delete_prefixed("cloud-")
    File.rm_rf(Path.join([HalC2.Paths.cache_dir(), "tools", "cloudflared"]))
    :ok
  end
end

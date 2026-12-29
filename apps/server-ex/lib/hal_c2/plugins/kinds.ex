defmodule HalC2.Plugins.Kind do
  @moduledoc """
  The callbacks every kind of plugin has (`use HalC2.Plugins.Kind` in a kind's
  behaviour):

    * `manifest/0`: `%{id, name, version, api_version, settings}`, where `settings`
      lists `%{key, label}` fields and a field with `secret: true` is kept in the
      MC's secret store rather than the settings document. A plugin package's
      `plugin.json` says this instead (`HalC2.Plugins.Package`), and its modules
      leave `manifest/0` out.
    * `validate_settings/1` (optional): `:ok`, or `{:error, message}` shown to the
      user when they save settings the plugin cannot use.
    * `start_link/1` (optional): the plugin's process, started with its settings
      under the plugin's own supervisor while the plugin is enabled. A restart after
      a crash starts it with the settings saved last.
    * `settings_changed/3` (optional): `settings_changed(pid, settings, old)` hands
      the process `start_link/1` started (`pid`) the settings the user just saved, in
      the shape `start_link/1` takes, and answers `:ok` once it runs with them. It is
      called from the MC's plugin host while the save waits, so it answers promptly
      and never calls back into `HalC2.Plugins`. A plugin without it, or one that
      answers anything else, raises or exits, is restarted with the new settings,
      which stops the work its process was doing.

  A plugin of one kind declares that kind's behaviour. A plugin of several kinds
  declares this one for the callbacks above and each kind's `Own` behaviour (the
  kind's callbacks without these), since two behaviours that both declare a
  callback make Elixir warn when the plugin compiles:

      @behaviour HalC2.Plugins.Kind
      @behaviour HalC2.Plugins.SpeechBackend.Own
      @behaviour HalC2.Plugins.Extension.Own
  """

  # The same four as `__using__/1` puts in each kind; `Own` drops exactly these.
  @callback manifest() :: map
  @callback validate_settings(settings :: map) :: :ok | {:error, String.t()}
  @callback start_link(settings :: map) :: GenServer.on_start()
  @callback settings_changed(pid, settings :: map, old :: map) :: :ok | {:error, term}
  @optional_callbacks manifest: 0, validate_settings: 1, start_link: 1, settings_changed: 3

  defmacro __using__(_opts) do
    kind = __CALLER__.module

    quote do
      @callback manifest() :: map
      @callback validate_settings(settings :: map) :: :ok | {:error, String.t()}
      @callback start_link(settings :: map) :: GenServer.on_start()
      @callback settings_changed(pid, settings :: map, old :: map) :: :ok | {:error, term}
      @optional_callbacks manifest: 0, validate_settings: 1, start_link: 1, settings_changed: 3

      defmodule Own do
        @moduledoc """
        The callbacks of `#{inspect(unquote(kind))}` other than `HalC2.Plugins.Kind`'s,
        for a plugin of several kinds.
        """
        def behaviour_info(key) when key in [:callbacks, :optional_callbacks],
          do: unquote(kind).behaviour_info(key) -- HalC2.Plugins.Kind.behaviour_info(key)
      end
    end
  end
end

defmodule HalC2.Plugins.ProviderAdapter do
  @capabilities ~w(interrupt active_steering interrupt_restart_steering queued_messages fork fork_from_turn rollback rollback_snapshot context_handoff strong_terminal_status approvals plan_updates model_switching interaction_mode text_generation native_sessions usage_limits sign_in compact)a
  @moduledoc """
  An agent provider. The orchestration runs every turn through the adapter behind
  the thread's provider instance (`HalC2.Plugins.provider/1`); Codex, Claude and the
  ACP agents are bundled adapters (`HalC2.Plugins.Bundled`), and a plugin file with
  the same id replaces the bundled one.

  An adapter writes its turn into the thread's log with `HalC2.Orchestration.TurnWriter`
  (`started/1` when the turn runs, `finish/3` when it ends). `start_turn/2` returns
  once the turn is under way; a process it starts for the thread belongs under
  `HalC2.Plugins.sessions(driver)`, the plugin's own sessions supervisor. The process
  that calls `started/1` drives the turn: if it crashes before `finish/3`, the MC
  ends the turn as failed.
  The user's Force stop kills the process under the sessions supervisor that it runs
  in and, with SIGKILL, every program that process and those it started run through
  `HalC2.Subprocess`, unless it also drives another thread's turn: a process threads
  share stays, and the run's end says how many working threads it still serves.

  A turn names its provider instance (`turn.ids.instance`) and that instance's own
  provider thread: another instance of one driver runs with its own settings, home and
  account. The MC only calls `start_turn/2`, so replacing the thread's process is the
  adapter's job: an adapter must replace a process serving a thread on one instance
  when a turn names another (the bundled adapters do).

  A turn with `new_conversation: true` carries the thread in `turn.text` for a new
  native conversation; the adapter must not add it to one its live process holds,
  which already has part of the thread and may not have room for the rest. A turn the
  provider took confirms its handoff as `TurnWriter.confirmed/2` says: an adapter
  whose provider says it started the turn commits the changes that returns, so a turn
  stopped before its first output still goes on in its conversation.

  The manifest's `provider:` map declares the rest (atom keys, all optional):

    * `driver`: the driver instances name (default: the plugin id).
    * `name`, `icon`, `accent_color`, `documentation_url`: how clients show it.
    * `capabilities`: what it can do, from `#{inspect(@capabilities)}`;
      anything left out is not offered (see `provider/3`, `session_capabilities/2`).
    * `runtime_modes`: the access modes it supports (default: all).
    * `models`: `[%{slug, name}]`.
    * `instance_settings`: the fields an instance of it needs, as plugin
      setting fields with form hints (`HalC2.Plugins.ProviderSettings`);
      clients build the Providers form from them and the MC checks a saved
      instance's `config` against them. A secret one is moved out of the settings
      document: read it with `HalC2.Settings.instance_setting/2`.
    * `default_enabled`: whether a new instance starts on (default: true);
      an opt-in driver such as Grok says false.

  `providers/1` (optional) answers the `ServerProvider` snapshots itself; without
  it they are built from the manifest.

  A plugin that declares `native_sessions` has its session carried when a thread
  moves to another machine (`HalC2.PortableSessions`) if it also says where a session
  lives and how a copy is placed:

    * `session_files(native_id, cwd)`: the files of the session it keeps as
      `native_id` for work in `cwd`, as `[{name, path}]` with the main file first,
      each named relative to where `place_session/3` puts it.
    * `place_session(files, from, to)`: places a copy of `[{name, path}]` (each file
      as it arrived on this machine's disk, which is not the plugin's to keep) for the
      project at `to` (the session recorded `from`), never replacing a file already
      there, and answers `{:ok, native_id}`. The thread's next run there gets
      `fork: %{thread: native_id, carried: true, fallback: context}` and branches a
      new session from the copy; when it cannot open it, it starts a new one with
      `HalC2.Orchestration.Handoff.not_carried(turn)`.

  A turn that names a `native_thread_id` the provider no longer has, and so goes on
  in a new native conversation, is handed the whole thread first
  (`HalC2.Orchestration.Handoff.fresh_start/2`).

  Without them, or when either fails, the thread moves and its next run there gets
  a summary of the conversation.

  `interrupt/2` stops the turn running as `run_id` and answers `{:error, reason}`
  when the adapter drives another run: the caller read `run_id` as active, and a
  newer turn may have started since. A `nil` run id stops whichever turn runs.
  Between turns an adapter that stops the work its turns left running answers
  `{:error, reason}` for a run that started before its latest turn's
  (`HalC2.Orchestration.earlier_run?/3`) and stops the work for that run, a later
  one (a client stopping that work names the thread's latest run, which may have
  run on another provider), or `nil`. A stop of the thread's active run reaches
  only that run's adapter, so it leaves background work any adapter holds; a stop
  between turns reaches every adapter.

  `await_background/3` (optional) marks or clears the mark on background work the
  agent waits on (`hal_c2_background_wait`), named by the task ids the agent saw, and
  answers `{:ok, matched}`, the ids that named running background work. An adapter
  without it, or one that answers `:unsupported` for this thread's agent, refuses the
  mark; its commands and monitors never hold the thread Working
  (`HalC2.Projection.BackgroundWork`).

  An adapter that declares `active_steering` implements `steer/3`: it hands
  `%{text, attachments}` (attachments shaped like a turn's) to the turn running as
  `run_id`, or answers `{:error, reason}` when the provider does not take it. The
  message is already recorded in the turn when `steer/3` is called and only an
  `{:error, _}` (or an exit) takes it back out, so an adapter whose own call times
  out after the request reached the provider answers `:held` itself (the provider
  may still take it, but nobody heard it do so); a timeout exit out of `steer/3`
  counts as a refusal.
  """
  use HalC2.Plugins.Kind

  @runtime_modes ~w(approval-required auto-accept-edits auto full-access)

  # `:provider_updating`: the turn needs a new provider process while an update replaces the
  # provider's CLI (`HalC2.ProviderUpdates.running?/1`). Nothing of it was taken; it is
  # started again once the update ended.
  @callback start_turn(thread_id :: String.t(), turn :: map) :: :ok | :provider_updating
  @callback interrupt(thread_id :: String.t(), run_id :: String.t() | nil) ::
              :ok | :held | {:error, String.t()}
  @callback steer(
              thread_id :: String.t(),
              run_id :: String.t(),
              message :: %{text: String.t(), attachments: [map]}
            ) ::
              :ok | :held | {:error, String.t()}
  @callback respond(thread_id :: String.t(), request_id :: String.t(), response :: map) ::
              :ok | {:error, String.t()}
  @callback rollback(thread_id :: String.t(), plan :: map) :: {:ok, map} | {:error, String.t()}
  @callback await_background(
              thread_id :: String.t(),
              task_ids :: [String.t()],
              awaited :: boolean
            ) ::
              {:ok, [String.t()]} | :unsupported
  @callback providers(settings :: map) :: [map]
  @callback session_files(native_id :: String.t(), cwd :: String.t()) :: [{String.t(), Path.t()}]
  @callback place_session(
              files :: [{String.t(), Path.t()}],
              from :: String.t(),
              to :: String.t()
            ) ::
              {:ok, String.t()} | {:error, String.t()}
  @optional_callbacks interrupt: 2,
                      steer: 3,
                      respond: 3,
                      rollback: 2,
                      await_background: 3,
                      providers: 1,
                      session_files: 2,
                      place_session: 3

  @doc "The capabilities a plugin can declare."
  def capabilities, do: @capabilities

  @doc "The capabilities `module`'s manifest declares."
  def declared(provider), do: MapSet.new(provider[:capabilities] || [])

  @doc """
  The `ServerProvider` snapshot of instance `instance_id` of a plugin that declares
  `provider` (its manifest's `provider:` map).
  """
  def provider(provider, instance_id, driver) do
    can = declared(provider)

    %{
      "instanceId" => instance_id,
      "driver" => driver,
      "displayName" => provider[:name],
      "accentColor" => provider[:accent_color],
      "iconUrl" => provider[:icon],
      "showInteractionModeToggle" => :interaction_mode in can,
      "supportedRuntimeModes" => provider[:runtime_modes] || @runtime_modes,
      "requiresNewThreadForModelChange" => :model_switching not in can,
      "supportsConversationRollback" => :rollback in can,
      "supportsTextGeneration" => :text_generation in can,
      "setup" => %{
        "canAuthenticate" => :sign_in in can,
        "canInstall" => false,
        "documentationUrl" => provider[:documentation_url]
      },
      "enabled" => true,
      "installed" => true,
      "version" => nil,
      "status" => "ready",
      "availability" => "available",
      "auth" => %{"status" => "unknown"},
      "checkedAt" => HalC2.Orchestration.Entities.now(),
      "models" =>
        for(
          {model, index} <- Enum.with_index(provider[:models] || []),
          do: %{
            "slug" => to_string(model[:slug]),
            "name" => to_string(model[:name] || model[:slug]),
            "isCustom" => false,
            "isDefault" => index == 0,
            "capabilities" => nil
          }
        ),
      "slashCommands" => [],
      "skills" => []
    }
    |> Map.reject(fn {_key, value} -> value == nil end)
    |> then(fn entry ->
      if :native_sessions in can,
        do:
          Map.put(entry, "nativeSessions", %{
            "canList" => true,
            "canLoad" => true,
            "canResume" => true,
            "canDelete" => false
          }),
        else: entry
    end)
  end

  @doc """
  A provider session's capabilities (`HalC2.Orchestration.Entities`) narrowed to what
  a plugin declares, so the core offers only what works.
  """
  # The finer capability atoms (`HalC2.Orchestration.CommandPolicy` cares
  # about them). A manifest that declares none of them predates them, so its
  # capabilities keep the defaults it shipped with: queueing is the MC's own,
  # a run's end is taken as reliable, steering by interrupt is the fallback
  # for a provider that cannot steer, a fork can come from a turn, and a
  # context can be handed over.
  @finer_capabilities ~w(queued_messages interrupt_restart_steering fork_from_turn
                         rollback_snapshot context_handoff strong_terminal_status)a

  def session_capabilities(base, provider) do
    can = declared(provider)
    approvals = :approvals in can
    plans = :plan_updates in can
    earlier = not Enum.any?(@finer_capabilities, &(&1 in can))
    handoff = earlier or :context_handoff in can

    base
    |> put_in(["turns", "supportsInterrupt"], :interrupt in can)
    |> put_in(["turns", "supportsActiveSteering"], :active_steering in can)
    |> put_in(
      ["turns", "supportsSteeringByInterruptRestart"],
      if(earlier, do: :active_steering not in can, else: :interrupt_restart_steering in can)
    )
    |> put_in(["turns", "supportsQueuedMessages"], earlier or :queued_messages in can)
    |> put_in(
      ["turns", "terminalStatusQuality"],
      if(earlier or :strong_terminal_status in can, do: "strong", else: "weak")
    )
    |> put_in(["threads", "canForkThread"], :fork in can)
    |> put_in(
      ["threads", "canForkFromTurn"],
      if(earlier, do: :fork in can, else: :fork_from_turn in can)
    )
    |> put_in(["threads", "canRollbackThread"], :rollback in can)
    |> put_in(["checkpointing", "providerCanRollbackConversation"], :rollback in can)
    |> put_in(
      ["checkpointing", "providerRollbackReturnsSnapshot"],
      not earlier and :rollback_snapshot in can
    )
    |> put_in(["context", "canConsumeHandoffSummaries"], handoff)
    |> put_in(["context", "acceptsSyntheticUserContext"], handoff)
    |> put_in(["context", "supportsDeltaHandoff"], handoff)
    |> put_in(["context", "supportsFullThreadHandoff"], handoff)
    |> put_in(["sessions", "supportsProviderSwitchingViaHandoff"], handoff)
    |> put_in(["sessions", "supportsModelSwitchInSession"], :model_switching in can)
    |> put_in(["approvals", "supportsCommandApproval"], approvals)
    |> put_in(["approvals", "supportsFileChangeApproval"], approvals)
    |> put_in(["planning", "emitsPlanUpdated"], plans)
    |> put_in(["planning", "emitsTodoList"], plans)
  end
end

defmodule HalC2.Plugins.McpToolPack do
  @moduledoc """
  Tools offered to agents next to HAL-C2's own in the `hal-c2` MCP server (`HalC2.Mcp`),
  in projects that allow it. Tools are MCP tool definitions (`name`, `description`,
  `inputSchema`); a call answers JSON or an error the agent reads. An error that is a
  map, or a JSON object, with a `code` (a short word such as `invalid_input`), a
  `message` and optionally JSON `details` reaches the agent with that code and those
  details, and `plugin` naming the plugin; any other error, or a crash, reaches it as
  `plugin_failed`.
  """
  use HalC2.Plugins.Kind
  @callback tools(settings :: map) :: [map]
  @callback call_tool(name :: String.t(), arguments :: map, settings :: map) ::
              {:ok, term} | {:error, String.t() | map}
end

defmodule HalC2.Plugins.GitHost do
  @moduledoc """
  A git host the MC's pull request listing reads (`HalC2.PullRequests.list/1`) for
  projects whose remote is on it. A pull request is the listing's entry shape
  (`number`, `title`, `url`, `state`, `headBranch`, `baseBranch`, `updatedAt`, ...).
  """
  use HalC2.Plugins.Kind
  @callback host?(host :: String.t(), settings :: map) :: boolean
  @callback list_pull_requests(repository :: String.t(), settings :: map) ::
              {:ok, [map]} | {:error, String.t()}
end

defmodule HalC2.Plugins.NotificationChannel do
  @moduledoc """
  Carries the MC's notifications outside it. A turn that finished while no client
  had its thread in the foreground arrives as
  `%{"type" => "turn.finished", "threadId", "title", "status"}`
  (`HalC2.Plugins.turn_finished/3`), and an alert the MC decided a thread needs
  the user for arrives as `%{"type" => "alert", "due", "activity", "sentAt"}`
  (`HalC2.Plugins.alert/1`, `HalC2.Push`): `due` lists the alerts now due, each
  `%{"id", "kind", "key", "title", "environmentId", "threadId"}` with kind
  `completed`, `failed`, `approval` or `input`, and `activity` is the agent
  activity card at that moment, or nil. A channel that delivers to the phones
  registered for push reads them with `HalC2.Plugins.Host.push_subscriptions/1`
  (the `push:deliver` permission); the same alert also starts flows through the
  core `trigger.alert` node, so a channel may ship a notify node and a default
  flow instead of, or as well as, answering `notify/2`.
  """
  use HalC2.Plugins.Kind
  @callback notify(notification :: map, settings :: map) :: :ok | {:error, String.t()}
end

defmodule HalC2.Plugins.TextGeneration do
  @moduledoc """
  Writes titles, commit messages and pull request text (`HalC2.TextGeneration`) when
  the user picks the plugin's id as their text generation model. It answers a JSON
  object matching `schema`.
  """
  use HalC2.Plugins.Kind

  @callback generate(prompt :: String.t(), schema :: map, settings :: map) ::
              {:ok, map} | {:error, String.t()}
end

defmodule HalC2.Plugins.SpeechBackend do
  @moduledoc """
  Transcribes speech for the composer (`HalC2.Plugins.transcribe/2`, served as
  `speech.transcribe`): a client that the user chose this environment's speech
  backend on sends a finished recording and gets its text back. The composer
  asks for "a speech backend" by the plugin's id; any plugin can provide one,
  and with none running the composer offers no dictation to this environment.

  A recording is `%{"audio" => base64, "format" => format}` with an optional
  `"language"` (a BCP 47 tag such as `"de"`; absent means the backend decides).
  `transcribe/2` answers `{:ok, %{"text" => text}}` (with `"language"` when it
  knows it) or `{:error, message}`; there is no fallback to another backend —
  audio goes only where the user sent it. Audio is never kept by the core: it
  exists only for the call.

  `speech_capabilities/1` (optional) says what the backend can do, so clients
  can name it before recording: `%{"languages" => [tag], "streaming" => bool,
  "maxSeconds" => seconds}`, every key optional. Without it the backend is
  listed with no languages named and no streaming.
  """
  use HalC2.Plugins.Kind

  @callback transcribe(recording :: map, settings :: map) ::
              {:ok, map} | {:error, String.t()}
  @callback speech_capabilities(settings :: map) :: map
  @optional_callbacks speech_capabilities: 1
end

defmodule HalC2.Plugins.UsageLimitSource do
  @moduledoc """
  Subscription limits this MC cannot read through a provider it runs: a hub
  pooling accounts, a team plan read from its own API. The plugin reports
  `UsageLimitSourceSnapshot`s (`id`, `label`, `accounts`, and `error` when a
  source could not be read, beside an empty account list), which
  `HalC2.UsageLimitSources` pools next to the MC's own providers' limits; the
  MC sets each snapshot's `kind` to the plugin's id. An account is a
  `UsageLimitSourceAccount` (`id`, `driver`, `usageLimits`, and the `email`,
  `workspaceId` (`HalC2.Plugins.Host.workspace_id/1`) and `plan` when known). A
  source read over HTTP also names its `origin` and `endpoint` (the origin with
  the path it is served under), by which clients count an account without an
  email once when several MCs report the same hub.
  `HalC2.Plugins.Host.provider_usage_limits/3` maps a provider's own reading to
  the `usageLimits` shape, so an account pools with the same account read natively.

  `usage_limit_sources/1` is called in the aggregator's process whenever
  limits are read (at boot, on refresh, and on the health-check interval
  while a client shows them), so it reads promptly and keeps no state of its
  own. A plugin whose sources change outside those reads (the user edits
  them on its page) calls `HalC2.Plugins.Host.usage_limit_sources_changed/1`.

  `consume_reset_credit/4` (optional) redeems one banked reset credit of one
  account this plugin reported, answering the `provider.consumeResetCredit`
  result (`%{"outcome" => ...}`, with a `"warning"` when the reset applied
  but something beside it did not). The source is read again afterwards.

  `limit_reset/2` (optional) says when a limit that stopped a turn lifts, for a
  turn that ran through one of this plugin's sources and whose provider named no
  reset. `request` has the `driver`, the `endpoint` the turn's requests went to
  and its `model` (nil when not known). It answers an ISO time, or nil when the
  endpoint is not one of its sources or no reset is known. It runs after the turn
  has ended, in a process of its own.
  """
  use HalC2.Plugins.Kind

  @callback usage_limit_sources(settings :: map) :: {:ok, [map]} | {:error, String.t()}
  @callback consume_reset_credit(
              source_id :: String.t(),
              account_id :: String.t(),
              credit_id :: String.t(),
              settings :: map
            ) :: {:ok, map} | {:error, String.t()}
  @callback limit_reset(request :: map, settings :: map) :: {:ok, String.t() | nil}
  @optional_callbacks consume_reset_credit: 4, limit_reset: 2
end

defmodule HalC2.Plugins.UsageSource do
  @moduledoc """
  Token use this MC cannot read from a provider's transcripts: a proxy the agents
  send their requests through, an API's own usage report. `usage_sources/1`
  answers `{:ok, sources}`, each source
  `%{"id", "label", "countsInTotals", "records", "error"}`:

    * `id`: what the source read, unique to this MC (a data folder, say), so two
      environments reading the same thing count it once. Required.
    * `label`: its name on the usage page. Defaults to the plugin's id.
    * `countsInTotals`: `false` when what it saw is also in another source (a proxy
      the MC's own agents route through, whose turns their transcripts already
      count); clients then show it beside the totals rather than in them. Defaults
      to `true`.
    * `records`: `%{"at", "model", "account", "requests", "inputTokens",
      "cachedInputTokens", "cacheCreationTokens", "outputTokens", "reasoningTokens",
      "costUsd", "session", "rateModel"}`, one per request or already summed (an hour of one account and
      model, say: `at` is then the hour's start). `at` (ISO 8601) and `model` are
      required, every count defaults to 0 and `requests` to 1; `inputTokens`
      excludes the cached ones and `reasoningTokens` is part of `outputTokens`. A
      `costUsd` is used as the provider's reported cost, otherwise the MC prices the
      tokens, a summed record's by the average prompt of its `requests`. `account` is optional: the name of the account that used it (an
      email, say), shown as it is. `session` is optional: the id of the session it was
      used in, for the count of sessions. `rateModel` is optional: the name the price
      table lists a reseller's own rates under, tried before `model`.
    * `error`: why the source is incomplete, shown beside it.

  The MC buckets the records into `server.getUsageSummary` under the plugin's id as
  the provider, and sums each `account` over the asked window into the source's
  `accounts`, so the summary carries one row an account however many hours it holds. It is called in the usage scan's process on every read, so it
  answers promptly from what the plugin already holds and keeps no state.
  """
  use HalC2.Plugins.Kind

  @callback usage_sources(settings :: map) :: {:ok, [map]} | {:error, String.t()}
end

defmodule HalC2.Plugins.Extension do
  @moduledoc """
  The MC part of a plugin package that has UI parts or does work of its own. Every
  callback but `call/3` is optional, and each gets a context
  `%{id, settings, thread_id}` (`thread_id` only where a thread is asking):

    * `call(method, input, context)`: answers its UI parts (`plugins.call`) with
      `{:ok, json}` or `{:error, message}`; a refusal the client can act on is
      `{:error, %{"reason" => reason, "message" => message}}`, and the client gets
      `reason` beside the message.
    * `handle_event(event, context)`: a turn finished in a thread the plugin started,
      `%{"type" => "turn.finished", "threadId", "status", "plugin" => mark}`, plus
      `"errorClass"`, `"error"` and `"resetAt"` when the turn failed (a usage limit
      has class `"usage_limit"` and the time it resets), and `"started" => false` when it
      ended before its agent started (its worktree could not be set up, or the user stopped
      it first); with
      `slack:read`, what happens in the MC's Slack (`HalC2.Slack.Bot`):
      `%{"type" => "slack.mention", "channel", "user", "userName", "text", "ts",
      "threadTs"}`, `slack.reply` (the same, in the thread of a message the bot posted,
      plus `"parentTs"`), `%{"type" => "slack.command", "command", "text", "user",
      "userName", "channel", "responseUrl"}` and `%{"type" => "slack.status",
      "connected"}`. Each runs in a process of its own, so it may take its time;
      `slack.status` events reach a plugin one at a time, in the order they happened.
      With `threads:create`, `%{"type" => "provider.account", "instanceId"}` when
      another account signs in to a provider instance (`HalC2.Plugins.provider_account/1`),
      and `%{"type" => "providers.changed"}` when the MC's settings, or anything else its
      providers are listed from (a route, a probe), changed.
      With `providers:configure`, `%{"type" => "provider.models", "instanceIds"}` when
      the user refreshes the models of those instances (`HalC2.Plugins.provider_models/1`).
    * `agent_tools(context)` and `call_agent_tool(name, arguments, context)`: tools
      offered to agents in HAL-C2's MCP server, as an MCP tool pack's are (errors
      included), when the plugin was granted `agentTools`. The context names the thread whose agent is
      asking, so a plugin can offer a tool to its own threads only.
    * `mcp_servers(context)`: MCP servers of its own for an agent session, when the
      plugin was granted `agentTools`; the context adds the thread's `project_id`
      and `cwd` (its worktree, else its project's root, nil when it has neither). Each is a connector as
      the user writes one (`HalC2.Mcp.Connectors`, no `id`): `%{"name", "command",
      "args", "env" => [%{"name", "value"}]}` or `%{"transport" => "http", "url",
      "headers"}`. They join the user's connectors as `plugin:<id>:<name>`, so a
      project's `disabledMcpConnectors` turns one off, and a user connector of the
      same name wins. Asked as each session starts, so it answers promptly.
    * `observe(event, context)`: with `turns:observe`, what agents do in every
      thread, as it happens (`HalC2.Plugins.observe/1`): `turn.started` (`"threadId",
      "runId", "projectId", "instanceId", "provider", "model", "newConversation"`,
      and `"handedHistory"`, whether the conversation was handed the thread's earlier
      one as text: a transcript or its imported history, however much of it fit),
      `turn.item` (a tool call or message that ended, or a subagent the provider
      started, as it starts, with `"itemType"` `subagent`: `"threadId", "runId", "provider"`
      (the run's, which a subagent's late call keeps after its thread went on in another),
      `"projectId"` (the thread's, so a plugin that heard nothing of the turn yet knows
      whose it is),
      `"itemId", "itemType", "tool"`, the provider's own name for the tool where it has
      one, `"title", "status"` (`"completed"`, `"failed"`, `"interrupted"` or
      `"cancelled"`), `"input", "output"` and an assistant message's `"text"`, each cut
      to its last 4,000 characters but a structured input, which stays JSON with its
      long strings cut to their start (`"inputCut"` says whether the input was cut;
      `HalC2.Orchestration.TurnWriter.observed_item/1`), `"exitCode"`, `"ordinal"`, its place in the thread,
      given as it started, and, for a file change, the file's `"path"`; a call a
      subagent of the turn's made has `"subagent" => true`, and a use of a provider's
      own tool that no thread shows as a call, such as Codex viewing an image or
      setting its goal, comes as an item of its own) and
      `turn.finished` (`"threadId", "runId", "ordinal"`, the run's place in its thread
      as `HalC2.Plugins.Host.history/3` has it, `"status", "tokenUsage"`: the provider's
      last report of the conversation's context, `%{"usedTokens", "inputTokens",
      "cachedInputTokens", "outputTokens", "maxTokens"}` as far as it reports them, or
      nil when it has not). Events reach the plugin one at a time, in the order
      each thread's turns had them, in a process of the plugin's own. A plugin too slow
      to keep up misses events rather than holding agents back: the next event it gets
      counts what it missed in `"dropped"`, and in `"waiting"` the events queued behind
      it then, which with it are all that may have come before the missed ones. What it missed while it was not running
      stays in the threads (`HalC2.Plugins.Host.history/2`).
    * `shape_run(run, context)`: with `runs:shape`, called as an agent starts a new
      conversation, never for one it resumes, with `%{"threadId", "runId",
      "projectId", "cwd", "instanceId", "provider", "model", "message", "toolUnit"}`.
      It answers nil, or `%{"context" => text, "deniedTools" => [name]}` within 300 ms
      (or is left out): `context` goes ahead of the conversation's first message, and
      the conversation keeps `deniedTools` turned off for as long as it lasts, so its
      tools never change under the provider's prompt cache. `toolUnit` says what
      `deniedTools` names for the provider: `"tool"` (Claude's tool names, such as
      `"WebFetch"`), `"capability"` (Codex's `"collaboration"`, `"goals"` and
      `"image_media"`) or nil when the provider takes none.
    * `node_types()`: the flow node types it offers, `HalC2.Flows.NodeType` modules
      whose spec names the type without the plugin's id (`"action"`); flows know it as
      `"<pluginId>.action"` while the plugin runs (`HalC2.Plugins.node_types/0`). Only
      the types its `plugin.json` declares under `contributes.nodeTypes` count, with
      the permissions declared there at most.
    * `export_traces(payload, context)`: with `observability:export`, the OTLP JSON
      trace payloads clients post to this MC (`HalC2.Traces.accept/1` keeps them in
      the local trace file first), to send on to a collector of the user's. It
      answers `:ok` or `{:error, message}`; an error makes the MC answer the client
      that its export failed, as a refusing collector did when the MC exported
      itself. It runs in the caller's process, so it answers promptly.
    * `trace_export_status(context)`: with `observability:export`, how clients show
      this MC's export (`ServerObservability`): `%{"tracesEnabled" => boolean,
      "tracesUrl" => redacted | nil, "metricsEnabled" => boolean, "metricsUrl" =>
      redacted | nil, "logsEnabled" => boolean, "logsUrl" => redacted | nil}` —
      URLs with no credentials in them, or nil when it has nothing to say.

  What else it may do goes through `HalC2.Plugins.Host`, checked against the
  permissions the user granted.
  """
  use HalC2.Plugins.Kind

  @callback call(method :: String.t(), input :: term, context :: map) ::
              {:ok, term}
              | {:error, String.t() | %{required(String.t()) => String.t()}}
  @callback handle_event(event :: map, context :: map) :: any
  @callback agent_tools(context :: map) :: [map]
  @callback mcp_servers(context :: map) :: [map]
  @callback call_agent_tool(name :: String.t(), arguments :: map, context :: map) ::
              {:ok, term} | {:error, String.t() | map}
  @callback observe(event :: map, context :: map) :: any
  @callback shape_run(run :: map, context :: map) :: map | nil
  @callback node_types() :: [module]
  @callback export_traces(payload :: map, context :: map) :: :ok | {:error, String.t()}
  @callback trace_export_status(context :: map) :: map | nil
  @optional_callbacks handle_event: 2,
                      agent_tools: 1,
                      mcp_servers: 1,
                      call_agent_tool: 3,
                      observe: 2,
                      shape_run: 2,
                      node_types: 0,
                      export_traces: 2,
                      trace_export_status: 1
end

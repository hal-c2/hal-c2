defmodule HalC2.Web.Protocol do
  @moduledoc """
  The client wire protocol (version 3): JSON text frames over one WebSocket.

  A client subscribes to *shapes* and keeps each one in sync from an offset, the way
  Electric shapes work:

    * `{"type": "shell"}`: every MC's environment and every project and thread
      summary on it
    * `{"type": "stream", "mc": n, "stream": id}`: one project or thread; with
      `"kinds": {kind: {field: value}}` only its entities of those kinds whose fields
      have those values (`HalC2.Streams.View`)
    * `{"type": "config", "mc": n}`: that MC's `ServerConfig` and name, then its settings and providers as they change;
      with `"usageLimitsCommand": true` (a client that answers `/usage-limits` itself),
      every provider with limits to show offers that command
    * `{"type": "terminal", "mc": n, "input": TerminalAttachInput}`: one terminal,
      opened if needed; a snapshot, then its events
    * `{"type": "terminals", "mc": n}`: that MC's terminal summaries, then changes
    * the shapes in `routed/0` with `"environment": id` instead of `"mc"`: on this
      MC or the cluster member serving that environment (`HalC2.Shell.mc_for/1`)
    * `{"type": "vcs", "mc": n, "cwd": dir}`: a checkout's git status, then changes
    * `{"type": "worktreeSetup", "mc": n, "threadId": id}`: a new thread's worktree
      setup (`WorktreeSetupStreamEvent`: null, or a snapshot), then changes
    * `{"type": "authAccess"}`: this MC's pairing links and paired clients
      (`AuthAccessStreamEvent`), for a session with `access:read`
    * `{"type": "resourceTelemetry", "mc": n}`: that MC's resource monitor
      (`ResourceTelemetrySnapshot`), sampled every few seconds while subscribed
    * `{"type": "preview", "mc": n}`: that MC's preview tab events (`PreviewEvent`)
    * `{"type": "previewAutomation", "mc": n, "host": PreviewAutomationHost}`: this
      client as that MC's browser automation host; agents' browser actions
      (`PreviewAutomationStreamEvent`) until the MC drops the host, which ends it, or
      is lost, which a `resync` tells once it is back: the client then offers it again
    * `{"type": "serverUpdate", "mc": n, "input": ServerSelfUpdateInput}`: moves
      that MC to another version (`HalC2.Upgrade`), streaming its progress and
      ending after `complete`
    * `{"type": "desktopUpdateControl", "mc"?: n}`: this client as the desktop app
      that started that MC (`HalC2.DesktopUpdate`); the update control messages
      (`DesktopUpdateControlMessage`) the MC sends it
    * `{"type": "localServers", "mc": n, "configuredUrls"?: [url]}`: web servers listening on that MC's
      host (`DiscoveredLocalServerList`), then the list whenever it changes
    * `{"type": "devices", "mc": n}`: that MC's simulators, emulators and
      open device sessions (`DeviceServiceState`), then the whole state on every change
    * `{"type": "slack", "mc": n}`: that MC's Slack connection (`SlackStatus`), then
      again on every change
    * `{"type": "aws", "mc": n}`: that MC's AWS connections (`AwsStatus`), then
      again on every change
    * `{"type": "projectClones", "mc": n}`: that MC's project clones in
      progress (`ProjectCloneSnapshot[]`), then the whole list on every change
    * `{"type": "openShell", "mc": n}`: the OpenShell operation that MC's Settings
      runs, or ran last (`OpenShellOperationState`, `HalC2.OpenShell.Operations`),
      then again on every step and its outcome
    * `{"type": "scheduledTasks", "mc": n}`: that MC's scheduled tasks, then
      the whole list again whenever one changes
    * `{"type": "backgroundPolicy", "mc": n}`: that MC's background policy
      (`BackgroundPolicySnapshot`), then again whenever it changes
    * `{"type": "storeSpace", "mc": n}`: that MC's store size and the space it could
      reclaim (`StoreSpaceStatus`, null for a dev store, `HalC2.StoreSpace`), then
      again whenever it changes
    * `{"type": "pullRequestRefreshes", "mc": n}`: that MC's pull request
      refresh revision, then each new one (`pullRequests.subscribeRefreshes`)
    * `{"type": "plugins", "mc": n}`: that MC's plugin list (`PluginEntry[]`), then
      the whole list again whenever it changes
    * `{"type": "plugin", "mc": n, "id": id, "topic": topic}`: what plugin `id`
      last published on `topic` (null before it has), then each new value
    * `{"type": "providerAuth", "mc": n, "instanceId": id}`: that provider
      instance's sign-in state (`ProviderAuthState`), then changes
    * `{"type": "providerInstall", "mc": n, "instanceId": id}`: that provider
      instance's managed runtime installation (`ProviderInstallState`), then changes
    * `{"type": "gitAction", "mc": n, "input": GitRunStackedActionInput}`: runs the
      action once and streams its progress, ending with action_finished or
      action_failed

  Client to server:

      {"t": "sub", "id": 1, "shape": {...}, "offset": 1234 | null}
        (a stream also takes "handle": the one its offset came with, and "window":
        {"items": n} to start with the newest runs holding n turn items or
        {"floor": f} to keep the window it has, either with "partial": true from a
        client that understands a run held in part, which names the "cut" of the
        window it keeps as it was sent; the shell takes "have":
        {mc: [epoch, rev]}, each MC's rows as the client holds them, its shape's
        "omitIdleSubagents": true to leave idle subagent threads out of an MC
        sent whole (`HalC2.Shell.idle_subagent?/2`; a resume delta is never
        filtered), and "settledLimit": n, to be
        sent of an MC's rows sent whole only the n newest settled threads of each
        project, and the pinned and snoozed ones; a terminal takes
        "acks": true, to answer with "ack" and have its output held back when it falls
        behind, and "maxHistoryBytes": n in its shape's input, to be sent at most the
        newest n bytes of its history)
      {"t": "more", "id": 1, "items": n}
        (a windowed stream: the runs before its floor holding n turn items, as a page;
        with a cut, only the next n of the run it cuts)
      {"t": "ack", "id": 1, "sequence": n}
        (a terminal subscribed with "acks": the client has handled its snapshot and
        output up to that sequence. Past `HalC2.Terminal.OutputWindow.limit/0`
        unacknowledged bytes no output is sent; acknowledging all it was sent brings
        a new snapshot, which replaces what it shows)
      {"t": "unsub", "id": 1}
      {"t": "ping"}
      {"t": "rpc", "id": 1, "environment": id, "method": m, "payload": ...}
        (a client RPC such as orchestration.dispatchCommand, run where that
        environment is served, as shapes are routed; answered by rpc.result or
        rpc.error)

  Server to client:

      {"t": "hello", "protocol": 3, "mc": n, "environment": id}
        (the environment this MC serves, for RPCs about the MC itself)
      {"t": "shell", "id", "mcs": [{"mc", "online", "trying", "environment", "epoch", "rev",
       "reset"}],
       "rows": [[mc, id, kind, row]]}
        (the rows the client lacks: all of an MC marked "reset", whose rows the
        client held are dropped, else those after the "have" it sent; an MC sent
        whole to a client with "settledLimit" also has "settledLeftOut":
        {projectId: n}, the settled threads of each project it was not sent, and
        "settledPluginLeftOut", the same of the ones plugins started; it reads them
        with the RPC hal-c2.settledThreads)
      {"t": "shell.environment", "id", "mc", "environment"}
      {"t": "shell.rows", "id", "mc", "rows": [[id, kind, row]], "epoch", "rev", "reset"}
        (they bring that MC's rows to [epoch, rev], what a client sends as "have";
        a "reset" to a client with "settledLimit" carries both counts as above)
      {"t": "shell.mc", "id", "mc", "online", "trying"}
        (with "removed": true once the machine was removed or switched off: its
        environment and rows are no longer part of the shell; "trying" is false for
        an offline machine this MC stopped trying to reach often)
      {"t": "snapshot", "id", "offset", "at", "part", "rows": [[kind, id, entity]], "done",
       "handle", "floor"?, "cut"?}
        ("floor" with a window: the ordinal of its first run, null when it reaches
        the start of the thread; "cut" to a "partial" client when that run is held in
        part (`HalC2.Streams.View`): {"run", "from", "keep", "items"}, the last how many
        of its turn items are left out)
      {"t": "events", "id", "offset", "events": [[seq, kind, id, patch, at]]}
      {"t": "live", "id", "offset", "handle"}     (caught up; later events are live)
      {"t": "page", "id", "offset", "rows": [[kind, id, entity]], "floor", "cut"?, "done"}
        (answers "more": rows to add, and the window's floor and cut once they are, no
        cut when its runs are all whole. The rows of a run that was cut are all it has
        before the cut, in creation order, those the client holds among them)
      {"t": "resync", "id", "offset"?}  (fell behind: resubscribe from offset; without
        one the stream restarted: resubscribe from what you hold)
      {"t": "error", "id", "reason", "detail"?}
      {"t": "config", "id", "mc", "config"}
      {"t": "config.settings", "id", "settings"}   (the MC's ServerSettings changed)
      {"t": "config.providers", "id", "providers"} (its ServerConfig.providers changed)
      {"t": "config.ready", "id", "environment", "updateOutcome"} (the MC moved to
        another version in place: its new descriptor, and how the update went)
      {"t": "serverUpdate", "id", "event"} (ServerSelfUpdateProgressEvent)
      {"t": "desktopUpdateControl", "id", "event"} (DesktopUpdateControlMessage)
      {"t": "config.themes", "id", "themes"} (the EnvironmentTheme[] it publishes; after
        the snapshot, then on every change)
      {"t": "config.usageLimitSources", "id", "sources"} (its UsageLimitSourceSnapshot[];
        after the snapshot, then on every change)
      {"t": "terminal", "id", "event"}   (TerminalAttachStreamEvent)
      {"t": "terminals", "id", "event"}  (TerminalMetadataStreamEvent)
      {"t": "vcs", "id", "event"}        (VcsStatusStreamEvent)
      {"t": "spacePresence", "id", "viewers"} (SpacePresenceStreamEvent; the client says
        where it is on the page itself with the RPC space.presence.update)
      {"t": "gitAction", "id", "event"}  (GitActionProgressEvent)
      {"t": "providerAuth", "id", "state"} (ProviderAuthState)
      {"t": "providerInstall", "id", "state"} (ProviderInstallState)
      {"t": "worktreeSetup", "id", "event"} (WorktreeSetupStreamEvent)
      {"t": "scheduledTasks", "id", "tasks"} (ScheduledTask[])
      {"t": "backgroundPolicy", "id", "policy"} (BackgroundPolicySnapshot)
      {"t": "storeSpace", "id", "status"} (StoreSpaceStatus | null)
      {"t": "projectClones", "id", "clones"} (ProjectCloneSnapshot[])
      {"t": "openShell", "id", "operation"} (OpenShellOperationState)
      {"t": "preview", "id", "event"} (PreviewEvent)
      {"t": "previewAutomation", "id", "event"} (PreviewAutomationStreamEvent)
      {"t": "end", "id"}   (the shape is over; unsubscribed)
      {"t": "resourceTelemetry", "id", "snapshot"} (ResourceTelemetrySnapshot)
      {"t": "authAccess", "id", "event"} (AuthAccessStreamEvent)
      {"t": "localServers", "id", "list"} (DiscoveredLocalServerList)
      {"t": "devices", "id", "state"} (DeviceServiceState)
      {"t": "slack", "id", "status"} (SlackStatus)
      {"t": "aws", "id", "status"} (AwsStatus)
      {"t": "pullRequestRefreshes", "id", "revision"} (non-negative integer)
      {"t": "plugins", "id", "plugins"} (PluginEntry[])
      {"t": "plugin", "id", "topic", "value"} (what the plugin published)
      {"t": "rpc.result", "id", "result"} / {"t": "rpc.error", "id", "error", "detail"?}
        (`detail` is the contract error as `{"_tag", ...fields}` when there is one)
      {"t": "pong"}

  A client that opens the socket with `frameParts=1` in its query is sent a message too
  large for one frame in parts (`HalC2.Web.Parts`), each a text frame of a line of JSON
  and then, after a newline, a piece of the message's text:

      {"t": "part", "id": 1, "part": 0, "done": false}\\n<text>

  No other message holds a newline. The client joins the texts of an id's parts, numbered
  from 0, and reads them as the message once one is `done`. Each part is a sign of life,
  as any frame is. Messages for other ids arrive between them, but none for the same id.
  Part 0 drops what the client held of an unfinished message for that id, as an `unsub`
  does. A WebSocket ping follows each part and the MC sends the next ones by its pong, so
  the client must answer pings while it is still receiving a message.

  Shell rows are `OrchestrationV2ThreadShell` (`kind` "thread") or
  `OrchestrationProjectShell` (`kind` "project") in their JSON encoding.

  A `snapshot` with `"part": 0` replaces the client's copy of the shape; later parts
  add to it, and rows arrive in creation order. `events` carry `HalC2.Patch` values,
  already merged per entity, with `at` in unix ms.

  A client that keeps a stream between connections keeps its `handle`, `offset` and
  `floor` with it and subscribes with them. It is then sent only what it lacks, as
  `events`: the changes since its offset, or past a point one event replacing each
  entity changed since. A snapshot follows only when the handle no longer names
  what the client holds (the thread moved, the wire format changed, or the client
  asks for other kinds than its copy was made of).
  """

  @version 3

  def version, do: @version

  @type request ::
          {:sub, integer,
           :shell
           | {:stream, node, String.t()}
           | {:config, node}
           | {:config, node, :usage_limits_command}
           | {:environment, String.t(), map}, resume}
          | {:more, integer, pos_integer}
          | {:unsub, integer}
          | {:rpc, integer, String.t(), String.t(), term}
          | :ping
          | {:ack, integer, integer}

  @typedoc """
  Where a subscription continues from: a stream's `offset`, `handle`, `window`,
  `partial`, `cut` and `kinds` (`HalC2.Streams.Server.client/0`), the shell's `have` and
  `settled_limit`. A shape that
  does not resume ignores it.
  """
  @type resume :: %{
          offset: non_neg_integer | nil,
          handle: String.t() | nil,
          window: {:items, pos_integer} | {:floor, integer | nil} | nil,
          partial: boolean,
          cut: HalC2.Streams.View.cut() | nil,
          kinds: %{String.t() => map} | nil,
          have: %{String.t() => {String.t(), non_neg_integer}},
          omit_idle_subagents: boolean,
          settled_limit: pos_integer | nil
        }

  # The shapes a client may name by environment. The rest are about the MC a client
  # talks to (shell, authAccess) or administer one MC's host (serverUpdate,
  # desktopUpdateControl, resourceTelemetry, localServers, devices, slack, aws, preview,
  # previewAutomation, scheduledTasks, backgroundPolicy, providerInstall),
  # and are asked of that MC by name. projectClones is routed because a client
  # starts a clone on any environment with a routed rpc and follows it there, and
  # openShell for the same reason: Settings runs an operation on its environment. A
  # plugin's UI parts follow the environment the plugin is installed on.
  @routed ~w(stream terminal terminals config vcs gitAction worktreeSetup providerAuth
             pullRequestRefreshes projectClones openShell plugins plugin spacePresence)

  @doc "The shape types a client may name by environment rather than MC."
  def routed, do: @routed

  @doc """
  An environment-named shape as `mc` serves it: its MC form, decoded. Where the
  shape goes is `HalC2.Shell.mc_for/1`'s answer.
  """
  @spec at_mc(map, node) :: {:ok, term} | {:error, String.t()}
  def at_mc(shape, mc),
    do:
      shape
      |> Map.delete("environment")
      |> Map.put("mc", Atom.to_string(mc))
      |> decode_shape([mc])

  @spec decode(binary, [node]) :: {:ok, request} | {:error, String.t()}
  def decode(frame, known_mcs) do
    case JSON.decode!(frame) do
      %{"t" => "sub", "id" => id, "shape" => shape} = msg when is_integer(id) ->
        with {:ok, decoded} <- decode_shape(shape, known_mcs),
             do: {:ok, {:sub, id, decoded, resume(msg, shape)}}

      %{"t" => "more", "id" => id, "items" => items}
      when is_integer(id) and is_integer(items) and items > 0 ->
        {:ok, {:more, id, items}}

      %{"t" => "ack", "id" => id, "sequence" => sequence}
      when is_integer(id) and is_integer(sequence) ->
        {:ok, {:ack, id, sequence}}

      %{"t" => "unsub", "id" => id} when is_integer(id) ->
        {:ok, {:unsub, id}}

      %{"t" => "ping"} ->
        {:ok, :ping}

      %{"t" => "rpc", "id" => id, "environment" => env, "method" => method} = msg
      when is_integer(id) and is_binary(env) and is_binary(method) ->
        {:ok, {:rpc, id, env, method, msg["payload"]}}

      _ ->
        {:error, "unknown message"}
    end
  rescue
    _ -> {:error, "invalid json"}
  end

  # By environment instead of MC: routed where that environment is served
  # (`HalC2.Shell.mc_for/1`). The rest of the shape must be valid in its MC form.
  defp decode_shape(%{"type" => type, "environment" => env} = shape, _mcs)
       when type in @routed and is_binary(env) do
    with {:ok, _} <- at_mc(shape, node()), do: {:ok, {:environment, env, shape}}
  end

  defp decode_shape(%{"type" => "shell"}, _mcs), do: {:ok, :shell}

  defp decode_shape(%{"type" => "stream", "mc" => mc, "stream" => id}, mcs)
       when is_binary(id) do
    # Only MCs this server knows about; never create atoms from client input.
    case Enum.find(mcs, &(Atom.to_string(&1) == mc)) do
      nil -> {:error, "unknown MC"}
      mc -> {:ok, {:stream, mc, id}}
    end
  end

  defp decode_shape(%{"type" => "config", "usageLimitsCommand" => true} = shape, mcs) do
    with {:ok, config} <- decode_shape(Map.delete(shape, "usageLimitsCommand"), mcs),
         do: {:ok, Tuple.insert_at(config, 2, :usage_limits_command)}
  end

  defp decode_shape(%{"type" => "config", "mc" => mc}, mcs) do
    case Enum.find(mcs, &(Atom.to_string(&1) == mc)) do
      nil -> {:error, "unknown MC"}
      mc -> {:ok, {:config, mc}}
    end
  end

  defp decode_shape(%{"type" => "terminal", "mc" => mc, "input" => %{} = input}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:terminal, mc, input}}
  end

  defp decode_shape(%{"type" => "vcs", "mc" => mc, "cwd" => cwd}, mcs)
       when is_binary(cwd) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:vcs, mc, cwd}}
  end

  defp decode_shape(
         %{"type" => "gitAction", "mc" => mc, "input" => %{"actionId" => id} = input},
         mcs
       )
       when is_binary(id) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:git_action, mc, input}}
  end

  defp decode_shape(%{"type" => "authAccess"}, _mcs), do: {:ok, :auth_access}

  defp decode_shape(%{"type" => "resourceTelemetry", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:resource_telemetry, mc}}
  end

  defp decode_shape(%{"type" => "preview", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:preview, mc}}
  end

  defp decode_shape(
         %{"type" => "previewAutomation", "mc" => mc, "host" => %{"clientId" => id} = host},
         mcs
       )
       when is_binary(id) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:preview_automation, mc, host}}
  end

  defp decode_shape(%{"type" => "serverUpdate", "mc" => mc, "input" => %{} = input}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:server_update, mc, input}}
  end

  # The desktop app subscribes before it knows its MC's name, and only the MC it
  # started serves this shape.
  defp decode_shape(%{"type" => "desktopUpdateControl", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:desktop_update_control, mc}}
  end

  defp decode_shape(%{"type" => "desktopUpdateControl"}, _mcs),
    do: {:ok, {:desktop_update_control, node()}}

  defp decode_shape(%{"type" => "localServers", "mc" => mc} = shape, mcs) do
    urls = Enum.filter(List.wrap(shape["configuredUrls"]), &is_binary/1)
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:local_servers, mc, urls}}
  end

  defp decode_shape(%{"type" => "devices", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:devices, mc}}
  end

  defp decode_shape(%{"type" => "slack", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:slack, mc}}
  end

  defp decode_shape(%{"type" => "aws", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:aws, mc}}
  end

  defp decode_shape(%{"type" => "projectClones", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:project_clones, mc}}
  end

  defp decode_shape(%{"type" => "openShell", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:openshell, mc}}
  end

  defp decode_shape(%{"type" => "scheduledTasks", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:scheduled_tasks, mc}}
  end

  defp decode_shape(%{"type" => "backgroundPolicy", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:background_policy, mc}}
  end

  defp decode_shape(%{"type" => "storeSpace", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:store_space, mc}}
  end

  defp decode_shape(%{"type" => "pullRequestRefreshes", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:pull_request_refreshes, mc}}
  end

  defp decode_shape(%{"type" => "plugins", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:plugins, mc}}
  end

  defp decode_shape(%{"type" => "plugin", "mc" => mc, "id" => id, "topic" => topic}, mcs)
       when is_binary(id) and is_binary(topic) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:plugin_topic, mc, id, topic}}
  end

  defp decode_shape(%{"type" => "worktreeSetup", "mc" => mc, "threadId" => id}, mcs)
       when is_binary(id) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:worktree_setup, mc, id}}
  end

  defp decode_shape(%{"type" => "spacePresence", "mc" => mc, "spaceId" => s, "pageId" => p}, mcs)
       when is_binary(s) and is_binary(p) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:space_presence, mc, s, p}}
  end

  defp decode_shape(%{"type" => "providerAuth", "mc" => mc, "instanceId" => id}, mcs)
       when is_binary(id) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:provider_auth, mc, id}}
  end

  defp decode_shape(%{"type" => "providerInstall", "mc" => mc, "instanceId" => id}, mcs)
       when is_binary(id) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:provider_install, mc, id}}
  end

  defp decode_shape(%{"type" => "terminals", "mc" => mc}, mcs) do
    with {:ok, mc} <- known_mc(mc, mcs), do: {:ok, {:terminals, mc}}
  end

  defp decode_shape(_, _), do: {:error, "unknown shape"}

  defp known_mc(name, mcs) do
    case Enum.find(mcs, &(Atom.to_string(&1) == name)) do
      nil -> {:error, "unknown MC"}
      mc -> {:ok, mc}
    end
  end

  defp resume(msg, shape) do
    %{
      offset: offset(msg["offset"]),
      handle: if(is_binary(msg["handle"]), do: msg["handle"]),
      window: window(msg["window"]),
      partial: match?(%{"partial" => true}, msg["window"]),
      cut: cut(msg["window"]),
      kinds: kinds(shape["kinds"]),
      have: have(msg["have"]),
      omit_idle_subagents: shape["omitIdleSubagents"] == true,
      settled_limit: settled_limit(msg["settledLimit"]),
      acks: msg["acks"] == true
    }
  end

  defp offset(n) when is_integer(n) and n >= 0, do: n
  defp offset(_), do: nil

  defp window(%{"items" => items}) when is_integer(items) and items > 0, do: {:items, items}
  defp window(%{"floor" => floor}) when is_integer(floor) or floor == nil, do: {:floor, floor}
  defp window(_), do: nil

  defp cut(%{"cut" => %{"run" => run, "from" => from, "keep" => keep, "items" => items}})
       when is_binary(run) and is_integer(from) and is_list(keep) and is_integer(items) do
    if Enum.all?(keep, &is_binary/1), do: %{run: run, from: from, keep: keep, items: items}
  end

  defp cut(_), do: nil

  defp kinds(%{} = kinds), do: Map.filter(kinds, fn {_kind, where} -> is_map(where) end)
  defp kinds(_), do: nil

  defp have(%{} = have) do
    for {mc, [epoch, rev]} <- have, is_binary(epoch), is_integer(rev), into: %{} do
      {mc, {epoch, rev}}
    end
  end

  defp have(_), do: %{}

  defp settled_limit(n) when is_integer(n) and n > 0, do: n
  defp settled_limit(_), do: nil

  @typedoc "A server message, encoded."
  @type frame :: {:text, iodata}

  @spec encode(map) :: frame
  def encode(message),
    do: {:text, HalC2.TextJSON.encode_to_iodata!(message, "socket message", &object/1)}

  # `JSON`'s own text for a message, its fields kept apart for `id/1`.
  defp object(message) do
    fields =
      Enum.map(message, fn {key, value} ->
        {JSON.encode!(key), JSON.encode_to_iodata!(value)}
      end)

    [
      "{",
      fields |> Enum.map(fn {key, value} -> [key, ":", value] end) |> Enum.intersperse(","),
      "}"
    ]
  end

  @doc "The id of the subscription or RPC an encoded message is for, as JSON; nil without one."
  @spec id(frame) :: String.t() | nil
  def id({:text, ["{", fields, "}"]}) do
    Enum.find_value(fields, fn
      [~s("id"), ":", id] -> IO.iodata_to_binary(id)
      _ -> nil
    end)
  end

  @doc "Part `n` of a message for `id`, carrying `text` of it (`HalC2.Web.Parts`)."
  @spec part(String.t(), non_neg_integer, boolean, binary) :: frame
  def part(id, n, done, text) do
    {:text,
     [
       ~s({"t":"part","id":),
       id,
       ~s(,"part":),
       Integer.to_string(n),
       ~s(,"done":),
       to_string(done),
       "}\n",
       text
     ]}
  end

  @doc """
  Merges consecutive patches to the same entity. The result is ordered by each
  entity's latest seq, which is all the ordering the fold depends on.
  """
  @spec coalesce([HalC2.Store.event()]) :: [HalC2.Store.event()]
  def coalesce(events) do
    events
    |> Enum.reduce(%{}, fn %{kind: k, entity: id} = event, acc ->
      Map.update(acc, {k, id}, event, fn prev ->
        %{event | patch: HalC2.Patch.compose(prev.patch, event.patch)}
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.seq)
  end
end

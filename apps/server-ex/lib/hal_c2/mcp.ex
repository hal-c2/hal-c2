defmodule HalC2.Mcp do
  @moduledoc """
  The `hal-c2` MCP server that agents get in their provider sessions, so an agent
  can work with HAL-C2 itself: read and message threads, launch new ones, and manage
  the queue, projects, and schedule (`HalC2.Mcp.Tools`).

  It is served at `POST /mcp` on the MC, as JSON-RPC over HTTP (MCP's
  streamable HTTP transport, answered with plain JSON). Each thread has its own
  bearer credential (`server/2`), given to that thread's agent, so every tool call
  acts as the thread that made it. A credential lapses after a day without MCP
  traffic while its thread has no run in progress (`:mcp_liveness_ms`): it is refused
  until the thread's next run, which the same credential serves, as the provider session
  still holds it. It is revoked, for good, when the thread's provider session stops
  (`revoke/1`) or its thread is archived.

  The credentials and sessions live in tables that outlive a crash of this server
  (`HalC2.Heir`), so the agents running keep their tools while it starts again, and a
  revocation in that gap still deletes from the table the next run takes back. The
  MC starts this server before the provider runtimes, so it stops after them and
  their last saves read the credentials they hold.

  A credential also carries what the user lets agents reach: the `"preview"`
  capability when agent browser access is on for the thread's project, the
  `"device"` capability when agent device access is. Settings that cannot be
  read grant neither. Preparing a session (`for_agent/2`) whose capabilities
  no longer match its thread's credential rotates it, so a flipped setting
  never survives through reuse, while a detach that changes nothing (a
  workspace move) keeps the credential it started with.

  A project can turn the server off for its threads (`enableAgentBrowserAccess`
  in its settings overrides): no server is attached to its agents then, and a
  credential minted anyway carries no browser capability, so the choice holds
  everywhere the token is honoured.

  A thread a plugin started with `tools: :plugin` (`HalC2.Plugins.Host.launch_thread/4`,
  a code review's) gets a credential kept to that plugin's agent tools: it lists and
  calls nothing else, and its server is marked `report: true` so runtimes tell the
  agent nothing of orchestration. The plugin's tools are not HAL-C2's, so the access
  settings do not withhold them.

  An agent outside any thread (a script, a terminal, another app's agent) signs in with
  a project-scoped credential instead (`outside/2`): bound to one project, or to none,
  and to an access ceiling, the broadest runtime mode it may launch or message threads
  in. It acts as no thread: the tools that act as the calling thread refuse it, and a
  launch takes the project's defaults clamped to the ceiling (`HalC2.Mcp.Tools`). It
  ends when idle as long as a thread's takes to lapse, for no run could bring it back,
  and `revoke_outside/1` ends it at once.

  Tool definitions (`priv/mcp_tools.json`, `priv/mcp_mc_tools.json`) and the instructions
  agents get (`priv/mcp_instructions.md`) are edited in place.
  """

  require Logger

  use GenServer

  alias HalC2.Mcp.Protocol

  @workers_only "\n\nThe user keeps agents to HAL-C2's workers: do not use this provider's built-in subagents. Delegate child work with `delegate_task`, so the user can see it.\n"

  @table __MODULE__.Credentials
  @sessions __MODULE__.Sessions
  @heir __MODULE__.Heir
  @capabilities %{"tools" => %{"listChanged" => false}}
  # The header of a client that has HAL-C2's tools on two servers (`Codex.ThreadRuntime`):
  # Codex puts a server's instructions beside its tools, so one of the two brings none.
  @no_instructions "x-hal-c2-no-instructions"
  @liveness_ms 24 * 60 * 60 * 1_000
  @access ~w(approval-required auto-accept-edits full-access)

  # Why `delegate_task` refuses a native subagent: a task's result comes back as a
  # message to its owner's thread, which wakes that thread's agent, never a subagent.
  @subagent_delegation "A native subagent can't own HAL-C2 workers: nothing can wake it " <>
                         "when they finish. Work that fans out must itself be started " <>
                         "with delegate_task."

  # The heir starts first, and a restart of it takes this server with it.
  def child_spec(_) do
    server = %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}}
    HalC2.Heir.supervise(@heir, server, HalC2.Mcp.Supervisor)
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The MCP server for the agent of `thread_id` running on `instance`:
  `%{url: url, authorization: "Bearer ..."}`.
  """
  def server(thread_id, instance) do
    token = GenServer.call(__MODULE__, {:credential, thread_id, instance})
    %{url: endpoint(), authorization: "Bearer " <> token}
  end

  @doc """
  The server a live session of `thread_id` on `instance` was given, or nil:
  a read, never a mint or a rotation. Per-turn and per-prompt readers use
  this, so an access setting flipped mid-session cannot revoke the token
  the running agent still carries; rotation belongs to preparing a session
  (`for_agent/2`), and runtimes relaunch when `prepared?/2` goes false.
  """
  def current(thread_id, instance) do
    case :ets.match_object(@table, {:_, %{thread_id: thread_id, instance: instance}, :_}) do
      [{token, caller, _}] ->
        {capabilities, plugin} = carries(caller)
        served(token, capabilities, plugin)

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  # The server a credential is handed out as: kept to a plugin's tools, or HAL-C2's
  # while the user lets agents reach them.
  defp served(token, capabilities, plugin) do
    server = %{url: endpoint(), authorization: "Bearer " <> token}

    cond do
      is_binary(plugin) -> Map.put(server, :report, true)
      MapSet.member?(capabilities, "preview") -> server
      true -> nil
    end
  end

  @doc """
  Whether the credential of `thread_id` on `instance` still matches what the
  user lets its agent reach, so a runtime can keep its session: one that
  lapsed while the thread was idle answers again in the run that asks.
  No credential is prepared: a session opened without a server (this
  server was down, or the thread could not be read) has no token a flip
  could strand, and it gains one at its next ordinary relaunch. A session
  of a thread kept to a plugin's tools is the exception: it needs that
  server to do its work (a review's report tool), so once the thread can
  be read it relaunches to get it.
  """
  def prepared?(thread_id, instance) do
    case :ets.match_object(@table, {:_, %{thread_id: thread_id, instance: instance}, :_}) do
      [] -> unserved?(thread_id)
      # A thread that cannot be read keeps its session: its credential was scoped when
      # the thread could be read, or is refused until it can (`scoped/2`).
      [{_, caller, _} | _] -> current?(caller, wanted(thread_id))
    end
  rescue
    ArgumentError -> true
  end

  @doc """
  The access ceilings an outside credential (`outside/2`) may carry, narrowest first:
  Supervised, Auto-accept and Full, as runtime modes.
  """
  def access_ceilings, do: @access

  @doc """
  A credential for an agent outside any thread, bound to `project_id` (nil for none)
  and to `access`, one of `access_ceilings/0`: `%{url: url, authorization: "Bearer ..."}`.
  Each call mints a new one; `revoke_outside/1` ends it.
  """
  def outside(project_id, access) when access in @access do
    token = GenServer.call(__MODULE__, {:outside, project_id, access})
    %{url: endpoint(), authorization: "Bearer " <> token}
  end

  @doc """
  Revokes the outside credential `authorization` carries (`outside/2`) and the sessions it
  opened. A thread's credential is never revoked this way, and one this MC no longer
  has is not an error.
  """
  def revoke_outside(authorization) do
    with {:ok, token} <- mcp_bearer(authorization),
         true <- :ets.whereis(@table) != :undefined,
         [{_, %{thread_id: nil, outside: id}, _}] <- :ets.lookup(@table, token) do
      :ets.delete(@table, token)
      drop_sessions(%{outside: id})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The MCP endpoint agents reach this MC at."
  def endpoint do
    port = Application.get_env(:hal_c2, :port, 3780)
    "http://127.0.0.1:#{port}/mcp"
  end

  @doc "Revokes every credential of `thread_id`, as its provider session stops."
  def revoke(thread_id) do
    if :ets.whereis(@table) != :undefined do
      forget(thread_id, {:_, %{thread_id: thread_id, instance: :_}, :_})
      drop_sessions(%{thread_id: thread_id})
    end

    :ok
  end

  @doc """
  Revokes the credential of `thread_id` on one provider `instance` only, as
  when the session it was minted for failed to open: a replacement session on
  another instance keeps its own.
  """
  def revoke(thread_id, instance) do
    if :ets.whereis(@table) != :undefined do
      forget(thread_id, {:_, %{thread_id: thread_id, instance: instance}, :_})
      drop_sessions(%{thread_id: thread_id, instance: instance})
    end

    :ok
  end

  # Deletes the thread's credentials `pattern` matches, which no program that outlives
  # this MC may then take to the next (`HalC2.Subprocess.Durable.revoked/2`).
  defp forget(thread_id, pattern) do
    tokens = for {token, _caller, _at} <- :ets.match_object(@table, pattern), do: token
    :ets.match_delete(@table, pattern)

    with {:error, reason} <- HalC2.Subprocess.Durable.revoked(thread_id, tokens),
         do:
           Logger.error(
             "#{thread_id}: a program dir refused an MCP revocation (#{inspect(reason)})"
           )
  end

  # Sessions outlive nothing: a revoked (or lapsed) credential's are dropped
  # with it, so the table holds only sessions a live credential opened.
  defp drop_sessions(caller_match) do
    if :ets.whereis(@sessions) != :undefined,
      do: :ets.match_delete(@sessions, {:_, caller_match})
  end

  @doc "The capabilities the live credential of `thread_id` on `instance` carries, or nil."
  def capabilities(thread_id, instance) do
    case :ets.match(
           @table,
           {:_, %{thread_id: thread_id, instance: instance, capabilities: :"$1"}, :_}
         ) do
      [[capabilities] | _] -> capabilities
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  What the user lets the agent of `thread_id` reach, as capabilities:
  `"preview"` for the browser, `"device"` for simulators and emulators.
  Settings that cannot be read grant neither — an explicit "off" silently
  becoming "on" would break the user's stated choice, whereas the reverse
  costs an agent one toolset and is visible at once.
  """
  def agent_access(thread_id) do
    # No settings service to read (down, or not started yet): withhold both,
    # like any other unreadable settings.
    if Process.whereis(HalC2.Settings) == nil do
      MapSet.new()
    else
      settings = HalC2.Settings.for_project(project(thread_id))

      MapSet.new(
        Enum.reject(
          [
            if(settings["enableAgentBrowserAccess"] != false, do: "preview"),
            if(HalC2.Devices.agent_access?(settings), do: "device")
          ],
          &is_nil/1
        )
      )
    end
  rescue
    # The settings table is gone or unreadable: withhold both.
    _ -> MapSet.new()
  catch
    :exit, _ -> MapSet.new()
  end

  # The thread's project from its own stream, not its sidebar row: the row is put a
  # moment after the events (`@shell_debounce` in `HalC2.Streams.Server`), so a new
  # thread's first turn would read the environment's settings and its second turn
  # its project's, launching differently (#1452). Without streams (tools, some
  # tests) there is no thread to read, so the environment's settings apply; preparing
  # a session then gives no server at all (`wanted/1`).
  defp project(thread_id), do: thread(thread_id)["projectId"]

  defp thread(thread_id) do
    case read_thread(thread_id) do
      %{} = thread -> thread
      _ -> %{}
    end
  end

  # The thread as its stream holds it, nil when its stream holds no thread, or
  # `:unreadable` when no stream can answer: no streams to ask, or a stream that
  # fails to start (`HalC2.Streams.ensure/1` raises on a refused start), whose
  # supervisor or registry is gone, or whose call exits.
  defp read_thread(thread_id) do
    if Process.whereis(HalC2.Streams.Registry),
      do: HalC2.Streams.get(thread_id, "thread", thread_id),
      else: :unreadable
  rescue
    _ in [CaseClauseError, ArgumentError] -> :unreadable
  catch
    :exit, _ -> :unreadable
  end

  @doc """
  The plugin whose agent tools alone the agent of `thread_id` gets, or nil: the
  plugin that started it with `tools: :plugin`. A code review started before
  launches carried the `"tools"` mark is kept to its plugin's tools too, as every
  review now is.
  """
  def kept_to(thread_id), do: plugin_kept(thread(thread_id))

  @doc """
  Whether the agent of `thread_id` may have the MC run commands and write files for it
  (`HalC2.Acp.ClientAccess`): not one kept to a plugin's tools (`kept_to/1`), not a side
  chat's, and not while the thread cannot be read to tell.
  """
  def client_access?(thread_id) do
    case read_thread(thread_id) do
      %{} = thread ->
        plugin_kept(thread) == nil and get_in(thread, ["lineage", "sideChat"]) != true

      _ ->
        false
    end
  end

  defp plugin_kept(thread) do
    case thread["plugin"] do
      %{"id" => id, "tools" => "plugin"} when is_binary(id) -> id
      %{"id" => "code-review", "kind" => "review"} -> "code-review"
      _ -> nil
    end
  end

  # A credential this MC did not mint for the thread as it stands (an earlier MC's,
  # restored with a reattached program or kept over a release upgrade) is narrowed
  # to the thread's plugin's tools when the thread is kept to them. It is never
  # widened: one that reaches more than `wanted/1` says rotates at the next preparation.
  # `:unreadable` when the thread cannot be read to tell: the credential is then
  # neither scoped nor honoured until it can.
  defp kept(caller) do
    case read_thread(caller.thread_id) do
      :unreadable ->
        :unreadable

      thread ->
        case plugin_kept(thread || %{}) do
          nil -> {:ok, Map.put_new(caller, :plugin, nil)}
          plugin -> {:ok, %{caller | capabilities: MapSet.new()} |> Map.put(:plugin, plugin)}
        end
    end
  end

  # Whether a session with no credential may keep running without a server: all may
  # but one kept to a plugin's tools whose thread can now be read.
  defp unserved?(thread_id) do
    case read_thread(thread_id) do
      :unreadable -> true
      thread -> plugin_kept(thread || %{}) == nil
    end
  end

  defp current?(_caller, :unreadable), do: true
  defp current?(caller, wanted), do: carries(caller) == wanted

  # What a credential carries, as `wanted/1` says it: one an earlier MC minted, before
  # credentials named a plugin, reaches no plugin's tools alone.
  defp carries(caller), do: {caller.capabilities, Map.get(caller, :plugin)}

  # What the credential of `thread_id` should carry: `{capabilities, plugin}`. One kept
  # to a plugin's tools reaches nothing of HAL-C2's. `:unreadable` when the thread
  # cannot be read to tell whether it is kept: no credential is minted for it then.
  defp wanted(thread_id) do
    case read_thread(thread_id) do
      :unreadable ->
        :unreadable

      thread ->
        case plugin_kept(thread || %{}) do
          nil -> {agent_access(thread_id), nil}
          plugin -> {MapSet.new(), plugin}
        end
    end
  end

  @doc """
  The MCP server to give the agent of `thread_id`, or nil when the user keeps HAL-C2's
  tools from agents (`enableAgentBrowserAccess`, which gates the whole server). A
  thread kept to its plugin's tools (`kept_to/1`) gets a server of those alone, marked
  `report: true`. Nil too while the thread cannot be read to tell whether it is kept.
  """
  def for_agent(thread_id, instance) do
    # Preparing the session resolves (or rotates) its credential first, so a
    # flipped access setting takes effect with this run even when the server
    # itself ends up withheld. Call this only where a session is prepared;
    # a read mid-session goes through `current/2` and never rotates.
    with pid when is_pid(pid) <- Process.whereis(__MODULE__),
         {capabilities, plugin} <- wanted(thread_id) do
      token = GenServer.call(__MODULE__, {:prepare, thread_id, instance, capabilities, plugin})
      served(token, capabilities, plugin)
    else
      :unreadable ->
        Logger.warning(
          "withheld HAL-C2's MCP server from a session whose thread could not be read"
        )

        nil

      nil ->
        nil
    end
  end

  @doc """
  How long a provider's MCP client waits on one tool call, in milliseconds: past the
  longest wait an HAL-C2 tool accepts (an hour), so a wait ends with its own result
  instead of the client's 60-second default.
  """
  def tool_timeout_ms, do: 3_900_000

  @doc """
  The longest a waiting tool (`hal_c2_thread_wait`, `delegate_task` in wait mode) may
  block for a caller on provider `instance`. Claude and Codex are given `tool_timeout_ms/0`;
  the other providers take their MCP servers over ACP, which has no field for a tool
  timeout, so they keep their client's 60 s default and a wait is clamped under it
  (`:acp_max_wait_ms`, which tests shorten).
  """
  def max_wait_ms(instance) do
    driver =
      Enum.find_value(
        HalC2.Environment.providers(),
        &(&1["instanceId"] == instance && &1["driver"])
      )

    if driver in ["claudeAgent", "codex"],
      do: 3_600_000,
      else: Application.get_env(:hal_c2, :acp_max_wait_ms, 55_000)
  end

  @doc """
  Whether an agent session given `mcp` (`for_agent/2`) is kept to HAL-C2's workers: the
  user chose so (`nativeSubagents`) and the agent has the tools to delegate with. An
  adapter reads it once per session, for both the provider tool it takes away and
  `instructions/1`, so the two cannot disagree.
  """
  def workers_only?(nil), do: false
  # A server kept to a plugin's tools has no workers to hand work to.
  def workers_only?(%{report: true}), do: false

  def workers_only?(_mcp),
    do: Process.whereis(HalC2.Settings) != nil and HalC2.Settings.hal_c2_subagents?()

  @doc """
  What agents are told about the tools, for their system or developer prompt. For a
  session kept to HAL-C2's workers (`workers_only?/1`) it ends by saying so.
  """
  def instructions(workers_only \\ false)
  def instructions(true), do: instructions(false) <> @workers_only
  def instructions(false), do: HalC2.Mcp.Instructions.orchestration()

  @doc "The note a session kept to HAL-C2's workers ends its instructions with."
  def workers_only_note, do: @workers_only

  @doc """
  The instructions for one caller: the orchestration text, with the browser
  section only when its credential carries the preview capability, so an
  agent is never promised tools every call would refuse.
  """
  def instructions_for(caller, opts \\ [])

  def instructions_for(%{plugin: plugin}, _opts) when is_binary(plugin),
    do: "This server has only the tools of the HAL-C2 plugin that started this thread."

  def instructions_for(caller, opts) do
    capabilities = Map.get(caller, :capabilities, MapSet.new(["preview"]))

    HalC2.Mcp.Instructions.for_session([capabilities: capabilities] ++ opts) <>
      if(Keyword.get(opts, :workers_only, false), do: @workers_only, else: "")
  end

  @doc """
  Answers one MCP request: `{status, body}` where `body` is JSON or nil. `authorization`
  is the request's Authorization header.
  """
  def handle(authorization, body) do
    {status, _headers, reply} = handle_request(authorization, %{}, body)
    {status, reply}
  end

  @doc """
  Serves `POST /mcp` on `HalC2.Pump`, so a waiting tool call (`delegate_task` with
  `mode: "wait"`, `hal_c2_thread_wait`, or a flow-offered MCP tool) waits in frozen
  pump code with no frames of `HalC2.Web.Entry`, `HalC2.Web.Router`, `HalC2.Mcp`,
  `HalC2.Mcp.Tools`, `HalC2.Orchestration.Delegation`, `HalC2.Flows` or
  `HalC2.Flows.Live` on the connection process's stack.
  """
  def serve(conn), do: HalC2.Pump.run(__MODULE__, {:http, conn})

  @doc """
  `handle/2` with the request's headers in and the answer's out:
  `{status, headers, body}`. An `initialize` answer carries the new
  `mcp-session-id`; a refused credential asks for a Bearer [REDACTED] and
  forbids storing the answer.
  """
  def handle_request(authorization, headers, body),
    do: HalC2.Pump.run(__MODULE__, {:direct, authorization, headers, body})

  @doc false
  def step({:http, conn}, :start) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)
    authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

    headers =
      Map.new(
        ~w(mcp-session-id mcp-protocol-version mcp-method mcp-name #{@no_instructions}),
        &{&1, conn |> Plug.Conn.get_req_header(&1) |> List.first()}
      )

    case begin_request(authorization, headers, body) do
      {:done, response} ->
        {:done, send_http(conn, response)}

      {:last, thread_id, response} ->
        {:done, last(thread_id, fn -> send_http(conn, response) end)}

      {:receive, tags, timeout, wait} ->
        {:receive, tags, timeout, {:http_wait, conn, wait}}
    end
  end

  def step({:direct, authorization, headers, body}, :start) do
    case begin_request(authorization, headers, body) do
      {:done, response} ->
        {:done, response}

      {:last, thread_id, response} ->
        {:done, last(thread_id, fn -> response end)}

      {:receive, tags, timeout, wait} ->
        {:receive, tags, timeout, {:direct_wait, wait}}
    end
  end

  def step({:http_wait, conn, wait}, event) do
    case step_wait(wait, event) do
      {:done, response} ->
        {:done, send_http(conn, response)}

      {:receive, tags, timeout, next} ->
        {:receive, tags, timeout, {:http_wait, conn, next}}
    end
  end

  def step({:direct_wait, wait}, event) do
    case step_wait(wait, event) do
      {:done, response} ->
        {:done, response}

      {:receive, tags, timeout, next} ->
        {:receive, tags, timeout, {:direct_wait, next}}
    end
  end

  # A review in the built-in sandbox is over once its report is taken: its sandbox closes
  # after the answer, sent or not (Bandit raises when its peer is gone).
  defp last(thread_id, answer) do
    answer.()
  after
    HalC2.ReviewSandbox.close(thread_id, "reported")
  end

  defp send_http(conn, {status, reply_headers, reply}) do
    conn =
      Enum.reduce(reply_headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)

    case reply do
      nil ->
        Plug.Conn.send_resp(conn, status, "")

      reply ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.put_resp_header("cache-control", "no-store")
        |> Plug.Conn.send_resp(
          status,
          HalC2.TextJSON.encode_to_iodata!(reply, "#{conn.request_path} answer")
        )
    end
  end

  defp begin_request(authorization, headers, body) do
    with {:ok, token} <- mcp_bearer(authorization),
         [{_, caller, last_alive}] <- :ets.lookup(@table, token),
         :ok <- alive(token, caller, last_alive),
         {:ok, caller} <- scoped(token, caller) do
      case JSON.decode(body) do
        {:ok, %{"method" => method} = request} ->
          answered(request, method, caller, headers)

        _ ->
          {:done, {400, %{}, rpc_error(nil, -32700, "Parse error")}}
      end
    else
      :unreadable ->
        Logger.warning("refused an MCP request whose thread could not be read to scope it")

        {:done,
         {503, %{"retry-after" => "1", "cache-control" => "no-store"},
          rpc_error(nil, -32603, "HAL-C2 cannot read this thread right now; try again.")}}

      refused ->
        # Which part was wrong, never the credential itself (upstream #23782).
        reason = if is_binary(refused), do: refused, else: "unknown_or_expired_token"
        Logger.warning("rejected MCP request with an unusable credential: #{reason}")

        {:done,
         {401, %{"www-authenticate" => "Bearer", "cache-control" => "no-store"},
          %{
            "error" => "invalid_mcp_credential",
            "reason" => reason,
            "message" => "A valid provider-scoped MCP bearer credential is required."
          }}}
    end
  end

  # A credential minted before credentials named a plugin, still live after a release
  # upgrade, takes its thread's scope (`kept/1`) at its first request here that can
  # read the thread. Until then it is refused, and stays unscoped so the next tries again.
  defp scoped(_token, caller) when is_map_key(caller, :plugin), do: {:ok, caller}

  defp scoped(token, caller) do
    with {:ok, caller} <- kept(caller) do
      :ets.update_element(@table, token, {2, caller})
      {:ok, caller}
    end
  end

  defp mcp_bearer(authorization) do
    case HalC2.Auth.credential(authorization) do
      :missing -> "missing_authorization_header"
      {"bearer", ""} -> "missing_bearer_token"
      {"bearer", token} -> {:ok, token}
      _ -> "unsupported_scheme"
    end
  end

  # A credential stays alive while its agent calls in or its thread has a run in
  # progress; an idle one lapses. A thread's is kept as `:lapsed`, not deleted: the live
  # session carries it still, and runtimes keep that session for the next run (#3152).
  # The run brings it back only while it carries what the user lets the agent reach now,
  # as a rotation would have ended it otherwise.
  defp alive(token, caller, :lapsed) do
    if running?(caller.thread_id) and current?(caller, wanted(caller.thread_id)) do
      HalC2.Subprocess.Durable.unlapsed(caller.thread_id, token)
      used(token)
    else
      :expired
    end
  end

  defp alive(token, caller, last_alive) do
    idle = System.monotonic_time(:millisecond) - last_alive

    cond do
      idle <= Application.get_env(:hal_c2, :mcp_liveness_ms, @liveness_ms) or
          (caller.thread_id != nil and running?(caller.thread_id)) ->
        used(token)

      caller.thread_id == nil ->
        :ets.delete(@table, token)
        drop_sessions(%{outside: caller.outside})
        :expired

      true ->
        if :ets.update_element(@table, token, {3, :lapsed}),
          do: HalC2.Subprocess.Durable.lapsed(caller.thread_id, token)

        drop_sessions(%{thread_id: caller.thread_id, instance: caller.instance})
        :expired
    end
  end

  # Expired once a revocation has deleted the credential since it was looked up.
  defp used(token) do
    if :ets.update_element(@table, token, {3, System.monotonic_time(:millisecond)}),
      do: :ok,
      else: :expired
  end

  defp running?(thread_id) do
    HalC2.Streams.state(thread_id)
    |> HalC2.StreamState.list("run")
    |> Enum.any?(&(&1["status"] in ~w(preparing starting running waiting)))
  end

  @doc """
  Ends one MCP session (an `initialize` answer's `mcp-session-id`) for the
  credential `authorization` carries, as a `DELETE /mcp` does. Only the
  credential that opened a session may end it; a session this MC no longer
  has is not an error.
  """
  def end_session(authorization, session_id) do
    with {:ok, token} <- mcp_bearer(authorization),
         [{_, caller, last_alive}] <- :ets.lookup(@table, token),
         :ok <- alive(token, caller, last_alive) do
      if :ets.whereis(@sessions) != :undefined do
        case :ets.lookup(@sessions, session_id) do
          [{_, %{thread_id: thread_id, instance: instance} = opener}]
          when thread_id == caller.thread_id and instance == caller.instance and
                 :erlang.map_get(:outside, opener) == :erlang.map_get(:outside, caller) ->
            :ets.delete(@sessions, session_id)
            :ok

          [{_, %{thread_id: thread_id, instance: instance} = opener}]
          when thread_id == caller.thread_id and instance == caller.instance and
                 not is_map_key(opener, :outside) and not is_map_key(caller, :outside) ->
            :ets.delete(@sessions, session_id)
            :ok

          [] ->
            :ok

          _other ->
            :error
        end
      else
        :ok
      end
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Whether `session_id` is a live MCP session of this MC."
  def session?(session_id) do
    :ets.whereis(@sessions) != :undefined and :ets.member(@sessions, session_id)
  rescue
    ArgumentError -> false
  end

  # A request that raises is still answered on its id, never as an empty HTTP 500 the
  # agent cannot read (#2729): a tool call as a failed result, anything else as a
  # JSON-RPC error. Both carry the id the log names the failure by.
  defp answered(request, method, caller, headers) do
    answer =
      if Protocol.stateless?(request, headers),
        do: stateless(request, method, caller, headers),
        else: answer(request, method, caller, headers)

    case answer do
      {:done, response} -> {:done, Protocol.answered(response, request)}
      {:last, thread_id, response} -> {:last, thread_id, Protocol.answered(response, request)}
      waiting -> waiting
    end
  catch
    kind, reason ->
      {:done, failed_request(request, method, caller, kind, reason, __STACKTRACE__)}
  end

  defp instructed(_caller, %{@no_instructions => "1"}, result), do: result

  defp instructed(caller, _headers, result),
    do: Map.put(result, "instructions", instructions_for(caller))

  # A notification needs no request `_meta` and must never get a 400 (#4457):
  # `answer/4` accepts it (202) and still acts on `notifications/cancelled`.
  defp stateless(request, method, caller, headers) when not is_map_key(request, "id"),
    do: answer(request, method, caller, headers)

  # A request of MCP 2026-07-28 (`HalC2.Mcp.Protocol`), which opens no session. Its
  # client keeps no list: a plugin's tools come and go unannounced.
  defp stateless(request, method, caller, headers) do
    case Protocol.check(request, headers) do
      {:error, code, message, data} ->
        error = rpc_error(request["id"], code, message)
        {:done, {400, %{}, if(data, do: put_in(error, ["error", "data"], data), else: error)}}

      :ok when method == "tools/call" ->
        answer(request, method, caller, headers)

      :ok when method == "server/discover" ->
        {:done,
         {200, %{},
          result(
            request["id"],
            instructed(caller, headers, %{
              "supportedVersions" => Protocol.versions(),
              "capabilities" => @capabilities,
              "ttlMs" => 0,
              "cacheScope" => "private"
            })
          )}}

      :ok when method == "tools/list" ->
        {:done, {200, %{}, reply}} = answer(request, method, caller, headers)
        fresh = %{"ttlMs" => 0, "cacheScope" => "private"}
        {:done, {200, %{}, update_in(reply["result"], &Map.merge(&1, fresh))}}

      :ok ->
        {:done, {404, %{}, rpc_error(request["id"], -32601, "Method not found: #{method}")}}
    end
  end

  defp step_wait(
         %{request: request, caller: caller, name: name, tool_state: tool_state} = wait,
         event
       ) do
    case HalC2.Mcp.Tools.step(tool_state, event) do
      {:done, answer} ->
        response = {200, %{}, result(request["id"], content(answer, name))}
        {:done, Protocol.answered(response, request)}

      {:receive, tags, timeout, next_tool_state} ->
        {:receive, tags, timeout, %{wait | tool_state: next_tool_state}}
    end
  catch
    kind, reason ->
      {:done, failed_request(request, "tools/call", caller, kind, reason, __STACKTRACE__)}
  end

  defp step_wait(
         %{request: request, caller: caller, name: name, flow_state: flow_state} = wait,
         event
       ) do
    case HalC2.Flows.step_call_tool(flow_state, event) do
      {:done, answer} ->
        response = {200, %{}, result(request["id"], content(answer, name))}
        {:done, Protocol.answered(response, request)}

      {:receive, tags, timeout, next_flow_state} ->
        {:receive, tags, timeout, %{wait | flow_state: next_flow_state}}
    end
  catch
    kind, reason ->
      {:done, failed_request(request, "tools/call", caller, kind, reason, __STACKTRACE__)}
  end

  defp failed_request(request, method, caller, kind, reason, stacktrace) do
    request_id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    tool = if method == "tools/call", do: get_in(request, ["params", "name"])

    Logger.error(
      "MCP #{method}#{if is_binary(tool), do: " #{tool}"} failed (request #{request_id}) " <>
        "for thread #{caller.thread_id}: " <> Exception.format(kind, reason, stacktrace)
    )

    message =
      "HAL-C2 failed while answering this request (request #{request_id}). " <>
        "Try again; if it keeps failing, report the request id."

    cond do
      not is_map_key(request, "id") ->
        {202, %{}, nil}

      method == "tools/call" ->
        failure = failure_result("internal_error", message, %{"requestId" => request_id})
        Protocol.answered({200, %{}, result(request["id"], failure)}, request)

      true ->
        {200, %{},
         request["id"]
         |> rpc_error(-32603, message)
         |> put_in(["error", "data"], %{"requestId" => request_id})}
    end
  end

  # A provider that gives up on a tool call says so (its turn was steered or stopped, or
  # its own limit on the call ran out): the call's answer reaches nobody any more.
  defp answer(
         %{"params" => %{"requestId" => id}} = request,
         "notifications/cancelled",
         %{thread_id: thread_id} = caller,
         headers
       )
       when not is_map_key(request, "id") and is_binary(thread_id) do
    HalC2.Orchestration.Delegation.cancel_wait(thread_id, call_key(id, caller, headers))
    {:done, {202, %{}, nil}}
  end

  # Notifications have no id and get no answer.
  defp answer(request, _method, _caller, _headers) when not is_map_key(request, "id"),
    do: {:done, {202, %{}, nil}}

  defp answer(%{"id" => id} = request, method, caller, headers) do
    case method do
      "initialize" ->
        session_id = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
        # Session bookkeeping never answers the handshake: a table this server
        # has not made (new code loaded over one started before sessions were
        # kept) must not turn every agent's connect into a 500.
        if :ets.whereis(@sessions) != :undefined,
          do: :ets.insert(@sessions, {session_id, caller})

        {:done,
         {200, %{"mcp-session-id" => session_id},
          result(
            id,
            instructed(caller, headers, %{
              "protocolVersion" =>
                Protocol.initialized(get_in(request, ["params", "protocolVersion"])),
              "capabilities" => @capabilities,
              "serverInfo" => Protocol.server_info()
            })
          )}}

      "ping" ->
        {:done, {200, %{}, result(id, %{})}}

      "tools/list" ->
        tools = Enum.map(listed(caller), &HalC2.Mcp.Schema.advertised/1)
        {:done, {200, %{}, result(id, %{"tools" => tools})}}

      "tools/call" ->
        %{"name" => name} = params = request["params"] || %{}
        tool_use = get_in(params, ["_meta", "claudecode/toolUseId"])
        caller = Map.put(caller, :call, call_key(id, caller, headers))
        begin_call(request, name, params["arguments"] || %{}, caller, tool_use)

      _ ->
        {:done, {200, %{}, rpc_error(id, -32601, "Method not found: #{method}")}}
    end
  end

  # What names one tool call of a thread, kept with a result it took: a client counts its
  # request ids anew in each session, whose own id is not for a record clients read.
  defp call_key(id, caller, headers) do
    session = to_string(headers["mcp-session-id"] || caller.instance)
    :crypto.hash(:sha256, [session, 0, JSON.encode!(id)]) |> Base.url_encode64(padding: false)
  end

  # A call outside its tool's advertised input schema, or with an argument the
  # schema does not name (whether or not the published copy says so), never
  # reaches the tool: refused as an `invalid_request` tool failure, as the Node
  # server's toolkits refused it before their handlers ran. What it accepts reaches the
  # tool as `HalC2.Mcp.Tools.arguments/2` reads it. Tools this MC does not
  # advertise (a plugin's, an unknown name) keep their own answers.
  defp accept(name, arguments) do
    with %{} = tool <- Enum.find(HalC2.Mcp.Tools.list(), &(&1["name"] == name)),
         :ok <- HalC2.Mcp.Schema.validate_call(tool, arguments) do
      HalC2.Mcp.Tools.arguments(name, arguments)
    else
      nil -> {:ok, arguments}
      error -> error
    end
  end

  # A caller kept to its plugin's tools lists those alone.
  defp listed(%{plugin: plugin} = caller) when is_binary(plugin),
    do: HalC2.Plugins.tools_of(plugin, caller.thread_id)

  # An agent outside any thread is told which tools need one.
  defp listed(%{thread_id: nil}), do: HalC2.Mcp.Tools.list_outside()
  defp listed(caller), do: HalC2.Mcp.Tools.list() ++ plugin_tools(caller)

  # Tools of the enabled tool packs and extensions (`HalC2.Plugins`) for the caller's
  # thread, then those flows offer (`HalC2.Flows.tools/0`); HAL-C2's own keep their names,
  # and a plugin's keeps its name over a flow's, as `call/4` runs the plugin's.
  defp plugin_tools(caller) do
    own = MapSet.new(HalC2.Mcp.Tools.list(), & &1["name"])
    plugins = Enum.reject(HalC2.Plugins.tools(caller.thread_id), &MapSet.member?(own, &1["name"]))
    taken = MapSet.union(own, MapSet.new(plugins, & &1["name"]))
    plugins ++ Enum.reject(HalC2.Flows.tools(), &MapSet.member?(taken, &1["name"]))
  end

  # A tool's answer as MCP content; a failure is an error result the agent can read.
  # `tool_use` is the provider's id for the call, which Claude sends.
  defp begin_call(request, name, arguments, %{plugin: plugin} = caller, _tool_use)
       when is_binary(plugin) do
    answer =
      HalC2.Plugins.call_tool_of(plugin, name, arguments, caller.thread_id) ||
        {:error, "capability_denied",
         "This thread has only the tools of the plugin that started it, and #{name} is not one."}

    response = {200, %{}, result(request["id"], content(answer, name))}

    if match?({:ok, _}, answer) and HalC2.ReviewSandbox.report_tool?(caller.thread_id, name),
      do: {:last, caller.thread_id, response},
      else: {:done, response}
  end

  defp begin_call(request, name, arguments, caller, tool_use) do
    caller =
      Map.merge(caller, %{
        tool_use_id: tool_use,
        tool_name: name,
        tool_arguments: arguments
      })

    case accept(name, arguments) do
      {:ok, arguments} ->
        begin_accepted_call(request, name, arguments, caller, tool_use)

      {:error, message} ->
        {:done,
         {200, %{}, result(request["id"], content({:error, "invalid_request", message}, name))}}
    end
  end

  defp begin_accepted_call(request, name, arguments, caller, tool_use) do
    cond do
      name == "delegate_task" and
          (codex_subagent?(request["params"]) or native_subagent?(caller, tool_use)) ->
        {:done,
         {200, %{},
          result(
            request["id"],
            content({:error, "capability_denied", @subagent_delegation}, name)
          )}}

      Enum.any?(HalC2.Mcp.Tools.list(), &(&1["name"] == name)) ->
        case HalC2.Mcp.Tools.begin_call(name, arguments, caller) do
          {:done, answer} ->
            {:done, {200, %{}, result(request["id"], content(answer, name))}}

          {:receive, tags, timeout, tool_state} ->
            {:receive, tags, timeout,
             %{request: request, caller: caller, name: name, tool_state: tool_state}}
        end

      true ->
        begin_external_call(request, name, arguments, caller)
    end
  end

  defp begin_external_call(request, name, arguments, caller) do
    case HalC2.Plugins.call_tool(name, arguments, caller.thread_id) do
      nil ->
        case HalC2.Flows.begin_call_tool(name, arguments) do
          nil ->
            answer = HalC2.Mcp.Tools.call(name, arguments, caller)
            {:done, {200, %{}, result(request["id"], content(answer, name))}}

          {:done, answer} ->
            {:done, {200, %{}, result(request["id"], content(answer, name))}}

          {:receive, tags, timeout, flow_state} ->
            {:receive, tags, timeout,
             %{request: request, caller: caller, name: name, flow_state: flow_state}}
        end

      answer ->
        {:done, {200, %{}, result(request["id"], content(answer, name))}}
    end
  end

  # Text that is not UTF-8 in an answer is repaired, never a failed request
  # (`HalC2.TextJSON`).
  defp content(answer, name) do
    case answer do
      {:ok, value} ->
        {value, text} = HalC2.TextJSON.checked(value, "MCP #{name} answer")

        %{
          "content" => [%{"type" => "text", "text" => text}],
          "structuredContent" => value
        }

      # A tool whose answer is more than JSON, such as a screenshot.
      {:ok, value, content} ->
        value = HalC2.TextJSON.valid(value, "MCP #{name} answer")
        %{"content" => content, "structuredContent" => value}

      {:error, code, message} ->
        failure_result(code, message)

      {:error, code, message, extra} ->
        failure_result(code, message, extra)
    end
  end

  @doc """
  A failed tool call as an MCP result: an `OrchestratorMcpFailure` with `code` and
  `message`, and what `extra` adds (a plugin tool's `plugin` and `details`). It is both
  the text and the structured result, as a tool's answer is: clients read either.
  """
  def failure_result(code, message, extra \\ %{}) do
    failure =
      Map.merge(extra, %{"_tag" => "OrchestratorMcpFailure", "code" => code, "message" => message})

    %{
      "content" => [%{"type" => "text", "text" => JSON.encode!(failure)}],
      "structuredContent" => failure,
      "isError" => true
    }
  end

  # A Claude subagent shares its thread's credential, so its calls arrive as the
  # thread's; Claude names the tool call, which the runtime knows as the subagent's.
  defp native_subagent?(_caller, nil), do: false
  defp native_subagent?(%{thread_id: nil}, _tool_use), do: false

  defp native_subagent?(%{thread_id: thread_id}, tool_use),
    do: HalC2.Claude.ThreadRuntime.subagent_tool?(thread_id, tool_use)

  # Codex says in each call's metadata which thread started the calling one. That is a
  # subagent's alone: its `thread_source` is "subagent" for a HAL-C2 worker too, which may
  # delegate (`HalC2.Codex.ThreadRuntime` starts it so), and a fork names no parent.
  defp codex_subagent?(%{
         "_meta" => %{"x-codex-turn-metadata" => %{"parent_thread_id" => parent}}
       }),
       do: is_binary(parent)

  defp codex_subagent?(_params), do: false

  defp result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp rpc_error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  # --- server ------------------------------------------------------------------

  @impl true
  def init(nil) do
    HalC2.Heir.claim(@heir, [@table, @sessions])
    ensure_tables()
    {:ok, nil}
  end

  # The tables claimed back from the heir.
  @impl true
  def handle_info({:"ETS-TRANSFER", _table, _from, _data}, state), do: {:noreply, state}

  # A release upgrade loading code over this server migrates it here, never through
  # init: a table a newer module keeps is made now, in this process, so the
  # requests the new code answers find it there.
  @impl true
  def code_change(_old, state, _extra) do
    ensure_tables()
    {:ok, state}
  end

  # A table this server already holds is handed to the heir too: one a server from
  # before the heir made has none.
  defp ensure_tables do
    heir = HalC2.Heir.option(@heir)

    for name <- [@table, @sessions] do
      if :ets.whereis(name) == :undefined,
        do: :ets.new(name, [:named_table, :public, read_concurrency: true] ++ heir),
        else: :ets.setopts(name, heir)
    end

    :ok
  end

  # Resolves the thread's credential on `instance`: a still-valid one whose
  # capabilities still match what the user lets agents reach is reused (a
  # thread that left its session and came back keeps it); a mismatch or a lapse
  # rotates, revoking the old token as the new one is minted.
  # `outside/2`: a new credential for an agent outside any thread.
  @impl true
  def handle_call({:outside, project_id, access}, _from, state) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    caller = %{
      thread_id: nil,
      instance: nil,
      outside: make_ref(),
      project_id: project_id,
      access: access,
      environment_id: HalC2.Environment.id(),
      capabilities: MapSet.new(),
      plugin: nil,
      # Nothing outside a thread has a provider's tool-call timeout to stay under.
      max_wait_ms: 3_600_000
    }

    :ets.insert(@table, {token, caller, System.monotonic_time(:millisecond)})
    {:reply, token, state}
  end

  # `server/2`: the thread's credential, minted on first ask and then
  # reused as it stands — a live session's token is never rotated under it.
  def handle_call({:credential, thread_id, instance}, _from, state) do
    token =
      case :ets.match(@table, {:"$1", %{thread_id: thread_id, instance: instance}, :_}) do
        [[token] | _] -> token
        [] -> mint(thread_id, instance, wanted(thread_id))
      end

    {:reply, token, state}
  end

  # `for_agent/2`, at session preparation: like `:credential`, except a
  # credential that lapsed, or whose capabilities no longer match the settings,
  # rotates — the old token is revoked as its replacement is minted, and the
  # caller hands the new one to the session it is about to open.
  # `{capabilities, plugin}` is what `wanted/1` read for the thread, in the caller.
  def handle_call({:prepare, thread_id, instance, capabilities, plugin}, _from, state) do
    wanted = {capabilities, plugin}

    token =
      case :ets.match_object(@table, {:_, %{thread_id: thread_id, instance: instance}, :_}) do
        [{token, caller, last_alive} | _] ->
          if last_alive != :lapsed and carries(caller) == wanted do
            token
          else
            forget(thread_id, {token, :_, :_})
            drop_sessions(%{thread_id: thread_id, instance: instance})
            mint(thread_id, instance, wanted)
          end

        [] ->
          mint(thread_id, instance, wanted)
      end

    {:reply, token, state}
  end

  @doc """
  The thread's live credentials, for `restore/1`: a provider program that outlives the MC
  keeps the token it was started with, and this table does not outlive it. Nil once this
  server and its heir have stopped, which says nothing of what the thread holds.
  """
  def credentials(thread_id) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.match_object(@table, {:_, %{thread_id: thread_id}, :_})
  end

  @doc """
  Honours credentials an earlier MC gave a program this one reattached to, each kept
  to its thread's plugin's tools when the thread is (`kept_to/1`), whatever it carried.
  The idle day of one still alive starts again, for this VM has another clock; one that
  had lapsed still waits for its thread's next run.
  """
  def restore(credentials) do
    if :ets.whereis(@table) != :undefined do
      now = System.monotonic_time(:millisecond)

      for {token, caller, last_alive} <- credentials do
        last_alive = if last_alive == :lapsed, do: :lapsed, else: now
        :ets.insert(@table, {token, restored(caller), last_alive})
      end
    else
      # The reattached agent's every HAL-C2 tool call will be refused.
      if credentials != [],
        do: Logger.error("could not restore a reattached program's HAL-C2 credential")
    end

    :ok
  end

  # One whose thread cannot be read yet loses any plugin it named, so its first request
  # scopes it (`scoped/2`) instead of trusting what the earlier MC wrote.
  defp restored(caller) do
    case kept(caller) do
      {:ok, caller} -> caller
      :unreadable -> Map.delete(caller, :plugin)
    end
  end

  # While the thread cannot be read, a credential asked for outside preparation
  # (`server/2`) names no plugin: its first request that can read the thread scopes
  # it (`scoped/2`), and it is refused until then.
  defp mint(thread_id, instance, :unreadable),
    do: insert(thread_id, instance, %{capabilities: agent_access(thread_id)})

  defp mint(thread_id, instance, {capabilities, plugin}),
    # The plugin whose agent tools alone this credential reaches, or nil.
    do: insert(thread_id, instance, %{capabilities: capabilities, plugin: plugin})

  defp insert(thread_id, instance, scope) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    caller =
      Map.merge(
        %{thread_id: thread_id, instance: instance, environment_id: HalC2.Environment.id()},
        scope
      )

    :ets.insert(@table, {token, caller, System.monotonic_time(:millisecond)})
    token
  end
end

defmodule HalC2.Claude.Protocol do
  @moduledoc """
  Pure encoding for the Claude Code CLI's stream-json protocol, the same wire the
  official Agent SDKs speak (`claude -p --input-format stream-json --output-format
  stream-json --permission-prompt-tool stdio`).

  Both directions carry `control_request` / `control_response` envelopes correlated
  by `request_id`. The CLI asks for tool permission with a `can_use_tool` control
  request; we send `initialize`, `interrupt`, `set_model`, `set_permission_mode`, and
  so on. Everything else (system, assistant, user, result, rate_limit_event, ...) is
  a transcript message.
  """

  @type incoming ::
          {:control_response, String.t(), {:ok, map} | {:error, String.t()}}
          | {:permission, String.t(), String.t(), map, map}
          | {:control_request, String.t(), map}
          | {:control_cancel, String.t()}
          | {:message, map}
          | {:invalid, binary}

  @strict_mcp ["--strict-mcp-config"]

  @doc """
  The arguments a session starts `claude` with. `:strict_mcp` is what keeps an untrusted
  project's MCP servers out (`HalC2.Claude.Provider.strict_mcp/1`).
  """
  @spec cli_args(keyword) :: [String.t()]
  def cli_args(opts) do
    base = [
      "-p",
      "--input-format",
      "stream-json",
      "--output-format",
      "stream-json",
      "--verbose",
      "--permission-prompt-tool",
      "stdio"
    ]

    settings =
      if opts[:trusted] == false,
        do: Map.put(opts[:settings] || %{}, "disableAllHooks", true),
        else: opts[:settings]

    base ++
      flag("--model", opts[:model]) ++
      flag("--effort", opts[:effort]) ++
      if(opts[:trusted] == false,
        do: ["--setting-sources", "user"] ++ Keyword.get(opts, :strict_mcp, @strict_mcp),
        else: []
      ) ++
      if(settings in [nil, %{}],
        do: [],
        else: ["--settings", JSON.encode!(settings)]
      ) ++
      flag("--permission-mode", opts[:permission_mode]) ++
      flag("--resume", opts[:resume]) ++
      if(opts[:resume] && opts[:resume_at],
        do: ["--resume-session-at=#{opts[:resume_at]}"],
        else: []
      ) ++
      if(opts[:resume] && opts[:fork_session], do: ["--fork-session"], else: []) ++
      if(opts[:persist_session] == false, do: ["--no-session-persistence"], else: []) ++
      if(opts[:partial_messages] == true, do: ["--include-partial-messages"], else: []) ++
      if(opts[:thinking_display], do: ["--thinking-display", "summarized"], else: []) ++
      if(opts[:tools] in [nil, []], do: [], else: ["--tools", Enum.join(opts[:tools], ",")]) ++
      Enum.flat_map(List.wrap(opts[:add_dirs]), &["--add-dir", &1]) ++
      mcp_args(opts[:mcp], opts[:workers_only] == true, opts) ++
      if(opts[:disallowed_tools] in [nil, []],
        do: [],
        else: ["--disallowedTools", Enum.join(opts[:disallowed_tools], ",")]
      ) ++
      List.wrap(opts[:extra_args])
  end

  # Of the agents given these instructions only Claude can mark its background work awaited
  # (`hal_c2_background_wait`); OpenCode reads of it in the tool's own description.
  @background_wait_note """

  ### Background work you wait on

  A background command or monitor keeps this thread Working only while you mark it with `hal_c2_background_wait`. Mark the background work whose result you need before you are done (tests, a build, a deploy you watch) with its task id; leave dev servers, watchers and other processes left running unmarked. Pass `waiting: false` when you stop waiting on it.
  """

  # Claude 5.1+ returns text written before a tool call only as a summary (upstream
  # #36384); Claude's adapter shows what `send_to_user` sends as Claude's own text.
  @send_to_user_note """

  ### Text the user must read mid-turn

  Text you write before a tool call may reach the user only as a one-line summary. When the user must read something in full before your turn ends, such as a draft, a code block, or what a question you're about to ask refers to, send it with `send_to_user`. Put everything else in your final reply.
  """

  # HAL-C2's tools allowed without a prompt, and what they are for. The server
  # itself, with its credential, goes over stdin (`mcp_servers/1`).
  # Instructions appended in the instance's launch arguments follow HAL-C2's
  # own in the one `--append-system-prompt` (a second flag would lose one of
  # them); without HAL-C2's tools they are the whole of it.
  defp mcp_args(nil, _workers_only, opts) do
    case appended(opts) do
      "" -> []
      text -> ["--append-system-prompt", text]
    end
  end

  # A review's server, its sandbox's broker (`HalC2.OpenShell.Broker`) or HAL-C2's kept
  # to its plugin's tools (`HalC2.Mcp.kept_to/1`), has its report tool, which is all
  # the agent is allowed and nothing it is told about orchestration.
  defp mcp_args(%{url: _url, authorization: _authorization, report: true}, _workers_only, opts),
    do: ["--allowedTools", "mcp__hal-c2"] ++ mcp_args(nil, false, opts)

  defp mcp_args(%{url: _url, authorization: _authorization}, workers_only, opts) do
    # A read-only run pre-approves only HAL-C2's reading tools, so it cannot
    # silently start threads or schedule tasks; others pre-approve them all.
    allowed =
      case opts[:mcp_allowed] do
        [_ | _] = names -> Enum.join(names, ",")
        _ -> "mcp__hal-c2"
      end

    [
      "--allowedTools",
      allowed,
      "--append-system-prompt",
      # The orchestration instructions in the system prompt, the user's own
      # messages sent as written; runtime context names the harness, the
      # model and the effort this session runs with.
      HalC2.Mcp.Instructions.for_session(
        # What this thread's credential may reach; its native subagents are told
        # the same by the server's own instructions (`HalC2.Mcp.instructions_for/2`).
        capabilities: opts[:capabilities] || MapSet.new(["preview"]),
        runtime: %{harness: "Claude Code", model: opts[:model], effort: opts[:effort]}
      ) <>
        @background_wait_note <>
        @send_to_user_note <>
        if(workers_only, do: HalC2.Mcp.workers_only_note(), else: "") <>
        case appended(opts) do
          "" -> ""
          text -> "\n\n" <> text
        end
    ]
  end

  defp appended(opts) do
    opts[:appended]
    |> List.wrap()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, to_string(value)]

  @doc """
  HAL-C2's own MCP server as `mcp_set_servers` names it. It reaches Claude on stdin,
  so no command line, environment or file holds its credential: commands, hooks and
  local MCP servers Claude starts cannot read it (upstream #17898), and the header
  is no `${VAR}` that Claude's subprocess environment scrub would empty.
  """
  @spec mcp_servers(%{url: String.t(), authorization: String.t()} | nil, [map]) :: map
  def mcp_servers(mcp, connectors \\ []) do
    hal_c2 =
      case mcp do
        %{url: url, authorization: authorization} ->
          %{
            "hal-c2" => %{
              "type" => "http",
              "url" => url,
              "headers" => %{"Authorization" => authorization}
            }
          }

        _ ->
          %{}
      end

    # The user's own connectors (`HalC2.Mcp.Connectors`) ride along; `hal-c2`
    # is a reserved name there, so the merge can never shadow it.
    Map.merge(HalC2.Mcp.Connectors.claude(connectors), hal_c2)
  end

  @spec control_request(String.t(), String.t(), map) :: iodata
  def control_request(request_id, subtype, params),
    do:
      JSON.encode_to_iodata!(%{
        "type" => "control_request",
        "request_id" => request_id,
        "request" => Map.put(params, "subtype", subtype)
      })

  @spec user_message(String.t() | [map]) :: iodata
  def user_message(content, opts \\ []) do
    message = %{
      "type" => "user",
      "message" => %{"role" => "user", "content" => content},
      "parent_tool_use_id" => nil,
      "session_id" => ""
    }

    # "now" steers the running turn instead of waiting for it to end.
    message = if opts[:priority], do: Map.put(message, "priority", opts[:priority]), else: message
    # Claude names the prompt by its uuid in its command_lifecycle messages.
    message = if opts[:uuid], do: Map.put(message, "uuid", opts[:uuid]), else: message
    JSON.encode_to_iodata!(message)
  end

  @spec permission_reply(
          String.t(),
          :allow | {:allow, map} | {:allow_session, [map]} | {:deny, String.t()} | :cancel,
          map
        ) :: iodata
  def permission_reply(request_id, decision, original_input) do
    body =
      case decision do
        :allow ->
          %{"behavior" => "allow", "updatedInput" => original_input}

        # Allowed, and the CLI adds these permission rules for the rest of the session.
        {:allow_session, updates} ->
          %{
            "behavior" => "allow",
            "updatedInput" => original_input,
            "updatedPermissions" => updates
          }

        {:allow, input} ->
          %{"behavior" => "allow", "updatedInput" => input}

        {:deny, message} ->
          %{"behavior" => "deny", "message" => message}

        # The user cancelled the approval: Claude is told so and stops the turn.
        :cancel ->
          %{
            "behavior" => "deny",
            "message" => "User cancelled tool execution.",
            "interrupt" => true
          }
      end

    control_success(request_id, body)
  end

  @doc "The reply to a `request_user_dialog`: the user's choice, or the dialog cancelled."
  @spec dialog_reply(String.t(), {:completed, term} | :cancelled) :: iodata
  def dialog_reply(request_id, {:completed, result}),
    do: control_success(request_id, %{"behavior" => "completed", "result" => result})

  def dialog_reply(request_id, :cancelled),
    do: control_success(request_id, %{"behavior" => "cancelled"})

  @doc "The reply to an MCP `elicitation`: its action (`accept`, `decline` or `cancel`) and content."
  @spec elicitation_reply(String.t(), map) :: iodata
  def elicitation_reply(request_id, answer), do: control_success(request_id, answer)

  @spec control_success(String.t(), map) :: iodata
  def control_success(request_id, body),
    do:
      JSON.encode_to_iodata!(%{
        "type" => "control_response",
        "response" => %{"subtype" => "success", "request_id" => request_id, "response" => body}
      })

  @spec decode(binary) :: incoming
  def decode(line) do
    line |> JSON.decode!() |> classify()
  rescue
    _ -> {:invalid, line}
  end

  defp classify(%{
         "type" => "control_response",
         "response" => %{"request_id" => id, "subtype" => "success"} = r
       }),
       do: {:control_response, id, {:ok, r["response"] || %{}}}

  defp classify(%{"type" => "control_response", "response" => %{"request_id" => id} = r}),
    do: {:control_response, id, {:error, r["error"] || "control request failed"}}

  defp classify(%{
         "type" => "control_request",
         "request_id" => id,
         "request" => %{"subtype" => "can_use_tool"} = r
       }),
       do:
         {:permission, id, r["tool_name"], r["input"] || %{},
          Map.drop(r, ["subtype", "tool_name", "input"])}

  defp classify(%{"type" => "control_request", "request_id" => id, "request" => r}),
    do: {:control_request, id, r}

  defp classify(%{"type" => "control_cancel_request", "request_id" => id}),
    do: {:control_cancel, id}

  defp classify(%{"type" => _} = message), do: {:message, message}
  defp classify(other), do: {:invalid, other}
end

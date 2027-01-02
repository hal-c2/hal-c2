defmodule HalC2.Acp.Generation do
  @moduledoc """
  The two generations of the Agent Client Protocol on one connection. HAL-C2 speaks the
  first; for an agent of the second, `HalC2.JsonRpc.Connection` (`:generations`) passes
  what it sends and hears through here, so that its callers see the first only.

  The generation is read from how the agent answers `initialize`: the second names itself
  under `info`. The version it states says nothing (Antigravity states 2 and speaks 1).

  The second generation acknowledges a prompt at once and ends it by saying that the
  session is idle, so the prompt's answer is held until then. It also sends what a tool
  shows piece by piece, where the first sends all of it so far each time. And a null in a
  tool call's update takes back what the call said, where the first's says nothing: such an
  update names the fields it clears under `:cleared`, an atom, which nothing an agent sends
  can be.
  """

  alias HalC2.Acp.PromptErrors
  alias HalC2.Orchestration.CommandTail

  @typedoc """
  `v` is nil until the agent has answered. `prompts` is the open prompt of each session,
  as `{request id, acknowledged?, its end | nil}`, and `said` the length and checksum of
  what each message has said so far. `tools` is what each tool call of a session shows so
  far, or `:ended`; one adopted from an earlier MC has none.
  """
  @type t :: %{
          required(:v) => nil | 1 | 2,
          required(:caps) => map,
          required(:prompts) => map,
          required(:said) => map,
          optional(:tools) => map
        }
  @type reply :: {:ok, term} | {:error, term}

  @ended ~w(completed failed cancelled)
  # What a tool call shows that a null clears.
  @clearable ~w(title content rawInput)
  @setups ~w(session/new session/load session/resume session/fork)
  @renamed %{"authenticate" => "auth/login", "logout" => "auth/logout"}
  # What an agent has only if it says so, whatever its generation (upstream #27771).
  @stated %{
    "session/delete" => ["sessionCapabilities", "delete"],
    "providers/list" => ["providers"],
    "providers/set" => ["providers"],
    "providers/disable" => ["providers"]
  }

  @spec new() :: t
  def new, do: %{v: nil, caps: %{}, prompts: %{}, said: %{}, tools: %{}}

  @doc "How the call `method`, made as request `id`, is sent, or why it is not."
  @spec call(t, term, String.t(), term) :: {:ok, String.t(), term, t} | {:error, map}
  def call(gen, _id, "initialize", params), do: {:ok, "initialize", offer(params), gen}

  def call(%{v: v} = gen, _id, method, params) when v != nil and is_map_key(@stated, method) do
    if is_map(get_in(gen.caps, @stated[method])),
      do: {:ok, method, params, gen},
      else: not_found(method)
  end

  def call(%{v: 2}, _id, "session/set_model" = method, _params), do: not_found(method)

  def call(%{v: 2} = gen, id, "session/prompt" = method, %{"sessionId" => session} = params) do
    if is_map_key(gen.prompts, session) do
      message = "ACP session '#{session}' already has an active prompt."
      {:error, %{"code" => -32603, "message" => message}}
    else
      {:ok, method, params, put_in(gen.prompts[session], {id, false, nil})}
    end
  end

  def call(%{v: 2} = gen, _id, "session/load", params) do
    params = params |> typed_servers() |> Map.put("replayFrom", %{"type" => "start"})
    {:ok, "session/resume", params, gen}
  end

  def call(%{v: 2} = gen, _id, method, params) when method in @setups,
    do: {:ok, method, typed_servers(params), gen}

  def call(%{v: 2} = gen, _id, "session/set_config_option" = method, params) do
    type = if is_boolean(params["value"]), do: "boolean", else: "id"
    {:ok, method, Map.put(params, "type", type), gen}
  end

  def call(%{v: 2} = gen, _id, method, params),
    do: {:ok, Map.get(@renamed, method, method), params, gen}

  def call(gen, _id, method, params), do: {:ok, method, params, gen}

  @doc "The answer to the call `method`, as its caller reads it, or `:hold` for a prompt that runs."
  @spec reply(t, term, String.t(), reply) :: {:ok, reply, t} | {:hold, t}
  def reply(gen, _id, "initialize", {:ok, %{"info" => _} = result}) do
    init = initialized(result)
    {:ok, {:ok, init}, %{gen | v: 2, caps: init["agentCapabilities"]}}
  end

  def reply(gen, _id, "initialize", {:ok, result} = reply) do
    caps = if is_map(result), do: result["agentCapabilities"]
    {:ok, reply, %{gen | v: 1, caps: if(is_map(caps), do: caps, else: %{})}}
  end

  def reply(%{v: 2} = gen, id, "session/prompt", reply) do
    case {Enum.find(gen.prompts, &match?({_, {^id, _, _}}, &1)), reply} do
      {{session, {_, _, nil}}, {:ok, _}} -> {:hold, put_in(gen.prompts[session], {id, true, nil})}
      {{session, {_, _, ended}}, {:ok, _}} -> {:ok, ended, forget(gen, session)}
      {{session, _}, refused} -> {:ok, refused, forget(gen, session)}
      {nil, reply} -> {:ok, reply, gen}
    end
  end

  def reply(%{v: 2} = gen, _id, method, {:ok, %{} = result})
      when method in @setups or method == "session/set_config_option",
      do: {:ok, {:ok, options(result)}, gen}

  def reply(gen, _id, _method, reply), do: {:ok, reply, gen}

  @doc """
  What the agent said unasked, as the first generation says it, and the prompt it ends:
  `{messages, {request id, answer} | nil, generation}`.
  """
  @spec heard(t, HalC2.JsonRpc.message()) ::
          {[HalC2.JsonRpc.message()], {term, reply} | nil, t}
  def heard(
        %{v: 2} = gen,
        {:notification, "session/update", %{"update" => %{} = update} = params}
      ) do
    {updates, gen} = updates(gen, params["sessionId"], update)
    messages = for u <- updates, do: {:notification, "session/update", %{params | "update" => u}}
    {ended, gen} = idle(gen, params["sessionId"], update)
    {messages, ended, gen}
  end

  def heard(%{v: 2} = gen, {:request, id, "session/request_permission" = method, %{} = params})
      when not is_map_key(params, "toolCall"),
      do: {[{:request, id, method, Map.put(params, "toolCall", asked_of(id, params))}], nil, gen}

  def heard(gen, message), do: {[message], nil, gen}

  defp not_found(method),
    do: {:error, %{"code" => -32601, "message" => "Method not found: #{method}"}}

  # Both generations' first message at once: the second is offered, and an agent of the
  # first finds what it reads.
  defp offer(params) do
    caps = params["clientCapabilities"] || %{}

    terminal =
      if get_in(caps, ["auth", "terminal"]) == true, do: %{"auth" => %{"terminal" => %{}}}

    Map.merge(params, %{
      "protocolVersion" => 2,
      "info" => params["clientInfo"],
      "capabilities" => caps |> Map.take(["elicitation", "_meta"]) |> Map.merge(terminal || %{}),
      "clientCapabilities" => caps
    })
  end

  defp initialized(result) do
    caps = map(result["capabilities"])
    session = caps["session"]
    methods = for %{} = method <- List.wrap(result["authMethods"]), m = sign_in(method), do: m
    has = fn from, names -> Map.new(names, &{&1, map(from)[&1] != nil}) end

    sessions =
      for name <- ~w(delete fork additionalDirectories),
          map(session)[name] != nil,
          into: %{"list" => %{}, "resume" => %{}, "close" => %{}},
          do: {name, %{}}

    agent =
      %{
        "loadSession" => session != nil,
        "promptCapabilities" => has.(map(session)["prompt"], ~w(image audio embeddedContext)),
        "mcpCapabilities" => has.(map(session)["mcp"], ~w(stdio http acp))
      }
      |> put_if(session != nil, "sessionCapabilities", sessions)
      |> put_if(caps["providers"] != nil, "providers", %{})
      |> put_if(methods != [], "auth", %{"logout" => %{}})

    result
    |> Map.drop(["info", "capabilities"])
    |> Map.merge(%{"agentInfo" => result["info"], "agentCapabilities" => agent})
    |> put_if(is_list(result["authMethods"]), "authMethods", methods)
  end

  defp sign_in(%{"type" => type, "methodId" => id} = method)
       when type in ["agent", "env_var", "terminal"] do
    method = method |> Map.delete("methodId") |> Map.put("id", id)

    if is_list(method["env"]),
      do: %{
        method
        | "env" => for(%{"name" => n, "value" => v} <- method["env"], into: %{}, do: {n, v})
      },
      else: method
  end

  defp sign_in(_method), do: nil

  # A server without a type is one started as a program, which the second generation names.
  defp typed_servers(%{"mcpServers" => servers} = params) when is_list(servers),
    do: %{params | "mcpServers" => Enum.map(servers, &Map.put_new(&1, "type", "stdio"))}

  defp typed_servers(params), do: params

  defp options(%{"configOptions" => options} = holder) when is_list(options) do
    known =
      for %{"type" => type, "configId" => id} = option <- options,
          type in ["boolean", "select"],
          do: option |> Map.delete("configId") |> Map.put("id", id)

    %{holder | "configOptions" => known}
  end

  defp options(holder), do: holder

  defp updates(gen, _session, %{"sessionUpdate" => "config_option_update"} = update),
    do: {[options(update)], gen}

  # Whether the session works or is idle, which the first generation tells by a prompt that
  # waits for its answer: `idle/3` gives that answer, so none of it goes on.
  defp updates(gen, _session, %{"sessionUpdate" => "state_update"}), do: {[], gen}

  defp updates(gen, _session, %{"sessionUpdate" => "available_commands_update"} = update) do
    commands =
      for command <- List.wrap(update["availableCommands"]) do
        if is_map(command) and not match?(%{"input" => %{"type" => "text"}}, command),
          do: Map.put(command, "input", nil),
          else: command
      end

    {[Map.put(update, "availableCommands", commands)], gen}
  end

  defp updates(gen, session, %{"sessionUpdate" => kind, "messageId" => id} = update)
       when kind in ["agent_message_chunk", "agent_thought_chunk"] do
    key = {session, String.replace_suffix(kind, "_chunk", ""), id}
    {[update], put_in(gen.said[key], more(gen.said[key], text(update["content"])))}
  end

  # A message sent whole: what its chunks have not said yet. One that says something else
  # than they did is left as they said it.
  defp updates(
         gen,
         session,
         %{"sessionUpdate" => kind, "messageId" => id, "content" => [_ | _] = blocks} = update
       )
       when kind in ["agent_message", "agent_thought"] do
    key = {session, kind, id}
    {size, _} = said = gen.said[key] || {0, 0}
    whole = Enum.map_join(blocks, &text/1)
    before = binary_part(whole, 0, min(size, byte_size(whole)))

    cond do
      size == 0 ->
        {Enum.map(blocks, &chunk(update, &1)), put_in(gen.said[key], more(nil, whole))}

      byte_size(whole) > size and more(nil, before) == said ->
        rest = binary_part(whole, size, byte_size(whole) - size)

        {[chunk(update, %{"type" => "text", "text" => rest})],
         put_in(gen.said[key], more(said, rest))}

      true ->
        {[], gen}
    end
  end

  # One that says nothing, or that no chunks can be of.
  defp updates(gen, _session, %{"sessionUpdate" => kind} = update)
       when kind in ["agent_message", "agent_thought"] do
    {for(%{} = block <- List.wrap(update["content"]), do: chunk(update, block)), gen}
  end

  # One more piece of what a tool call shows. An ended call shows what its end said.
  defp updates(
         gen,
         session,
         %{"sessionUpdate" => "tool_call_content_chunk", "content" => %{} = piece} = update
       ) do
    key = {session, update["toolCallId"]}

    case tools(gen)[key] do
      :ended ->
        {[], gen}

      shown ->
        content = newest((shown || []) ++ [piece])
        whole = %{update | "sessionUpdate" => "tool_call_update", "content" => content}
        {[whole], tools(gen, key, content)}
    end
  end

  # What a call shows is replaced by an update that says it, and stays with one that does
  # not: an end without any ends the call with the pieces it sent.
  defp updates(gen, session, %{"sessionUpdate" => kind, "toolCallId" => id} = update)
       when kind in ["tool_call", "tool_call_update"] do
    update = cleared(update)
    key = {session, id}
    shown = tools(gen)[key]

    cond do
      update["status"] in @ended and is_list(shown) and not is_map_key(update, "content") ->
        {[Map.put(update, "content", shown)], tools(gen, key, :ended)}

      update["status"] in @ended ->
        {[update], tools(gen, key, :ended)}

      is_map_key(update, "content") ->
        {[update], tools(gen, key, update["content"] |> List.wrap() |> newest())}

      true ->
        {[update], gen}
    end
  end

  defp updates(gen, _session, update), do: {[update], gen}

  # Content that is cleared is said to be empty too: an end without any would bring back
  # what the call showed.
  defp cleared(update) do
    case Enum.filter(@clearable, &(Map.fetch(update, &1) == {:ok, nil})) do
      [] ->
        update

      fields ->
        update = update |> Map.drop(fields) |> Map.put(:cleared, fields)
        if "content" in fields, do: Map.put(update, "content", []), else: update
    end
  end

  defp chunk(%{"sessionUpdate" => kind} = message, block),
    do: %{message | "sessionUpdate" => kind <> "_chunk", "content" => block}

  defp tools(gen), do: Map.get(gen, :tools, %{})
  defp tools(gen, key, shown), do: Map.put(gen, :tools, Map.put(tools(gen), key, shown))

  # The newest pieces, up to what the thread keeps of an output, and always the last one.
  defp newest(content) do
    content
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn piece, {kept, size} ->
      size = size + :erlang.external_size(piece)

      if kept == [] or size <= CommandTail.kept(),
        do: {:cont, {[piece | kept], size}},
        else: {:halt, {kept, size}}
    end)
    |> elem(0)
  end

  defp text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp text(_block), do: ""

  defp more(nil, text), do: more({0, 0}, text)
  defp more({size, sum}, text), do: {size + byte_size(text), :erlang.crc32(sum, text)}

  # The end of the session's prompt. One not acknowledged yet is answered once it is,
  # with the first end it was given.
  defp idle(gen, session, %{"sessionUpdate" => "state_update", "state" => "idle"} = update) do
    ended =
      case PromptErrors.idle(update) do
        nil ->
          kept = update |> Map.take(["usage", "_meta"]) |> Map.reject(fn {_, v} -> v == nil end)
          {:ok, Map.put(kept, "stopReason", update["stopReason"] || "end_turn")}

        error ->
          {:error, error}
      end

    case gen.prompts[session] do
      {id, true, _} -> {{id, ended}, forget(gen, session)}
      {id, false, nil} -> {nil, put_in(gen.prompts[session], {id, false, ended})}
      _none_or_ended -> {nil, gen}
    end
  end

  defp idle(gen, _session, _update), do: {nil, gen}

  defp forget(gen, session) do
    said = Map.reject(gen.said, fn {{of, _, _}, _} -> of == session end)
    tools = Map.reject(tools(gen), fn {{of, _}, _} -> of == session end)

    gen
    |> Map.merge(%{prompts: Map.delete(gen.prompts, session), said: said})
    |> Map.put(:tools, tools)
  end

  # The tool call a permission request is about, which the second generation may leave out.
  defp asked_of(_id, %{"subject" => %{"type" => "tool_call", "toolCall" => %{} = call}}), do: call

  defp asked_of(id, params) do
    subject = map(params["subject"])
    command = subject["type"] == "command"
    call = if command and is_binary(subject["toolCallId"]), do: subject["toolCallId"], else: id
    kind = if command, do: "execute", else: "other"
    %{"toolCallId" => to_string(call), "title" => params["title"], "kind" => kind}
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, false, _key, _value), do: map
end

defmodule HalC2.Acp.OpenCode do
  @moduledoc """
  The HTTP API of the server OpenCode 1's `opencode acp --port` runs beside its ACP
  stdio, for what ACP has no call for (`OpenCodeAdapterV2`): forking a session at a user message, which
  is how a thread rewinds and how a forked thread starts, reading the session's
  messages, whose ids name those cut points, titling the session with the thread's
  name, and answering what a subagent asks permission for (`HalC2.Acp.OpenCode.Asks`).
  The server listens on loopback and takes the `opencode` user with a password made for
  the process.

  OpenCode's fork keeps the messages before the one it is given (exclusive) and gives
  the copies new ids, in order.

  OpenCode 2 has no such server and refuses to start when asked for one, so a program is
  asked (`serve/2`) unless it is known not to have one. What is known is kept per
  command: from the version it last said (`learn/2`), and from its death when it was
  asked (`refused?/1`). A program updated since, or a wrapper that starts either, is
  found out by its next start.
  """

  @timeout 30_000

  # The command this process last started asking for a server, until it is known how that
  # went (`learn/2`, `refused?/1`).
  @asked {__MODULE__, :asked}

  # How OpenCode 1 names a configuration it cannot start with (its `FormatError`).
  @misconfigured ~r/Configuration is invalid|Config file at .+ is not valid JSON/

  @type server :: %{
          required(:url) => String.t(),
          required(:password) => String.t(),
          optional(:timeout) => pos_integer
        }

  @doc """
  `command` and `env` with a server of their own, and how to reach it; as they are, and
  nil, for a command known to have none (OpenCode 2).
  """
  @spec serve([String.t()], [{String.t(), String.t()}]) ::
          {[String.t()], [{String.t(), String.t()}], server | nil}
  def serve(command, env) do
    if serves?(command) == false do
      Process.delete(@asked)
      {command, env, nil}
    else
      Process.put(@asked, command)
      ask(command, env)
    end
  end

  @doc "Whether the program `command` starts has a server; nil when that is not known."
  @spec serves?([String.t()]) :: boolean | nil
  def serves?(command), do: :persistent_term.get({__MODULE__, command}, nil)

  @doc """
  Keeps what `version`, as the program this process started with `command` says it,
  tells of its server, and returns it (`serves?/1`). A version that is no release's
  (`0.0.0-dev`, "local") tells nothing.
  """
  @spec learn([String.t()], term) :: boolean | nil
  def learn(command, version) do
    # The command as it was before it was given a server, should `command` have one.
    command = Process.delete(@asked) || command

    case major(version) do
      nil -> nil
      major -> keep(command, major == 1)
    end
  end

  @doc "The major of a release's `version`; nil for one that is no release's (see `learn/2`)."
  @spec major(term) :: pos_integer | nil
  def major(version) do
    case is_binary(version) && Regex.run(~r/^\s*v?([1-9]\d*)\./, version) do
      [_, major] -> String.to_integer(major)
      _ -> nil
    end
  end

  @doc """
  Whether a session update carries text OpenCode keeps from the user: text it generated
  for its model (its `synthetic`), or text it ignores. Both versions mark it, in their
  `content.ts`, with an audience of one: `["assistant"]` for the first and `["user"]` for
  the second, which elsewhere in ACP would mean the opposite.
  """
  @spec hidden?(map) :: boolean
  def hidden?(%{"content" => %{"annotations" => %{"audience" => [audience]}}}),
    do: audience in ["assistant", "user"]

  def hidden?(_update), do: false

  @doc """
  The goal a session update tells of, as a provider thread keeps it
  (`OrchestrationV2ProviderThreadGoal`), or nil inside the tuple for one that was cleared.
  `:error` for an update that says nothing of a goal. Only OpenCode 2 reports its goals.
  """
  @spec goal(map) :: {:ok, map | nil} | :error
  def goal(%{"sessionUpdate" => "session_info_update", "_meta" => %{"opencode/goal" => goal}}) do
    case goal do
      nil ->
        {:ok, nil}

      %{"objective" => objective, "status" => status} when is_binary(objective) ->
        status = if status in ~w(active complete), do: status, else: "paused"
        {:ok, %{"objective" => objective, "status" => status}}

      _ ->
        :error
    end
  end

  def goal(_update), do: :error

  @doc """
  A turn's token usage (`TurnTokenUsage` in the contracts, less `hasSubagents`) from the
  `usage` of the prompt's reply, by the OpenCode `major` that replied and how the turn
  ended. OpenCode 2 adds up every step that ended, so a completed turn's is complete and
  another's lacks the step it was in. OpenCode 1 reports its last message only, which is
  part of a turn that used tools. Either reports none for a turn no step of which counted.
  Both leave the cache out of the input and the reasoning out of the output.
  """
  @spec turn_usage(term, pos_integer | nil, String.t()) :: map
  def turn_usage(%{"inputTokens" => input, "outputTokens" => output} = usage, major, status)
      when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    count = &if(is_integer(usage[&1]) and usage[&1] >= 0, do: usage[&1], else: 0)
    {read, written} = {count.("cachedReadTokens"), count.("cachedWriteTokens")}

    %{
      "usageScope" => "main_agent",
      "usageStatus" => if(major == 2 and status == "completed", do: "complete", else: "partial"),
      "inputTokens" => input + read + written,
      "cachedInputTokens" => read,
      "cacheCreationTokens" => written,
      "outputTokens" => output + count.("thoughtTokens"),
      "reasoningTokens" => count.("thoughtTokens")
    }
  end

  def turn_usage(_usage, _major, _status),
    do: %{"usageScope" => "main_agent", "usageStatus" => "unavailable"}

  @doc """
  Whether the program this process started died, with `reason`, of being asked for a
  server (`serve/2`), as far as can be told, so that it is to be started again without.
  Its words need not say so, as a wrapper may hide them, but they may name something else
  it died of: OpenCode 1's configuration, which no start without a server mends. From then
  on its command is known to have no server, until it says a version that does.
  """
  @spec refused?(term) :: boolean
  def refused?(reason) do
    command = Process.delete(@asked)
    said = HalC2.ProviderCli.died(reason)
    refused? = command != nil and said != nil and not (said =~ @misconfigured)
    if refused?, do: keep(command, false)
    refused?
  end

  @doc """
  Whether the program this process started died, with `reason`, of finding its database
  locked by another OpenCode. It has opened no session then, so it is safe to start again,
  and it says nothing of the program or its server.

  Only OpenCode 1 says so: it opens the database itself before it answers `initialize`, and
  prints SQLite's error as it exits. OpenCode 2's is opened by the server its `acp` starts,
  whose error output it drops: that `acp` fails with "Standalone server exited before
  reporting readiness" whatever the cause, which is not tried again.
  """
  @spec locked?(term) :: boolean
  def locked?(reason) do
    locked? = (HalC2.ProviderCli.died(reason) || "") =~ ~r/SQLITE_BUSY|database is locked/i
    if locked?, do: Process.delete(@asked)
    locked?
  end

  # Written only when it changes: a persistent term's change is paid by every process.
  defp keep(command, serves?) do
    if serves?(command) != serves?,
      do: HalC2.PersistentTerm.put({__MODULE__, command}, serves?)

    serves?
  end

  defp ask(command, env) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    password = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    {command ++ ["--port", "#{port}", "--hostname", "127.0.0.1"],
     [{"OPENCODE_SERVER_USERNAME", "opencode"}, {"OPENCODE_SERVER_PASSWORD", password} | env],
     %{url: "http://127.0.0.1:#{port}", password: password}}
  end

  @doc """
  What a turn needs before instance `turn.ids.driver` is started for it, when that is an
  OpenCode: something to say (`says?/1`), unless it only goes on with a stopped turn, and a
  model it could have. OpenCode names each model by its provider; none, or the default,
  leaves the choice to it.
  """
  @spec check_turn(map) :: :ok | {:error, String.t()}
  def check_turn(turn) do
    model = Map.get(turn, :model)

    cond do
      HalC2.Acp.driver(turn.ids.driver) != "opencode" ->
        :ok

      not says?(turn) and not HalC2.Orchestration.Handoff.bare_resume?(turn) ->
        {:error, "OpenCode turns require text or at least one valid attachment"}

      model in [nil, "", "default"] or model =~ ~r{^[^/]+/.} ->
        :ok

      true ->
        {:error, "OpenCode model '#{model}' must use provider/model format"}
    end
  end

  @doc "Whether `message` gives OpenCode anything: text, or a file the MC still has."
  @spec says?(map) :: boolean
  def says?(message) do
    said = if HalC2.ComposerContext.wordless?(message.text), do: "", else: message.text
    text = HalC2.Attachments.prompt_text(said, Map.get(message, :attachments, []))
    String.trim(text) != ""
  end

  @doc "The session's messages (`limit`: the newest that many), oldest first."
  @spec messages(server, String.t(), pos_integer | nil) :: {:ok, [map]} | {:error, String.t()}
  def messages(server, session, limit \\ nil) do
    query = if limit, do: "?limit=#{limit}", else: ""

    case request(server, :get, "/session/#{session}/message#{query}", nil) do
      {:ok, 200, list} when is_list(list) -> {:ok, list}
      other -> {:error, failure("read the session", other)}
    end
  end

  @doc "The id of the session's newest message: nil for an empty session."
  @spec leaf(server, String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def leaf(server, session) do
    with {:ok, list} <- messages(server, session, 1),
         do: {:ok, list |> List.last() |> then(&(&1 && id(&1)))}
  end

  @doc """
  The first user message after `leaf` (the newest message before the turn began, nil
  when the session was empty): the turn's own message, whatever was steered in after it.
  It is looked for in the newest 100 messages, then in the whole session; given `:recent`,
  only in that many of the newest. With no `leaf`, as many messages as were asked for may
  start after the turn's own, at one steered in, so they do not say. A read gets
  `:timeout` ms.
  """
  @spec turn_message(server, String.t(), String.t() | nil, map) :: String.t() | nil
  def turn_message(server, session, leaf, opts \\ %{}) do
    server = Map.merge(server, Map.take(opts, [:timeout]))
    limit = opts[:recent] || 100

    recent =
      with {:ok, list} <- messages(server, session, limit) do
        if leaf == nil and length(list) >= limit, do: :missing, else: after_leaf(list, leaf)
      end

    found =
      case recent do
        :missing when not is_map_key(opts, :recent) ->
          with {:ok, list} <- messages(server, session), do: after_leaf(list, leaf)

        other ->
          other
      end

    case found do
      list when is_list(list) ->
        Enum.find_value(list, &(get_in(&1, ["info", "role"]) == "user" && id(&1)))

      _ ->
        nil
    end
  end

  defp after_leaf(list, nil), do: list

  defp after_leaf(list, leaf) do
    case Enum.split_while(list, &(id(&1) != leaf)) do
      {_, [_ | rest]} -> rest
      {_, []} -> :missing
    end
  end

  @doc """
  Forks `session` before the message `before` (all of it for nil): the fork's id and
  each kept message's new id by its old one. What the server drops or fails at is asked
  once more. A session it no longer has is an error `gone?/2` tells from the others.
  """
  @spec fork(server, String.t(), String.t() | nil) ::
          {:ok, String.t(), %{String.t() => String.t()}} | {:error, String.t()}
  def fork(server, session, before) do
    server = Map.put(server, :retry, true)

    with {:ok, source} <- messages(server, session),
         {:ok, kept} <- kept(source, before),
         {:ok, fork} <- fork_session(server, session, before),
         {:ok, copied} <- messages(server, fork) do
      if length(copied) == length(kept),
        do: {:ok, fork, Map.new(Enum.zip(Enum.map(kept, &id/1), Enum.map(copied, &id/1)))},
        else: {:error, "OpenCode did not preserve the requested rewind boundary."}
    end
  end

  @doc "Whether the server says it has no `session`. One that says nothing does not."
  @spec gone?(server, String.t()) :: boolean
  def gone?(server, session),
    do: match?({:ok, 404, _}, request(server, :get, "/session/#{session}", nil))

  @doc "Titles `session`, so OpenCode does not name it itself."
  @spec retitle(server, String.t(), String.t()) :: :ok | {:error, String.t()}
  def retitle(server, session, title) do
    case request(server, :patch, "/session/#{session}", %{"title" => title}) do
      {:ok, 200, _} -> :ok
      other -> {:error, failure("title the session", other)}
    end
  end

  @doc """
  Deletes `session`: over ACP only OpenCode 2 can. It fails for an agent without a
  server (`serve/2`).
  """
  @spec delete(server | nil, String.t()) :: :ok | {:error, String.t()}
  def delete(nil, _session),
    do: {:error, "OpenCode could not delete the session: it has no server."}

  def delete(server, session) do
    case request(server, :delete, "/session/#{session}", nil) do
      {:ok, 200, _} -> :ok
      other -> {:error, failure("delete the session", other)}
    end
  end

  @doc "The folder `session` runs in, whichever one the agent was started or resumed in."
  @spec folder(server, String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def folder(server, session) do
    case request(server, :get, "/session/#{session}", nil) do
      {:ok, 200, %{"directory" => folder}} when is_binary(folder) -> {:ok, folder}
      other -> {:error, failure("read the session", other)}
    end
  end

  @doc """
  The sessions of `folder` that work now. nil from a release that does not list them.
  """
  @spec busy(server, String.t()) :: {:ok, [String.t()] | nil} | {:error, String.t()}
  def busy(server, folder) do
    case request(server, :get, "/session/status", nil, [within(folder)]) do
      {:ok, 200, %{} = statuses} ->
        {:ok, for({session, %{"type" => type}} <- statuses, type != "idle", do: session)}

      {:ok, 404, _body} ->
        {:ok, nil}

      other ->
        {:error, failure("list the working sessions", other)}
    end
  end

  @doc """
  What the session said last: the id and the text of its newest message, nil unless that is
  the agent's.
  """
  @spec last_said(server, String.t()) ::
          {:ok, %{id: String.t(), text: String.t()} | nil} | {:error, String.t()}
  def last_said(server, session) do
    with {:ok, list} <- messages(server, session, 1) do
      case List.last(list) do
        %{"info" => %{"role" => "assistant", "id" => id}, "parts" => parts} ->
          {:ok, %{id: id, text: for(%{"type" => "text", "text" => t} <- parts, into: "", do: t)}}

        _ ->
          {:ok, nil}
      end
    end
  end

  @doc "The permission asks waiting for an answer in `folder`, whatever their session."
  @spec asks(server, String.t()) :: {:ok, [map]} | {:error, String.t()}
  def asks(server, folder) do
    case request(server, :get, "/permission", nil, [within(folder)]) do
      {:ok, 200, asks} when is_list(asks) -> {:ok, asks}
      other -> {:error, failure("list the permission requests", other)}
    end
  end

  @doc """
  Refuses the ask `id` of a session in `folder`, telling its agent `message`. `:gone` for
  an ask that no longer waits.
  """
  @spec refuse(server, String.t(), String.t(), String.t()) :: :ok | :gone | {:error, String.t()}
  def refuse(server, folder, id, message),
    do: reply(server, folder, id, %{"reply" => "reject", "message" => message}, "refuse")

  @doc """
  Grants the ask `id` of a session in `folder` this one time: OpenCode asks again the next
  time. `:gone` for an ask that no longer waits.
  """
  @spec grant(server, String.t(), String.t()) :: :ok | :gone | {:error, String.t()}
  def grant(server, folder, id), do: reply(server, folder, id, %{"reply" => "once"}, "grant")

  defp reply(server, folder, id, body, verb) do
    path = "/permission/#{encode(id)}/reply"

    case request(server, :post, path, body, [within(folder)]) do
      {:ok, 200, _} -> :ok
      {:ok, 404, _} -> :gone
      other -> {:error, failure("#{verb} the permission request", other)}
    end
  end

  @typedoc "An open event stream: its connection, and whether it was answered yet."
  @type stream :: {Mint.HTTP.t(), :asked | :open}

  @doc """
  Opens the stream of the server's events (server-sent) in `folder`. What the calling
  process then receives of it is read with `heard/2`.
  """
  @spec listen(server, String.t()) :: {:ok, stream} | {:error, String.t()}
  def listen(server, folder) do
    uri = URI.parse(server.url)
    headers = [{"accept", "text/event-stream"}, authorization(server), within(folder)]

    with {:ok, conn} <-
           Mint.HTTP.connect(:http, uri.host, uri.port,
             protocols: [:http1],
             transport_opts: [timeout: 5_000]
           ),
         {:ok, conn, _ref} <- Mint.HTTP.request(conn, "GET", "/event", headers, nil) do
      {:ok, {conn, :asked}}
    else
      {:error, reason} -> {:error, unheard(reason)}
      {:error, _conn, reason} -> {:error, unheard(reason)}
    end
  end

  @doc """
  What a socket's `message` carries of `stream`: its data, "" for a message of another
  one, or `:ended` once an answered stream is over.
  """
  @spec heard(stream, term) :: {:ok, stream, binary} | :ended | {:error, String.t()}
  def heard({conn, phase} = stream, message) do
    case Mint.HTTP.stream(conn, message) do
      :unknown ->
        {:ok, stream, ""}

      {:ok, conn, responses} ->
        phase = if List.keymember?(responses, :status, 0), do: :open, else: phase

        case List.keyfind(responses, :status, 0) do
          {:status, _, status} when status != 200 ->
            {:error, failure("follow its events", {:ok, status, nil})}

          _ ->
            if List.keymember?(responses, :done, 0),
              do: :ended,
              else: {:ok, {conn, phase}, for({:data, _, data} <- responses, into: "", do: data)}
        end

      {:error, _conn, _reason, _responses} when phase == :open ->
        :ended

      {:error, _conn, reason, _responses} ->
        {:error, unheard(reason)}
    end
  end

  @doc "Closes `stream`."
  @spec hang_up(stream) :: :ok
  def hang_up({conn, _phase}) do
    Mint.HTTP.close(conn)
    :ok
  end

  defp unheard(reason), do: failure("follow its events", {:error, reason})

  @doc """
  `env` with OpenCode's own switch that leaves out the project's configuration, for an
  untrusted checkout. It comes after the project's variables, so the checkout cannot turn
  its configuration back on.
  """
  @spec without_project_config([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def without_project_config(env) do
    Enum.reject(env, &(elem(&1, 0) == "OPENCODE_DISABLE_PROJECT_CONFIG")) ++
      [{"OPENCODE_DISABLE_PROJECT_CONFIG", "1"}]
  end

  @writer "hal-c2-writer"

  @doc """
  `env` for a run that may use no tool and that nobody can answer, such as one that writes a
  title. OpenCode runs most tools without asking, so refusing what it asks is not enough:
  the run gets an agent of its own that is denied them all. An agent's own rules come after
  every other, so none in the user's configuration opens one again. The rest of an
  `OPENCODE_CONFIG_CONTENT` in `env`, or else the MC's own, is kept.
  """
  @spec without_tools([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def without_tools(env) do
    {own, env} = Enum.split_with(env, &(elem(&1, 0) == "OPENCODE_CONFIG_CONTENT"))

    content =
      case List.last(own) do
        {_name, value} -> value
        nil -> System.get_env("OPENCODE_CONFIG_CONTENT")
      end

    config =
      case JSON.decode(content || "") do
        {:ok, %{} = config} -> config
        _ -> %{}
      end

    agents = if is_map(config["agent"]), do: config["agent"], else: %{}
    writer = %{"mode" => "primary", "permission" => %{"*" => "deny"}}

    config =
      Map.merge(config, %{
        "agent" => Map.put(agents, @writer, writer),
        "default_agent" => @writer
      })

    env ++ [{"OPENCODE_CONFIG_CONTENT", JSON.encode!(config)}]
  end

  defp kept(source, nil), do: {:ok, source}

  defp kept(source, before) do
    case Enum.split_while(source, &(id(&1) != before)) do
      {kept, [_ | _]} -> {:ok, kept}
      {_, []} -> {:error, "The OpenCode rewind boundary is no longer available."}
    end
  end

  defp fork_session(server, session, before) do
    body = if before, do: %{"messageID" => before}, else: %{}

    case request(server, :post, "/session/#{session}/fork", body) do
      {:ok, 200, %{"id" => id}} when is_binary(id) -> {:ok, id}
      other -> {:error, failure("fork the session", other)}
    end
  end

  defp id(message), do: get_in(message, ["info", "id"])

  defp failure(action, {:ok, status, body}) do
    detail =
      case body do
        %{"data" => %{"message" => message}} when is_binary(message) -> ": #{message}"
        %{"message" => message} when is_binary(message) -> ": #{message}"
        _ -> ""
      end

    "OpenCode could not #{action} (HTTP #{status})#{detail}"
  end

  defp failure(action, {:error, reason}),
    do: "OpenCode could not #{action}: #{HalC2.ProviderEnding.words(reason)}"

  # The folder a request is about, as OpenCode's own client names it.
  defp within(folder), do: {"x-opencode-directory", encode(folder)}

  defp encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  defp authorization(server),
    do: {"authorization", "Basic " <> Base.encode64("opencode:#{server.password}")}

  defp request(server, method, path, body, headers \\ [])

  # A fork's (`fork/3`): one that got no answer, or a failure of the server's own, is made
  # again. One that ran out of time is not: it would take as long again.
  defp request(%{retry: true} = server, method, path, body, headers) do
    server = Map.delete(server, :retry)

    case request(server, method, path, body, headers) do
      {:ok, status, _body} when status >= 500 -> request(server, method, path, body, headers)
      {:error, reason} when reason != :timeout -> request(server, method, path, body, headers)
      answer -> answer
    end
  end

  defp request(server, method, path, body, headers) do
    headers =
      for {name, value} <- [authorization(server) | headers],
          do: {to_charlist(name), to_charlist(value)}

    url = to_charlist(server.url <> path)
    timeout = Map.get(server, :timeout, @timeout)

    request =
      case method do
        method when method in [:get, :delete] -> {url, headers}
        _ -> {url, headers, ~c"application/json", JSON.encode!(body || %{})}
      end

    case :httpc.request(method, request, [timeout: timeout, connect_timeout: min(timeout, 5_000)],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, body}} ->
        {:ok, status,
         case JSON.decode(body) do
           {:ok, json} -> json
           _ -> nil
         end}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

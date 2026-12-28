defmodule HalC2.Mcp.Tools.Secrets do
  @moduledoc """
  The MCP tool an agent gets a secret with (`HalC2.Mcp.Tools`): a login, token, PIN or
  code only the user can give, one per call. The user enters it on a card in the thread
  (`HalC2.Orchestration.SecretRequests`), or already pasted it, and the agent gets the
  path of a private file its commands can read (`HalC2.SecretFiles`), never the value.

  A one-use reference in place of a file is not offered: nothing takes one yet.
  """

  require Logger

  alias HalC2.Orchestration.SecretRequests

  @tools ~w(request_secret)
  @max_label 80
  @max_reason 500
  @max_url 2048
  # As long as the caller's provider lets a tool call last.
  @wait_ms :timer.hours(1)
  # Watching the thread says when the card closes; this catches a watch that was lost.
  @look_ms 5_000

  def tools, do: @tools

  @doc "Runs the tool in the calling process, waiting for the user when it must."
  def run(name, args, caller), do: HalC2.Pump.run(HalC2.Mcp.Tools, {:call, name, args, caller})

  @doc "Starts a call, for `HalC2.Pump`: its answer, or what to wait for."
  # A crash is reported with the arguments of the call it happened in, and one may be a
  # secret: nothing that fails here is passed on.
  def begin_request(args, caller) do
    begin(args, caller)
  catch
    kind, _reason ->
      Logger.error("request_secret failed (#{kind})")
      {:done, {:error, "internal_error", "The secret could not be asked for. Try again."}}
  end

  defp begin(args, %{row: me} = caller) do
    with :ok <- readable(me),
         {:ok, wanted} <- wanted(args),
         {:ok, pasted} <- pasted(args[HalC2.SecretInput.argument()]) do
      if pasted, do: {:done, keep(pasted)}, else: ask(me["id"], wanted, caller)
    else
      {:error, message} -> {:done, refused(message)}
    end
  end

  # A sandboxed agent's commands see none of the MC's own folders, and opening this one to
  # them would show each the files of every thread.
  defp readable(me) do
    if contained?(me),
      do:
        {:error,
         "This agent runs in a sandbox, whose commands cannot read a private file. " <>
           "Tell the user to run the step that needs the secret in a terminal."},
      else: :ok
  end

  # A session stays in the sandbox it started in, whatever the project's setting says
  # since; the setting speaks for one that started before the MC did.
  @doc "Whether the agent of thread row `me` runs in a sandbox."
  def contained?(%{"plugin" => %{"sandboxed" => true}}), do: true

  def contained?(me) do
    case HalC2.AgentSandbox.Proxy.session(me["id"]) do
      :off ->
        false

      nil ->
        settings = HalC2.Settings.for_project(me["projectId"])
        HalC2.AgentSandbox.tier(settings["agentSandbox"]) != "off"

      _key ->
        true
    end
  end

  # The schema bounds these too, but does not check their types.
  defp wanted(args) do
    label = args["label"]
    reason = args["reason"]
    url = args["signInUrl"]

    cond do
      args["delivery"] not in [nil, "file"] ->
        {:error, "A secret is delivered as a file: leave delivery out, or pass \"file\"."}

      not line?(label, @max_label) ->
        {:error,
         "label must name one value in one line of at most #{@max_label} characters. " <>
           "Ask for each value with a call of its own."}

      not text?(reason, @max_reason) ->
        {:error, "reason must say in at most #{@max_reason} characters what the value is for."}

      url != nil and not web_address?(url) ->
        {:error, "signInUrl must be an http or https address."}

      true ->
        {:ok,
         %{"delivery" => "file", "label" => String.trim(label), "reason" => String.trim(reason)}
         |> then(&if(url, do: Map.put(&1, "signInUrl", url), else: &1))}
    end
  end

  defp text?(text, max),
    do: is_binary(text) and String.trim(text) != "" and String.length(text) <= max

  defp line?(text, max), do: text?(text, max) and not String.contains?(text, ["\n", "\r"])

  defp web_address?(url) do
    with true <- is_binary(url) and byte_size(url) <= @max_url,
         {:ok, %URI{scheme: scheme, host: host}} <- URI.new(url),
         do: scheme in ["http", "https"] and host not in [nil, ""],
         else: (_ -> false)
  end

  defp pasted(nil), do: {:ok, nil}

  defp pasted(value) do
    cond do
      not is_binary(value) or value == "" ->
        {:error, "pastedSecret must be the one value the user pasted, as text."}

      byte_size(value) > SecretRequests.max_bytes() ->
        {:error, "pastedSecret is longer than 64 KB."}

      true ->
        {:ok, value}
    end
  end

  defp keep(value) do
    case SecretRequests.save(value) do
      {:ok, file} -> saved(%{"path" => file.path, "expiresAt" => file.expires_at})
      {:error, message} -> refused(message)
    end
  end

  defp ask(thread_id, wanted, caller) do
    # Watched before the card is there, so its closing cannot be missed.
    :ok = HalC2.Streams.watch(thread_id, self())
    deadline = now() + HalC2.Mcp.Tools.wait_limit(@wait_ms, caller)

    case SecretRequests.ask(thread_id, wanted) do
      {:waiting, id} -> wait(%{thread_id: thread_id, request_id: id, deadline: deadline})
      status -> ended(thread_id, status)
    end
  catch
    kind, reason ->
      HalC2.Streams.Server.unsubscribe(thread_id, self())
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc "Goes on with a call that waits for its card to close."
  def step_request(%{thread_id: thread_id} = waiting) do
    case SecretRequests.status(thread_id, waiting.request_id) do
      {:waiting, _id} -> wait(waiting)
      status -> ended(thread_id, status)
    end
  catch
    kind, reason ->
      HalC2.Streams.Server.unsubscribe(thread_id, self())
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp wait(waiting) do
    left = waiting.deadline - now()

    if left > 0,
      do: {:receive, %{hal_c2_stream: true}, min(left, @look_ms), waiting},
      else: ended(waiting.thread_id, {:waiting, waiting.request_id})
  end

  defp ended(thread_id, status) do
    HalC2.Streams.Server.unsubscribe(thread_id, self())
    {:done, answer(status)}
  end

  defp answer({:saved, secret}), do: saved(secret)
  defp answer({:error, message}), do: refused(message)

  defp answer({:waiting, _id}) do
    {:ok,
     %{
       "status" => "waiting",
       "message" =>
         "The user has not entered it yet, and the card stays open while your turn runs. " <>
           "Call again with the same arguments to go on waiting."
     }}
  end

  defp answer(:declined) do
    {:ok,
     %{
       "status" => "declined",
       "message" =>
         "The card was closed without a value. Go on without it, or say what you cannot do; " <>
           "never ask for the value in chat."
     }}
  end

  defp saved(secret) do
    {:ok,
     %{
       "status" => "saved",
       "path" => secret["path"],
       "expiresAt" => secret["expiresAt"],
       "message" =>
         "The value is in this file, exactly as entered. Let your commands read it from there; " <>
           "never print it, copy it, or put it on a command line."
     }}
  end

  defp refused(message), do: {:error, "invalid_request", message}

  defp now, do: System.monotonic_time(:millisecond)
end

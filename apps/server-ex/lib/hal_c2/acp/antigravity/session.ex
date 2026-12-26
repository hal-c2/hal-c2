defmodule HalC2.Acp.Antigravity.Session do
  @moduledoc """
  Antigravity's parts of a thread session (`HalC2.Acp.ThreadRuntime`); each is a no-op
  for other agents.

  A session authenticates with the instance's configured method right after
  `initialize`. A Google login that is missing or expired makes the agent print a
  sign-in link instead of answering; a thread never opens that link (sign-in runs
  from Settings, `HalC2.Acp.Antigravity.Auth`), so the turn fails and the instance
  shows as signed out. An opened session records the account's models and gets
  the thread's access mode as an Antigravity mode.
  """

  alias HalC2.Acp.Antigravity
  alias HalC2.JsonRpc.Connection

  @doc "Whether an instance runs Antigravity."
  def antigravity?(instance), do: HalC2.Acp.driver(instance) == "antigravity"

  @doc """
  What a turn needs before its session: `:ok`, or `{:error, message}` for attachments
  Antigravity does not take. A `/logout` alone never gets here: the MC signs the
  instance out itself (`HalC2.Orchestration`).
  """
  def check_turn(turn) do
    attachments = Map.get(turn, :attachments, [])

    cond do
      not antigravity?(turn.ids.driver) ->
        :ok

      String.trim(turn.text || "") == "" and
          Enum.all?(attachments, &pasted_only?/1) ->
        {:error, "A turn requires text or supported attachments."}

      true ->
        Antigravity.check_attachments(attachments)
    end
  end

  defp pasted_only?(attachment),
    do: get_in(attachment, [Access.key(:source), "_tag"]) == "pasted-text"

  # Antigravity reports a spent quota as the turn's whole reply, not as an error.
  @reply_limit 1024
  @quota ~r/\A\s*Usage Limit Reached\s+(You have reached your current quota\b.*?)\s*\z/s
  @reset_in ~r/(\d+)\s+(day|hour|minute|second)s?\b/
  @unit_ms %{"day" => 86_400_000, "hour" => 3_600_000, "minute" => 60_000, "second" => 1000}

  @doc "Keeps the start of an Antigravity turn's reply, where `usage_limit/2` looks."
  def reply(turn, text) do
    if antigravity?(turn.ids.driver) do
      reply = Map.get(turn, :reply, "")
      if byte_size(reply) > @reply_limit, do: turn, else: Map.put(turn, :reply, reply <> text)
    else
      turn
    end
  end

  @doc """
  The `usage_limit` failure of a turn whose whole reply was Antigravity's quota notice,
  resetting after the time it names from `now_ms`; nil for any other reply.
  """
  def usage_limit(turn, now_ms) do
    with reply when is_binary(reply) and byte_size(reply) <= @reply_limit <- turn[:reply],
         [_, message] <- Regex.run(@quota, reply) do
      reset_ms =
        case Regex.run(~r/reset in ([^.]*)/, message) do
          [_, after_] ->
            for [_, n, unit] <- Regex.scan(@reset_in, after_),
                reduce: 0,
                do: (ms -> ms + String.to_integer(n) * @unit_ms[unit])

          nil ->
            0
        end

      %{
        "class" => "usage_limit",
        "message" => message,
        "code" => "quota_exhausted",
        "retryable" => nil,
        "resetAt" => if(reset_ms > 0, do: HalC2.Projection.JS.iso(now_ms + reset_ms))
      }
    else
      _ -> nil
    end
  end

  @doc "The stderr lines a thread's agent connection passes on: Antigravity's sign-in link."
  def stderr_prefix(instance), do: if(antigravity?(instance), do: Antigravity.auth_prefix())

  @doc """
  Authenticates a new connection with the instance's method: `:ok` or `{:error,
  message}`; a runtime that died meanwhile fails with how its connection ended
  (`{:error, :closed}`, or the connection's `"ended"` failure), and its sign-in stands.
  """
  def authenticate(conn, instance) do
    if antigravity?(instance) do
      method = Antigravity.config(instance)["authMethod"]

      task = Task.async(fn -> call_authenticate(conn, method) end)

      case await(conn, task) do
        {:ok, _} ->
          :ok

        :sign_in ->
          Antigravity.drop_account(instance)
          {:error, Antigravity.sign_in_required()}

        {:error, %{"ended" => true}} = ended ->
          ended

        {:error, :closed} = closed ->
          closed

        {:error, _reason} ->
          if Antigravity.browser?(method) do
            Antigravity.drop_account(instance)
            {:error, Antigravity.sign_in_required()}
          else
            {:error, "Antigravity could not authenticate with the configured credentials."}
          end
      end
    else
      :ok
    end
  end

  # A runtime that died before the call reached it stopped its connection already.
  defp call_authenticate(conn, method) do
    Connection.call(conn, "authenticate", %{"methodId" => method}, 60_000)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  defp await(conn, task) do
    prefix = Antigravity.auth_prefix()

    receive do
      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        result

      # A caller that traps exits (`HalC2.Acp.with_agent/5`) is not stopped by the
      # task's link: it stops as it would have.
      {:DOWN, ref, :process, _pid, reason} when ref == task.ref ->
        exit(reason)

      {:json_rpc, ^conn, {:invalid, line}} when is_binary(line) ->
        if String.starts_with?(line, prefix) do
          Task.shutdown(task, :brutal_kill)
          :sign_in
        else
          await(conn, task)
        end
    end
  end

  @doc """
  After a session opens: records the account's `models` and sets the thread's
  access mode (full access is `yolo`, auto-accept edits `auto_edit`).
  """
  def opened(conn, session_id, instance, runtime_mode, models) do
    if antigravity?(instance) do
      Registry.update_value(HalC2.Acp.Registry, self_key(), fn _ -> instance end)

      mode =
        case runtime_mode do
          "full-access" -> "yolo"
          "auto-accept-edits" -> "auto_edit"
          _ -> "default"
        end

      Connection.call(conn, "session/set_mode", %{"sessionId" => session_id, "modeId" => mode})

      account = Antigravity.account(instance)

      if models != [] and
           (account == nil or account["models"] != models or
              :persistent_term.get({HalC2.Acp, instance, :unauthenticated}, false)),
         do: Antigravity.put_account(instance, models)
    end

    :ok
  end

  # The thread id this process is registered under.
  defp self_key do
    [key | _] = Registry.keys(HalC2.Acp.Registry, self())
    key
  end

  @doc "The aliases that mean the account's default model, not a model of their own."
  def default_alias?(model), do: model in [nil, "", "default", "antigravity-default"]

  @doc """
  Checks the thread's model against the models the account's session lists:
  `:ok` or `{:error, message}`.
  """
  def check_model(instance, model, models) do
    slugs = for %{"slug" => slug} <- models || [], do: slug
    {model, _level} = model_and_level(instance, model, models)

    if antigravity?(instance) and is_binary(model) and not default_alias?(model) and
         slugs != [] and model not in slugs,
       do:
         {:error,
          "Antigravity model '#{model}' is unavailable for this Google account. Select an available model."},
       else: :ok
  end

  @levels ~w(minimal low medium high)

  @doc """
  The model and thinking level the thread's `model` asks for: `{model, level | nil}`.
  Antigravity once listed each level of a model as a model of its own
  ("gemini-3.8-flash-low"), and threads were saved with those ids. It now lists the model
  and takes the level as a session option, so an id it no longer lists that is a listed
  model and a level is read as the two. Every other id is a model as it stands.
  """
  def model_and_level(instance, model, models) do
    if antigravity?(instance),
      do: split_level(model, for(%{"slug" => slug} <- models || [], do: slug)),
      else: {model, nil}
  end

  @doc "`model_and_level/3` for an Antigravity model, `offered` the ids the account lists."
  def split_level(model, offered) do
    with true <- is_binary(model) and model not in offered,
         level when level != nil <- Enum.find(@levels, &String.ends_with?(model, "-" <> &1)),
         family = String.replace_suffix(model, "-" <> level, ""),
         true <- family in offered,
         do: {family, level},
         else: (_ -> {model, nil})
  end

  @doc """
  The session option and value that set thinking `level`, among a session's `options`:
  `{id, value}`, or nil when it offers no such level or none is asked for.
  """
  def level_option(options, level) do
    with true <- is_binary(level),
         %{"id" => id} = option <-
           Enum.find(options || [], &(&1["category"] == "thought_level")),
         choices = Enum.flat_map(List.wrap(option["options"]), &(&1["options"] || [&1])),
         %{"value" => value} <- Enum.find(choices, &level?(&1, level)),
         do: {id, value},
         else: (_ -> nil)
  end

  defp level?(choice, level),
    do:
      Enum.any?(
        [choice["value"], choice["name"]],
        &(is_binary(&1) and String.downcase(&1) == level)
      )

  @doc """
  The model a turn on the default alias runs on: HAL-C2's preferred model
  when the account offers it, else the model Antigravity has selected
  (`current`). Nil when there is nothing to ask for.
  """
  def default_model(models, current) do
    preferred = Antigravity.preferred_model()
    slugs = for %{"slug" => slug} <- models || [], do: slug

    if preferred && preferred in slugs, do: preferred, else: current
  end

  @doc "A session's start failure, as the thread shows it."
  def failure(instance, %{"code" => -32000} = reason) do
    if antigravity?(instance) do
      Antigravity.drop_account(instance)
      Antigravity.sign_in_required()
    else
      reason
    end
  end

  def failure(_instance, reason), do: reason
end

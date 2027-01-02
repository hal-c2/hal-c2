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
  alias HalC2.Acp.Antigravity.StartFailure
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

  @doc """
  Whether HAL-C2 applies the thread's access mode to what the instance asks: the `agy`
  CLI, which has no mode that acts without asking.
  """
  def gated?(instance), do: antigravity?(instance) and Antigravity.cli?(instance)

  @doc "Keeps the version a thread's new runtime answered with (`Antigravity.started/2`)."
  def started(instance, init) do
    if antigravity?(instance), do: Antigravity.started(instance, init)
    :ok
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

        {:error, reason} ->
          cond do
            # The runtime could not ask Google: the sign-in stands.
            said = StartFailure.explain(reason) ->
              {:error, said}

            Antigravity.browser?(method) ->
              Antigravity.drop_account(instance)
              {:error, Antigravity.sign_in_required()}

            true ->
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
  access mode (full access is `yolo`, auto-accept edits `auto_edit`). The `agy` CLI has
  neither: it stays in `default`, and the thread answers its approvals by its mode.
  """
  def opened(conn, session_id, instance, runtime_mode, models) do
    if antigravity?(instance) do
      Registry.update_value(HalC2.Acp.Registry, self_key(), fn _ -> instance end)

      mode =
        cond do
          runtime_mode not in ~w(full-access auto-accept-edits) -> "default"
          Antigravity.cli?(instance) -> "default"
          runtime_mode == "full-access" -> "yolo"
          true -> "auto_edit"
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

  # How long reading the models' levels may take together, and one of them.
  @levels_ms 30_000
  defp level_ms, do: Application.get_env(:hal_c2, :antigravity_level_ms, 5_000)

  @doc """
  The models a disposable `session` lists, each with the thinking levels it offers and its
  own default. Antigravity names those of the model a session is on alone, so the session
  goes through them; a model it does not answer for in time is listed without.
  """
  def models(conn, session) do
    models = HalC2.Acp.session_models(session)
    until = System.monotonic_time(:millisecond) + @levels_ms

    if Enum.any?(session["configOptions"] || [], &level_option?/1) do
      {models, _} =
        Enum.map_reduce(models, :go, fn %{"slug" => slug} = model, go ->
          with :go <- go,
               true <- System.monotonic_time(:millisecond) < until,
               {:ok, %{"configOptions" => [_ | _] = options}} <-
                 switch(conn, session["sessionId"], slug) do
            {with_levels(model, options), :go}
          else
            {:error, %{"code" => _}} -> {model, :go}
            {:ok, _} -> {model, :go}
            _ -> {model, :stop}
          end
        end)

      models
    else
      models
    end
  end

  defp switch(conn, session, slug) do
    params = %{"sessionId" => session, "configId" => "model", "value" => slug}
    Connection.call(conn, "session/set_config_option", params, level_ms())
  catch
    :exit, _ -> :stop
  end

  defp with_levels(model, options) do
    with %{"currentValue" => on} <- Enum.find(options, &(&1["id"] == "model")),
         true <- on == model["slug"],
         [levels] <- HalC2.Acp.session_options(Enum.filter(options, &level_option?/1)),
         do: Map.put(model, "capabilities", %{"optionDescriptors" => [levels]}),
         else: (_ -> model)
  end

  defp level_option?(option), do: is_map(option) and option["category"] == "thought_level"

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
           Enum.find(options || [], &level_option?/1),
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
  def failure(instance, reason) do
    cond do
      not antigravity?(instance) ->
        reason

      said = StartFailure.explain(reason) ->
        said

      match?(%{"code" => -32000}, reason) ->
        Antigravity.drop_account(instance)
        Antigravity.sign_in_required()

      true ->
        reason
    end
  end
end

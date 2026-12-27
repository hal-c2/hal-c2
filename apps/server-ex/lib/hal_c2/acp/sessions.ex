defmodule HalC2.Acp.Sessions do
  @moduledoc """
  An ACP agent's own sessions and model providers, managed from a project: the
  `server.*AcpRegistry*` session, provider, and logout RPCs. Each request starts the
  agent in the project's root (`HalC2.Acp.with_agent/5`), makes one call, and stops it.
  The start is contained as the project's threads are, and keeps an untrusted project's
  configuration out; when the sandbox cannot be made, nothing starts and the request
  fails with why. An agent whose sessions are outside the folders its sandbox shows then
  lists none, as its threads there find none.

  Importing a session creates a thread whose provider thread points at the session,
  so the first message resumes or loads it; the history
  stays with the agent. The thread id derives from the instance and session id, so
  importing twice finds the same thread.
  """

  alias HalC2.JsonRpc.Connection
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState}

  @timeout 60_000
  @timed_out "request timed out."

  @doc "`server.listAcpRegistrySessions`: the agent's sessions for a project."
  def list(%{"instanceId" => instance, "projectId" => project_id} = input) do
    params = if is_binary(input["cursor"]), do: %{"cursor" => input["cursor"]}, else: %{}

    with {:ok, root} <- project_root(project_id),
         {:ok, {result, caps}} <-
           call(instance, {project_id, root}, "session/list", Map.put(params, "cwd", root), :list) do
      {:ok,
       %{
         "sessions" =>
           for(
             %{"sessionId" => id, "cwd" => cwd} = session <-
               Enum.take(result["sessions"] || [], 256),
             usable?(id) and folder?(cwd),
             do: session_row(instance, session)
           ),
         "nextCursor" => text(result["nextCursor"], 2048),
         "canLoad" => caps["loadSession"] == true,
         "canResume" => is_map(get_in(caps, ["sessionCapabilities", "resume"])),
         "canDelete" => is_map(get_in(caps, ["sessionCapabilities", "delete"]))
       }}
    end
  end

  # An id that is empty or padded cannot be imported as it was listed. A folder is any
  # that has a name.
  defp usable?(text), do: is_binary(text) and text != "" and String.trim(text) == text
  defp folder?(path), do: is_binary(path) and String.trim(path) != ""

  defp session_row(instance, session) do
    thread_id = thread_id(instance, session["sessionId"])

    %{
      "sessionId" => session["sessionId"],
      "cwd" => session["cwd"],
      "additionalDirectories" =>
        (session["additionalDirectories"] || []) |> Enum.filter(&is_binary/1) |> Enum.take(32),
      "title" => text(session["title"], 1024),
      "updatedAt" => text(session["updatedAt"], 128),
      "importedThreadId" => if(thread?(thread_id), do: thread_id)
    }
  end

  @doc "`server.importAcpRegistrySession`: a thread that continues the session."
  def import(
        %{"instanceId" => instance, "projectId" => project_id, "sessionId" => session_id} = input
      ) do
    thread_id = thread_id(instance, session_id)
    caps = HalC2.Acp.capabilities(instance) || %{}

    cond do
      not HalC2.Acp.agent?(instance) ->
        error("instance_not_found", "#{instance} is not an ACP agent on this MC.")

      match?({:error, _}, project_root(project_id)) ->
        error("project_not_found", "The project is not on this MC.")

      caps != %{} and caps["loadSession"] != true and
          not is_map(get_in(caps, ["sessionCapabilities", "resume"])) ->
        error("session_resume_unsupported", "The ACP agent cannot load or resume sessions.")

      true ->
        write_thread(thread_id, instance, project_id, session_id, input)
    end
  end

  defp write_thread(thread_id, instance, project_id, session_id, input) do
    at = Entities.now()
    provider_thread_id = Entities.provider_thread_id(instance, thread_id)

    thread =
      Entities.thread(
        %{
          "threadId" => thread_id,
          "projectId" => project_id,
          "title" => input["title"] || "Imported ACP session",
          "modelSelection" => %{"instanceId" => instance, "model" => default_model(instance)},
          "runtimeMode" => "approval-required",
          "interactionMode" => "default"
        },
        at
      )

    provider_thread =
      Entities.provider_thread(provider_thread_id, thread_id, nil, nil, at, instance, instance)
      |> Map.merge(%{
        "nativeThreadRef" => Entities.provider_ref(session_id, instance),
        "nativeMetadata" =>
          Map.reject(
            %{
              "itemIdentityVersion" => 2,
              "title" => input["title"],
              "updatedAt" => input["updatedAt"]
            },
            fn {_, v} -> is_nil(v) end
          )
      })

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      if StreamState.get(state, "thread")[thread_id] do
        {[], {:ok, %{"threadId" => thread_id, "imported" => false}}}
      else
        {[
           {"thread", thread_id, Patch.diff(nil, thread)},
           {"provider-thread", provider_thread_id, Patch.diff(nil, provider_thread)}
         ], {:ok, %{"threadId" => thread_id, "imported" => true}}}
      end
    end)
  end

  defp default_model(instance) do
    models = (HalC2.Acp.entry(instance) || %{})["models"] || []
    model = Enum.find(models, & &1["isDefault"]) || List.first(models)
    (model || %{})["slug"] || "default"
  end

  @doc "`server.deleteAcpRegistrySession`: deletes a session that was not imported."
  def delete(%{"instanceId" => instance, "projectId" => project_id, "sessionId" => session_id}) do
    with {:ok, root} <- project_root(project_id) do
      if thread?(thread_id(instance, session_id)) do
        error(
          "session_delete_failed",
          "Delete the imported HAL-C2 thread before deleting its native ACP session."
        )
      else
        with {:ok, _} <-
               call(
                 instance,
                 {project_id, root},
                 "session/delete",
                 %{"sessionId" => session_id},
                 :delete
               ),
             do: {:ok, %{"deleted" => true}}
      end
    end
  end

  @doc "`server.listAcpRegistryProviders`: the model providers the agent can use."
  def providers(%{"instanceId" => instance, "projectId" => project_id}) do
    with {:ok, root} <- project_root(project_id),
         {:ok, {result, _}} <-
           call(instance, {project_id, root}, "providers/list", %{}, :providers_list) do
      {:ok,
       %{
         "providers" =>
           for %{"providerId" => id} = provider <- Enum.take(result["providers"] || [], 64),
               is_binary(id) do
             current = provider["current"]

             %{
               "providerId" => id,
               "supported" =>
                 (provider["supported"] || []) |> Enum.filter(&is_binary/1) |> Enum.take(16),
               "required" => provider["required"] == true,
               "current" =>
                 if(
                   is_map(current) and is_binary(current["apiType"]) and
                     web_address?(current["baseUrl"]),
                   do: Map.take(current, ["apiType", "baseUrl"])
                 )
             }
           end
       }}
    end
  end

  @doc "`server.setAcpRegistryProvider`: points one of the agent's providers at an API."
  def set_provider(%{"instanceId" => instance, "projectId" => project_id} = input) do
    params = Map.take(input, ["providerId", "apiType", "baseUrl", "headers"])

    with :ok <- headers(params["headers"]),
         {:ok, root} <- project_root(project_id),
         {:ok, _} <- call(instance, {project_id, root}, "providers/set", params, :providers_set) do
      HalC2.Acp.forget(instance)
      {:ok, %{"configured" => true}}
    end
  end

  defp web_address?(url) when is_binary(url),
    do:
      match?(
        %URI{scheme: scheme, host: host}
        when scheme in ["http", "https"] and host not in [nil, ""],
        URI.parse(url)
      )

  defp web_address?(_), do: false

  # Headers are a JSON object of strings (the contract's `Record<string, string>`).
  defp headers(nil), do: :ok

  defp headers(headers) when is_map(headers) do
    if Enum.all?(headers, fn {key, value} -> is_binary(key) and is_binary(value) end),
      do: :ok,
      else: headers(false)
  end

  defp headers(_),
    do:
      error(
        "provider_configuration_failed",
        "Headers must be a JSON object with string values."
      )

  @doc "`server.disableAcpRegistryProvider`."
  def disable_provider(%{"instanceId" => instance, "projectId" => project_id} = input) do
    with {:ok, root} <- project_root(project_id),
         {:ok, _} <-
           call(
             instance,
             {project_id, root},
             "providers/disable",
             Map.take(input, ["providerId"]),
             :providers_disable
           ) do
      HalC2.Acp.forget(instance)
      {:ok, %{"disabled" => true}}
    end
  end

  @doc """
  `server.logoutAcpRegistry`: signs the agent out; it is probed again. The instance's
  running threads were working on that sign-in, so their turns end and their sessions
  close; the threads keep their history, and their next message starts the agent again.
  """
  def logout(%{"instanceId" => instance}) do
    result = call(instance, {nil, System.tmp_dir!()}, "logout", %{}, :logout)

    # One that failed on the way may have signed out all the same.
    unless match?({:error, %{"reason" => "logout_unsupported"}}, result),
      do: HalC2.Acp.SignIn.forget_login(instance)

    with {:ok, _} <- result do
      HalC2.Acp.Antigravity.stop_sessions(instance)
      HalC2.Acp.forget(instance)
      HalC2.Settings.notify_providers()
      {:ok, %{"loggedOut" => true}}
    end
  end

  @doc "Whether a failure of these calls (its `message`) is an agent that did not answer in time."
  def timed_out?(%{"message" => message}) when is_binary(message),
    do: String.ends_with?(message, @timed_out)

  def timed_out?(_detail), do: false

  # --- helpers ---------------------------------------------------------------------

  @doc "The thread an imported session becomes."
  def thread_id(instance, session_id) do
    parts = [
      "provider",
      "acpRegistry",
      "provider-instance",
      instance,
      "native-thread",
      session_id
    ]

    Enum.join(["thread" | Enum.map(parts, &encode_part/1)], ":")
  end

  # JavaScript's encodeURIComponent.
  defp encode_part(part), do: URI.encode(part, &(URI.char_unreserved?(&1) or &1 in ~c"!'()*"))

  defp thread?(thread_id) do
    case HalC2.Shell.row(node(), thread_id) do
      {"thread", row} -> row["deletedAt"] == nil
      _ -> false
    end
  end

  defp project_root(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      # Deleted projects leave the shell.
      {"project", %{"workspaceRoot" => root}} when is_binary(root) ->
        {:ok, root}

      _ ->
        error("project_not_found", "The project is not on this MC.")
    end
  end

  # What each operation needs of the agent, and what the user is told when it does not
  # have it, does not answer in time, or fails: `{capability, {unsupported reason,
  # message}, failed reason, what timed out, what could not be done}`. A `nil` message
  # passes on the agent's own.
  @providers ["providers"]
  @no_providers "The ACP agent does not advertise provider configuration."
  @provider_update "Could not update the ACP provider configuration."
  @needs %{
    list:
      {["sessionCapabilities", "list"], {"session_list_unsupported", nil},
       "session_import_failed", "session list", nil},
    delete:
      {["sessionCapabilities", "delete"], {"session_delete_unsupported", nil},
       "session_delete_failed", "session delete", "Could not delete the ACP session."},
    providers_list:
      {@providers, {"providers_unsupported", @no_providers}, "providers_list_failed",
       "provider list", "Could not list ACP providers."},
    providers_set:
      {@providers, {"providers_unsupported", @no_providers}, "provider_configuration_failed",
       "provider configuration", @provider_update},
    providers_disable:
      {@providers, {"providers_unsupported", @no_providers}, "provider_configuration_failed",
       "provider disable", @provider_update},
    logout:
      {["auth", "logout"], {"logout_unsupported", "The ACP agent does not advertise logout."},
       "logout_failed", "logout", nil}
  }

  # Tests shorten the minute with `:acp_session_timeout_ms`.
  defp timeout, do: Application.get_env(:hal_c2, :acp_session_timeout_ms, @timeout)

  # Signing out belongs to no project: it starts in the temp folder, where there is no
  # project's configuration to load.
  defp start_opts(_instance, _place, :logout), do: {:ok, []}

  defp start_opts(instance, {project_id, root}, _op) do
    with {:ok, contain} <- HalC2.AgentSandbox.outside_turn(instance, root, project_id),
         do: {:ok, contain: contain, trusted: HalC2.Projects.trusted?(project_id)}
  end

  # `place` is `{project id, folder}`: the project the user chose, which may lie in a
  # worktree of another one's.
  defp call(instance, {_project_id, cwd} = place, method, params, op) do
    case start_opts(instance, place, op) do
      {:ok, opts} -> call(instance, cwd, method, params, op, opts)
      {:error, reason} -> error(elem(@needs[op], 2), reason)
    end
  end

  defp call(instance, cwd, method, params, op, opts) do
    {path, {unsupported, unsupported_message}, failed, request, could_not} = @needs[op]

    # An agent that dies says why (hal-c2#3362): its exit and last lines are the cause.
    result =
      HalC2.Acp.with_agent(
        instance,
        cwd,
        fn conn, init ->
          caps = init["agentCapabilities"] || %{}

          if is_map(get_in(caps, path)) do
            with {:ok, result} <- call_in_time(conn, method, params),
                 do: {:ok, {result || %{}, caps}}
          else
            {:unsupported, unsupported_message || "The ACP agent does not support #{method}."}
          end
        end,
        nil,
        [last_words: true] ++ opts
      )

    case result do
      {:ok, _} = ok ->
        ok

      {:unsupported, message} ->
        error(unsupported, message)

      :timeout ->
        error(failed, "The ACP #{request} " <> @timed_out)

      {:error, %{"_tag" => _} = detail} ->
        {:error, detail}

      {:error, reason} ->
        case reason_for(reason, failed) do
          ^failed when is_binary(could_not) -> error(failed, could_not, cause(reason))
          tag -> error(tag, message(reason), last_words(reason))
        end
    end
  end

  # The call's reply arrives at a process alias, so one given up on leaves nothing behind.
  # A call that reaches the connection after the agent died fails with how it ended.
  defp call_in_time(conn, method, params) do
    Connection.call(conn, method, params, timeout())
  catch
    :exit, {:timeout, _} -> :timeout
    :exit, reason -> Connection.gone(conn, reason)
  end

  # What the agent said, kept with the failure for the curious, its secrets redacted:
  # its error, or how it ended and the last lines it printed.
  defp cause(%{"stderr" => stderr} = reason) when is_binary(stderr) and stderr != "",
    do: "#{message(reason)}\n#{stderr}" |> HalC2.Acp.Stderr.redact() |> String.slice(0, 1_000)

  defp cause(reason),
    do: reason |> message() |> HalC2.Acp.Stderr.redact() |> String.slice(0, 1_000)

  # The cause of a failure that passes on the agent's own message: only the lines an
  # agent that died printed add to it.
  defp last_words(%{"stderr" => stderr} = reason) when is_binary(stderr) and stderr != "",
    do: cause(reason)

  defp last_words(_reason), do: nil

  # ACP reports a missing sign-in as error -32000.
  defp reason_for(%{"code" => -32000}, _failed), do: "authentication_failed"
  defp reason_for(_reason, failed), do: failed

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(reason), do: HalC2.ProviderEnding.words(reason)

  defp text(value, max) when is_binary(value) and value != "", do: String.slice(value, 0, max)
  defp text(_, _), do: nil

  defp error(reason, message),
    do:
      {:error, %{"_tag" => "AcpRegistryOperationError", "reason" => reason, "message" => message}}

  defp error(reason, message, nil), do: error(reason, message)

  defp error(reason, message, cause),
    do:
      {:error,
       %{
         "_tag" => "AcpRegistryOperationError",
         "reason" => reason,
         "message" => message,
         "cause" => cause
       }}
end

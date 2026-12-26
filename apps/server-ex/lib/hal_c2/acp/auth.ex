defmodule HalC2.Acp.Auth do
  @moduledoc """
  ACP sign-in for `HalC2.ProviderAuth`. Credentials stay in the agent's own store.

  An agent lists its methods in `initialize`: `agent` methods sign in through
  `authenticate`, during which the agent may ask the client to open a URL
  (`elicitation/create`); `terminal` methods run the agent's login command in a
  PTY whose output the client shows and types into; `env_var` methods read
  variables set on the instance, so there is nothing to run. Every method ends by
  opening a session, which only works once the agent is signed in.

  Failures reach clients as fixed messages. One the agent refused, its sign-in or the
  session after it, also names the agent's reason (upstream #30295), redacted as its
  error output is (`HalC2.Acp.Stderr`) and cut to 500 characters, so a proxy's error
  page cannot fill the panel. A reason holding an address or a device code is left
  out of the message altogether; it and what else the agent said goes to the log only.
  Cursor's sidecar is HAL-C2's own and writes its sign-in failures for the user (a free
  plan needs a paid one), so its words are the failure message. An agent that dies
  listing its methods or signing in says how it ended and what it printed (`last_words/2`).
  """

  alias HalC2.JsonRpc.Connection

  require Logger

  @login_timeout 300_000
  @transcript_bytes 16_384

  @doc """
  The instance's sign-in methods as `ProviderAuthMethod`s, asked of the agent once for
  each version of it (`HalC2.Acp.SignIn.methods/2`).
  """
  def methods(instance),
    do: HalC2.Acp.SignIn.methods(instance, fn -> read_methods(instance) end)

  defp read_methods(instance) do
    result =
      HalC2.Acp.with_agent(
        instance,
        System.tmp_dir!(),
        fn _conn, init ->
          {:ok,
           for %{"id" => id, "name" => name} = method <- Enum.take(init["authMethods"] || [], 32),
               is_binary(id) and is_binary(name) and byte_size(id) <= 128 and known?(method) do
             %{
               "id" => id,
               "name" => String.slice(name, 0, 128),
               "description" =>
                 if(is_binary(method["description"]),
                   do: String.slice(method["description"], 0, 1024)
                 ),
               "type" =>
                 case method["type"] do
                   "terminal" -> "terminal"
                   "env_var" -> "credentials"
                   _agent -> "agent"
                 end
             }
           end}
        end,
        nil,
        last_words: true
      )

    case result do
      {:ok, methods} ->
        {:ok, methods}

      {:error, reason} ->
        Logger.warning("#{instance} sign-in methods: #{redacted(instance, reason)}")

        {:error,
         "Could not discover this agent's sign-in methods."
         |> last_words(reason)
         |> HalC2.ProviderSecrets.hide(instance)}
    end
  end

  @doc """
  `fixed`, a sign-in failure the user is shown, then how the agent ended when `reason`
  is its end (`HalC2.Acp.with_agent/5`'s `last_words`): its exit, and the last lines it
  printed as `HalC2.Acp.Stderr.last_words/2` shows them, unless those hold a sign-in
  address or device code. `fixed` alone for any other reason.
  """
  @spec last_words(String.t(), term) :: String.t()
  def last_words(fixed, %{"ended" => true, "message" => ended} = reason) when is_binary(ended) do
    fixed = "#{fixed} #{String.trim_trailing(ended, ".")}."

    if sign_in_secret?(reason["stderr"] || ""),
      do: fixed,
      else: HalC2.Acp.Stderr.last_words(fixed, reason)
  end

  def last_words(fixed, _reason), do: fixed

  # A method without a kind is the agent's own; one of a kind HAL-C2 does not know is
  # not offered at all, rather than run as the agent's own.
  defp known?(method), do: method["type"] in [nil, "agent", "terminal", "env_var"]

  @doc "Runs one sign-in; exits `:normal` on success (see `HalC2.ProviderAuth`)."
  def login(instance, method_id, server, flow_id) do
    cwd = System.tmp_dir!()
    # An agent that dies stops its connection with how it ended and what it printed
    # (`start/4`); trapped, that fails the sign-in in those words rather than ending it.
    Process.flag(:trap_exit, true)

    with {:command, {:ok, command, env}} <- {:command, HalC2.Acp.command(instance)},
         {:ok, conn} <- start(instance, command, env, cwd),
         {:ok, init} <- call(conn, "initialize", HalC2.Acp.initialize_params()) do
      case Enum.find(init["authMethods"] || [], &(&1["id"] == method_id and known?(&1))) do
        nil ->
          HalC2.Acp.SignIn.forget_methods(instance)
          fail("The agent no longer advertises this sign-in method.")

        %{"type" => "terminal"} = method ->
          Connection.stop(conn)
          terminal(command, env, method, cwd, server, flow_id)

          with {:ok, conn} <- start(instance, command, env, cwd),
               {:ok, _} <- call(conn, "initialize", HalC2.Acp.initialize_params()) do
            verify(conn, cwd, server, flow_id, instance)
          else
            {:error, reason} ->
              fail(instance, "Could not initialize the selected ACP agent.", reason)
          end

        %{"type" => "env_var"} ->
          verify(conn, cwd, server, flow_id, instance)

        _agent ->
          authenticate(conn, method_id, server, flow_id, instance)
          verify(conn, cwd, server, flow_id, instance)
      end
    else
      {:command, {:error, reason}} ->
        fail(instance, "Could not prepare the selected ACP agent.", reason)

      {:error, reason} ->
        fail(instance, "Could not initialize the selected ACP agent.", reason)
    end
  end

  @doc """
  The saved login an instance signs in with (`HalC2.ProviderAuth.login_key/1`): the
  agent keeps its own, so every instance of one agent shares it.
  """
  def login_key(instance) do
    case HalC2.Acp.driver(instance) do
      "acpRegistry" ->
        {"provider", "acp:" <> (HalC2.Settings.instance_setting(instance, "agentId") || instance)}

      driver ->
        {"provider", "acp:" <> driver}
    end
  end

  @doc "Signs the instance out through its agent, stopping its sessions (`HalC2.ProviderAuth`)."
  def logout(instance, _session) do
    case HalC2.Acp.Sessions.logout(%{"instanceId" => instance}) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("#{instance} sign-out failed: #{redacted(instance, reason)}")
        {:error, "Could not sign out. Try again."}
    end
  end

  defp start(instance, command, env, cwd) do
    Connection.start_link(
      cmd: command,
      handler: self(),
      cd: cwd,
      env: env,
      dialect: :v2,
      program: HalC2.Acp.program(instance),
      stderr_tail: true
    )
  end

  # An agent that dies as a call is sent stops its connection before the call reaches it.
  defp call(conn, method, params, timeout \\ 30_000) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  # `authenticate` runs off this process, which answers the agent's requests meanwhile.
  defp authenticate(conn, method_id, server, flow_id, instance) do
    task =
      Task.async(fn ->
        call(conn, "authenticate", %{"methodId" => method_id}, @login_timeout)
      end)

    await_authenticate(conn, task, server, flow_id, instance)
  end

  defp await_authenticate(conn, task, server, flow_id, instance) do
    receive do
      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])

        case result do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            refused(instance, "The ACP agent could not complete sign-in.", reason)
        end

      {:json_rpc, ^conn, {:request, id, "elicitation/create", %{"mode" => "url"} = params}} ->
        Connection.respond(conn, id, {:ok, elicit(params, conn, server, flow_id)})
        await_authenticate(conn, task, server, flow_id, instance)

      {:json_rpc, ^conn, {:request, id, "elicitation/create", params}} ->
        Connection.respond(conn, id, HalC2.Acp.UrlAuth.unadvertised(params))
        await_authenticate(conn, task, server, flow_id, instance)

      {:json_rpc, ^conn, {:request, id, method, _params}} ->
        Connection.respond(conn, id, {:error, %{"code" => -32601, "message" => method}})
        await_authenticate(conn, task, server, flow_id, instance)

      {:json_rpc, ^conn, _notification} ->
        await_authenticate(conn, task, server, flow_id, instance)

      # This worker traps exits (`login/4`): a call that timed out, or any exit but the
      # agent's (which its call answers), still ends it as it would have.
      {:DOWN, ref, :process, _pid, reason} when ref == task.ref ->
        exit(reason)

      {:EXIT, from, reason} when from != conn and reason != :normal ->
        exit(reason)
    end
  end

  # The client opens the URL after the user consents; the agent watches for the result.
  defp elicit(
         %{"mode" => "url", "url" => raw, "elicitationId" => id},
         conn,
         server,
         flow_id
       )
       when is_binary(raw) and byte_size(raw) <= 2048 and is_binary(id) and
              byte_size(id) <= 128 do
    with %URI{scheme: scheme, host: host} = url
         when scheme in ["http", "https"] and host not in [nil, ""] <-
           URI.parse(raw),
         id when id != "" <- String.trim(id) do
      ask(URI.to_string(url), id, conn, server, flow_id)
    else
      _ -> %{"action" => "decline"}
    end
  end

  defp elicit(_params, _conn, _server, _flow_id), do: %{"action" => "decline"}

  # Local sign-in pages (http://localhost:…) count as much as hosted ones. An agent that
  # dies meanwhile is declined, and its `authenticate` call says how it ended.
  defp ask(url, id, conn, server, flow_id) do
    interaction = %{"type" => "browser", "id" => id, "url" => url, "requiresConsent" => true}
    send(server, {:auth_interaction, flow_id, interaction, self()})

    receive do
      {:auth_response, %{"type" => "browser", "action" => "accept"}} -> %{"action" => "accept"}
      {:auth_response, %{"type" => "browser"}} -> %{"action" => "decline"}
      {:EXIT, ^conn, _reason} -> %{"action" => "decline"}
      {:EXIT, _from, reason} when reason != :normal -> exit(reason)
    end
  end

  # The agent's login command, in a PTY the client sees and types into.
  defp terminal(command, env, method, cwd, server, flow_id) do
    {argv, env} = terminal_command(command, env, method)

    # Linked, so a cancelled sign-in (this worker killed) takes the command down too;
    # this worker traps exits (`login/4`), so the command's own arrives as a message.
    options = [
      :stdin,
      :stdout,
      :pty,
      # Echo on, as in a real terminal; password prompts turn it off themselves.
      :pty_echo,
      :link,
      :monitor,
      {:winsz, {24, 80}},
      {:cd, String.to_charlist(cwd)},
      {:env, [:clear | Map.to_list(env)]},
      {:kill_timeout, 1}
    ]

    case :exec.run(argv, options) do
      {:ok, exec_pid, os_pid} ->
        try do
          show(server, flow_id, "", 0)
          terminal_loop({exec_pid, os_pid}, server, flow_id, {"", 0, ""})
        after
          :exec.stop(os_pid)
        end

      {:error, reason} ->
        fail("Could not open the sign-in terminal: #{message(reason)}")
    end
  end

  @doc false
  # The login command's argv and whole environment: the MC's without what its release
  # put there (`HalC2.Subprocess.Env`), then the agent's and the method's variables.
  def terminal_command(command, env, method) do
    [program | args] = command ++ Enum.filter(method["args"] || [], &is_binary/1)
    method_env = for {k, v} <- method["env"] || %{}, is_binary(v), do: {k, v}
    # erlexec sets a blank variable rather than unsetting it, so the whole environment.
    env = Map.merge(HalC2.Subprocess.Env.clean(), Map.new(env ++ method_env))
    # erlexec runs an argv as is, so the program is looked up on the child's own PATH.
    found = :os.find_executable(to_charlist(program), to_charlist(env["PATH"] || ""))
    {[if(found, do: to_string(found), else: program) | args], env}
  end

  # `offset` counts UTF-16 code units, as clients measure the
  # transcript: a byte count would make a client replay the tail of what it already
  # showed. A character split across PTY reads waits in `partial`.
  defp terminal_loop(
         {exec_pid, os_pid} = process,
         server,
         flow_id,
         {transcript, offset, partial} = out
       ) do
    receive do
      {:stdout, ^os_pid, data} ->
        {text, partial} = complete_utf8(partial <> data)
        transcript = binary_tail(transcript <> text, @transcript_bytes)
        offset = offset + utf16_length(text)
        if text != "", do: show(server, flow_id, transcript, offset)
        terminal_loop(process, server, flow_id, {transcript, offset, partial})

      {:auth_response, %{"type" => "terminal"} = response} ->
        case response["size"] do
          %{"cols" => cols, "rows" => rows} -> :exec.winsz(os_pid, rows, cols)
          _ -> :ok
        end

        if is_binary(response["data"]) and response["data"] != "",
          do: :exec.send(os_pid, response["data"])

        terminal_loop(process, server, flow_id, out)

      # Linked, the command's exit arrives as a signal rather than a monitor message.
      {tag, ^os_pid, :process, _pid, reason} when tag == :DOWN ->
        exited(reason)

      {:EXIT, ^exec_pid, reason} ->
        exited(reason)

      {:EXIT, _from, reason} when reason != :normal ->
        exit(reason)
    end
  end

  defp exited(:normal), do: :ok
  defp exited(_reason), do: fail("The provider login command did not finish successfully.")

  defp show(server, flow_id, transcript, offset) do
    interaction = %{
      "type" => "terminal",
      "id" => "terminal",
      "output" => transcript,
      "outputOffset" => offset
    }

    send(server, {:auth_interaction, flow_id, interaction, self()})
  end

  @doc false
  # Splits off an incomplete UTF-8 character at the end, to finish with the next
  # read; anything else that is not UTF-8 shows as a replacement character.
  def complete_utf8(data) do
    cut =
      Enum.find(1..min(3, byte_size(data))//1, fn n ->
        <<lead, _::binary>> = binary_part(data, byte_size(data) - n, n)
        # The lead byte of a sequence longer than what is here.
        (lead >= 0xC0 and n < 2) or (lead >= 0xE0 and n < 3) or (lead >= 0xF0 and n < 4)
      end)

    {text, partial} =
      if cut,
        do:
          {binary_part(data, 0, byte_size(data) - cut),
           binary_part(data, byte_size(data) - cut, cut)},
        else: {data, ""}

    {String.replace_invalid(text), partial}
  end

  @doc false
  def utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  # Keeps the last `max` bytes without splitting a UTF-8 character.
  defp binary_tail(text, max) when byte_size(text) <= max, do: text

  defp binary_tail(text, max) do
    tail = binary_part(text, byte_size(text) - max, max)
    if String.valid?(tail), do: tail, else: binary_tail(tail, max - 1)
  end

  defp verify(conn, cwd, server, flow_id, instance) do
    send(server, {:auth_verifying, flow_id})

    case call(conn, "session/new", %{"cwd" => cwd, "mcpServers" => []}, 60_000) do
      {:ok, _} ->
        Connection.stop(conn)
        :ok

      {:error, reason} ->
        refused(instance, "The provider could not create a session after sign-in.", reason)
    end
  end

  defp fail(message), do: exit({:shutdown, {:failed, message}})

  defp fail(instance, message, reason) do
    Logger.warning("ACP sign-in failed: #{message} #{redacted(instance, reason)}")
    message |> last_words(reason) |> HalC2.ProviderSecrets.hide(instance) |> fail()
  end

  @reason_chars 500

  # What a sign-in failure never shows: an address with a scheme, a scheme-less host/path
  # that looks like a login page (`github.com/login/device`), or a device code: two groups
  # of 4-5 characters standing alone: no `-` or word character on either side, so a group
  # inside a UUID or a longer hyphenated word is never a pair. RFC 8628 §6.1 recommends
  # upper-case letters from the base-20 alphabet `BCDFGHJKLMNPQRSTVWXZ` (`WDJB-MJHT`), so
  # an all-letter upper-case pair counts only when both groups use it (`AUTH-ERROR` has
  # vowels and is shown). Upper-case pairs holding a digit count (`AB12C-DE34F`,
  # `WXYZ-9876`) but an all-digit one never does (`2025-2026`). In lower case only a pair with an all-digit group beside a group holding
  # a letter is one (`wxyz-9876`): `gpt4-mini` has no all-digit group, and
  # `HTTP-502`/`SHA-256` have a group under 4.
  @sign_in_address ~r/https?:\/\/|\b[a-z0-9-]+(?:\.[a-z0-9-]+)+\/\S*(?:login|device|oauth|auth|activate|verify)/i
  @device_code ~r/(?<![\w-])[a-z0-9]{4,5}-[a-z0-9]{4,5}(?![\w-])/i

  defp sign_in_secret?(said) do
    said =~ @sign_in_address or
      Enum.any?(Regex.scan(@device_code, said), fn [code] -> device_code?(code) end)
  end

  defp device_code?(code) do
    groups = String.split(code, "-")

    cond do
      code =~ ~r/\A[A-Z]+-[A-Z]+\z/ -> Enum.all?(groups, &(&1 =~ ~r/\A[BCDFGHJKLMNPQRSTVWXZ]+\z/))
      code =~ ~r/\A[A-Z0-9]+-[A-Z0-9]+\z/ -> code =~ ~r/[A-Z]/
      code =~ ~r/[A-Z]/ -> false
      true -> Enum.any?(groups, &(&1 =~ ~r/\A\d+\z/)) and code =~ ~r/[a-z]/
    end
  end

  # The user's words for a failed sign-in: the agent's reason after the fixed message, except
  # from our own Cursor sidecar, whose error is written for the user (see moduledoc). An
  # agent that died says how instead (`last_words/2`).
  defp refused(instance, fixed, %{"ended" => true} = reason),
    do: fail(instance, fixed, reason)

  defp refused(instance, fixed, reason) do
    with "cursor" <- HalC2.Acp.driver(instance),
         %{"message" => text} when is_binary(text) and text != "" <- reason,
         {:ok, said} <- user_words(instance, text) do
      Logger.warning("ACP sign-in failed: #{said}")
      fail(said)
    else
      _ -> reasoned(instance, fixed, reason)
    end
  end

  # Cursor's own wording goes through the same redaction, sign-in-secret suppression and
  # length limit as any agent's reason; only the fixed message in front of it is dropped.
  defp user_words(instance, text) do
    said = instance |> redacted(text) |> String.trim()

    if said == "" or sign_in_secret?(said),
      do: :error,
      else: {:ok, String.slice(said, 0, @reason_chars)}
  end

  defp reasoned(instance, message, reason) do
    said = redacted(instance, reason)
    Logger.warning("ACP sign-in failed: #{message} #{said}")

    # Redacted whole, then its start kept: the start of an error page says what it is.
    said = String.trim(said)

    cond do
      said == "" ->
        fail(message)

      # A device code or a sign-in address in the reason is for the user's eyes only
      # through the sign-in interaction, never in a failure shown or stored with it.
      sign_in_secret?(said) ->
        fail(message)

      true ->
        said = String.slice(said, 0, @reason_chars)
        fail(message <> " " <> if(said =~ ~r/[.!?]$/, do: said, else: said <> "."))
    end
  end

  # An agent's reason as the MC's log keeps it: the log is no place for its secrets, nor
  # for those set on its instance. The instance's own go first, whole, as a pattern can
  # stop inside one.
  defp redacted(instance, reason),
    do: reason |> message() |> HalC2.ProviderSecrets.hide(instance) |> HalC2.Acp.Stderr.redact()

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(reason), do: HalC2.ProviderEnding.words(reason)
end

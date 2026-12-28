defmodule HalC2.Acp.Auth do
  @moduledoc """
  ACP sign-in for `HalC2.ProviderAuth`. Credentials stay in the agent's own store.

  An agent lists its methods in `initialize`: `agent` methods sign in through
  `authenticate`, during which the agent may ask the client to open a URL
  (`elicitation/create`); `terminal` methods run the agent's login command in a
  PTY whose output the client shows and types into; `env_var` methods read
  variables set on the instance, so there is nothing to run. What either takes when done
  by hand comes with the method (`needs/3`). Every method ends by opening a session, which
  only works once the agent is signed in.

  Failures reach clients as fixed messages. One the agent refused, its sign-in or the
  session after it, also names the agent's reason (upstream #30295), redacted as its
  error output is (`HalC2.Acp.Stderr`) and cut to 500 characters, so a proxy's error
  page cannot fill the panel. A reason holding an address or a device code is left
  out of the message altogether; it and what else the agent said goes to the log only.
  Cursor's sidecar is HAL-C2's own and writes its sign-in failures for the user (a free
  plan needs a paid one), so its words are the failure message. An agent that dies
  listing its methods or signing in says how it ended and what it printed (`last_words/2`).
  """

  import HalC2.Acp.Elicitation, only: [is_request: 1]

  alias HalC2.Acp.Elicitation
  alias HalC2.JsonRpc.Connection

  require Logger

  @login_timeout 300_000
  # As clients count characters: UTF-16 code units.
  @transcript_chars 16_384
  @command_chars 2048
  @unstarted "Could not start the selected ACP agent."

  @doc """
  The instance's sign-in methods as `ProviderAuthMethod`s, asked of the agent once for
  each version of it (`HalC2.Acp.SignIn.methods/2`). One that runs in a terminal is left
  out where the MC cannot open one.
  """
  def methods(instance) do
    with {:ok, methods} <- HalC2.Acp.SignIn.methods(instance, fn -> read_methods(instance) end) do
      terminal? = HalC2.Terminal.available?()
      {:ok, Enum.filter(methods, &(terminal? or &1["type"] != "terminal"))}
    end
  end

  # A registry agent is made ready first, which can take as long as an install does and
  # has bounds of its own; what is left is the agent's time to answer.
  defp read_methods(instance) do
    with {:ok, command, _env} <- ready(instance),
         {:ok, methods} <-
           HalC2.Acp.Discovery.run(instance, fn -> ask_methods(instance, command) end) do
      {:ok, methods}
    else
      {:error, {step, reason}} ->
        Logger.warning("#{instance} sign-in methods: #{step} #{redacted(instance, reason)}")
        {:error, step |> last_words(reason) |> HalC2.ProviderSecrets.hide(instance)}

      {:error, given_up} ->
        Logger.warning("#{instance} sign-in methods: #{undiscovered(given_up)}")
        {:error, undiscovered(given_up)}
    end
  end

  # The command that runs the agent; a registry agent's newest version is installed when
  # only an older one is there.
  defp ready(instance) do
    with :ok <- installed(instance),
         {:error, reason} <- HalC2.Acp.command(instance),
         do: {:error, {"Could not prepare the selected ACP agent.", reason}}
  end

  # Signing in never fetches an agent the user has not added to this MC.
  defp installed(instance) do
    case HalC2.Acp.prepared(instance) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, {"Prepare this ACP agent before signing in.", ""}}
      {:error, reason} -> {:error, {"Could not inspect the selected ACP agent.", reason}}
    end
  end

  defp ask_methods(instance, command) do
    asked =
      HalC2.Acp.with_agent(
        instance,
        System.tmp_dir!(),
        fn _conn, init -> {:ok, advertised(init)} end,
        nil,
        last_words: true,
        initialize_timeout: :infinity
      )

    case asked do
      {:ok, methods} ->
        {:ok, Enum.map(methods, &Map.merge(listed(&1), needs(&1, instance, command)))}

      {:error, reason} ->
        {:error, {unasked(reason, "Could not discover this agent's sign-in methods."), reason}}
    end
  end

  defp undiscovered(:timeout), do: "The ACP agent did not advertise sign-in methods in time."

  defp undiscovered(:interrupted),
    do: "Sign-in discovery was interrupted by an active provider session. Try again."

  # The methods of an agent's `initialize` answer that a client can be shown. One without a
  # kind is the agent's own; one of a kind HAL-C2 does not know is not offered at all,
  # rather than run as the agent's own.
  defp advertised(init) do
    methods = if is_list(init["authMethods"]), do: init["authMethods"], else: []

    for %{"id" => id, "name" => name} = method <- Enum.take(methods, 32),
        is_binary(id) and is_binary(name) and byte_size(id) <= 128,
        method["type"] in [nil, "agent", "terminal", "env_var"],
        do: method
  end

  defp listed(%{"id" => id, "name" => name} = method) do
    %{
      "id" => id,
      "name" => String.slice(name, 0, 128),
      "description" =>
        if(is_binary(method["description"]), do: String.slice(method["description"], 0, 1024)),
      "type" =>
        case method["type"] do
          "terminal" -> "terminal"
          "env_var" -> "credentials"
          _agent -> "agent"
        end
    }
  end

  # What signing in by hand takes: a terminal method's command line, or the variables a
  # method reads and the page that says how to get them. What cannot be shown is left out,
  # such as a line holding a key the user set for the agent.
  defp needs(%{"type" => "terminal"} = method, instance, command) do
    env = for {name, value} <- method_env(method), do: name <> "=" <> quoted(value)
    line = Enum.join(env ++ Enum.map(command ++ method_args(method), &quoted/1), " ")

    if utf16_length(line) <= @command_chars and
         HalC2.ProviderSecrets.hide(line, instance) == line,
       do: %{"command" => line},
       else: %{}
  end

  defp needs(%{"type" => "env_var"} = method, _instance, _command) do
    names =
      for %{"name" => name} <- List.wrap(method["vars"]),
          is_binary(name) and String.trim(name) != "" and String.length(name) <= 256,
          do: name

    needs = if names == [], do: %{}, else: %{"envVarNames" => Enum.take(names, 16)}

    case web_address(method["link"]) do
      {:ok, url} -> Map.put(needs, "link", url)
      :error -> needs
    end
  end

  defp needs(_method, _instance, _command), do: %{}

  defp quoted(word) do
    if word =~ ~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/,
      do: word,
      else: "'" <> String.replace(word, "'", "'\\''") <> "'"
  end

  # The step an agent that gave no methods failed at. One whose program could not be run at
  # all never started: the MC's program runner says so in its place and exits with 125, and
  # a folder that cannot be entered fails the start itself.
  defp unasked(%{"exitCode" => 125, "stderr" => "[spawner]" <> _}, _asked), do: @unstarted
  defp unasked(%{"message" => _}, asked), do: asked
  defp unasked(:closed, asked), do: asked
  defp unasked(_reason, _asked), do: @unstarted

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

  @doc """
  Runs one sign-in; exits `:normal` on success (see `HalC2.ProviderAuth`). Without a
  method it is the first one the agent offers.
  """
  def login(instance, method_id, server, flow_id) do
    cwd = System.tmp_dir!()
    # An agent that dies stops its connection with how it ended and what it printed
    # (`start/4`); trapped, that fails the sign-in in those words rather than ending it.
    Process.flag(:trap_exit, true)

    with {:ok, command, env} <- ready(instance),
         {:ok, conn} <- start(instance, command, env, cwd),
         {:ok, init} <- discover(instance, conn) do
      case picked(advertised(init), method_id) do
        nil when method_id == nil ->
          fail("The provider did not advertise this sign-in method.")

        nil ->
          HalC2.Acp.SignIn.forget_methods(instance)
          # The user is offered what the agent has now.
          send(server, :refresh)
          fail("The agent no longer advertises this sign-in method.")

        %{"type" => "terminal"} = method ->
          Connection.stop(conn)
          terminal(instance, {command, env}, method, cwd, server, flow_id)
          send(server, {:auth_verifying, flow_id})
          failed = "The provider could not create a session after terminal sign-in."

          with {:ok, conn} <- start(instance, command, env, cwd),
               {:ok, _} <- call(conn, "initialize", HalC2.Acp.initialize_params(instance)) do
            verify(conn, cwd, instance, failed)
          else
            {:error, reason} -> refused(instance, failed, reason)
          end

        method ->
          if method["type"] != "env_var",
            do: authenticate(conn, method["id"], server, flow_id, instance)

          send(server, {:auth_verifying, flow_id})
          verify(conn, cwd, instance, "The provider could not create a session after sign-in.")
      end
    else
      {:error, reason} when reason in [:timeout, :interrupted] ->
        Logger.warning("ACP sign-in failed: #{undiscovered(reason)}")
        fail(undiscovered(reason))

      {:error, {step, reason}} when is_binary(step) ->
        fail(instance, step, reason)

      {:error, reason} ->
        fail(instance, unasked(reason, "Could not initialize the selected ACP agent."), reason)
    end
  end

  # An agent that only signs in through a terminal gets as far as saying there is none.
  defp picked(methods, nil),
    do:
      Enum.find(methods, List.first(methods), fn method ->
        method["type"] != "terminal" or HalC2.Terminal.available?()
      end)

  defp picked(methods, id), do: Enum.find(methods, &(&1["id"] == id))

  # The agent's first answer, which names the methods it offers now. How an agent that died
  # ended is in this process's mailbox, as it started the connection.
  defp discover(instance, conn) do
    params = HalC2.Acp.initialize_params(instance)

    asked =
      HalC2.Acp.Discovery.run(instance, fn ->
        try do
          Connection.call(conn, "initialize", params, :infinity)
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    with {:exit, reason} <- asked, do: Connection.gone(conn, reason)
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
        {:error, not_signed_out(HalC2.Acp.driver(instance), instance, reason)}
    end
  catch
    # An agent that never got as far as being asked.
    :exit, {:timeout, _} = reason ->
      Logger.warning("#{instance} sign-out failed: #{redacted(instance, :timeout)}")
      {:error, not_signed_out(HalC2.Acp.driver(instance), instance, reason)}
  end

  @unfinished "The ACP agent did not finish signing out in time."

  defp not_signed_out("acpRegistry", _instance, {:timeout, _}), do: @unfinished

  defp not_signed_out("acpRegistry", instance, reason) do
    fixed = "This ACP agent could not sign out. It may not advertise logout support."

    cond do
      HalC2.Acp.Sessions.timed_out?(reason) -> @unfinished
      reason["reason"] == "logout_unsupported" -> fixed
      true -> with_reason(fixed, redacted(instance, reason))
    end
  end

  defp not_signed_out(_driver, _instance, _reason), do: "Could not sign out. Try again."

  defp start(instance, command, env, cwd) do
    Connection.start_link(
      cmd: command,
      handler: self(),
      cd: cwd,
      env: env,
      dialect: :v2,
      program: HalC2.Acp.program(instance),
      strict: HalC2.Acp.strict?(instance),
      generations: HalC2.Acp.driver(instance) == "acpRegistry",
      stderr_tail: true
    )
  end

  # An agent that dies as a call is sent stops its connection before the call reaches it;
  # one that does not answer is stopped as the sign-in ends.
  defp call(conn, method, params, timeout \\ 30_000) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, {:timeout, _} -> {:error, "It did not answer in time."}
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

      {:json_rpc, ^conn, {:request, id, method, params}} when is_request(method) ->
        answer =
          cond do
            not Elicitation.valid?(params) -> Elicitation.invalid(method)
            params["mode"] == "url" -> {:ok, elicit(params, conn, server, flow_id)}
            true -> HalC2.Acp.UrlAuth.unadvertised(params)
          end

        Connection.respond(conn, id, answer)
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
       when is_binary(id) and byte_size(id) <= 128 do
    with {:ok, url} <- web_address(raw),
         id when id != "" <- String.trim(id) do
      ask(url, id, conn, server, flow_id)
    else
      _ -> %{"action" => "decline"}
    end
  end

  defp elicit(_params, _conn, _server, _flow_id), do: %{"action" => "decline"}

  # An agent's address, when it is one a browser may be sent to.
  defp web_address(raw) when is_binary(raw) and byte_size(raw) <= 2048 do
    case URI.parse(raw) do
      %URI{scheme: scheme, host: host} = url
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok, URI.to_string(url)}

      _ ->
        :error
    end
  end

  defp web_address(_raw), do: :error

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
  defp terminal(instance, {command, env}, method, cwd, server, flow_id) do
    unless HalC2.Terminal.available?(),
      do: fail("Interactive provider login is unavailable on this environment.")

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
        fail(instance, "Could not open the provider sign-in terminal.", reason)
    end
  end

  @doc false
  # The login command's argv and whole environment: the MC's without what its release
  # put there (`HalC2.Subprocess.Env`), then the agent's and the method's variables.
  def terminal_command(command, env, method) do
    [program | args] = command ++ method_args(method)
    # erlexec sets a blank variable rather than unsetting it, so the whole environment.
    env = Map.merge(HalC2.Subprocess.Env.clean(), Map.new(env ++ method_env(method)))
    # erlexec runs an argv as is, so the program is looked up on the child's own PATH.
    found = :os.find_executable(to_charlist(program), to_charlist(env["PATH"] || ""))
    {[if(found, do: to_string(found), else: program) | args], env}
  end

  defp method_args(method), do: Enum.filter(List.wrap(method["args"]), &is_binary/1)

  defp method_env(%{"env" => %{} = env}), do: for({k, v} <- env, is_binary(v), do: {k, v})
  defp method_env(_method), do: []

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
        transcript = recent(transcript <> text, @transcript_chars)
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

  @doc false
  # The last `max` UTF-16 code units of `text`, or one fewer where that would split a
  # character that takes two.
  def recent(text, max) when byte_size(text) <= max, do: text

  def recent(text, max) do
    utf16 = :unicode.characters_to_binary(text, :utf8, :utf16)
    tail = binary_part(utf16, max(byte_size(utf16) - 2 * max, 0), min(byte_size(utf16), 2 * max))

    case tail do
      <<0b110111::6, _::10, rest::binary>> -> rest
      tail -> tail
    end
    |> :unicode.characters_to_binary(:utf16, :utf8)
  end

  # `failed` is what a refused session is told as.
  defp verify(conn, cwd, instance, failed) do
    case call(conn, "session/new", %{"cwd" => cwd, "mcpServers" => []}, 60_000) do
      {:ok, _} ->
        Connection.stop(conn)
        :ok

      {:error, reason} ->
        refused(instance, failed, reason)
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

    fail(with_reason(message, said))
  end

  # `fixed`, then the agent's reason for it, already redacted. Redacted whole, then its start
  # kept: the start of an error page says what it is.
  defp with_reason(fixed, said) do
    said = String.trim(said)

    # A device code or a sign-in address in the reason is for the user's eyes only
    # through the sign-in interaction, never in a failure shown or stored with it.
    if said == "" or sign_in_secret?(said) do
      fixed
    else
      said = String.slice(said, 0, @reason_chars)
      fixed <> " " <> if(said =~ ~r/[.!?]$/, do: said, else: said <> ".")
    end
  end

  @doc """
  `fixed`, then the agent's `reason` for it as a user may be told it: without secrets, and
  left out whole when it holds a sign-in address or a device code.
  """
  @spec explained(String.t(), String.t(), term) :: String.t()
  def explained(instance, fixed, reason), do: with_reason(fixed, redacted(instance, reason))

  # An agent's reason as the MC's log keeps it: the log is no place for its secrets, nor
  # for those set on its instance. The instance's own go first, whole, as a pattern can
  # stop inside one.
  defp redacted(instance, reason),
    do: reason |> message() |> HalC2.ProviderSecrets.hide(instance) |> HalC2.Acp.Stderr.redact()

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(reason), do: HalC2.ProviderEnding.words(reason)
end

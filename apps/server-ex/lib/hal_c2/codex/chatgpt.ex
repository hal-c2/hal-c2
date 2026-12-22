defmodule HalC2.Codex.ChatGpt do
  @moduledoc """
  A ChatGPT account connected to a Codex instance through HAL-C2 rather than the
  Codex CLI's own login: the instance's `setupMode` setting is `"managed"`.

  Codex runs the sign-in itself (`account/login/start`), so the OAuth exchange,
  its PKCE and state, and every later token refresh stay Codex's. HAL-C2 shows
  OpenAI's link (`login/4`, under `HalC2.ProviderAuth`), delivers a callback
  address pasted from another device to Codex's login listener
  (`validate_callback/2`, `forward_callback/1`), and keeps the login in a Codex
  home of the instance's own beside the MC's secrets (`home/1`). That home is a
  shadow of the shared Codex home (`HalC2.Codex.Home`), so the instance's threads
  continue on the CLI's account and back; the CLI's own login is never read or
  written.

  The account is remembered (`record/1`: its email and plan, and whether it is
  signed in) across sign-outs, so a signed-out instance still names it.
  `move/1` hands the login to another environment of the cluster: a refresh
  token is good on one machine at a time, so the source forgets it.
  """

  require Logger

  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.Codex, as: Usage

  @method "chatgpt"
  @authorize "https://auth.openai.com/oauth/authorize"
  @first "Signed in with ChatGPT. Using Codex counts against your ChatGPT plan's usage limits."
  @signed_out "Codex is not signed in. Connect a ChatGPT account in its provider settings."
  @unauthenticated %{"status" => "unauthenticated", "message" => @signed_out}

  @doc """
  Whether `instance` is a Codex instance whose ChatGPT account HAL-C2 connects.
  The mode is the instance's own: unlike its other settings, another instance
  does not take it from the built-in one (`providers.codex`), so connecting one
  account leaves every other instance on its own login.
  """
  def managed?(instance) when is_binary(instance) do
    settings = HalC2.Settings.settings()

    mode =
      case (settings["providerInstances"] || %{})[instance] do
        %{"driver" => "codex", "config" => %{"setupMode" => mode}} -> mode
        %{"driver" => "codex"} when instance != "codex" -> nil
        _ when instance == "codex" -> get_in(settings, ["providers", "codex", "setupMode"])
        _ -> nil
      end

    mode == "managed"
  end

  def managed?(_), do: false

  @doc "What a managed instance that is not signed in tells the user."
  def signed_out_message, do: @signed_out

  # --- the home and the account ----------------------------------------------------

  @doc """
  The instance's own Codex home: under the MC's secrets, owner-only, made on
  first use. Its `auth.json` is the connected account's login.
  """
  # Every path here is under `<data>/secrets/codex/<dir_name>`, a plain or hashed id.
  # sobelow_skip ["Traversal.FileModule"]
  def home(instance) do
    dir = dir(instance)
    secrets = dir |> Path.dirname() |> Path.dirname()
    File.mkdir_p!(dir)
    for path <- [secrets, Path.dirname(dir), dir], do: File.chmod(path, 0o700)
    dir
  end

  # Where `home/1` is, without making it.
  defp dir(instance),
    do: Path.join([HalC2.Paths.data_dir(), "secrets", "codex", dir_name(instance)])

  # Instance ids are the operator's; anything but a plain id is hashed into one.
  defp dir_name(instance) do
    if instance =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/,
      do: instance,
      else: :crypto.hash(:sha256, instance) |> Base.encode16(case: :lower)
  end

  defp login_path(instance), do: Path.join(home(instance), "auth.json")
  defp secret(instance), do: "codex-chatgpt-" <> dir_name(instance)

  @doc """
  The account remembered for `instance`: `%{"email", "planType", "signedIn"}`,
  or nil when none was ever connected.
  """
  def record(instance) do
    with bytes when is_binary(bytes) <- HalC2.Secrets.get(secret(instance)),
         {:ok, %{} = record} <- JSON.decode(bytes),
         do: record,
         else: (_ -> nil)
  end

  defp put_record(instance, record),
    do: HalC2.Secrets.put(secret(instance), JSON.encode!(record))

  @doc """
  What a usage probe of a managed instance saw (`account/read`'s account, or nil):
  the remembered account follows it, and the hint for a signed-out one is returned.
  """
  def seen(instance, %{"type" => "chatgpt"} = account) do
    remember(instance, account)
    nil
  end

  def seen(instance, nil) do
    case record(instance) do
      %{"signedIn" => true} = record -> put_record(instance, %{record | "signedIn" => false})
      _ -> :ok
    end

    @signed_out
  end

  def seen(_instance, _other), do: nil

  defp remember(instance, account) do
    put_record(instance, %{
      "email" => account["email"],
      "planType" => account["planType"],
      "signedIn" => true
    })
  end

  # --- signing in (`HalC2.ProviderAuth`) ---------------------------------------------

  @doc "The one sign-in method, naming the remembered account's email."
  def methods(instance) do
    method =
      Limits.put_present(
        %{
          "id" => @method,
          "name" => "Sign in with ChatGPT",
          "description" => "Use your ChatGPT plan with Codex, signed in through HAL-C2.",
          "type" => "agent"
        },
        "accountEmail",
        (record(instance) || %{})["email"]
      )

    {:ok, [method]}
  end

  @doc """
  Runs one sign-in (see `HalC2.ProviderAuth`): Codex's link goes to the clients,
  and the sign-in ends when Codex reports it complete and reads the account. The
  account is `HalC2.ProviderAuth`'s to save (`signed_in/2`), or to drop when the
  sign-in is not kept (`discard/3`).
  """
  def login(instance, _method_id, server, flow_id) do
    first? = record(instance) == nil

    with {:ok, conn} <- open(instance),
         {:ok, %{"authUrl" => url} = started} <-
           call(conn, "account/login/start", %{"type" => @method}, 30_000),
         {:ok, _pending} <- checked(authorization(url)) do
      interaction = %{
        "type" => "browser",
        "id" => flow_id,
        "url" => url,
        "requiresConsent" => false,
        "acceptsCallback" => true
      }

      send(server, {:auth_interaction, flow_id, interaction, self()})
      await_completed(conn, started["loginId"])
      send(server, {:auth_verifying, flow_id})

      case call(conn, "account/read", %{"refreshToken" => false}, 30_000) do
        {:ok, %{"account" => %{"type" => "chatgpt"} = account}} ->
          stop(conn)
          exit({:shutdown, {:signed_in, %{account: account, first?: first?}}})

        _ ->
          fail("Codex finished the ChatGPT sign-in but cannot read the account. Start again.")
      end
    else
      {:error, detail} when is_binary(detail) -> fail(detail)
      {:ok, _} -> fail("Codex did not offer a ChatGPT sign-in. Update Codex and try again.")
      _ -> fail("Codex could not start the ChatGPT sign-in. Update Codex and try again.")
    end
  end

  @doc """
  Remembers the account a sign-in (`login/4`) connected. The first account ever
  connected to the instance says what that costs: the message is returned, else nil.
  """
  def signed_in(instance, %{account: account, first?: first?}) do
    remember(instance, account)
    Limits.remember_account(instance, Usage.account(account))
    if first?, do: @first
  end

  @doc """
  What a sign-in starting now finds, noted by `HalC2.ProviderAuth` for `discard/3`:
  `{:ok, %{login, record}}`, the instance's login (the contents of its file, or nil
  when there is none) and the account remembered. A login that is there but cannot be
  read is `{:error, detail}`, and the sign-in does not start: with no note of it, a
  cancel would remove it. The login is a secret: it stays in the sign-in's state,
  never in a log or a client's view.
  """
  # The path is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  def before(instance) do
    # Read where `home/1` is, without making it: a home that cannot be made has no login.
    case File.read(Path.join(dir(instance), "auth.json")) do
      {:ok, login} ->
        {:ok, %{login: login, record: record(instance)}}

      {:error, :enoent} ->
        {:ok, %{login: nil, record: record(instance)}}

      {:error, reason} ->
        {:error,
         "HAL-C2 could not read this Codex's ChatGPT login (#{:file.format_error(reason)}), " <>
           "so it cannot sign in over it. Check the MC's secrets folder and try again."}
    end
  end

  @doc """
  Drops the login a sign-in (`login/4`) may have left in the instance's home, which
  Codex wrote before the sign-in was cancelled or the instance stopped being
  managed: nothing of it is kept. The login and account the sign-in found
  (`before/1`) are put back as they were, and with no login then, the remembered
  account is signed out. With no note of that (`before` nil, a sign-in from before
  a release upgrade, which remembered its account itself), the login goes and the
  remembered account is signed out. The account clients are shown follows, so one a
  usage probe saw while the sign-in ran does not outlive it.

  `:ok`, or `{:error, message}` for the user when what the instance had cannot be
  put back (the MC's secrets cannot be written): the instance is then signed out, or
  the message says it may still have the sign-in's login. It never raises, since it
  runs on the sign-in's process (`HalC2.ProviderAuth`).
  """
  def discard(instance, _result, before) do
    restore(instance, before)
  rescue
    error in [File.Error, File.RenameError] ->
      Logger.error(
        "codex #{instance}: the ChatGPT account it had before a sign-in " <>
          "was not put back: #{Exception.message(error)}"
      )

      not_restored(instance, before, :file.format_error(error.reason))
  end

  # Puts back what the sign-in found, raising a `File` error when it cannot. The record
  # goes first: a failure after the login is back would otherwise take that login away
  # (`not_restored/3`).
  # The path is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp restore(instance, %{login: login, record: record}) when is_binary(login) do
    if record, do: put_record(instance, record), else: HalC2.Secrets.delete(secret(instance))
    put_login!(instance, login)
    # A login with no account remembered: which one it is waits for the next probe.
    Limits.remember_account(instance, if(record, do: shown(record), else: %{}))
    :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp restore(instance, %{record: record}) do
    _ = File.rm(login_path(instance))

    if record,
      do: put_record(instance, Map.put(record, "signedIn", false)),
      else: HalC2.Secrets.delete(secret(instance))

    Limits.remember_account(instance, @unauthenticated)
    :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp restore(instance, nil) do
    _ = File.rm(login_path(instance))
    seen(instance, nil)
    Limits.remember_account(instance, @unauthenticated)
    :ok
  end

  # What the sign-in found cannot be put back. Its login is removed rather than kept:
  # the user cancelled it, and maybe signed in with another account than they meant
  # to, so keeping it would leave Codex on the wrong account. Signed out, they sign in
  # again with the one they want; when even that removal fails, the message says so.
  # The path is under the MC's secrets (`home/1`), which is not made again here.
  # sobelow_skip ["Traversal.FileModule"]
  defp not_restored(instance, before, reason) do
    removed? = File.rm(Path.join(dir(instance), "auth.json")) in [:ok, {:error, :enoent}]

    try do
      record = before && before.record
      if record, do: put_record(instance, Map.put(record, "signedIn", false))
    rescue
      _ in [File.Error, File.RenameError] -> :ok
    end

    if removed?, do: Limits.remember_account(instance, @unauthenticated)

    {:error,
     "HAL-C2 could not put this Codex's ChatGPT account back as it was before the " <>
       "sign-in (#{reason}). " <>
       if(removed?,
         do: "Codex is signed out: sign in again.",
         else:
           "Codex may still be signed in with the account the sign-in connected: " <>
             "sign out of it."
       )}
  end

  # The account clients are shown for a remembered one.
  defp shown(%{"signedIn" => true} = record),
    do: Usage.account(Map.put(record, "type", "chatgpt"))

  defp shown(_record), do: @unauthenticated

  # Writes the instance's login whole, owner-only as Codex writes it. Each write
  # stages its own file, so the login a rename puts in place is the one this write
  # was given, even while another write of the instance's login runs.
  # The path is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp put_login!(instance, login) do
    path = login_path(instance)
    tmp = "#{path}.#{System.unique_integer([:positive])}.writing"

    try do
      File.write!(tmp, login, [:exclusive])
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    after
      _ = File.rm(tmp)
    end
  end

  defp checked({:ok, pending}), do: {:ok, pending}
  defp checked(:error), do: {:error, "Codex returned an invalid ChatGPT sign-in link."}

  defp await_completed(conn, login_id) do
    receive do
      {:json_rpc, ^conn, {:notification, "account/login/completed", %{} = done}} ->
        cond do
          done["loginId"] not in [login_id, nil] -> await_completed(conn, login_id)
          done["success"] != true -> fail(failure(done["error"]))
          true -> :ok
        end

      {:json_rpc, ^conn, {:request, id, method, _params}} ->
        Connection.respond(conn, id, {:error, %{"code" => -32601, "message" => method}})
        await_completed(conn, login_id)

      {:json_rpc, ^conn, _other} ->
        await_completed(conn, login_id)

      # Codex is gone (`open/1` traps exits): its sign-in can never complete.
      {:EXIT, ^conn, _reason} ->
        fail("Codex stopped before the ChatGPT sign-in finished. Start sign-in again.")
    end
  end

  defp failure(error) do
    if is_binary(error) and error =~ ~r/access_denied|denied|cancel/i,
      do: "ChatGPT sign-in was not approved. Start sign-in again.",
      else: "ChatGPT sign-in failed. Start sign-in again."
  end

  defp fail(message), do: exit({:shutdown, {:failed, message}})

  # --- the callback ------------------------------------------------------------------

  @doc """
  The loopback callback and state an OpenAI sign-in link carries: `{:ok,
  %{redirect_uri, state}}`, or `:error` for anything but OpenAI's page.
  """
  def authorization(url) when is_binary(url) do
    with %URI{scheme: "https", host: "auth.openai.com", path: "/oauth/authorize"} = uri <-
           URI.parse(url),
         true <- String.starts_with?(url, @authorize),
         params = URI.query_decoder(uri.query || "") |> Enum.to_list(),
         [state] <- for({"state", v} <- params, v != "", do: v),
         [redirect] <- for({"redirect_uri", v} <- params, do: v),
         %URI{scheme: "http", host: host, port: port}
         when host in ["localhost", "127.0.0.1"] and
                is_integer(port) <-
           URI.parse(redirect) do
      {:ok, %{redirect_uri: redirect, state: state}}
    else
      _ -> :error
    end
  end

  def authorization(_), do: :error

  @doc """
  Checks a pasted callback address against the sign-in's own: the address may
  come without its scheme or with spaces around it, but it must point at the
  callback (the loopback port and path the link named) and carry one OpenAI
  answer, and the sign-in's state when it carries one. `{:ok, uri}` is the
  callback to deliver, or `{:error, detail}`.
  """
  def validate_callback(pending, url) do
    expected = URI.parse(pending.redirect_uri)
    url = String.trim(to_string(url))
    url = if url =~ ~r{\A[A-Za-z][A-Za-z0-9+.-]*://}, do: url, else: "http://" <> url
    foreign = {:error, "This address is not the ChatGPT sign-in callback."}

    with true <- byte_size(url) <= 16_384 || {:error, "The callback address is too long."},
         %URI{host: host} = uri when is_binary(host) <- URI.parse(url) do
      params = URI.query_decoder(uri.query || "") |> Enum.to_list()
      values = fn key -> for {^key, v} <- params, do: v end

      cond do
        uri.scheme != "http" or uri.host not in ["localhost", "127.0.0.1"] or
          uri.port != expected.port or uri.path != expected.path or uri.userinfo != nil or
            uri.fragment != nil ->
          foreign

        values.("state") not in [[], [pending.state]] ->
          {:error, "This callback address belongs to another ChatGPT sign-in."}

        not match?({[c], []} when c != "", {values.("code"), values.("error")}) and
            not match?({[], [e]} when e != "", {values.("code"), values.("error")}) ->
          {:error, "The callback address must carry one ChatGPT sign-in answer."}

        true ->
          query = URI.encode_query(Map.put_new(Map.new(params), "state", pending.state))
          {:ok, %{expected | query: query}}
      end
    else
      {:error, _} = error -> error
      _ -> foreign
    end
  end

  @doc "Delivers a checked callback to Codex's login listener on this machine, once."
  def forward_callback(%URI{} = uri) do
    target =
      case Application.get_env(:hal_c2, :codex_login_callback_origin) do
        nil -> %{uri | host: "127.0.0.1", fragment: nil}
        origin -> %{URI.parse(origin) | path: uri.path, query: uri.query}
      end

    request = {String.to_charlist(URI.to_string(target)), []}

    case :httpc.request(:get, request, [timeout: 10_000, autoredirect: false], []) do
      {:ok, {{_, status, _}, _headers, _body}} when status in 200..299 ->
        :ok

      {:ok, {{_, status, _}, _headers, _body}} when status in 400..499 ->
        {:error, "Codex refused this callback address. Start sign-in again."}

      {:error, :timeout} ->
        {:error, "The sign-in answer timed out. Start sign-in again."}

      _ ->
        {:error, "Codex is no longer waiting for this sign-in. Start sign-in again."}
    end
  end

  # --- signing out -------------------------------------------------------------------

  @doc """
  The saved login an instance signs in with (`HalC2.ProviderAuth.login_key/1`): its
  own, in its own home.
  """
  def login_key(instance), do: {"hal-c2", "codex:" <> instance}

  @doc """
  Disconnects the account: the instance's idle sessions stop, Codex signs out
  of it (and the login file goes), and the account stays remembered as signed
  out. `:ok`.
  """
  def logout(instance, _session \\ nil) do
    stop_sessions(instance)

    case open(instance) do
      {:ok, conn} ->
        _ = call(conn, "account/logout", nil, 30_000)
        stop(conn)

      _ ->
        :ok
    end

    signed_out(instance)
  end

  # The login is gone from this machine: its file, and the account as signed in.
  # Every path here is under `<data>/secrets/codex/<dir_name>`, a plain or hashed id.
  # sobelow_skip ["Traversal.FileModule"]
  defp signed_out(instance) do
    File.rm(login_path(instance))
    seen(instance, nil)
    Limits.remember_account(instance, @unauthenticated)
    :ok
  end

  # A turn that is running keeps its session until it ends; the next one starts
  # Codex again in the signed-out home.
  defp stop_sessions(instance) do
    HalC2.Orchestration.release_instances([instance])
    :ok
  catch
    kind, reason ->
      Logger.warning("codex #{instance} sessions not stopped: #{inspect({kind, reason})}")
      :ok
  end

  # --- moving the account ------------------------------------------------------------

  @doc """
  `provider.chatgpt.move`: hands `instanceId`'s connected account to the same
  instance on environment `environmentId`, which then runs Codex signed in with
  it. The login leaves this environment.

  A move commits on each environment only while no sign-in of the instance runs
  there, and none starts until it is done (`HalC2.ProviderAuth.hold/2`): a sign-in's
  rollback (`discard/3`) puts back what it found, so one that outlived a move would
  bring the login back to the source, or take the moved one from the destination.
  """
  def move(%{"instanceId" => instance, "environmentId" => environment}) do
    cond do
      not managed?(instance) ->
        error(instance, "This Codex does not use a ChatGPT account connected through HAL-C2.")

      environment == HalC2.Environment.id() ->
        error(instance, "The account is already on this environment.")

      true ->
        case HalC2.ProviderAuth.hold(instance, fn -> move_out(instance, environment) end) do
          {:error, busy} when is_atom(busy) -> error(instance, busy(busy, "here"))
          result -> result
        end
    end
  end

  # Every path here is under `<data>/secrets/codex/<dir_name>`, a plain or hashed id.
  # sobelow_skip ["Traversal.FileModule"]
  defp move_out(instance, environment) do
    mc = HalC2.Shell.mc_for(environment)

    cond do
      not match?(%{"signedIn" => true}, record(instance)) or
          not File.exists?(login_path(instance)) ->
        error(instance, "No signed-in ChatGPT account to move. Connect one first.")

      mc == nil ->
        error(instance, "That environment cannot be reached. Try again once it is online.")

      true ->
        login = File.read!(login_path(instance))
        args = [instance, login, record(instance)]

        case :erpc.call(mc, __MODULE__, :adopt, args, 90_000) do
          :ok ->
            stop_sessions(instance)
            File.rm(login_path(instance))
            HalC2.Secrets.delete(secret(instance))
            Limits.remember_account(instance, @unauthenticated)
            {:ok, %{"instanceId" => instance, "environmentId" => environment}}

          {:error, detail} ->
            error(instance, detail)
        end
    end
  catch
    :error, {:erpc, _} ->
      error(instance, "That environment cannot be reached. Try again once it is online.")
  end

  @doc """
  Takes a login moved here (`move/1`): `instance` becomes a managed Codex
  instance if it was not one, signed in with the login. `:ok` or `{:error, detail}`;
  refused while a sign-in of the instance runs here (see `move/1`).
  """
  def adopt(instance, login, record) when is_binary(login) and is_map(record) do
    case HalC2.ProviderAuth.hold(instance, fn -> take(instance, login, record) end) do
      :ok ->
        _ = Limits.refresh([instance])
        :ok

      {:error, busy} when is_atom(busy) ->
        {:error, busy(busy, "on that environment")}

      {:error, detail} ->
        {:error, detail}
    end
  end

  defp take(instance, login, record) do
    {:ok, _} = make_managed(instance)
    put_login!(instance, login)
    put_record(instance, Map.put(record, "signedIn", true))
    Limits.remember_account(instance, Usage.account(Map.put(record, "type", "chatgpt")))
    :ok
  rescue
    error in [File.Error, File.RenameError] ->
      {:error, "The account could not be saved there: " <> Exception.message(error)}

    MatchError ->
      {:error, "That environment could not set Codex up for the account."}
  end

  defp busy(:signing_in, where),
    do:
      "A ChatGPT sign-in of this Codex is running #{where}. Finish or cancel it, then move the account."

  defp busy(:changing, where),
    do: "This Codex's ChatGPT account is changing #{where}. Try again once it is done."

  defp busy(:failed, where),
    do: "The ChatGPT account could not be moved #{where}. Try again."

  defp make_managed(instance) do
    if managed?(instance) do
      {:ok, nil}
    else
      HalC2.Settings.update(fn settings ->
        if instance == "codex" do
          put_in(
            settings,
            [Access.key("providers", %{}), Access.key("codex", %{}), "setupMode"],
            "managed"
          )
        else
          entry = get_in(settings, ["providerInstances", instance]) || %{"driver" => "codex"}
          entry = put_in(entry, [Access.key("config", %{}), "setupMode"], "managed")
          put_in(settings, [Access.key("providerInstances", %{}), instance], entry)
        end
      end)
    end
  end

  # --- Codex -------------------------------------------------------------------------

  # A fresh, initialized app-server of `instance` in its managed home.
  defp open(instance) do
    Process.flag(:trap_exit, true)
    env = HalC2.Codex.Home.instance_env(instance)

    with {:ok, home} <- HalC2.Codex.Home.env(instance),
         {:ok, conn} <-
           Connection.start_link(cmd: Usage.command(instance), handler: self(), env: home ++ env),
         {:ok, _} <-
           call(
             conn,
             "initialize",
             %{
               "clientInfo" => %{
                 "name" => "hal_c2_desktop",
                 "title" => "HAL-C2 Desktop",
                 "version" => "0.1.0"
               },
               "capabilities" => %{"experimentalApi" => true}
             },
             15_000
           ) do
      Connection.notify(conn, "initialized", nil)
      {:ok, conn}
    else
      {:error, detail} when is_binary(detail) -> {:error, detail}
      _ -> {:error, "Could not start Codex. Check its installation."}
    end
  catch
    :exit, _ -> {:error, "Could not start Codex. Check its installation."}
  end

  defp call(conn, method, params, timeout) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  defp stop(conn) do
    Connection.stop(conn)
  catch
    :exit, _ -> :ok
  end

  defp error(instance, detail) do
    {:error,
     %{
       "_tag" => "ProviderSetupError",
       "instanceId" => instance,
       "operation" => "move",
       "detail" => detail,
       "message" => detail
     }}
  end
end

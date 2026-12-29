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

  A sign-in runs in a home of its own beside that one (`login/4`), and its login
  reaches the instance's only once the sign-in is kept (`signed_in/2`). One that is
  cancelled, expires or fails is dropped with its home (`drop/2`), so whatever its
  Codex writes, and whenever, the instance's own login is not touched.

  The account is remembered (`record/1`: its email and plan, and whether it is
  signed in) across sign-outs, so a signed-out instance still names it.
  `move/1` hands the login to another environment of the cluster: a refresh
  token is good on one machine at a time, so the source forgets it.
  """

  require Logger

  alias HalC2.Codex.Home
  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.Codex, as: Usage

  @method "chatgpt"
  @authorize "https://auth.openai.com/oauth/authorize"
  @first "Signed in with ChatGPT. Using Codex counts against your ChatGPT plan's usage limits."
  @signed_out "Codex is not signed in. Connect a ChatGPT account in its provider settings."
  @not_started "Could not start Codex. Check its installation."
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

  # The home a sign-in runs in, beside the instance's: `dir_name/1` has no dot, so it is
  # no other instance's home. The flow's id is cut to keep Codex's socket paths short.
  defp sign_in_dir(instance, flow_id),
    do: dir(instance) <> "." <> String.slice(flow_id, 0, 8)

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
  Which login HAL-C2 last gave `instance`: an opaque id that changes with each sign-in,
  adopted account and sign-out, and not when Codex renews the login's token. An app-server
  holds the login it started with, so one started under another id holds an earlier login
  (`HalC2.Codex.ThreadRuntime`). Nil until the first.
  """
  def login_id(instance), do: HalC2.Secrets.get(login_secret(instance))

  # Goes after the login itself: an app-server that starts between the two holds the new
  # login under the old id, and is only replaced once more than it needs.
  defp login_changed(instance),
    do: HalC2.Secrets.put(login_secret(instance), HalC2.Environment.uuid4())

  defp login_secret(instance), do: "codex-login-" <> dir_name(instance)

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
  account and its login are `HalC2.ProviderAuth`'s to save (`signed_in/2`), or to drop
  when the sign-in is not kept (`drop/2`). However it ends by itself, its Codex has
  stopped by then.
  """
  def login(instance, _method_id, server, flow_id) do
    first? = record(instance) == nil
    drop_all(instance)

    with {:ok, home} <- sign_in_home(instance, flow_id),
         {:ok, conn} <- open(instance, home) do
      try do
        sign_in(conn, server, flow_id, %{first?: first?, home: home})
      after
        stop(conn)
      end
    else
      {:error, detail} -> fail(detail)
    end
  end

  defp sign_in(conn, server, flow_id, result) do
    with {:ok, %{"authUrl" => url} = started} <-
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
          exit({:shutdown, {:signed_in, Map.put(result, :account, account)}})

        _ ->
          fail("Codex finished the ChatGPT sign-in but cannot read the account. Start again.")
      end
    else
      {:error, detail} when is_binary(detail) -> fail(detail)
      {:ok, _} -> fail("Codex did not offer a ChatGPT sign-in. Update Codex and try again.")
      _ -> fail("Codex could not start the ChatGPT sign-in. Update Codex and try again.")
    end
  end

  # Makes the sign-in's own home, owner-only as the instance's is.
  # The path is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp sign_in_home(instance, flow_id) do
    # Makes the secrets folder too, owner-only.
    _ = home(instance)
    dir = sign_in_dir(instance, flow_id)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    {:ok, dir}
  rescue
    error in File.Error ->
      {:error, "The ChatGPT sign-in could not be prepared: " <> Exception.message(error)}
  end

  @doc """
  Keeps a sign-in (`login/4`): its login becomes the instance's, in one step, and its
  account is remembered. The first account ever connected to the instance says what that
  costs: the message is returned, else nil. `{:error, message}` when the login cannot be
  put in place: the instance keeps the one it had.

  The instance's sessions hold the login they started with, so the idle ones stop now. A
  running turn finishes on the account it started with, its token renewed by Codex itself,
  and its session stops then. One that could not be stopped is not used again
  (`login_id/1`): the next turn starts Codex on the new login either way.

  A sign-in from before a release upgrade ran in the instance's own home, so its login is
  there already.
  """
  # Both paths are under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  def signed_in(instance, %{home: home} = result) do
    login = Path.join(home, "auth.json")

    # Owner-only, as Codex writes it.
    with :ok <- File.chmod(login, 0o600),
         :ok <- File.rename(login, Path.join(dir(instance), "auth.json")) do
      signed_in(instance, Map.delete(result, :home))
    else
      {:error, reason} ->
        {:error,
         "HAL-C2 could not save the ChatGPT login (#{:file.format_error(reason)}). " <>
           "This Codex keeps the account it had. Check the MC's secrets folder and sign in again."}
    end
  end

  def signed_in(instance, %{account: account, first?: first?}) do
    login_changed(instance)
    remember(instance, account)
    Limits.remember_account(instance, Usage.account(account))
    stop_sessions(instance)
    if first?, do: @first
  end

  @doc """
  Drops a sign-in (`login/4`): its home goes, with any login in it. The instance's own
  login and the account remembered are not touched. The home's links into the shared Codex
  home are removed, not followed.
  """
  def drop(instance, flow_id), do: remove(sign_in_dir(instance, flow_id))

  # Drops what any earlier sign-in of the instance left: one the MC did not live to end,
  # or whose Codex would not stop.
  # The folder is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp drop_all(instance) do
    dir = dir(instance)
    parent = Path.dirname(dir)
    names = with {:ok, names} <- File.ls(parent), do: names, else: (_ -> [])
    prefix = Path.basename(dir) <> "."
    for name <- names, String.starts_with?(name, prefix), do: remove(Path.join(parent, name))
    :ok
  end

  # The path is a sign-in's home under the MC's secrets (`sign_in_dir/2`).
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(home) do
    case File.rm_rf(home) do
      {:ok, _} ->
        :ok

      {:error, reason, _file} ->
        Logger.warning("codex: a sign-in's home was not removed: #{:file.format_error(reason)}")
    end
  end

  @doc """
  Drops a sign-in from before a release upgrade, which ran in the instance's own home, and
  returns what the user has to know, or nil. One that had finished is signed out, its login
  being the last one written. A login it may have written unfinished cannot be told from
  the instance's own, refreshed by a session since, so that one stays.
  """
  def drop_in_place(instance, true = _finished?) do
    signed_out(instance)
    "The sign-in had already finished, so this Codex was signed out."
  end

  # The path is under the MC's secrets (`home/1`).
  # sobelow_skip ["Traversal.FileModule"]
  def drop_in_place(instance, false) do
    if File.exists?(Path.join(dir(instance), "auth.json")) do
      "It started before HAL-C2 was updated, so this Codex may be signed in with its " <>
        "account. If it shows an account you do not want, sign out of it."
    end
  end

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
  answer and this sign-in's state, once. An address without the state could be
  someone else's, signing this machine in to their account. `{:ok, uri}` is the
  callback to deliver, or `{:error, detail}`, after which the sign-in still waits.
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

        match?([other] when other not in ["", pending.state], values.("state")) ->
          {:error,
           "This callback address belongs to another ChatGPT sign-in. " <>
             "Copy the whole address from the page this sign-in ended on, and paste it here."}

        values.("state") != [pending.state] ->
          {:error,
           "This is not the whole callback address. " <>
             "Copy the whole address from the browser's address bar, and paste it here."}

        not match?({[c], []} when c != "", {values.("code"), values.("error")}) and
            not match?({[], [e]} when e != "", {values.("code"), values.("error")}) ->
          {:error, "The callback address must carry one ChatGPT sign-in answer."}

        true ->
          {:ok, %{expected | query: URI.encode_query(params)}}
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
    drop_all(instance)

    case open(instance, home(instance)) do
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
    login_changed(instance)
    seen(instance, nil)
    Limits.remember_account(instance, @unauthenticated)
    :ok
  end

  # A turn that is running keeps its session until it ends; the next one starts
  # Codex again with the login the home has then, if any. A session this could not stop
  # is replaced by the next turn (`login_id/1`).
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
  there, and none starts until it is done (`HalC2.ProviderAuth.hold/2`): a sign-in that
  finished meanwhile would replace the login being moved, or the one just taken.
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
            login_changed(instance)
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
    with :ok <- may_manage(instance) do
      {:ok, _} = make_managed(instance)
      put_login!(instance, login)
      login_changed(instance)
      put_record(instance, Map.put(record, "signedIn", true))
      Limits.remember_account(instance, Usage.account(Map.put(record, "type", "chatgpt")))
      # As a sign-in here does (`signed_in/2`).
      stop_sessions(instance)
    end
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

  # A policy that says how Codex starts leaves no instance for HAL-C2's own Codex.
  defp may_manage(instance) do
    if not managed?(instance) and HalC2.ManagedPolicy.Providers.locks?("codex", "setupMode"),
      do:
        {:error,
         "#{HalC2.ManagedPolicy.current().organization}'s policy on that environment does not " <>
           "allow a ChatGPT account connected through HAL-C2."},
      else: :ok
  end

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

  # A fresh, initialized app-server of `instance` in `home`, the instance's own or a
  # sign-in's. One that does not initialize has stopped once this returns.
  defp open(instance, home) do
    Process.flag(:trap_exit, true)
    cmd = Usage.command(instance) ++ Home.login_args(instance)

    with {:ok, env} <- Home.shadow_env(instance, home),
         env = env ++ Home.instance_env(instance),
         {:ok, conn} <- Connection.start_link(cmd: cmd, handler: self(), env: env) do
      case initialize(conn) do
        {:ok, _} ->
          Connection.notify(conn, "initialized", nil)
          {:ok, conn}

        _ ->
          stop(conn)
          {:error, @not_started}
      end
    else
      {:error, detail} when is_binary(detail) -> {:error, detail}
      _ -> {:error, @not_started}
    end
  catch
    :exit, _ -> {:error, @not_started}
  end

  defp initialize(conn) do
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
    )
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

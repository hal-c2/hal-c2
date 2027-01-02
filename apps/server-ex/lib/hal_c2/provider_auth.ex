defmodule HalC2.ProviderAuth do
  @moduledoc """
  Signing a provider instance in on this MC (`provider.auth.*`), for the agents
  that keep their own credentials: ACP agents (`HalC2.Acp.Auth`), and Codex
  instances whose ChatGPT account HAL-C2 connects (`HalC2.Codex.ChatGpt`).

  One process per instance holds its `ProviderAuthState` and runs at most one
  sign-in. It starts with its first subscriber or request and stops once no one
  watches and nothing runs. The sign-in itself is a linked worker that reports
  `{:auth_interaction, flow, interaction, responder}` (a URL to open, or a login
  terminal's output) and `{:auth_verifying, flow}`, and exits `:normal` when the
  agent can open a session again (`{:shutdown, {:succeeded, message}}` when the
  success has something to say) or `{:shutdown, {:failed, message}}`; client
  responses go to the responder as `{:auth_response, response}`. A sign-in that
  has something to save once it is done exits `{:shutdown, {:signed_in, result}}`
  instead, and this process saves it (`signed_in/2` of the module) only if the
  instance still signs in the way the flow started under.

  A flow keeps the way it signs in (`kind/1`) from its start. A settings change
  that signs the instance in another way, such as a Codex instance switched to the
  Codex CLI's own login, cancels it and drops whatever login it may have written
  (the module's `drop/2`, when it has one), whatever step it had reached; a flow
  that finishes after such a change saves nothing either and ends cancelled, not
  succeeded. The idle state then names the new way's credential owner and methods.
  A flow cancelled any other way, or that expires, keeps nothing it wrote either,
  even once its sign-in finished.

  An Antigravity worker also reports `{:auth_started, flow}` once its runtime has
  answered: a browser sign-in with no Google link 30 seconds after that says Google was
  not reached, one whose runtime has not answered after 90 seconds says so, and one that
  expires before its link names which of the two it was.

  A module with a `drop/2` signs in beside the instance's login, not over it: only its
  `signed_in/2` puts the new login in place, so a flow that is not kept leaves the
  instance's as it is, one written meanwhile included. Such a flow ends once the
  programs its worker ran have stopped, and `drop/2` then removes what they wrote. When
  they do not stop in time the flow says so, and is dropped again once they have.

  A flow belongs to the client that started it (its `owner/2`; `nil` is the MC
  itself, which may act on any flow). Only the owner answers or cancels it, and while it runs no one else starts
  another; other clients see it running, without its address, code or id (`view/2`).
  Subscribers get the whole state with the owner under `"_owner"`, and each socket
  shows its client `view/2` of it. Signing out is anyone's, and runs off this process
  so that nothing starts meanwhile. So does anything that must not race a flow's
  new login (`hold/2`), such as a ChatGPT account's move: it commits only while no
  flow runs, and none starts until it is done.

  Instances that share one saved login (`login_key/1`) take turns: while one signs in or
  out, starting either on another is refused. Once one has, the others' sessions, which
  were working on the login as it was, stop as they do on their own sign-out, their agents
  are read anew, and whoever watches their sign-in is told (`tell_sharing/1`).
  """

  use GenServer, restart: :temporary

  require Logger

  @registry HalC2.ProviderAuth.Registry
  @supervisor HalC2.ProviderAuth.Supervisor
  @active ~w(starting waiting verifying)
  # How long an ended flow's programs get to stop: longer than a connection takes to
  # close its program's input, signal it and end its group (`HalC2.Subprocess.stop/2`).
  @stop_ms 10_000
  # How long an Antigravity sign-in may go without a Google link once its runtime has
  # answered, and how long that runtime may take to answer, before the user is told.
  @unreached_ms 30_000
  @not_started_ms 90_000
  @antigravity_not_started "Antigravity has not started after 90 seconds. Its runtime may be " <>
                             "stuck starting on this machine."
  @antigravity_unreached "Antigravity has not reached Google after 30 seconds. Check this " <>
                           "machine's network connection. Broken IPv6 is a common cause."
  @antigravity_never_reached "Antigravity could not reach Google. Check this machine's network " <>
                               "connection, then start sign-in again."
  @in_progress "Provider setup is already in progress."
  @not_active "This sign-in is no longer active in this client."
  @shared "Another provider instance is changing this shared sign-in. Finish or cancel it first."
  @shared_changed "This provider's shared sign-in changed."

  # --- RPCs ------------------------------------------------------------------------

  @doc "A `provider.auth.*` RPC for the client `owner` (see the moduledoc)."
  def handle("provider.auth.start", input, owner), do: start(input, owner)
  def handle("provider.auth.respond", input, owner), do: respond(input, owner)
  def handle("provider.auth.cancel", input, owner), do: cancel(input, owner)
  def handle("provider.auth.logout", input, owner), do: logout(input, owner)
  def handle("provider.auth.complete", input, owner), do: complete(input, owner)
  def handle(_method, _input, _owner), do: {:error, "unknown method"}

  @doc "`provider.auth.start`: signs in with a method (the first one by default)."
  def start(%{"instanceId" => instance} = input, owner \\ nil),
    do: call(instance, {:start, input["methodId"], owner})

  @doc "`provider.auth.respond`: answers the flow's current interaction."
  def respond(%{"instanceId" => instance} = input, owner \\ nil),
    do:
      call(
        instance,
        {:respond, input["flowId"], input["interactionId"], input["response"], owner}
      )

  @doc "`provider.auth.cancel`."
  def cancel(%{"instanceId" => instance} = input, owner \\ nil),
    do: call(instance, {:cancel, input["flowId"], owner})

  @doc "`provider.auth.logout`."
  def logout(%{"instanceId" => instance}, owner \\ nil),
    do: call(instance, {:logout, nil, owner})

  @doc """
  `provider.auth.complete`: the redirect URL of a browser sign-in, pasted from
  another device (Antigravity, and a ChatGPT sign-in of Codex).
  """
  def complete(%{"instanceId" => instance} = input, owner \\ nil) do
    if antigravity?(instance) or codex?(instance),
      do: call(instance, {:complete, input["flowId"], input["callbackUrl"], owner}),
      else: error(instance, "complete", "This provider does not accept a pasted redirect URL.")
  end

  @doc """
  Whether a bare `/logout` sent to a thread last run on `instance` signs it out here,
  rather than going to the agent (`HalC2.Orchestration`): Antigravity and Cursor, as
  upstream, and a Codex instance whose ChatGPT account HAL-C2 connected.
  """
  def logout_prompt?(instance) when is_binary(instance),
    do: codex?(instance) or HalC2.Acp.driver(instance) in ["antigravity", "cursor"]

  def logout_prompt?(_instance), do: false

  @doc """
  Whether the sign-in of `instance`, or of an instance that shares its saved login
  (`login_key/1`), is changing: a sign-in or a sign-out runs. A turn does not start
  on it meanwhile (upstream's `ProviderAdapterRegistry`).
  """
  def changing?(instance) do
    key = login_key(instance)

    Enum.any?(running(), fn {other, server} ->
      (other == instance or (key != nil and login_key(other) == key)) and
        ask(server, :changing?)
    end)
  end

  # A process too busy to answer is ending a sign-in whose agent is slow to stop
  # (`end_flow/3`), so the answer is yes; one that has gone has nothing running.
  defp ask(server, question) do
    GenServer.call(server, question, 5_000)
  catch
    :exit, {:timeout, _} -> true
    :exit, _ -> false
  end

  @doc """
  The saved login an instance signs in with, or nil for one that does not sign in
  here: instances with equal keys share it, so a change to one changes all of them.
  """
  def login_key(instance) do
    if HalC2.Acp.agent?(instance) or codex?(instance),
      do: auth_module(kind(instance)).login_key(instance)
  end

  # The instances with a sign-in process, and their processes: the registry's other keys
  # are the logins those are changing (`claim/1`) and `HalC2.Acp.Discovery`'s.
  defp running do
    Registry.select(@registry, [
      {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [{{:"$1", :"$2"}}]}
    ])
  rescue
    ArgumentError -> []
  end

  @doc """
  Reads a running instance's sign-in methods again (`server.refreshProviders`); the
  ones already listed stay if the agent cannot say.
  """
  def refresh(instance) do
    case lookup(instance) do
      [{server, _}] -> send(server, :refresh)
      [] -> :ok
    end

    :ok
  end

  @doc """
  The owner a socket on `node` acts as: its paired session, so a device's sockets are
  one client, or for the MC's own token (`nil`) that MC's local tools, one client too.
  A sign-in may run on another MC of the cluster than the socket's, and a session, or
  the own token, means something only on its own MC, so each is qualified by its node.
  """
  def owner(session, node \\ node())
  def owner(nil, node), do: "own-token@#{node}"
  def owner(session, node), do: "session:#{session}@#{node}"

  @doc """
  What the client `viewer` (`nil`: the MC itself, which sees all) is shown of a state
  a subscriber got: someone else's flow without its id, address, interaction or expiry.
  """
  def view(auth, viewer) do
    {owner, auth} = Map.pop(auth, "_owner")

    if owner == nil or viewer == nil or owner == viewer do
      auth
    else
      Map.merge(auth, %{
        "flowId" => nil,
        "authorizationUrl" => nil,
        "interaction" => nil,
        "expiresAt" => nil,
        "message" =>
          if(auth["phase"] in @active,
            do: "Sign-in is in progress in another client.",
            else: auth["message"]
          )
      })
    end
  end

  @doc """
  Runs `commit` for `instance` while no sign-in or sign-out of it runs, and none
  starts until `commit` returns: a flow that is kept puts its login in place of the
  instance's, so one that finished meanwhile would replace what `commit` writes, or
  the login it is moving. One process decides both, so nothing starts between the
  check and the commit. Returns what `commit` returns, else `{:error,
  :signing_in}` while a sign-in runs, `{:error, :changing}` while a sign-out or
  another hold runs, or `{:error, :failed}` when `commit` crashed. `instance` need
  not sign in here yet: a Codex instance a ChatGPT account moves to becomes one.
  """
  def hold(instance, commit) when is_function(commit, 0) do
    # `commit` bounds itself (a move's call to the other MC does).
    ask_running(instance, {:hold, commit}, :infinity)
  end

  @doc "Whether a sign-in is running for an instance."
  def signing_in?(instance) do
    case lookup(instance) do
      [{server, _}] -> ask(server, :signing_in?)
      [] -> false
    end
  end

  @doc """
  Adds `pid` as a subscriber under `ref` (`HalC2.Watchers`); it gets
  `{:hal_c2_provider_auth, instance, state}`.
  """
  def subscribe(instance, pid, ref \\ nil), do: call(instance, {:subscribe, pid, ref})

  def unsubscribe(instance, pid, ref \\ nil) do
    case lookup(instance) do
      [{server, _}] -> GenServer.cast(server, {:unsubscribe, pid, ref})
      [] -> :ok
    end
  end

  # The registry is gone with the services it belongs to (a scenario's teardown):
  # nothing is subscribed any more.
  defp lookup(instance) do
    Registry.lookup(@registry, instance)
  rescue
    ArgumentError -> []
  end

  defp call(instance, message) do
    if HalC2.Acp.agent?(instance) or codex?(instance),
      do: ask_running(instance, message, 60_000),
      else: error(instance, "start", "This provider does not sign in here.")
  end

  # Asks the instance's process, started if it has none. One no one needs any more stops
  # (`maybe_stop/1`), and may do so with this request still unread: a new one is asked then.
  defp ask_running(instance, message, timeout) do
    server =
      case DynamicSupervisor.start_child(@supervisor, {__MODULE__, instance}) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    try do
      GenServer.call(server, message, timeout)
    catch
      :exit, {reason, _} when reason in [:normal, :noproc] -> :stopped
    end
    |> case do
      :stopped -> ask_running(instance, message, timeout)
      reply -> reply
    end
  end

  def start_link(instance),
    do: GenServer.start_link(__MODULE__, instance, name: {:via, Registry, {@registry, instance}})

  # --- server ----------------------------------------------------------------------

  @impl true
  def init(instance) do
    Process.flag(:trap_exit, true)
    # A change of how the instance signs in ends its flow.
    :ok = HalC2.Settings.watch(self())

    {:ok,
     read_methods(%{
       instance: instance,
       auth: idle(instance, nil),
       methods: nil,
       watchers: %{},
       flow: nil,
       stopping: nil,
       # The ended flows whose programs have not stopped yet, by the monitor of each.
       leaving: %{},
       # The saved login being changed (`claim/1`), while a flow or a sign-out runs.
       claim: nil,
       kind: kind(instance)
     })}
  end

  # A process from before a release upgrade watches no settings, and neither it nor
  # its flow knows its kind: both take the instance's current one, and the idle
  # state is read again once settings are watched. A flow from before sign-ins had a home
  # of their own runs in the instance's (`in_place?`), and a login it noted goes.
  @impl true
  def code_change(_old_vsn, state, _extra) do
    kind = kind(state.instance)
    unless Map.has_key?(state, :kind), do: send(self(), :watch_settings)

    {:ok,
     state
     |> Map.put_new(:kind, kind)
     |> Map.update!(:flow, fn
       %{} = flow -> Map.merge(%{kind: kind, in_place?: true}, Map.delete(flow, :before))
       nil -> nil
     end)
     |> Map.put_new(:claim, nil)
     |> Map.put_new(:leaving, %{})}
  end

  # The methods of the way the instance signs in now, as `{:methods, kind, result}`;
  # an instance that does not sign in here has none.
  defp read_methods(%{kind: :none} = state),
    do: %{state | methods: [], auth: Map.put(state.auth, "methods", [])}

  defp read_methods(%{instance: instance, kind: kind} = state) do
    server = self()
    module = auth_module(kind)
    Task.start(fn -> send(server, {:methods, kind, module.methods(instance)}) end)
    state
  end

  defp idle(instance, message) do
    %{
      "instanceId" => instance,
      "phase" => "idle",
      "flowId" => nil,
      "authorizationUrl" => nil,
      "expiresAt" => nil,
      "message" => message,
      "interaction" => nil,
      "credentialOwner" => credential_owner(instance),
      "_owner" => nil
    }
  end

  defp credential_owner(instance), do: if(codex?(instance), do: "hal-c2", else: "provider")

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    {:reply, {:ok, state.auth}, %{state | watchers: watchers}}
  end

  def handle_call(:signing_in?, _from, state), do: {:reply, state.flow != nil, state}

  def handle_call(:changing?, _from, state),
    do: {:reply, state.flow != nil or state.stopping != nil, state}

  def handle_call({:start, _method, _owner}, _from, %{stopping: %{}} = state),
    do: {:reply, error(state.instance, "start", @in_progress), state}

  def handle_call({:start, _method, owner}, _from, %{flow: %{} = flow} = state) do
    if owns?(flow, owner),
      do: {:reply, {:ok, view(state.auth, owner)}, state},
      else: {:reply, error(state.instance, "start", @in_progress), state}
  end

  def handle_call({:start, method_id, owner}, _from, state) do
    methods = state.methods || []

    method_id =
      cond do
        antigravity?(state.instance) -> HalC2.Acp.Antigravity.config(state.instance)["authMethod"]
        codex?(state.instance) -> method_id || "chatgpt"
        true -> method_id || default_method(state.instance, methods)
      end

    refusal =
      case kind(state.instance) do
        :codex -> nil
        # Switched away since `call/2` let the request through.
        :none -> "This provider does not sign in here."
        _acp -> HalC2.Acp.sign_in_refusal(state.instance)
      end

    if refusal do
      {:reply, error(state.instance, "start", refusal), state}
    else
      start_flow(method_id, methods, owner, state)
    end
  end

  def handle_call({:respond, flow_id, interaction_id, response, owner}, _from, state) do
    interaction = state.auth["interaction"]

    cond do
      terminal_closed?(state, flow_id, response, owner) ->
        detail = "The provider sign-in terminal is no longer available."
        {:reply, error(state.instance, "respond", detail), state}

      not active?(state, flow_id, owner) ->
        {:reply, error(state.instance, "respond", @not_active), state}

      is_pid(state.flow.responder) and is_map(interaction) and is_map(response) and
        interaction["id"] == interaction_id and interaction["type"] == response["type"] ->
        send(state.flow.responder, {:auth_response, response})
        {:reply, {:ok, view(state.auth, owner)}, state}

      true ->
        {:reply,
         error(state.instance, "respond", "This sign-in interaction is no longer available."),
         state}
    end
  end

  def handle_call({:cancel, flow_id, owner}, _from, state) do
    if active?(state, flow_id, owner) do
      state = release(end_flow(state, "cancelled", text(state, :cancelled)))
      {:reply, {:ok, view(state.auth, owner)}, state}
    else
      {:reply, error(state.instance, "cancel", @not_active), state}
    end
  end

  def handle_call({:complete, flow_id, url, owner}, _from, state) do
    interaction = state.auth["interaction"]

    result =
      cond do
        not active?(state, flow_id, owner) ->
          {:error, @not_active}

        # Its link is gone from the state once the address was sent.
        state.flow[:callback] ->
          {:error, text(state, :sent)}

        not is_map(interaction) ->
          {:error, text(state, :no_link)}

        # The flow's own way of signing in, whatever the instance's is now.
        state.flow.kind == :acp ->
          {:error, "This provider does not accept a pasted redirect URL."}

        true ->
          auth = auth_module(state.flow.kind)

          with {:ok, pending} <- authorization(auth, interaction["url"]),
               {:ok, uri} <- auth.validate_callback(pending, to_string(url || "")),
               :ok <- auth.forward_callback(uri),
               do: :ok
      end

    case result do
      :ok ->
        state =
          publish(put_in(state.flow[:callback], true), %{
            "phase" => "verifying",
            "interaction" => nil,
            "authorizationUrl" => nil,
            "message" => text(state, :finishing)
          })

        {:reply, {:ok, view(state.auth, owner)}, state}

      {:error, detail} ->
        {:reply, error(state.instance, "complete", detail), state}
    end
  end

  def handle_call({:hold, _commit}, _from, %{flow: %{}} = state),
    do: {:reply, {:error, :signing_in}, state}

  def handle_call({:hold, _commit}, _from, %{stopping: %{}} = state),
    do: {:reply, {:error, :changing}, state}

  # Like a sign-out, the commit runs off this process, which meanwhile refuses to
  # start a sign-in; the caller is answered with its result.
  def handle_call({:hold, commit}, from, state) do
    server = self()
    worker = spawn_link(fn -> send(server, {:held, self(), commit.()}) end)
    {:noreply, %{state | stopping: %{from: from, worker: worker, hold: true}}}
  end

  def handle_call({:logout, _session, _owner}, _from, %{stopping: %{}} = state),
    do: {:reply, error(state.instance, "logout", "Provider setup is already stopping."), state}

  # The agent signs out off this process, which meanwhile refuses to start a sign-in;
  # the caller is answered once it is done. Signing out of a login another instance is
  # changing is refused, with this instance's own flow left alone.
  def handle_call({:logout, session, owner}, from, state) do
    case claim(state) do
      {:ok, state} -> sign_out(session, owner, from, state)
      :taken -> {:reply, error(state.instance, "logout", @shared), state}
    end
  end

  defp sign_out(session, owner, from, state) do
    state =
      if state.flow, do: end_flow(state, "idle", text(state, :logout_ends)), else: state

    instance = state.instance
    server = self()

    worker =
      spawn_link(fn ->
        result = auth_module(kind(instance)).logout(instance, session)
        if result == :ok, do: tell_sharing(instance)
        send(server, {:logged_out, self(), result})
      end)

    {:noreply, %{state | stopping: %{from: from, worker: worker, owner: owner}}}
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    maybe_stop(%{state | watchers: HalC2.Watchers.remove(state.watchers, pid, ref)})
  end

  @impl true
  def handle_info({:methods, kind, {:ok, methods}}, %{kind: kind} = state) do
    state = %{state | methods: methods}
    {:noreply, publish(state, %{"methods" => methods})}
  end

  # Methods already listed stay; the user is told why they could not be read again.
  def handle_info({:methods, kind, {:error, message}}, %{kind: kind} = state) do
    state = %{state | methods: state.methods || []}
    {:noreply, publish(state, %{"methods" => state.methods, "message" => message})}
  end

  # The methods of a way the instance no longer signs in.
  def handle_info({:methods, _kind, _result}, state), do: {:noreply, state}

  # A read started before a release upgrade (`code_change/3`).
  def handle_info({:methods, result}, state),
    do: handle_info({:methods, state.kind, result}, state)

  def handle_info(:refresh, state), do: {:noreply, read_methods(state)}

  # Another instance changed the login this one shares (`tell_sharing/1`): what its last
  # sign-in said no longer holds. One that started since says how it goes itself.
  def handle_info(:shared_changed, %{flow: nil, stopping: nil} = state) do
    auth = Map.merge(idle(state.instance, @shared_changed), methods(state))
    {:noreply, publish(state, auth)}
  end

  def handle_info({:held, worker, result}, %{stopping: %{worker: worker, hold: true}} = state),
    do: released(state, result)

  def handle_info({:EXIT, worker, reason}, %{stopping: %{worker: worker, hold: true}} = state)
      when reason != :normal do
    Logger.warning("#{state.instance} held change failed: #{hidden(state, reason)}")
    released(state, {:error, :failed})
  end

  def handle_info({:logged_out, worker, result}, %{stopping: %{worker: worker}} = state),
    do: logged_out(state, result)

  def handle_info({:EXIT, worker, reason}, %{stopping: %{worker: worker}} = state)
      when reason != :normal do
    Logger.warning("#{state.instance} sign-out failed: #{hidden(state, reason)}")
    logged_out(state, {:error, text(state, :logout_failed)})
  end

  def handle_info(
        {:auth_interaction, flow_id, interaction, responder},
        %{flow: %{id: flow_id}} = state
      ) do
    state = put_in(state.flow.responder, responder)

    url = if interaction["type"] in ["browser", "deviceCode"], do: interaction["url"]

    {:noreply,
     publish(state, %{
       "phase" => "waiting",
       "interaction" => interaction,
       "authorizationUrl" => url,
       "message" => text(state, :waiting)
     })}
  end

  def handle_info({:auth_verifying, flow_id}, %{flow: %{id: flow_id}} = state) do
    state = put_in(state.flow.responder, nil)

    {:noreply,
     publish(state, %{
       "phase" => "verifying",
       "interaction" => nil,
       "authorizationUrl" => nil,
       "message" => text(state, :verifying)
     })}
  end

  def handle_info({:auth_started, flow_id}, %{flow: %{id: flow_id}} = state) do
    hint_after(flow_id, :unreached, @unreached_ms)
    {:noreply, put_in(state.flow[:started], true)}
  end

  # Only a sign-in still without its link is told; one whose runtime has answered since
  # is no longer waiting for it to start.
  def handle_info({:hint, flow_id, hint}, %{flow: %{id: flow_id} = flow} = state) do
    if state.auth["phase"] == "starting" and (hint == :unreached or flow[:started] != true),
      do: {:noreply, publish(state, %{"message" => text(state, hint)})},
      else: {:noreply, state}
  end

  def handle_info({:expire, flow_id}, %{flow: %{id: flow_id}} = state),
    do: {:noreply, release(end_flow(state, "failed", text(state, expired(state))))}

  # The instance signs in another way now: its flow is over, and its idle state
  # names the new way.
  def handle_info({:hal_c2_settings, _mc, _settings}, state) do
    kind = kind(state.instance)
    state = end_outlived(state, kind)
    maybe_stop(if kind == state.kind, do: state, else: switch_kind(state, kind))
  end

  # Settings are watched from a release upgrade on (`code_change/3`), and the idle
  # state from before may name a way the instance no longer signs in.
  def handle_info(:watch_settings, state) do
    :ok = HalC2.Settings.watch(self())
    kind = kind(state.instance)
    maybe_stop(switch_kind(end_outlived(state, kind), kind))
  end

  def handle_info({:EXIT, worker, reason}, %{flow: %{worker: worker} = flow} = state) do
    outlived? = flow.kind != kind(state.instance)

    # The worker stopped what it ran before it ended.
    state =
      case reason do
        # A sign-in that outlived the way it signs in saves nothing and does not
        # succeed, even if it ended before this process heard of the change.
        _ when outlived? ->
          unkept(state, "cancelled", text(state, :mode_changed), ended(reason))

        :normal ->
          succeeded(state, text(state, :succeeded))

        {:shutdown, {:signed_in, result}} ->
          case auth_module(flow.kind).signed_in(state.instance, result) do
            {:error, message} ->
              unkept(state, "failed", message)

            message ->
              drop(state, flow, :stopped)
              succeeded(state, message || text(state, :succeeded))
          end

        {:shutdown, {:succeeded, message}} ->
          succeeded(state, message)

        {:shutdown, {:failed, message}} ->
          unkept(state, "failed", message)

        other ->
          Logger.warning("#{state.instance} sign-in failed: #{hidden(state, other)}")
          unkept(state, "failed", "Sign-in failed. Start again.")
      end

    maybe_stop(%{state | flow: nil})
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # A program of an ended flow has stopped at last: what it wrote since goes.
  def handle_info({:DOWN, ref, :process, _pid, _}, %{leaving: leaving} = state)
      when is_map_key(leaving, ref) do
    {flow, leaving} = Map.pop!(leaving, ref)
    drop(state, flow, :stopped)
    maybe_stop(%{state | leaving: leaving})
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    maybe_stop(%{state | watchers: Map.delete(state.watchers, pid)})
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- helpers ---------------------------------------------------------------------

  # Drops what the ended `flow` left beside the instance's login, for the modules whose
  # sign-in writes one HAL-C2 keeps. It only removes files, never calling the
  # agent, so it runs on this process. What the user has to know of it, or nil. `ended`
  # is `:finished` when the sign-in itself succeeded, `:running` when its programs may
  # still write, else `:stopped`.
  defp drop(state, flow, ended) do
    module = auth_module(flow.kind)

    cond do
      not exports?(module, :drop, 2) ->
        nil

      flow.in_place? ->
        module.drop_in_place(state.instance, ended == :finished)

      true ->
        module.drop(state.instance, flow.id)
        if ended == :running, do: text(state, :not_stopped)
    end
  end

  defp ended(:normal), do: :finished
  defp ended({:shutdown, {how, _}}) when how in [:signed_in, :succeeded], do: :finished
  defp ended(_reason), do: :stopped

  defp exports?(module, function, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, arity)

  defp end_outlived(%{flow: %{kind: kind}} = state, kind), do: state
  defp end_outlived(%{flow: nil} = state, _kind), do: state

  defp end_outlived(state, _kind),
    do: end_flow(state, "cancelled", text(state, :mode_changed))

  # The idle state of the way the instance signs in now: its credential owner, and its
  # methods once they are read again.
  defp switch_kind(state, kind) do
    state = %{state | kind: kind, methods: nil, auth: Map.delete(state.auth, "methods")}
    publish(read_methods(state), %{"credentialOwner" => credential_owner(state.instance)})
  end

  defp released(state, result) do
    GenServer.reply(state.stopping.from, result)
    maybe_stop(%{state | stopping: nil})
  end

  # Signed out, or not: the flow is gone either way, and so is its owner.
  defp logged_out(state, result) do
    %{from: from, owner: owner} = state.stopping
    state = %{state | stopping: nil}

    # A Codex instance's status names its account, which is gone now.
    if result == :ok and codex?(state.instance), do: HalC2.Settings.notify_providers()

    {phase, message} =
      case result do
        :ok -> {"idle", text(state, :signed_out)}
        # The agent's own words for it, as the caller gets them.
        {:error, detail} when state.kind == :acp -> {"failed", detail}
        {:error, _} -> {"failed", text(state, :logout_failed)}
      end

    state = %{state | auth: Map.merge(idle(state.instance, message), methods(state))}
    state = publish(state, %{"phase" => phase})

    GenServer.reply(
      from,
      case result do
        :ok -> {:ok, view(state.auth, owner)}
        {:error, detail} -> error(state.instance, "logout", detail)
      end
    )

    maybe_stop(state)
  end

  # Why a flow that ran out of time did: an Antigravity one that never got its Google link
  # did not expire on the user.
  defp expired(%{flow: %{kind: :antigravity} = flow, auth: %{"phase" => "starting"}}),
    do: if(flow[:started], do: :never_reached, else: :no_answer)

  defp expired(_state), do: :expired

  defp hint_after(flow_id, hint, ms) do
    # Shorter in tests, by the hint.
    ms = Application.get_env(:hal_c2, :provider_auth_hint_ms, %{})[hint] || ms
    Process.send_after(self(), {:hint, flow_id, hint}, ms)
  end

  # Whether `owner` may act on the running flow `flow_id`: its own, unexpired.
  defp active?(%{flow: %{id: flow_id} = flow}, flow_id, owner),
    do: owns?(flow, owner) and System.system_time(:millisecond) < flow.expires

  defp active?(_state, _flow_id, _owner), do: false

  defp owns?(flow, owner), do: owner == nil or flow.owner == owner

  # Whether `response` is typed at the terminal of `owner`'s own sign-in after it closed:
  # its login is being checked, or the sign-in is over.
  defp terminal_closed?(%{flow: nil} = state, flow_id, %{"type" => "terminal"}, owner),
    do:
      flow_id != nil and state.auth["flowId"] == flow_id and owner in [nil, state.auth["_owner"]]

  defp terminal_closed?(state, flow_id, %{"type" => "terminal"}, owner),
    do: state.auth["phase"] == "verifying" and active?(state, flow_id, owner)

  defp terminal_closed?(_state, _flow_id, _response, _owner), do: false

  defp start_flow(method_id, methods, owner, state) do
    instance = state.instance
    kind = kind(instance)
    # Without a list there is nothing to check it against: the flow asks the agent itself,
    # and says what went wrong, or picks the agent's first method when none was named.
    advertised? = methods == [] or Enum.any?(methods, &(&1["id"] == method_id))

    if advertised? and (method_id != nil or kind == :acp) do
      case claim(state) do
        {:ok, state} -> run_flow(method_id, owner, kind, state)
        :taken -> {:reply, error(instance, "start", @shared), state}
      end
    else
      detail = "The provider did not advertise this sign-in method."
      {:reply, error(instance, "start", detail), state}
    end
  end

  # Takes the saved login the instance signs in with, so no other instance that shares it
  # (`login_key/1`) changes it meanwhile. ACP does not say where an agent keeps its login,
  # so instances of one agent are taken to share it. The registry lets go of what a process
  # that died had taken.
  defp claim(state) do
    case login_key(state.instance) do
      key when key in [nil, state.claim] ->
        {:ok, state}

      key ->
        case Registry.register(@registry, {:login, key}, nil) do
          {:ok, _} -> {:ok, %{let_go(state) | claim: key}}
          {:error, {:already_registered, _}} -> :taken
        end
    end
  end

  # Lets go of the login once neither a flow nor a sign-out runs.
  defp release(%{flow: nil, stopping: nil} = state), do: let_go(state)
  defp release(state), do: state

  defp let_go(%{claim: nil} = state), do: state

  defp let_go(state) do
    Registry.unregister(@registry, {:login, state.claim})
    %{state | claim: nil}
  end

  defp run_flow(method_id, owner, kind, state) do
    flow_id = HalC2.Environment.uuid4()
    timeout = Application.get_env(:hal_c2, :provider_auth_timeout_ms, 300_000)
    expires = System.system_time(:millisecond) + timeout
    server = self()
    instance = state.instance
    module = auth_module(kind)
    worker = spawn_link(fn -> module.login(instance, method_id, server, flow_id) end)

    Process.send_after(self(), {:expire, flow_id}, timeout)
    if kind == :antigravity, do: hint_after(flow_id, :not_started, @not_started_ms)

    flow = %{
      id: flow_id,
      worker: worker,
      responder: nil,
      owner: owner,
      expires: expires,
      kind: kind,
      in_place?: false,
      made_with: if(kind == :acp, do: HalC2.Acp.SignIn.made_with(instance)),
      # What an Antigravity flow calls itself, whatever the settings say meanwhile.
      browser?: kind == :antigravity and google?(instance)
    }

    state =
      publish(%{state | flow: flow}, %{
        "phase" => "starting",
        "flowId" => flow_id,
        "expiresAt" => iso(expires),
        "message" => text(state, :starting),
        "interaction" => nil,
        "authorizationUrl" => nil,
        "_owner" => owner
      })

    {:reply, {:ok, view(state.auth, owner)}, state}
  end

  # Called with the flow that succeeded still in `state`.
  defp succeeded(state, message) do
    # Remembered first, so whoever reads the agent anew finds it signed in. A flow from
    # before a release upgrade did not note what it was made with.
    HalC2.Acp.SignIn.confirm(state.instance, state.flow[:made_with])

    # The agent reads its new credentials when it is next started; a Codex
    # instance's sessions start Codex in its home each time.
    if state.flow.kind != :codex, do: HalC2.Acp.forget(state.instance)
    tell_sharing(state.instance)
    HalC2.Settings.notify_providers()
    # The account the sign-in connected is the methods' to name now.
    state = maybe_reload_methods(state)
    finish(state, "succeeded", message)
  end

  # The login of `instance` changed, and with it that of every instance sharing it
  # (`login_key/1`). The caller still holds the login (`claim/1`), so none of them starts a
  # turn or a sign-in before its sessions have stopped.
  defp tell_sharing(instance) do
    key = login_key(instance)

    sharing =
      for other <- HalC2.Acp.instances(),
          other != instance and key != nil and login_key(other) == key,
          do: other

    for other <- sharing do
      HalC2.Acp.Antigravity.stop_sessions(other)
      HalC2.Acp.forget(other)
      for {server, _} <- lookup(other), do: send(server, :shared_changed)
    end

    if sharing != [], do: HalC2.Settings.notify_providers()
  end

  defp maybe_reload_methods(state) do
    if state.flow.kind == :codex do
      {:ok, methods} = auth_module(:codex).methods(state.instance)
      %{state | methods: methods, auth: Map.put(state.auth, "methods", methods)}
    else
      state
    end
  end

  # Ends the running flow, which is not kept: its worker is killed, and the programs it
  # ran are waited for, so none writes a login once `drop/3` has looked. The worker may
  # already have exited, its EXIT queued before the unlink.
  defp end_flow(%{flow: flow} = state, phase, message) do
    programs = programs(flow)
    Process.unlink(flow.worker)
    Process.exit(flow.worker, :kill)

    ended =
      receive do
        {:EXIT, worker, reason} when worker == flow.worker -> ended(reason)
      after
        0 -> :stopped
      end

    running = await_stopped(programs)
    leaving = if flow.in_place?, do: %{}, else: Map.new(running, &{&1, flow})
    state = unkept(state, phase, message, if(running == [], do: ended, else: :running))
    %{state | flow: nil, leaving: Map.merge(state.leaving, leaving)}
  end

  # Monitors of a flow's worker and the programs it runs (the connections linked to it),
  # for the modules whose sign-in writes a login HAL-C2 keeps. A program started after this
  # and before the worker's end is not seen, but was never asked to sign in.
  defp programs(flow) do
    with true <- exports?(auth_module(flow.kind), :drop, 2),
         {:links, links} <- Process.info(flow.worker, :links) do
      for pid <- [flow.worker | links], is_pid(pid), pid != self(), do: Process.monitor(pid)
    else
      _ -> []
    end
  end

  # Waits for the monitored programs to stop; the monitors of those that have not in time.
  defp await_stopped(refs) do
    timeout = Application.get_env(:hal_c2, :provider_auth_stop_ms, @stop_ms)
    deadline = System.monotonic_time(:millisecond) + timeout

    Enum.reject(refs, fn ref ->
      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> true
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> false
      end
    end)
  end

  # Drops a flow that is not kept (`drop/3`) and says how it ended.
  defp unkept(state, phase, message, ended \\ :stopped) do
    note = drop(state, state.flow, ended)
    finish(state, phase, if(note, do: String.trim("#{message} #{note}"), else: message))
  end

  # A finished flow keeps its id, so clients can tell which sign-in ended.
  defp finish(state, phase, message) do
    publish(state, %{
      "phase" => phase,
      "interaction" => nil,
      "authorizationUrl" => nil,
      "expiresAt" => nil,
      "message" => message
    })
  end

  defp publish(state, patch) do
    state = %{state | auth: Map.merge(state.auth, patch)}
    broadcast(state)
    state
  end

  defp broadcast(state) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_provider_auth, state.instance, state.auth})
  end

  defp methods(%{methods: nil}), do: %{}
  defp methods(%{methods: methods}), do: %{"methods" => methods}

  defp maybe_stop(%{watchers: watchers, flow: nil, stopping: nil, leaving: leaving} = state)
       when map_size(watchers) == 0 and map_size(leaving) == 0,
       do: {:stop, :normal, state}

  defp maybe_stop(state), do: {:noreply, release(state)}

  # The instance's configured method, else the first one the agent listed.
  defp default_method(instance, methods),
    do: HalC2.Acp.SessionSignIn.configured(instance) || (List.first(methods) || %{})["id"]

  defp antigravity?(instance), do: HalC2.Acp.driver(instance) == "antigravity"

  defp codex?(instance), do: HalC2.Codex.ChatGpt.managed?(instance)

  # How `instance` signs in here now: through Google (Antigravity), with a ChatGPT
  # account HAL-C2 connects (Codex), as any other ACP agent does, or not here at all
  # (`:none`, such as a Codex instance on the Codex CLI's own login).
  defp kind(instance) do
    cond do
      antigravity?(instance) -> :antigravity
      codex?(instance) -> :codex
      HalC2.Acp.agent?(instance) -> :acp
      true -> :none
    end
  end

  # `:provider_auth_module` stands in for all of them in the property tests.
  defp auth_module(kind) do
    Application.get_env(:hal_c2, :provider_auth_module) ||
      case kind do
        :antigravity -> HalC2.Acp.Antigravity.Auth
        :codex -> HalC2.Codex.ChatGpt
        :acp -> HalC2.Acp.Auth
      end
  end

  defp authorization(auth, url) when is_binary(url) do
    case auth.authorization(url) do
      {:ok, pending} -> {:ok, pending}
      :error -> {:error, "This sign-in is no longer active in this client."}
    end
  end

  defp authorization(_auth, _url),
    do: {:error, "This sign-in is no longer active in this client."}

  # What a flow says at each step: Antigravity names Google, a Codex ChatGPT
  # sign-in OpenAI, others are generic. A running flow speaks as it started.
  defp text(%{flow: %{kind: :antigravity} = flow, instance: instance}, key) do
    # A flow from before a release upgrade did not note it.
    browser? = Map.get_lazy(flow, :browser?, fn -> google?(instance) end)
    antigravity_text(browser?, key)
  end

  defp text(%{flow: %{kind: kind}, instance: instance}, key), do: text(kind, instance, key)
  defp text(%{instance: instance}, key), do: text(kind(instance), instance, key)

  defp text(:antigravity, instance, key), do: antigravity_text(google?(instance), key)
  defp text(:codex, _instance, key), do: codex_text(key)
  defp text(_kind, _instance, key), do: generic_text(key)

  defp codex_text(key) do
    case key do
      :starting ->
        "Starting ChatGPT sign-in."

      :waiting ->
        "Open the ChatGPT sign-in link. If you are remote, paste the callback address here."

      :verifying ->
        "Checking the ChatGPT account."

      :succeeded ->
        "Signed in with ChatGPT."

      :expired ->
        "ChatGPT sign-in expired. Start sign-in again."

      :cancelled ->
        "ChatGPT sign-in was cancelled."

      :mode_changed ->
        "ChatGPT sign-in was cancelled: this Codex no longer signs in through HAL-C2."

      :not_stopped ->
        "This Codex keeps the account it had, but the Codex that ran the sign-in has not stopped yet."

      :no_link ->
        "Wait for the ChatGPT sign-in link before you paste a callback address."

      :sent ->
        "The callback address was already sent. Wait for Codex to finish."

      :finishing ->
        "Waiting for Codex to finish the ChatGPT sign-in."

      :logout_ends ->
        nil

      :signed_out ->
        "Signed out of ChatGPT."

      :logout_failed ->
        "Could not sign out of ChatGPT. Try again."
    end
  end

  defp generic_text(key) do
    case key do
      :starting -> "Starting sign-in."
      :waiting -> "Complete sign-in to continue."
      :verifying -> "Checking provider sign-in."
      :succeeded -> "Sign-in complete."
      :expired -> "Sign-in expired. Start again."
      :cancelled -> "Sign-in cancelled."
      :mode_changed -> "Sign-in cancelled: the provider's sign-in settings changed."
      :logout_ends -> nil
      :signed_out -> "Signed out."
      :logout_failed -> "Could not sign out. Try again."
    end
  end

  # Whether an Antigravity instance signs in with Google in a browser, not with an API key.
  defp google?(instance),
    do: HalC2.Acp.Antigravity.browser?(HalC2.Acp.Antigravity.config(instance)["authMethod"])

  defp antigravity_text(browser?, key) do
    case key do
      :starting when browser? -> "Starting Google sign-in."
      :starting -> "Checking credentials."
      :not_started -> @antigravity_not_started
      :unreached when browser? -> @antigravity_unreached
      :unreached -> "Checking credentials."
      :no_answer -> "Antigravity did not respond. Its runtime may not run on this machine."
      :never_reached when browser? -> @antigravity_never_reached
      :never_reached -> antigravity_text(browser?, :expired)
      :waiting -> "Open the Google sign-in link. If you are remote, paste the redirect URL here."
      :verifying -> "Checking Antigravity access and models."
      :succeeded when browser? -> "Signed in with Google."
      :succeeded -> "Connected to Antigravity."
      :expired when browser? -> "Google sign-in expired. Start sign-in again."
      :expired -> "Connecting to Antigravity took too long. Connect again."
      :cancelled when browser? -> "Google sign-in was cancelled."
      :cancelled -> "Connecting to Antigravity was cancelled."
      :mode_changed when not browser? -> "Connecting was cancelled: its settings changed."
      :mode_changed -> "Google sign-in was cancelled: the provider's sign-in settings changed."
      # Without a browser there is no link, so the three below are a Google sign-in's.
      :no_link when not browser? -> "This connection takes no redirect URL."
      :no_link -> "Wait for the Google sign-in link before you send a redirect URL."
      :sent -> "The sign-in response was already sent. Wait for Google to finish."
      :finishing -> "Waiting for Google to finish sign-in."
      :logout_ends when browser? -> "Google sign-in was cancelled by sign-out."
      :logout_ends -> "Connecting to Antigravity was cancelled by sign-out."
      :signed_out when browser? -> "Signed out of Google."
      :signed_out -> "Signed out of Antigravity."
      :logout_failed -> "Antigravity sign-out failed. Try again."
    end
  end

  # Why something of the instance's crashed, for the MC's log: it can quote the agent.
  defp hidden(state, reason),
    do: reason |> inspect() |> HalC2.ProviderSecrets.hide(state.instance)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp error(instance, operation, detail) do
    {:error,
     %{
       "_tag" => "ProviderSetupError",
       "instanceId" => instance,
       "operation" => operation,
       "detail" => detail,
       "message" => detail
     }}
  end
end

defmodule HalC2.ProviderAuthPropTest do
  @moduledoc """
  Who may do what with a provider sign-in (`HalC2.ProviderAuth`), over two clients
  and the MC itself (`nil`). The two are the local tools on the own tokens of two MCs
  of a cluster, which reach one MC's sign-ins as different owners (`owner/2`). A flow belongs to whoever started it: only
  they, or the MC, answer or cancel it, and no one else starts another meanwhile;
  an answer or a cancel for a flow that ended or expired is refused. Signing out is
  anyone's and ends the flow and its ownership. After every step each viewer is
  shown the state whole if the flow is theirs or no one's, and otherwise without its
  id, address, interaction or expiry, and as "in progress in another client" while
  it runs. Meanwhile it, and every instance sharing its login, is changing
  (`changing?/1`), and neither a sign-in nor a sign-out of another of those starts: the
  one that runs goes on as it was. Once it ends, or its process dies, the other's can.
  An instance whose shared login another changed says so and is idle again, whatever its
  own last sign-in said; one that was not signed in or out after all changes nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderAuth

  @moduletag timeout: :infinity
  @instance "grok"
  @sharing "cursor"
  @owners [ProviderAuth.owner(nil, :"mc-a@host"), ProviderAuth.owner(nil, :"mc-b@host"), nil]
  @in_progress "Provider setup is already in progress."
  @not_active "This sign-in is no longer active in this client."
  @elsewhere "Sign-in is in progress in another client."
  @shared "Another provider instance is changing this shared sign-in. Finish or cancel it first."
  @changed "This provider's shared sign-in changed."

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Acp.Auth`: one method, a browser interaction, and a
    # sign-out whose result the case sets.
    def methods(_instance), do: {:ok, [%{"id" => "m", "name" => "M", "type" => "agent"}]}

    def login(_instance, _method, server, flow_id) do
      interaction = %{"type" => "browser", "id" => "i", "url" => "https://x.test/#{flow_id}"}
      send(server, {:auth_interaction, flow_id, interaction, self()})

      receive do
        {:auth_response, %{"action" => "accept"}} -> :ok
      after
        60_000 -> exit({:shutdown, {:failed, "never answered"}})
      end
    end

    def logout(_instance, _session), do: :persistent_term.get({__MODULE__, :logout})

    # Every instance signs in with one saved login.
    def login_key(_instance), do: {"stub", "shared"}
  end

  property "only a sign-in's owner answers or cancels it, and others never see where it signs in",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              if result != :ok,
                do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

              result == :ok
            after
              HalC2.Prop.stop_services()
              Application.delete_env(:hal_c2, :provider_auth_module)
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `owner` is whose the state is (`"_owner"`); `flow` whether one runs, and `other`
  # whether one does for the instance sharing the login. `told` is whether the last thing
  # the instance said is that the other changed the login.
  def initial_state, do: %{flow: false, owner: nil, phase: "idle", other: false, told: false}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :start, [elements(@owners)]}},
      {3, {:call, __MODULE__, :respond, [elements(@owners), elements([:current, :stale])]}},
      {2, {:call, __MODULE__, :cancel, [elements(@owners), elements([:current, :stale])]}},
      {1, {:call, __MODULE__, :expire, []}},
      {1, {:call, __MODULE__, :logout, [elements(@owners), boolean()]}},
      {3, {:call, __MODULE__, :start_other, []}},
      {2, {:call, __MODULE__, :respond_other, []}},
      {1, {:call, __MODULE__, :cancel_other, []}},
      {1, {:call, __MODULE__, :logout_other, [boolean()]}},
      {1, {:call, __MODULE__, :die, [elements([@instance, @sharing])]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: expect(state, call) |> elem(1)

  def postcondition(state, call, {result, auth}) do
    {reply, next} = expect(state, call)

    result == reply and auth["phase"] == next.phase and auth["_owner"] == next.owner and
      auth["message"] == @changed == next.told and
      Enum.all?(@owners, &shown?(auth, next, &1)) and changing?(next)
  end

  # The instance's sign-in, and that of one sharing its login, is changing (no turn
  # starts on either) exactly while a flow runs: a sign-out is over once its call returns.
  defp changing?(next) do
    running = next.flow or next.other

    ProviderAuth.changing?(@instance) == running and
      ProviderAuth.changing?(@sharing) == running
  end

  # What the call answers and the model after it.
  defp expect(%{flow: true} = state, {:call, _, :start, [o]}),
    do: if(owns?(state, o), do: {{:ok, "waiting"}, state}, else: {{:error, @in_progress}, state})

  defp expect(%{other: true} = state, {:call, _, op, [_o | _]}) when op in [:start, :logout],
    do: {{:error, @shared}, state}

  defp expect(state, {:call, _, :start, [o]}),
    do: {{:ok, "starting"}, %{state | flow: true, owner: o, phase: "waiting", told: false}}

  defp expect(state, {:call, _, op, [o, which]}) when op in [:respond, :cancel] do
    if state.flow and which == :current and owns?(state, o) do
      phase = if op == :respond, do: "succeeded", else: "cancelled"

      {{:ok, if(op == :respond, do: "waiting", else: "cancelled")},
       %{state | flow: false, phase: phase}}
    else
      {{:error, @not_active}, state}
    end
  end

  defp expect(%{flow: true} = state, {:call, _, :expire, []}),
    do: {:ok, %{state | flow: false, phase: "failed"}}

  defp expect(state, {:call, _, :expire, []}), do: {:ok, state}

  defp expect(state, {:call, _, :logout, [_o, true]}),
    do: {{:ok, "idle"}, %{state | flow: false, owner: nil, phase: "idle", told: false}}

  defp expect(state, {:call, _, :logout, [_o, false]}),
    do:
      {{:error, "agent said no"},
       %{state | flow: false, owner: nil, phase: "failed", told: false}}

  defp expect(%{flow: true} = state, {:call, _, op, _}) when op in [:start_other, :logout_other],
    do: {{:error, @shared}, state}

  defp expect(%{other: true} = state, {:call, _, :start_other, []}), do: {:running, state}
  defp expect(state, {:call, _, :start_other, []}), do: {:started, %{state | other: true}}

  defp expect(%{other: true} = state, {:call, _, :cancel_other, []}),
    do: {{:ok, "cancelled"}, %{state | other: false}}

  defp expect(state, {:call, _, :cancel_other, []}), do: {{:error, @not_active}, state}

  # Neither runs beside a flow of the instance's own, so it is always free to be told.
  defp expect(%{other: true} = state, {:call, _, :respond_other, []}),
    do: {{:ok, "succeeded"}, changed(state)}

  defp expect(state, {:call, _, :respond_other, []}), do: {{:error, @not_active}, state}

  defp expect(state, {:call, _, :logout_other, [true]}), do: {{:ok, "idle"}, changed(state)}

  defp expect(state, {:call, _, :logout_other, [false]}),
    do: {{:error, "agent said no"}, %{state | other: false}}

  defp expect(state, {:call, _, :die, [@sharing]}), do: {:ok, %{state | other: false}}
  defp expect(state, {:call, _, :die, [_]}), do: {:ok, %{initial_state() | other: state.other}}

  defp changed(state), do: %{state | other: false, owner: nil, phase: "idle", told: true}

  defp owns?(state, o), do: o == nil or state.owner == o

  # Whole for its owner and the MC, else without where it signs in.
  defp shown?(auth, model, viewer) do
    view = ProviderAuth.view(auth, viewer)
    whole = Map.delete(auth, "_owner")

    if model.owner == nil or viewer == nil or viewer == model.owner do
      view == whole
    else
      message = if model.flow, do: @elsewhere, else: auth["message"]

      view ==
        Map.merge(whole, %{
          "flowId" => nil,
          "authorizationUrl" => nil,
          "interaction" => nil,
          "expiresAt" => nil,
          "message" => message
        })
    end
  end

  # --- commands: each answers `{reply, the state the server now holds}` ------------

  def start(owner) do
    reply =
      case ProviderAuth.start(%{"instanceId" => @instance, "methodId" => "m"}, owner) do
        {:ok, %{"phase" => "starting", "flowId" => flow}} ->
          await(&(&1["flowId"] == flow and &1["phase"] == "waiting"))
          {:ok, "starting"}

        other ->
          short(other)
      end

    {reply, auth()}
  end

  def respond(owner, which) do
    flow = flow_id(which)

    reply =
      ProviderAuth.respond(
        %{
          "instanceId" => @instance,
          "flowId" => flow,
          "interactionId" => "i",
          "response" => %{"type" => "browser", "action" => "accept"}
        },
        owner
      )

    # The worker then exits, and the server says the sign-in finished.
    if match?({:ok, _}, reply), do: await(&(&1["flowId"] == flow and &1["phase"] == "succeeded"))
    {short(reply), auth()}
  end

  def cancel(owner, which) do
    reply = ProviderAuth.cancel(%{"instanceId" => @instance, "flowId" => flow_id(which)}, owner)
    {short(reply), auth()}
  end

  # The flow's five-minute timer fires.
  def expire do
    send(server(), {:expire, flow_id(:current)})
    {:ok, auth()}
  end

  def logout(owner, ok) do
    {short(sign_out(@instance, owner, ok)), auth()}
  end

  defp sign_out(instance, owner, ok) do
    result = if ok, do: :ok, else: {:error, "agent said no"}
    HalC2.PersistentTerm.put({Stub, :logout}, result)
    ProviderAuth.logout(%{"instanceId" => instance}, owner)
  end

  # The MC itself acts on the instance sharing the login, which no one watches.
  def start_other do
    running = flow_id(:current, @sharing)

    reply =
      case ProviderAuth.start(%{"instanceId" => @sharing, "methodId" => "m"}, nil) do
        {:ok, %{"flowId" => ^running}} -> :running
        {:ok, %{"phase" => "starting"}} -> :started
        other -> short(other)
      end

    {reply, auth()}
  end

  def cancel_other do
    flow = %{"instanceId" => @sharing, "flowId" => flow_id(:current, @sharing)}
    {short(ProviderAuth.cancel(flow, nil)), auth()}
  end

  # The user opens the page of the other's sign-in, which then succeeds.
  def respond_other do
    flow = flow_id(:current, @sharing)
    input = %{"instanceId" => @sharing, "flowId" => flow}

    reply =
      if flow == "no-flow" do
        ProviderAuth.cancel(input, nil)
      else
        {:ok, auth} = ProviderAuth.subscribe(@sharing, self())
        other_until(auth, flow, "waiting")
        answer = %{"type" => "browser", "action" => "accept"}

        {:ok, auth} =
          ProviderAuth.respond(Map.merge(input, %{"interactionId" => "i", "response" => answer}))

        done = other_until(auth, flow, "succeeded")
        :ok = ProviderAuth.unsubscribe(@sharing, self())
        {:ok, done}
      end

    {short(reply), auth()}
  end

  def logout_other(ok), do: {short(sign_out(@sharing, nil, ok)), auth()}

  # The instance's process dies, and its sign-in with it.
  def die(instance) do
    with pid when pid != nil <- server(instance) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        5_000 -> raise "the sign-in process did not stop"
      end
    end

    if instance == @instance, do: watch()
    {:ok, auth()}
  end

  defp short({:ok, %{"phase" => phase}}), do: {:ok, phase}
  defp short({:error, %{"detail" => detail}}), do: {:error, detail}

  defp flow_id(which, instance \\ @instance)
  defp flow_id(:stale, _instance), do: "stale-flow"

  defp flow_id(:current, instance) do
    with pid when pid != nil <- server(instance),
         %{flow: %{id: id}} <- :sys.get_state(pid),
         do: id,
         else: (_ -> "no-flow")
  catch
    # The other instance's process stops once no one needs it, maybe only now.
    :exit, _ -> "no-flow"
  end

  # What the server holds, which must also be what it last told its subscriber.
  defp auth do
    auth = :sys.get_state(server()).auth
    told = drain(nil)
    if told != nil and told != auth, do: raise("told #{inspect(told)}, holds #{inspect(auth)}")
    auth
  end

  defp drain(last) do
    receive do
      {:hal_c2_provider_auth, @instance, auth} -> drain(auth)
    after
      0 -> last
    end
  end

  defp await(fun) do
    receive do
      {:hal_c2_provider_auth, @instance, auth} ->
        if fun.(auth),
          do: send(self(), {:hal_c2_provider_auth, @instance, auth}),
          else: await(fun)
    after
      5_000 -> raise "no sign-in state matched"
    end
  end

  defp other_until(%{"flowId" => flow, "phase" => phase} = auth, flow, phase), do: auth

  defp other_until(_auth, flow, phase) do
    receive do
      {:hal_c2_provider_auth, @sharing, auth} -> other_until(auth, flow, phase)
    after
      5_000 -> raise "the other instance's sign-in did not get to #{phase}"
    end
  end

  defp server(instance \\ @instance) do
    case Registry.lookup(HalC2.ProviderAuth.Registry, instance) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp start_case do
    HalC2.Prop.scratch_home("provider-auth")
    Application.put_env(:hal_c2, :provider_auth_module, Stub)

    HalC2.Prop.start_services([
      HalC2.Settings,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    ])

    watch()
  end

  # The stub's methods may be in before this subscribes, or arrive after.
  defp watch do
    drain(nil)
    {:ok, auth} = ProviderAuth.subscribe(@instance, self())
    unless is_list(auth["methods"]), do: await(&is_list(&1["methods"]))
    drain(nil)
  end
end

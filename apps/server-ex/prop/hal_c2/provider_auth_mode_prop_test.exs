defmodule HalC2.ProviderAuthModePropTest do
  @moduledoc """
  A Codex instance's ChatGPT sign-in (`HalC2.ProviderAuth`) against switches of its
  login source (`setupMode`), #3491. A flow keeps the way it signs in from its start:
  a switch to the Codex CLI's own login cancels it, and a flow that ends after the
  switch was saved, but before the sign-in's process heard of it, saves nothing
  (its login is discarded) and ends cancelled, never succeeded. While the instance
  is on the CLI's login it does not sign in here. Only a flow finished under the
  mode it started in saves its account. The state names the mode's credential owner
  and methods, flow or not. A release upgrade from before flows kept their kind
  (`code_change/3`) changes none of this.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderAuth

  @moduletag timeout: :infinity
  @instance "codex"
  @not_here "This provider does not sign in here."
  @not_active "This sign-in is no longer active in this client."

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Codex.ChatGpt`: a browser interaction, then an account
    # for the server to save or discard, each counted.
    def methods(_instance), do: {:ok, methods()}
    def methods, do: [%{"id" => "chatgpt", "name" => "C", "type" => "agent"}]

    def login(_instance, _method, server, flow_id) do
      interaction = %{"type" => "browser", "id" => "i", "url" => "https://x.test/#{flow_id}"}
      send(server, {:auth_interaction, flow_id, interaction, self()})

      # A case ends long before this; the bound only keeps the stub off HC001.
      receive do
        {:auth_response, %{"action" => "accept"}} -> :ok
      after
        60_000 -> exit({:shutdown, {:failed, "The stub was never accepted."}})
      end

      exit({:shutdown, {:signed_in, flow_id}})
    end

    def signed_in(_instance, _result), do: count(1)
    def discard(_instance, _result), do: count(2)
    def logout(_instance, _session), do: :ok
    def login_key(_instance), do: nil

    def counts do
      counters = :persistent_term.get({__MODULE__, :counts})
      {:counters.get(counters, 1), :counters.get(counters, 2)}
    end

    defp count(index) do
      :counters.add(:persistent_term.get({__MODULE__, :counts}), index, 1)
      nil
    end
  end

  property "a sign-in saves its account only under the login source it started in",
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

  # `saved` and `discarded` count the accounts the server saved and dropped.
  def initial_state,
    do: %{mode: "managed", flow: false, phase: "idle", saved: 0, discarded: 0}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :start, []}},
      {2, {:call, __MODULE__, :finish, []}},
      {2, {:call, __MODULE__, :set_mode, [elements(~w(managed existing))]}},
      {2, {:call, __MODULE__, :finish_then_switch, []}},
      {1, {:call, __MODULE__, :upgrade, []}}
    ])
  end

  def precondition(state, {:call, _, :set_mode, [mode]}), do: state.mode != mode
  def precondition(state, {:call, _, :finish_then_switch, []}), do: state.flow
  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: expect(state, call) |> elem(1)

  def postcondition(state, call, {result, auth}) do
    {reply, next} = expect(state, call)

    result == reply and auth["phase"] == next.phase and
      Stub.counts() == {next.saved, next.discarded} and
      ProviderAuth.changing?(@instance) == next.flow and
      {auth["credentialOwner"], auth["methods"]} == idle(next.mode)
  end

  # Who keeps the instance's credentials, and how it signs in here.
  defp idle("managed"), do: {"hal-c2", Stub.methods()}
  defp idle("existing"), do: {"provider", []}

  # What the call answers and the model after it.
  defp expect(%{mode: "existing"} = state, {:call, _, op, []}) when op in [:start, :finish],
    do: {{:error, @not_here}, state}

  defp expect(%{flow: true} = state, {:call, _, :start, []}), do: {{:ok, "waiting"}, state}

  defp expect(state, {:call, _, :start, []}),
    do: {{:ok, "starting"}, %{state | flow: true, phase: "waiting"}}

  defp expect(%{flow: true} = state, {:call, _, :finish, []}),
    do: {{:ok, "waiting"}, %{state | flow: false, phase: "succeeded", saved: state.saved + 1}}

  defp expect(state, {:call, _, :finish, []}), do: {{:error, @not_active}, state}

  # Leaving the managed mode ends its flow.
  defp expect(%{flow: true} = state, {:call, _, :set_mode, ["existing"]}),
    do: {:ok, %{state | mode: "existing", flow: false, phase: "cancelled"}}

  defp expect(state, {:call, _, :set_mode, [mode]}), do: {:ok, %{state | mode: mode}}

  defp expect(state, {:call, _, :upgrade, []}), do: {:ok, state}

  defp expect(state, {:call, _, :finish_then_switch, []}),
    do:
      {:ok,
       %{
         state
         | mode: "existing",
           flow: false,
           phase: "cancelled",
           discarded: state.discarded + 1
       }}

  # --- commands: each answers `{reply, the state the server now holds}` ------------

  def start do
    reply =
      case ProviderAuth.start(%{"instanceId" => @instance}) do
        {:ok, %{"phase" => "starting", "flowId" => flow}} ->
          await(&(&1["flowId"] == flow and &1["phase"] == "waiting"))
          {:ok, "starting"}

        other ->
          short(other)
      end

    {reply, auth()}
  end

  def finish do
    flow = flow_id()

    reply =
      ProviderAuth.respond(%{
        "instanceId" => @instance,
        "flowId" => flow,
        "interactionId" => "i",
        "response" => %{"type" => "browser", "action" => "accept"}
      })

    if match?({:ok, _}, reply), do: await(&(&1["flowId"] == flow and &1["phase"] == "succeeded"))
    {short(reply), auth()}
  end

  # The state is told the mode's owner after it ends a flow of the other mode.
  def set_mode(mode) do
    put_mode(mode)
    await_idle(mode)
    {:ok, auth()}
  end

  # The sign-in ends, and the switch is saved, before its process hears of either.
  def finish_then_switch do
    %{worker: worker, responder: responder} = :sys.get_state(server()).flow
    ref = Process.monitor(worker)
    :ok = :sys.suspend(server())
    send(responder, {:auth_response, %{"type" => "browser", "action" => "accept"}})

    receive do
      {:DOWN, ^ref, :process, ^worker, _} -> :ok
    after
      5_000 -> raise "the sign-in did not end"
    end

    put_mode("existing")
    :ok = :sys.resume(server())
    await_idle("existing")
    {:ok, auth()}
  end

  # The process from before is suspended, given the state it had then (no settings
  # watch, no kind of its own or its flow's), and migrated as a relup does.
  def upgrade do
    server = server()
    mode = if :sys.get_state(server).kind == :codex, do: "managed", else: "existing"
    :ok = :sys.suspend(server)
    HalC2.Settings.unwatch(server)

    :sys.replace_state(server, fn state ->
      Map.update!(Map.delete(state, :kind), :flow, &(&1 && Map.delete(&1, :kind)))
    end)

    :ok = :sys.change_code(server, ProviderAuth, :old, [])
    :ok = :sys.resume(server)
    # Settings are watched again, and the idle state read again.
    await_idle(mode)
    {:ok, auth()}
  end

  defp await_idle(mode) do
    {owner, _methods} = idle(mode)
    await(&(&1["credentialOwner"] == owner and is_list(&1["methods"])))
  end

  defp put_mode(mode) do
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providers", %{}), Access.key("codex", %{}), "setupMode"], mode)
      )
  end

  defp short({:ok, %{"phase" => phase}}), do: {:ok, phase}
  defp short({:error, %{"detail" => detail}}), do: {:error, detail}

  defp flow_id do
    case :sys.get_state(server()).flow do
      %{id: id} -> id
      nil -> "no-flow"
    end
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

  defp server do
    [{pid, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, @instance)
    pid
  end

  defp start_case do
    HalC2.Prop.scratch_home("provider-auth-mode")
    Application.put_env(:hal_c2, :provider_auth_module, Stub)
    HalC2.PersistentTerm.put({Stub, :counts}, :counters.new(2, []))

    HalC2.Prop.start_services([
      HalC2.Settings,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    ])

    put_mode("managed")
    {:ok, auth} = ProviderAuth.subscribe(@instance, self())
    unless is_list(auth["methods"]), do: await(&is_list(&1["methods"]))
    drain(nil)
  end
end

defmodule HalC2.ProviderAuthModePropTest do
  @moduledoc """
  A Codex instance's ChatGPT sign-in (`HalC2.ProviderAuth`) against switches of its
  login source (`setupMode`), #3491. A flow keeps the way it signs in from its start:
  a switch to the Codex CLI's own login cancels it, and a flow that ends after the
  switch was saved, but before the sign-in's process heard of it, saves nothing
  (its login is discarded) and ends cancelled, never succeeded. A flow cancelled
  from settings leaves no login behind, whether it was still waiting, already
  verifying with its login written, or had just ended. While the instance is on the
  CLI's login it does not sign in here. Only a flow finished under the
  mode it started in saves its account. A flow the client cancels, or that expires,
  whether waiting, verifying or just ended, keeps no login it wrote: the instance
  has the very login it had when the flow started, or none (#3562), as it does after
  a switch; a flow from before a release upgrade, which has no note of that, drops
  only what its ended worker left. The state names the mode's
  credential owner and methods, flow or not. A release upgrade from before flows
  kept their kind (`code_change/3`) changes none of this.

  A ChatGPT account moved away (`ChatGpt.move/1`) or moved here (`adopt/3`) goes
  through `ProviderAuth.hold/2`, so no sign-in's rollback undoes it: neither is
  committed while a sign-in runs, and no sign-in starts while one is. A login moved
  away never comes back, and one moved here stays until a sign-in saves another, or
  writes over it and cannot put it back.

  A rollback that cannot put back what the flow found (the MC's secrets cannot be
  written, #3619) ends the flow failed with what its `discard/3` says, however the
  flow ended, and the process lives on; the instance is left signed out.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderAuth

  @moduletag timeout: :infinity
  @instance "codex"
  @not_here "This provider does not sign in here."
  @not_active "This sign-in is no longer active in this client."
  @gone "This sign-in interaction is no longer available."
  @in_progress "Provider setup is already in progress."

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Codex.ChatGpt`: a browser interaction, then, as Codex
    # does, a login written before the sign-in verifies, and an account for the
    # server to save or discard, each counted. One held (`"hold"`) stays verifying.
    # Each login written is a new one, numbered; `discard/3` puts back the one
    # `before/1` noted, or none, unless the disk is broken (`disk/1`): then it
    # removes the login instead and says so, as `HalC2.Codex.ChatGpt.discard/3` does.
    def methods(_instance), do: {:ok, methods()}
    def methods, do: [%{"id" => "chatgpt", "name" => "C", "type" => "agent"}]

    def login(_instance, _method, server, flow_id) do
      interaction = %{"type" => "browser", "id" => "i", "url" => "https://x.test/#{flow_id}"}
      send(server, {:auth_interaction, flow_id, interaction, self()})

      # A case ends long before this; the bound only keeps the stub off HC001.
      action =
        receive do
          {:auth_response, %{"action" => action}} -> action
        after
          60_000 -> exit({:shutdown, {:failed, "The stub was never accepted."}})
        end

      :counters.add(counters(), 4, 1)
      :counters.put(counters(), 3, :counters.get(counters(), 4))
      send(server, {:auth_verifying, flow_id})

      if action == "hold" do
        receive do
        after
          60_000 -> exit({:shutdown, {:failed, "The stub was held too long."}})
        end
      end

      exit({:shutdown, {:signed_in, flow_id}})
    end

    def signed_in(_instance, _result), do: count(1)

    def before(_instance), do: {:ok, %{login: login()}}

    def discard(_instance, _result, before) do
      count(2)

      if :counters.get(counters(), 5) == 1 do
        :counters.put(counters(), 3, 0)
        {:error, not_restored()}
      else
        :counters.put(counters(), 3, (before && before.login) || 0)
        :ok
      end
    end

    def not_restored, do: "The stub could not put the login back."

    def disk(:ok), do: :counters.put(counters(), 5, 0)
    def disk(:broken), do: :counters.put(counters(), 5, 1)

    # A ChatGPT account moved away: its login leaves the home.
    def move_out do
      :counters.put(counters(), 3, 0)
      :ok
    end

    # One moved here: a new login, numbered with the ones the stub writes.
    def adopt do
      :counters.add(counters(), 4, 1)
      :counters.put(counters(), 3, :counters.get(counters(), 4))
      :ok
    end

    def logout(_instance, _session), do: :ok
    def login_key(_instance), do: nil

    def counts, do: {:counters.get(counters(), 1), :counters.get(counters(), 2)}

    # The login the instance's home holds, or nil.
    def login do
      case :counters.get(counters(), 3) do
        0 -> nil
        login -> login
      end
    end

    defp counters, do: :persistent_term.get({__MODULE__, :counts})

    defp count(index) do
      :counters.add(counters(), index, 1)
      nil
    end
  end

  property "a sign-in saves its account only under the login source it started in",
    numtests: HalC2.Prop.numtests(200),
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

  # `flow` is nil, `:waiting` or `:verifying`; `saved` and `discarded` count the
  # accounts the server saved and dropped, and `login` is which login is written (the
  # `written`th the stub wrote), or nil. `had` is the login the instance had when the
  # flow started, `:unknown` for a flow carried across a release upgrade. `gone` are
  # the logins moved away, and `adopted` the one moved here, until a sign-in saves
  # another (or a flow from before an upgrade, which knows of none, ends). `disk` is
  # `:broken` while a rollback cannot put back what its flow found.
  def initial_state,
    do: %{
      mode: "managed",
      flow: nil,
      phase: "idle",
      saved: 0,
      discarded: 0,
      login: nil,
      written: 0,
      had: nil,
      gone: [],
      adopted: nil,
      disk: :ok
    }

  # Mostly what a flow can meet while one runs, and starting one when none does.
  def command(%{flow: nil}) do
    frequency([
      {4, {:call, __MODULE__, :start, []}},
      {1, {:call, __MODULE__, :finish, [elements(~w(accept hold))]}},
      {2, {:call, __MODULE__, :set_mode, [elements(~w(managed existing))]}},
      {1, {:call, __MODULE__, :cancel, []}},
      {1, {:call, __MODULE__, :upgrade, []}},
      {1, {:call, __MODULE__, :move, []}},
      {1, {:call, __MODULE__, :adopt, []}},
      {1, {:call, __MODULE__, :start_during_move, []}},
      {1, {:call, __MODULE__, :disk, [elements([:ok, :broken])]}}
    ])
  end

  def command(_state) do
    frequency([
      {1, {:call, __MODULE__, :start, []}},
      {3, {:call, __MODULE__, :finish, [elements(~w(accept hold))]}},
      {1, {:call, __MODULE__, :set_mode, [elements(~w(managed existing))]}},
      {1, {:call, __MODULE__, :finish_then_switch, []}},
      {1, {:call, __MODULE__, :switch_then_finish, []}},
      {2, {:call, __MODULE__, :cancel, []}},
      {2, {:call, __MODULE__, :finish_then_cancel, []}},
      {2, {:call, __MODULE__, :expire, []}},
      {1, {:call, __MODULE__, :upgrade, []}},
      {1, {:call, __MODULE__, :move, []}},
      {1, {:call, __MODULE__, :adopt, []}},
      {1, {:call, __MODULE__, :disk, [elements([:ok, :broken])]}}
    ])
  end

  def precondition(state, {:call, _, :set_mode, [mode]}), do: state.mode != mode
  def precondition(state, {:call, _, :disk, [disk]}), do: state.disk != disk

  def precondition(state, {:call, _, op, []})
      when op in [:finish_then_switch, :switch_then_finish, :finish_then_cancel],
      do: state.flow == :waiting

  def precondition(state, {:call, _, :expire, []}), do: state.flow != nil
  def precondition(state, {:call, _, :start_during_move, []}), do: state.flow == nil

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: expect(state, call) |> elem(1)

  def postcondition(state, call, {result, auth}) do
    {reply, next} = expect(state, call)

    result == reply and auth["phase"] == next.phase and
      Stub.counts() == {next.saved, next.discarded} and Stub.login() == next.login and
      Stub.login() not in next.gone and
      (next.flow != nil or next.adopted == nil or Stub.login() == next.adopted) and
      ProviderAuth.changing?(@instance) == (next.flow != nil) and
      {auth["credentialOwner"], auth["methods"]} == idle(next.mode) and
      rolled_back?(state, next, auth)
  end

  # A flow whose rollback ran ends saying it failed exactly when the disk was broken.
  defp rolled_back?(state, next, auth) do
    next.discarded == state.discarded or
      auth["message"] == Stub.not_restored() == (state.disk == :broken)
  end

  # Who keeps the instance's credentials, and how it signs in here.
  defp idle("managed"), do: {"hal-c2", Stub.methods()}
  defp idle("existing"), do: {"provider", []}

  # What the call answers and the model after it.
  defp expect(state, {:call, _, :disk, [disk]}), do: {:ok, %{state | disk: disk}}

  defp expect(%{mode: "existing"} = state, {:call, _, :start, []}),
    do: {{:error, @not_here}, state}

  defp expect(%{mode: "existing"} = state, {:call, _, :finish, [_action]}),
    do: {{:error, @not_here}, state}

  defp expect(%{flow: nil} = state, {:call, _, :start, []}),
    do: {{:ok, "starting"}, %{state | flow: :waiting, phase: "waiting", had: state.login}}

  defp expect(state, {:call, _, :start, []}), do: {{:ok, state.phase}, state}

  defp expect(%{flow: :waiting} = state, {:call, _, :finish, ["accept"]}),
    do:
      {{:ok, "waiting"},
       %{wrote(state) | flow: nil, phase: "succeeded", saved: state.saved + 1, adopted: nil}}

  defp expect(%{flow: :waiting} = state, {:call, _, :finish, ["hold"]}),
    do: {{:ok, "waiting"}, %{wrote(state) | flow: :verifying, phase: "verifying"}}

  defp expect(%{flow: :verifying} = state, {:call, _, :finish, [_action]}),
    do: {{:error, @gone}, state}

  defp expect(state, {:call, _, :finish, [_action]}), do: {{:error, @not_active}, state}

  # Leaving the managed mode ends its flow, and a flow cancelled from settings leaves
  # no login behind, whatever it had reached.
  defp expect(%{flow: flow} = state, {:call, _, :set_mode, ["existing"]}) when flow != nil,
    do: {:ok, switched_away(state)}

  defp expect(state, {:call, _, :set_mode, [mode]}), do: {:ok, %{state | mode: mode}}

  defp expect(%{flow: nil} = state, {:call, _, :upgrade, []}), do: {:ok, state}

  defp expect(state, {:call, _, :upgrade, []}),
    do: {:ok, %{state | had: :unknown, adopted: nil}}

  # An account is not moved in or out while a sign-in runs, and no sign-in starts
  # while a move is being committed.
  defp expect(%{flow: flow} = state, {:call, _, op, []})
       when flow != nil and op in [:move, :adopt],
       do: {{:error, :signing_in}, state}

  defp expect(state, {:call, _, :move, []}), do: {:ok, moved(state)}

  defp expect(state, {:call, _, :adopt, []}),
    do: {:ok, %{wrote(state) | adopted: state.written + 1}}

  defp expect(state, {:call, _, :start_during_move, []}) do
    refused = if state.mode == "managed", do: @in_progress, else: @not_here
    {{{:error, refused}, true, :ok}, moved(state)}
  end

  defp expect(%{mode: "existing"} = state, {:call, _, :cancel, []}),
    do: {{:error, @not_here}, state}

  defp expect(%{flow: nil} = state, {:call, _, :cancel, []}), do: {{:error, @not_active}, state}

  # A flow the client cancels, or that expires, leaves the instance the login it had;
  # one from before a release upgrade knows of none it did not end with.
  defp expect(state, {:call, _, :cancel, []}), do: answered(unkept(state, "cancelled"))

  defp expect(state, {:call, _, :expire, []}), do: {:ok, unkept(state, "failed")}

  # The sign-in wrote its login and ended before its process heard of the cancel.
  defp expect(state, {:call, _, :finish_then_cancel, []}),
    do: answered(dropped(wrote(state), "cancelled"))

  defp expect(state, {:call, _, op, []}) when op in [:finish_then_switch, :switch_then_finish],
    do: {:ok, switched_away(wrote(state))}

  defp switched_away(state), do: %{dropped(state, "cancelled") | mode: "existing"}

  defp unkept(%{had: :unknown} = state, phase), do: %{state | flow: nil, phase: phase}
  defp unkept(state, phase), do: dropped(state, phase)

  # A cancel answers with the phase the flow ended in.
  defp answered(state), do: {{:ok, state.phase}, state}

  # The login the flow found is back, and none when it found none or no note of it.
  # On a broken disk none is, not even one moved here before the flow started (the
  # sign-in wrote over it), and the flow ends failed.
  defp dropped(%{disk: :broken} = state, _phase),
    do: %{
      state
      | flow: nil,
        phase: "failed",
        discarded: state.discarded + 1,
        login: nil,
        adopted: nil
    }

  defp dropped(state, phase) do
    had = if state.had == :unknown, do: nil, else: state.had
    %{state | flow: nil, phase: phase, discarded: state.discarded + 1, login: had}
  end

  defp moved(state),
    do: %{
      state
      | login: nil,
        gone: Enum.reject([state.login | state.gone], &is_nil/1),
        adopted: nil
    }

  # The stub wrote a new login.
  defp wrote(state), do: %{state | written: state.written + 1, login: state.written + 1}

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

  # `"accept"` finishes the sign-in, `"hold"` leaves it verifying.
  def finish(action) do
    flow = flow_id()

    reply =
      ProviderAuth.respond(%{
        "instanceId" => @instance,
        "flowId" => flow,
        "interactionId" => "i",
        "response" => %{"type" => "browser", "action" => action}
      })

    phase = if action == "accept", do: "succeeded", else: "verifying"
    if match?({:ok, _}, reply), do: await(&(&1["flowId"] == flow and &1["phase"] == phase))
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

  # The switch is saved, and then the sign-in ends, before its process hears of either.
  def switch_then_finish do
    %{worker: worker, responder: responder} = :sys.get_state(server()).flow
    ref = Process.monitor(worker)
    :ok = :sys.suspend(server())
    put_mode("existing")
    send(responder, {:auth_response, %{"type" => "browser", "action" => "accept"}})

    receive do
      {:DOWN, ^ref, :process, ^worker, _} -> :ok
    after
      5_000 -> raise "the sign-in did not end"
    end

    :ok = :sys.resume(server())
    await_idle("existing")
    {:ok, auth()}
  end

  def cancel do
    {short(ProviderAuth.cancel(%{"instanceId" => @instance, "flowId" => flow_id()})), auth()}
  end

  # The disk breaks, or is mended, under the MC's secrets.
  def disk(disk) do
    Stub.disk(disk)
    {:ok, auth()}
  end

  def move, do: {short(ProviderAuth.hold(@instance, &Stub.move_out/0)), auth()}
  def adopt, do: {short(ProviderAuth.hold(@instance, &Stub.adopt/0)), auth()}

  # A sign-in asked to start while a move is being committed, and whether the
  # instance counts as changing meanwhile.
  def start_during_move do
    test = self()

    mover =
      Task.async(fn ->
        ProviderAuth.hold(@instance, fn ->
          send(test, {:holding, self()})

          receive do
            :go -> Stub.move_out()
          after
            5_000 -> :timeout
          end
        end)
      end)

    holder =
      receive do
        {:holding, holder} -> holder
      after
        5_000 -> raise "the move did not start"
      end

    started = short(ProviderAuth.start(%{"instanceId" => @instance}))
    changing = ProviderAuth.changing?(@instance)
    send(holder, :go)
    {{started, changing, short(Task.await(mover))}, auth()}
  end

  # The sign-in's time is up.
  def expire do
    flow = flow_id()
    send(server(), {:expire, flow})
    await(&(&1["flowId"] == flow and &1["phase"] == "failed"))
    {:ok, auth()}
  end

  # The sign-in ends, and the client's cancel arrives, before its process hears of either.
  def finish_then_cancel do
    server = server()
    %{id: flow, worker: worker, responder: responder} = :sys.get_state(server).flow
    ref = Process.monitor(worker)
    :ok = :sys.suspend(server)
    # The cancel is queued ahead of the worker's exit, so the process reads it first.
    request = :gen_server.send_request(server, {:cancel, flow, nil})
    send(responder, {:auth_response, %{"type" => "browser", "action" => "accept"}})

    receive do
      {:DOWN, ^ref, :process, ^worker, _} -> :ok
    after
      5_000 -> raise "the sign-in did not end"
    end

    :ok = :sys.resume(server)
    {:reply, reply} = :gen_server.receive_response(request, 5_000)
    {short(reply), auth()}
  end

  # The process from before is suspended, given the state it had then (no settings
  # watch, no kind of its own or its flow's), and migrated as a relup does.
  def upgrade do
    server = server()
    mode = if :sys.get_state(server).kind == :codex, do: "managed", else: "existing"
    :ok = :sys.suspend(server)
    HalC2.Settings.unwatch(server)

    :sys.replace_state(server, fn state ->
      Map.update!(Map.delete(state, :kind), :flow, &(&1 && Map.drop(&1, [:kind, :before])))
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

  defp short(:ok), do: :ok
  defp short({:error, reason}) when is_atom(reason), do: {:error, reason}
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
    HalC2.PersistentTerm.put({Stub, :counts}, :counters.new(5, []))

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

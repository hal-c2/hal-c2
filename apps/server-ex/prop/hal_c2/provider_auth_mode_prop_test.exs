defmodule HalC2.ProviderAuthModePropTest do
  @moduledoc """
  A Codex instance's ChatGPT sign-in (`HalC2.ProviderAuth`) against switches of its
  login source (`setupMode`), #3491. A flow keeps the way it signs in from its start:
  a switch to the Codex CLI's own login cancels it, and a flow that ends after the
  switch was saved, but before the sign-in's process heard of it, saves nothing
  and ends cancelled, never succeeded. While the instance is on the CLI's login it does
  not sign in here. Only a flow finished under the mode it started in saves its account.
  The state names the mode's credential owner and methods, flow or not. A release upgrade
  from before flows kept their kind (`code_change/3`) changes none of this.

  A flow that is not kept (cancelled by the client or a switch, or expired), whether
  waiting, verifying or just ended, never changes the login the instance has (#3562,
  #3620): not with one its Codex wrote before, nor with one it writes while it stops, nor
  with one it writes after the cancel was answered because it would not stop in time, which
  the flow then says. Nor does it undo a login another program wrote meanwhile. Nothing it
  wrote is left beside the instance's login either, once its Codex has stopped. A flow
  from before a release upgrade signed in in the instance's own home: unfinished, it leaves
  any login there and says so; finished, it is signed out.

  A ChatGPT account moved away (`ChatGpt.move/1`) or moved here (`adopt/3`) goes
  through `ProviderAuth.hold/2`: neither is committed while a sign-in runs, and no sign-in
  starts while one is. A login moved away never comes back, and one moved here stays until
  a sign-in or another program saves another.

  A sign-in whose login cannot be put in place (the MC's secrets cannot be written) ends
  failed with what `signed_in/2` says, the instance keeping what it had, and the process
  lives on.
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
  @not_stopped "has not stopped yet"

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Codex.ChatGpt`: a browser interaction, then, as Codex
    # does, a login written before the sign-in verifies, and an account for the
    # server to save or drop. One held (`"hold"`) stays verifying. Each login written is a
    # new one, numbered. A sign-in writes its own beside the instance's, under its flow's
    # id; `signed_in/2` puts it in place, unless the disk is broken (`disk/1`). One an
    # `upgrade/0` carried (`carried/1`) writes the instance's.
    #
    # A process linked to the sign-in stands in for its Codex: when the sign-in is killed it
    # writes one more login, as Codex may, and stops; a stuck one (`stuck/1`) does so only
    # once told to (`:go`).
    def methods(_instance), do: {:ok, methods()}
    def methods, do: [%{"id" => "chatgpt", "name" => "C", "type" => "agent"}]

    def login(_instance, _method, server, flow_id) do
      program = spawn_link(fn -> program(flow_id) end)
      interaction = %{"type" => "browser", "id" => "i", "url" => "https://x.test/#{flow_id}"}
      send(server, {:auth_interaction, flow_id, interaction, self()})

      # A case ends long before this; the bound only keeps the stub off HC001.
      action =
        receive do
          {:auth_response, %{"action" => action}} -> action
        after
          60_000 -> exit({:shutdown, {:failed, "The stub was never accepted."}})
        end

      write(flow_id)
      send(server, {:auth_verifying, flow_id})

      if action == "hold" do
        receive do
        after
          60_000 -> exit({:shutdown, {:failed, "The stub was held too long."}})
        end
      end

      # As `HalC2.Codex.ChatGpt.login/4`, it stops its Codex before it ends by itself.
      Process.unlink(program)
      Process.exit(program, :kill)
      exit({:shutdown, {:signed_in, flow_id}})
    end

    defp program(flow_id) do
      Process.flag(:trap_exit, true)

      receive do
        {:EXIT, _worker, _reason} -> :ok
      after
        60_000 -> exit(:not_ended)
      end

      if :ets.lookup(__MODULE__, :stuck) == [{:stuck, true}] do
        receive do
          :go -> :ok
        after
          30_000 -> exit(:not_told)
        end
      end

      write(flow_id)
    end

    def signed_in(_instance, flow_id) do
      cond do
        in_place?(flow_id) ->
          saved()

        :ets.lookup(__MODULE__, :disk) == [{:disk, :broken}] ->
          {:error, not_saved()}

        true ->
          [{_, login}] = :ets.take(__MODULE__, {:beside, flow_id})
          put(login)
          saved()
      end
    end

    defp saved do
      :ets.update_counter(__MODULE__, :saved, 1)
      nil
    end

    def drop(_instance, flow_id), do: :ets.delete(__MODULE__, {:beside, flow_id})

    def drop_in_place(_instance, true) do
      put(nil)
      "The stub was signed out."
    end

    def drop_in_place(_instance, false), do: if(login(), do: kept())

    def not_saved, do: "The stub could not put the login in place."
    def kept, do: "The stub may be signed in."

    def disk(disk), do: :ets.insert(__MODULE__, {:disk, disk})
    def stuck(stuck?), do: :ets.insert(__MODULE__, {:stuck, stuck?})

    # The sign-in ran in the instance's home all along: what it wrote is the login there.
    def carried(flow_id) do
      :ets.insert(__MODULE__, {{:in_place, flow_id}, true})
      for {_, login} <- :ets.take(__MODULE__, {:beside, flow_id}), do: put(login)
    end

    defp in_place?(flow_id), do: :ets.member(__MODULE__, {:in_place, flow_id})

    defp write(flow_id) do
      login = :ets.update_counter(__MODULE__, :written, 1)
      if in_place?(flow_id), do: put(login), else: beside(flow_id, login)
    end

    defp beside(flow_id, login), do: :ets.insert(__MODULE__, {{:beside, flow_id}, login})
    defp put(login), do: :ets.insert(__MODULE__, {:login, login})

    # A ChatGPT account moved away: its login leaves the home.
    def move_out do
      put(nil)
      :ok
    end

    # A login moved here, or written by another program: a new one, numbered with the ones
    # the stub writes.
    def adopt do
      put(:ets.update_counter(__MODULE__, :written, 1))
      :ok
    end

    def logout(_instance, _session), do: :ok
    def login_key(_instance), do: nil

    def new do
      :ets.new(__MODULE__, [:named_table, :public])
      :ets.insert(__MODULE__, saved: 0, written: 0, login: nil, disk: :ok, stuck: false)
    end

    def saves, do: :ets.lookup_element(__MODULE__, :saved, 2)

    # The login the instance's home holds, or nil, and how many sign-ins left one beside it.
    def login, do: :ets.lookup_element(__MODULE__, :login, 2)
    def beside, do: length(:ets.match(__MODULE__, {{:beside, :_}, :_}))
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
              Application.delete_env(:hal_c2, :provider_auth_stop_ms)
              :ets.delete(Stub)
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `flow` is nil, `:waiting` or `:verifying`; `saved` counts the accounts the server
  # saved, and `login` is which login the instance has (the `written`th written), or nil.
  # `beside` is the last login a sign-in wrote beside it, and `in_place` whether the flow was
  # carried across a release upgrade. `gone` are the
  # logins moved away. `disk` is `:broken` while a login cannot be put in place. `note` is
  # what the last call's message must hold, or nil when it ended no flow that has one.
  def initial_state,
    do: %{
      mode: "managed",
      flow: nil,
      phase: "idle",
      saved: 0,
      login: nil,
      written: 0,
      in_place: false,
      beside: nil,
      gone: [],
      disk: :ok,
      note: nil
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
      {1, {:call, __MODULE__, :foreign, []}},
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
      {2, {:call, __MODULE__, :cancel_stuck, []}},
      {2, {:call, __MODULE__, :finish_then_cancel, []}},
      {2, {:call, __MODULE__, :expire, []}},
      {1, {:call, __MODULE__, :upgrade, []}},
      {1, {:call, __MODULE__, :move, []}},
      {1, {:call, __MODULE__, :foreign, []}},
      {1, {:call, __MODULE__, :adopt, []}},
      {1, {:call, __MODULE__, :disk, [elements([:ok, :broken])]}}
    ])
  end

  def precondition(state, {:call, _, :set_mode, [mode]}), do: state.mode != mode
  def precondition(state, {:call, _, :disk, [disk]}), do: state.disk != disk

  def precondition(state, {:call, _, op, []})
      when op in [:finish_then_switch, :switch_then_finish, :finish_then_cancel],
      do: state.flow == :waiting

  # A flow in the instance's own home is not told apart from a program that stays: the
  # cancel says its login may be there, whenever it was written.
  def precondition(state, {:call, _, :cancel_stuck, []}),
    do: state.flow != nil and not state.in_place

  def precondition(state, {:call, _, :expire, []}), do: state.flow != nil
  def precondition(state, {:call, _, :start_during_move, []}), do: state.flow == nil

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: expect(%{state | note: nil}, call) |> elem(1)

  def postcondition(state, call, {result, auth}) do
    {reply, next} = expect(%{state | note: nil}, call)

    result == reply and auth["phase"] == next.phase and
      Stub.saves() == next.saved and Stub.login() == next.login and
      Stub.login() not in next.gone and
      Stub.beside() == if(next.flow == :verifying and not next.in_place, do: 1, else: 0) and
      ProviderAuth.changing?(@instance) == (next.flow != nil) and
      {auth["credentialOwner"], auth["methods"]} == idle(next.mode) and
      (next.note == nil or auth["message"] =~ next.note)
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
    do: {{:ok, "starting"}, %{state | flow: :waiting, phase: "waiting", in_place: false}}

  defp expect(state, {:call, _, :start, []}), do: {{:ok, state.phase}, state}

  # The sign-in is kept: its login is the instance's, unless it cannot be put in place.
  defp expect(
         %{flow: :waiting, disk: :broken, in_place: false} = state,
         {:call, _, :finish, ["accept"]}
       ),
       do:
         {{:ok, "waiting"}, %{wrote(state) | flow: nil, phase: "failed", note: Stub.not_saved()}}

  defp expect(%{flow: :waiting} = state, {:call, _, :finish, ["accept"]}) do
    login = state.written + 1

    {{:ok, "waiting"},
     %{
       wrote(state)
       | flow: nil,
         phase: "succeeded",
         saved: state.saved + 1,
         login: login
     }}
  end

  defp expect(%{flow: :waiting} = state, {:call, _, :finish, ["hold"]}),
    do: {{:ok, "waiting"}, %{wrote(state) | flow: :verifying, phase: "verifying"}}

  defp expect(%{flow: :verifying} = state, {:call, _, :finish, [_action]}),
    do: {{:error, @gone}, state}

  defp expect(state, {:call, _, :finish, [_action]}), do: {{:error, @not_active}, state}

  # Leaving the managed mode ends its flow, which keeps nothing, whatever it had reached.
  defp expect(%{flow: flow} = state, {:call, _, :set_mode, ["existing"]}) when flow != nil,
    do: {:ok, %{unkept(state, "cancelled") | mode: "existing"}}

  defp expect(state, {:call, _, :set_mode, [mode]}), do: {:ok, %{state | mode: mode}}

  defp expect(%{flow: nil} = state, {:call, _, :upgrade, []}), do: {:ok, state}

  defp expect(state, {:call, _, :upgrade, []}),
    do: {:ok, carried(state)}

  defp expect(state, {:call, _, :foreign, []}), do: {:ok, another(state)}

  # An account is not moved in or out while a sign-in runs, and no sign-in starts
  # while a move is being committed.
  defp expect(%{flow: flow} = state, {:call, _, op, []})
       when flow != nil and op in [:move, :adopt],
       do: {{:error, :signing_in}, state}

  defp expect(state, {:call, _, :move, []}), do: {:ok, moved(state)}

  defp expect(state, {:call, _, :adopt, []}), do: {:ok, another(state)}

  defp expect(state, {:call, _, :start_during_move, []}) do
    refused = if state.mode == "managed", do: @in_progress, else: @not_here
    {{{:error, refused}, true, :ok}, moved(state)}
  end

  defp expect(%{mode: "existing"} = state, {:call, _, :cancel, []}),
    do: {{:error, @not_here}, state}

  defp expect(%{flow: nil} = state, {:call, _, :cancel, []}), do: {{:error, @not_active}, state}

  defp expect(state, {:call, _, :cancel, []}), do: answered(unkept(state, "cancelled"))

  defp expect(state, {:call, _, :cancel_stuck, []}),
    do: answered(%{unkept(state, "cancelled") | note: @not_stopped})

  defp expect(state, {:call, _, :expire, []}), do: {:ok, unkept(state, "failed")}

  # The sign-in wrote its login and ended before its process heard of the cancel.
  defp expect(state, {:call, _, :finish_then_cancel, []}),
    do: answered(finished(state))

  defp expect(state, {:call, _, op, []}) when op in [:finish_then_switch, :switch_then_finish],
    do: {:ok, %{finished(state) | mode: "existing"}}

  # A cancel answers with the phase the flow ended in.
  defp answered(state), do: {{:ok, state.phase}, state}

  # A flow ended while its sign-in ran, whose Codex wrote one more login as it stopped.
  # The instance's own is as it was, unless the flow ran in its home.
  defp unkept(state, phase) do
    state = wrote(state)
    note = if state.in_place, do: Stub.kept()
    %{state | flow: nil, phase: phase, note: note}
  end

  # A flow cancelled once its sign-in had succeeded: signed out if it ran in the
  # instance's home, else the instance's login is as it was.
  defp finished(state) do
    state = wrote(state)
    login = if state.in_place, do: nil, else: state.login
    %{state | flow: nil, phase: "cancelled", login: login}
  end

  # The sign-in ran in the instance's home, so the login a verifying one wrote last is there.
  defp carried(%{flow: :verifying, in_place: false} = state),
    do: %{state | in_place: true, login: state.beside}

  defp carried(state), do: %{state | in_place: true}

  defp moved(state),
    do: %{state | login: nil, gone: Enum.reject([state.login | state.gone], &is_nil/1)}

  # The flow's sign-in wrote a new login: beside the instance's, or in its place for one
  # carried across an upgrade.
  defp wrote(%{in_place: true} = state), do: another(state)
  defp wrote(state), do: %{state | written: state.written + 1, beside: state.written + 1}

  # The instance has a new login.
  defp another(state), do: %{state | written: state.written + 1, login: state.written + 1}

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

    phases = if action == "accept", do: ["succeeded", "failed"], else: ["verifying"]
    if match?({:ok, _}, reply), do: await(&(&1["flowId"] == flow and &1["phase"] in phases))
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

  # A cancel whose Codex does not stop in time: it is answered meanwhile, and the login
  # Codex writes after that goes once it has stopped.
  def cancel_stuck do
    server = server()
    %{id: flow, worker: worker} = :sys.get_state(server).flow
    {:links, links} = Process.info(worker, :links)
    [program] = Enum.filter(links, &(is_pid(&1) and &1 != server))
    ref = Process.monitor(program)
    Application.put_env(:hal_c2, :provider_auth_stop_ms, 20)
    Stub.stuck(true)
    reply = ProviderAuth.cancel(%{"instanceId" => @instance, "flowId" => flow})
    Application.delete_env(:hal_c2, :provider_auth_stop_ms)
    Stub.stuck(false)
    send(program, :go)

    receive do
      {:DOWN, ^ref, :process, ^program, _} -> :ok
    after
      5_000 -> raise "the sign-in's Codex did not stop"
    end

    # The process was told of the stop before this call, so it has dropped the login.
    %{leaving: leaving} = :sys.get_state(server)
    if leaving != %{}, do: raise("a stopped Codex is still waited for")
    {short(reply), auth()}
  end

  # Another program writes the instance's login, as a session refreshing it does.
  def foreign do
    Stub.adopt()
    {:ok, auth()}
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
  # watch, no kind of its own or its flow's, the sign-in in the instance's own home), and
  # migrated as a relup does.
  def upgrade do
    server = server()
    mode = if :sys.get_state(server).kind == :codex, do: "managed", else: "existing"
    :ok = :sys.suspend(server)
    HalC2.Settings.unwatch(server)

    :sys.replace_state(server, fn state ->
      if state.flow, do: Stub.carried(state.flow.id)

      state
      |> Map.drop([:kind, :leaving])
      |> Map.update!(:flow, &(&1 && Map.drop(&1, [:kind, :in_place?])))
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
    Stub.new()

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

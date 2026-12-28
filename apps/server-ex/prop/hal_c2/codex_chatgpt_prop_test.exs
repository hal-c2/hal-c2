defmodule HalC2.CodexChatGptPropTest do
  @moduledoc """
  `HalC2.Codex.ChatGpt`'s account against a model of two Codex instances on one
  shared home, each on the CLI's login or on a ChatGPT account HAL-C2 connects.

  Sign-ins arrive the ways they do in production: one the user finished here
  (`signed_in/2`), a login moved here (`adopt/3`), and Codex itself writing or losing the login in the instance's
  own home (a sign-in, a revoked token). The remembered account follows what a
  usage probe last saw of a managed instance: signed in as the login's account,
  or signed out with its email kept. A disconnect (`logout/1`) removes the login
  and keeps the email. An instance on the CLI's login is never touched, and one
  instance's mode, login or account never reaches the other's.

  Each instance also has a thread whose session comes, takes turns and goes. A session
  holds the login it started with, so a new login or a disconnect stops it: at once when
  idle, as its turn ends when one runs, and never the other instance's. Should the stop not
  reach one, its next turn still finds it out: `ChatGpt.login_id/1` is a new id after each
  sign-in, adoption and disconnect of the instance, and the same through all else, Codex
  renewing or losing the login itself included.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.ChatGpt
  alias HalC2.Orchestration
  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.Settings

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @instances ~w(codex codex-work)

  # A thread's app-server as far as a release goes.
  defmodule Session do
    use GenServer

    @impl true
    def init(thread_id) do
      {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
      {:ok, thread_id}
    end

    # As the runtime does, it leaves the registry before it answers.
    @impl true
    def handle_call(:release, _from, thread_id) do
      :ok = Registry.unregister(HalC2.Codex.Registry, thread_id)
      {:stop, :normal, :ok, thread_id}
    end
  end

  property "a connected ChatGPT account follows its login and stays its instance's own",
    numtests: HalC2.Prop.numtests(15) do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    for instance <- @instances, do: Process.delete({:login_ids, instance})
    home = HalC2.Prop.scratch_home("codex-chatgpt")
    shared = Path.join(home, "codex")
    File.mkdir_p!(shared)
    HalC2.Prop.put_system_env("FAKE_CODEX_CHATGPT", "1")
    HalC2.Prop.put_env(:codex_command, ["python3", @fake_codex])
    # An adoption waits out any sign-in of its instance (`HalC2.ProviderAuth.hold/2`).
    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Orchestration.IdleSessions,
      Settings,
      Limits,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    ])

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{"codex" => %{"homePath" => shared}},
          "providerInstances" => %{
            "codex-work" => %{"driver" => "codex", "enabled" => true, "displayName" => "Work"}
          }
        },
        elem(Settings.get(), 1)
      )

    drain()
  end

  # --- the model -----------------------------------------------------------------
  #
  # Per instance: its mode, the account its home's login is (`{email, plan}`, or
  # nil), the remembered account (`{email, plan, signed_in?}`, or nil), and its thread's
  # session: nil, `:idle`, `:busy` with a turn, or `:leaving` once that turn ends. `given`
  # counts the logins HAL-C2 gave it or took from it.

  def initial_state,
    do:
      Map.new(
        @instances,
        &{&1, %{mode: "existing", login: nil, record: nil, session: nil, given: 0}}
      )

  def command(_state) do
    instance = oneof(@instances)
    account = {oneof(~w(a@example.com b@example.com)), oneof(~w(plus pro))}

    frequency([
      {3, {:call, __MODULE__, :probe, [instance]}},
      {2, {:call, __MODULE__, :set_mode, [instance, oneof(~w(managed existing))]}},
      {2, {:call, __MODULE__, :sign_in, [instance, account]}},
      {2, {:call, __MODULE__, :adopt, [instance, account]}},
      {5, {:call, __MODULE__, :start_turn, [instance]}},
      {3, {:call, __MODULE__, :end_turn, [instance]}},
      {2, {:call, __MODULE__, :codex_signs_in, [instance, account]}},
      {1, {:call, __MODULE__, :codex_loses_login, [instance]}},
      {2, {:call, __MODULE__, :logout, [instance]}},
      {1, {:call, __MODULE__, :restart_limits, []}}
    ])
  end

  # A mode set to what it is changes no setting, so it probes nothing.
  def precondition(state, {:call, _, :set_mode, [instance, mode]}),
    do: state[instance].mode != mode

  # A sign-in and a disconnect are offered for a managed instance only (`HalC2.ProviderAuth`).
  def precondition(state, {:call, _, :sign_in, [instance, _account]}),
    do: state[instance].mode == "managed"

  def precondition(state, {:call, _, :logout, [instance]}),
    do: state[instance].mode == "managed"

  def precondition(state, {:call, _, :start_turn, [instance]}),
    do: state[instance].session in [nil, :idle]

  def precondition(state, {:call, _, :end_turn, [instance]}),
    do: state[instance].session in [:busy, :leaving]

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :probe, [instance]}), do: probed(state, instance)

  # A changed instance is read again at once.
  def next_state(state, _result, {:call, _, :set_mode, [instance, mode]}),
    do: state |> put_in([instance, :mode], mode) |> probed(instance)

  def next_state(state, _result, {:call, _, fun, [instance, {email, plan}]})
      when fun in [:sign_in, :adopt] do
    state
    |> Map.update!(
      instance,
      &%{
        &1
        | mode: "managed",
          login: {email, plan},
          record: {email, plan, true},
          given: &1.given + 1
      }
    )
    |> released(instance)
  end

  def next_state(state, _result, {:call, _, :start_turn, [instance]}),
    do: put_in(state, [instance, :session], :busy)

  def next_state(state, _result, {:call, _, :end_turn, [instance]}),
    do: update_in(state, [instance, :session], &if(&1 == :busy, do: :idle))

  def next_state(state, _result, {:call, _, :codex_signs_in, [instance, account]}),
    do: put_in(state, [instance, :login], account)

  def next_state(state, _result, {:call, _, :codex_loses_login, [instance]}),
    do: put_in(state, [instance, :login], nil)

  def next_state(state, _result, {:call, _, :logout, [instance]}),
    do:
      state
      |> put_in([instance, :login], nil)
      |> update_in([instance, :given], &(&1 + 1))
      |> signed_out(instance)
      |> released(instance)

  # A restarted service reads every instance again.
  def next_state(state, _result, {:call, _, :restart_limits, []}),
    do: Enum.reduce(@instances, state, &probed(&2, &1))

  defp released(state, instance),
    do: update_in(state, [instance, :session], &if(&1 in [:busy, :leaving], do: :leaving))

  defp probed(state, instance) do
    case state[instance] do
      %{mode: "managed", login: {email, plan}} ->
        put_in(state, [instance, :record], {email, plan, true})

      %{mode: "managed", login: nil} ->
        signed_out(state, instance)

      _existing ->
        state
    end
  end

  defp signed_out(state, instance) do
    case state[instance].record do
      {email, plan, _} -> put_in(state, [instance, :record], {email, plan, false})
      nil -> state
    end
  end

  def postcondition(state, call, _result) do
    after_call = next_state(state, nil, call)
    Enum.all?(@instances, &matches?(&1, after_call[&1]))
  end

  defp matches?(instance, model) do
    record =
      case ChatGpt.record(instance) do
        %{"email" => email, "planType" => plan, "signedIn" => signed_in?} ->
          {email, plan, signed_in?}

        nil ->
          nil
      end

    {:ok, [method]} = ChatGpt.methods(instance)
    email = with {email, _plan, _} <- model.record, do: email

    record == model.record and method["accountEmail"] == email and
      ChatGpt.managed?(instance) == (model.mode == "managed") and
      login(instance) == model.login and
      given(instance) == model.given and
      Orchestration.IdleSessions.live?(thread(instance)) == (model.session != nil)
  end

  # How many login ids the instance has had, read after every command: one that came back
  # to an earlier id, or lost its id, is none of them.
  defp given(instance) do
    ids = Process.get({:login_ids, instance}, [nil])
    id = ChatGpt.login_id(instance)

    cond do
      id == hd(ids) ->
        length(ids) - 1

      id in ids ->
        :came_back

      true ->
        Process.put({:login_ids, instance}, [id | ids])
        length(ids)
    end
  end

  # --- the commands ------------------------------------------------------------------

  def probe(instance), do: Limits.refresh([instance])

  def set_mode(instance, mode) do
    {:ok, _} =
      Settings.update(fn settings ->
        path =
          if instance == "codex",
            do: [Access.key("providers", %{}), Access.key("codex", %{})],
            else: [Access.key("providerInstances", %{}), instance, Access.key("config", %{})]

        put_in(settings, path ++ ["setupMode"], mode)
      end)

    drain()
  end

  # As `HalC2.ProviderAuth` keeps a finished sign-in, which ran in a home of its own.
  def sign_in(instance, {email, plan}) do
    home = ChatGpt.home(instance) <> ".sign-in"
    File.mkdir_p!(home)
    File.write!(Path.join(home, "auth.json"), login_file(email, plan))
    account = %{"type" => "chatgpt", "email" => email, "planType" => plan}
    result = ChatGpt.signed_in(instance, %{home: home, account: account, first?: false})
    drain()
    result
  end

  def adopt(instance, {email, plan}) do
    result =
      ChatGpt.adopt(instance, login_file(email, plan), %{"email" => email, "planType" => plan})

    drain()
    result
  end

  # As Codex writes its own login in the instance's home.
  def codex_signs_in(instance, {email, plan}),
    do: File.write!(login_path(instance), login_file(email, plan))

  def codex_loses_login(instance) do
    File.rm(login_path(instance))
    :ok
  end

  def logout(instance) do
    result = ChatGpt.logout(instance)
    drain()
    result
  end

  # A turn as the turn writer leaves it, on the thread's session, started if none is up.
  def start_turn(instance) do
    thread = thread(instance)

    if Registry.lookup(HalC2.Codex.Registry, thread) == [],
      do: {:ok, _} = GenServer.start(Session, thread)

    session = Orchestration.Entities.provider_session_id(instance, thread)

    commit(thread, [
      {"provider-session", session, %{"status" => "ready"}},
      {"run", "run-1", %{"ordinal" => 1, "status" => "running"}}
    ])
  end

  def end_turn(instance) do
    commit(thread(instance), [{"run", "run-1", %{"status" => "completed"}}])
    Orchestration.release_marked(thread(instance))
    :ok
  end

  defp thread(instance), do: "thread-" <> instance

  defp commit(thread, entities) do
    changes = for {kind, id, s} <- entities, do: {kind, id, %{"s" => Map.put(s, "id", id)}}
    {:ok, _} = HalC2.Streams.commit(thread, :thread, changes)
    :ok
  end

  def restart_limits do
    HalC2.Prop.restart_service(Limits)
    drain()
  end

  # The usage service probes in its own process, a settings change's probe
  # included: an empty refresh returns once everything queued before it is done.
  defp drain, do: Limits.refresh([])

  defp login_path(instance), do: Path.join(ChatGpt.home(instance), "auth.json")

  # A login as the fake Codex (test/support/fake_codex_chatgpt.py) writes it.
  defp login_file(email, plan),
    do:
      JSON.encode!(%{
        "auth_mode" => "chatgpt",
        "tokens" => %{"refresh_token" => "fake"},
        "fake_account" => %{"email" => email, "planType" => plan}
      })

  defp login(instance) do
    with {:ok, bytes} <- File.read(login_path(instance)),
         {:ok, %{"fake_account" => %{"email" => email, "planType" => plan}}} <-
           JSON.decode(bytes) do
      {email, plan}
    else
      _ -> nil
    end
  end
end

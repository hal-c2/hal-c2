defmodule HalC2.ProviderUsageLimitsLoginsPropTest do
  @moduledoc """
  `HalC2.ProviderUsageLimits` watching the `auth.json` each Codex instance's own home
  keeps (`codex login` and `codex logout` run in a shell), against a model of which
  homes hold a login.

  After each look of the watch, every instance's account status is the one its home
  holds; an instance whose home did not change since the last look (or since the
  service started) is not probed again. Looks asked for early leave one pending look,
  not one more for each ask. The fake Codex (`FAKE_CODEX_ACCOUNT=login`) is signed in
  while its `$CODEX_HOME/auth.json` exists.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @instances ~w(codex codex-work)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", @fake_codex])
  end

  property "each Codex instance's status follows its home's login after a look",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        setup()
        {history, state, result} = run_commands(__MODULE__, cmds)
        teardown()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp setup do
    root = HalC2.Prop.scratch_home("provider-usage-limits-logins")
    Process.put(:homes, Map.new(@instances, &{&1, Path.join(root, "home-" <> &1)}))
    for {_, home} <- homes(), do: File.mkdir_p!(home)
    System.put_env("FAKE_CODEX_ACCOUNT", "login")
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    # Only the looks the commands ask for: the watch's own interval never comes.
    Application.put_env(:hal_c2, :codex_login_poll, :timer.hours(1))
    HalC2.Prop.start_services([Settings, Limits])

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{"codex" => %{"homePath" => homes()["codex"]}},
          "providerInstances" => %{
            "codex-work" => %{
              "driver" => "codex",
              "enabled" => true,
              "config" => %{"homePath" => homes()["codex-work"]}
            }
          }
        },
        0
      )

    :ok = Limits.refresh(@instances)
    # The service booted on the default homes; one look takes in these.
    send(Limits, :watch_logins)
    settle()
  end

  defp teardown do
    HalC2.Prop.stop_services()
    System.delete_env("FAKE_CODEX_ACCOUNT")
    Application.delete_env(:hal_c2, :codex_login_poll)
  end

  defp homes, do: Process.get(:homes)

  # --- model ------------------------------------------------------------------

  # signed_in: the instances whose home holds a login; changed: those whose home
  # changed since the service last looked.
  def initial_state, do: %{signed_in: MapSet.new(), changed: MapSet.new()}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :login, [oneof(@instances)]}},
      {3, {:call, __MODULE__, :logout, [oneof(@instances)]}},
      {4, {:call, __MODULE__, :look, [integer(1, 3)]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(state, {:call, _, :login, [instance]}),
    do: instance not in state.signed_in

  def precondition(state, {:call, _, :logout, [instance]}), do: instance in state.signed_in
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :login, [instance]}),
    do: %{
      state
      | signed_in: MapSet.put(state.signed_in, instance),
        changed: MapSet.put(state.changed, instance)
    }

  def next_state(state, _result, {:call, _, :logout, [instance]}),
    do: %{
      state
      | signed_in: MapSet.delete(state.signed_in, instance),
        changed: MapSet.put(state.changed, instance)
    }

  def next_state(state, _result, {:call, _, call, _}) when call in [:look, :restart],
    do: %{state | changed: MapSet.new()}

  def postcondition(state, {:call, _, call, _}, {statuses, checked_before, checked_after, timers})
      when call in [:look, :restart] do
    expected =
      Map.new(@instances, fn instance ->
        {instance, if(instance in state.signed_in, do: "authenticated", else: "unauthenticated")}
      end)

    # A home that did not change is not probed by a look (a restart probes them all).
    unprobed =
      call == :restart or
        Enum.all?(@instances -- MapSet.to_list(state.changed), fn instance ->
          checked_before[instance] == checked_after[instance]
        end)

    statuses == expected and unprobed and timers == 1
  end

  def postcondition(_state, _call, result), do: result == :ok

  # --- calls --------------------------------------------------------------------

  # `codex login` in a shell: Codex writes the login into the instance's home.
  def login(instance) do
    File.write!(Path.join(homes()[instance], "auth.json"), ~s({"auth_mode":"chatgpt"}))
  end

  # `codex logout`: the login is gone from its home.
  def logout(instance), do: File.rm!(Path.join(homes()[instance], "auth.json"))

  # The watch's next look, asked for `asks` times early.
  def look(asks) do
    before = checked()
    for _ <- 1..asks, do: send(Limits, :watch_logins)
    settle()
    {statuses(), before, checked(), pending_looks()}
  end

  def restart do
    before = checked()
    HalC2.Prop.restart_service(Limits)
    settle()
    {statuses(), before, checked(), pending_looks()}
  end

  # The probes' account casts land before this call returns.
  defp settle do
    _ = :sys.get_state(Limits)
    _ = :sys.get_state(Limits)
    :ok
  end

  # What the last probe recorded of each instance's account: signed in with the fake's
  # account, or signed out.
  defp statuses do
    Map.new(@instances, fn instance ->
      status =
        case :ets.lookup(Limits, {:account, instance}) do
          [{_, %{"status" => "unauthenticated"}}] -> "unauthenticated"
          [{_, %{"email" => "me@example.com"}}] -> "authenticated"
          other -> other
        end

      {instance, status}
    end)
  end

  defp checked, do: Map.new(@instances, &{&1, (Limits.get(&1) || %{})["checkedAt"]})

  # Looks still to come: one timer, whatever was asked.
  defp pending_looks do
    %{login_timer: timer} = :sys.get_state(Limits)
    {:messages, mailbox} = Process.info(Process.whereis(Limits), :messages)

    if(is_reference(timer) and Process.read_timer(timer), do: 1, else: 0) +
      Enum.count(mailbox, &(&1 == :watch_logins))
  end
end

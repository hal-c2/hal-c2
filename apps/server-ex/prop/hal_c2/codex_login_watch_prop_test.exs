defmodule HalC2.CodexLoginWatchPropTest do
  @moduledoc """
  `HalC2.Codex.LoginWatch` against a model of two Codex instances whose login files
  change, whose homes move and which are turned off and on, with checks that take as long
  as the case likes and may crash. An instance is checked once for every change a look
  finds in the home it has, never for the first look at a home, and a change made while
  a check runs is found by the first look after it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.LoginWatch
  alias HalC2.Settings

  @moduletag timeout: :infinity
  @moduletag :capture_log

  @ids ~w(codex codex-work)
  @homes [1, 2]

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "each login change is checked once, by the instance that has the home" do
    numtests(
      HalC2.Prop.numtests(60),
      forall cmds <- commands(__MODULE__) do
        setup_case()

        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    )
  end

  defp setup_case do
    dir = HalC2.Prop.scratch_home("codex-login-watch")
    Process.put(:dir, dir)
    for id <- @ids, home <- @homes, do: File.mkdir_p!(home(id, home))
    HalC2.Prop.start_services([Settings])
    configure(initial_state())
    test = self()

    check = fn ids ->
      send(test, {:check, self(), ids})

      receive do
        :finish -> :ok
        :crash -> exit(:crashed)
      end
    end

    # Looks come from the commands alone: the clock's first is an hour away.
    {:ok, _} =
      Supervisor.start_child(
        Process.get({HalC2.Prop, :services}),
        {LoginWatch, interval: :timer.hours(1), check: check}
      )

    :ok = :sys.install(LoginWatch, {:ended, &tell_ended/3, test})
  end

  # Tells the test when the watch takes a check's end, its result or its crash.
  defp tell_ended(test, {:in, {ref, _result}}, _) when is_reference(ref), do: ended(test)
  defp tell_ended(test, {:in, {:DOWN, _, _, _, _}}, _), do: ended(test)
  defp tell_ended(test, _event, _), do: test

  defp ended(test) do
    send(test, :ended)
    test
  end

  # --- model ------------------------------------------------------------------

  # logins: the size of each home's login file, nil without one; seen: what the last look
  # found in the homes it looked at; checking: the instances the running check is for.
  def initial_state do
    %{
      logins: for(id <- @ids, home <- @homes, into: %{}, do: {{id, home}, nil}),
      home: Map.new(@ids, &{&1, 1}),
      enabled: Map.new(@ids, &{&1, true}),
      size: 0,
      seen: Map.new(@ids, &{{&1, 1}, nil}),
      checking: nil
    }
  end

  def command(state) do
    frequency([
      {6, {:call, __MODULE__, :look, []}},
      {4, {:call, __MODULE__, :sign_in, [oneof(@ids), oneof(@homes), state.size + 1]}},
      {2, {:call, __MODULE__, :sign_out, [oneof(@ids), oneof(@homes)]}},
      {1, {:call, __MODULE__, :move, [state, oneof(@ids), oneof(@homes)]}},
      {1, {:call, __MODULE__, :enable, [state, oneof(@ids), boolean()]}}
      | if(state.checking,
          do: [{4, {:call, __MODULE__, :end_check, [oneof([:finish, :crash])]}}],
          else: []
        )
    ])
  end

  def precondition(state, {:call, _, :end_check, _}), do: state.checking != nil
  def precondition(state, {:call, _, :sign_in, [_, _, size]}), do: size > state.size
  def precondition(state, {:call, _, :move, [was | _]}), do: config(was) == config(state)
  def precondition(state, {:call, _, :enable, [was | _]}), do: config(was) == config(state)
  def precondition(_state, _call), do: true

  def next_state(%{checking: nil} = state, _result, {:call, _, :look, []}) do
    checking = if (changed = changed(state)) != [], do: changed
    %{state | seen: watched(state), checking: checking}
  end

  def next_state(state, _result, {:call, _, :look, []}), do: state

  def next_state(state, _result, {:call, _, :sign_in, [id, home, size]}),
    do: %{state | logins: Map.put(state.logins, {id, home}, size), size: size}

  def next_state(state, _result, {:call, _, :sign_out, [id, home]}),
    do: %{state | logins: Map.put(state.logins, {id, home}, nil)}

  def next_state(state, _result, {:call, _, :move, [_, id, home]}), do: moved(state, id, home)
  def next_state(state, _result, {:call, _, :enable, [_, id, on?]}), do: enabled(state, id, on?)
  def next_state(state, _result, {:call, _, :end_check, _}), do: %{state | checking: nil}

  def postcondition(%{checking: nil} = state, {:call, _, :look, []}, result),
    do: result == changed(state)

  def postcondition(_state, {:call, _, :look, []}, result), do: result == :checking
  def postcondition(_state, {:call, _, :end_check, _}, result), do: result == nil
  def postcondition(_state, _call, _result), do: true

  defp watched(state) do
    for id <- @ids, state.enabled[id], into: %{} do
      key = {id, state.home[id]}
      {key, state.logins[key]}
    end
  end

  defp changed(state) do
    for {{id, _} = key, login} <- watched(state),
        Map.get(state.seen, key, login) != login,
        do: id
  end

  defp moved(state, id, home), do: put_in(state.home[id], home)
  defp enabled(state, id, on?), do: put_in(state.enabled[id], on?)
  defp config(state), do: Map.take(state, [:home, :enabled])

  # --- commands ---------------------------------------------------------------

  # The instances the look had checked, or `:checking` when one already ran.
  def look do
    before = :sys.get_state(LoginWatch).task
    send(LoginWatch, :look)

    case :sys.get_state(LoginWatch).task do
      nil ->
        []

      ^before ->
        :checking

      _ ->
        receive do
          {:check, pid, ids} ->
            Process.put(:check, pid)
            Enum.sort(ids)
        after
          5_000 -> :no_check
        end
    end
  end

  def end_check(how) do
    send(Process.get(:check), how)

    receive do
      :ended -> :sys.get_state(LoginWatch).task
    after
      5_000 -> :still_checking
    end
  end

  # Every login has a size of its own, so two written within a second differ.
  def sign_in(id, home, size), do: File.write!(login(id, home), String.duplicate("x", size))
  def sign_out(id, home), do: File.rm(login(id, home))
  def move(state, id, home), do: state |> moved(id, home) |> configure()
  def enable(state, id, on?), do: state |> enabled(id, on?) |> configure()

  defp home(id, home), do: Path.join([Process.get(:dir), "homes", id, "#{home}"])
  defp login(id, home), do: Path.join(home(id, home), "auth.json")

  defp configure(state) do
    path = &home(&1, state.home[&1])
    {_, version} = Settings.get()

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{
            "codex" => %{"enabled" => state.enabled["codex"], "homePath" => path.("codex")}
          },
          "providerInstances" => %{
            "codex-work" => %{
              "driver" => "codex",
              "enabled" => state.enabled["codex-work"],
              "config" => %{"homePath" => path.("codex-work")}
            }
          }
        },
        version
      )
  end
end

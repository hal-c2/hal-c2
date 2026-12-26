defmodule HalC2.AcpSignInPropTest do
  @moduledoc """
  What is remembered of registry agents' sign-ins (`HalC2.Acp.SignIn`), over three
  instances, two of one agent. An instance reads as signed in exactly when the last thing
  that happened to its record is a sign-in that began under the settings it has now.
  Settings change and change back between a sign-in's start and its end, and which method
  its threads sign in with changes nothing, as the agent keeps one login; an instance is
  pointed at another agent, removed and added again; an agent is found signed out, a
  sign-out takes the login of all who share it, a record is damaged, and the MC restarts.

  The methods kept for an instance are the ones last read for the version it runs, and
  are asked for whenever there are none, or an executable override runs.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.SignIn

  @moduletag timeout: :infinity
  @ids ~w(one two three)
  # An instance's settings: its agent, override, distribution, one variable and the method
  # its threads sign in with.
  @unset %{agent: "acme", command: nil, distribution: nil, variable: nil, method: nil}

  property "an instance is signed in only by a sign-in made with what it is set to",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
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
              end_case()
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- the model -----------------------------------------------------------------------

  # `made` is what each instance's record was made with, `began` what a running sign-in
  # started with, `kept` the version and settings its methods were read for, and what.
  def initial_state do
    %{
      set: Map.new(@ids, &{&1, settings_of(&1)}),
      made: %{},
      began: %{},
      kept: %{},
      version: "1.0.0"
    }
  end

  defp settings_of("three"), do: %{@unset | agent: "beta"}
  defp settings_of(_id), do: @unset

  def command(state) do
    id = elements(@ids)

    frequency([
      {4, {:call, __MODULE__, :change, [id, change()]}},
      {3, {:call, __MODULE__, :begin, [id]}},
      {4, {:call, __MODULE__, :finish, [id]}},
      {1, {:call, __MODULE__, :remove, [id]}},
      {1, {:call, __MODULE__, :add, [id]}},
      {1, {:call, __MODULE__, :found_signed_out, [id]}},
      {1, {:call, __MODULE__, :sign_out, [id]}},
      {1, {:call, __MODULE__, :damage, [id, integer(0, 40)]}},
      {1, {:call, __MODULE__, :restart, []}},
      {3, {:call, __MODULE__, :methods, [id, elements([:fails, :a, :b])]}},
      {1, {:call, __MODULE__, :release, [elements(["1.0.0", "1.1.0"] -- [state.version])]}}
    ])
  end

  defp change do
    oneof([
      {:command, elements([nil, "/opt/acme"])},
      {:distribution, elements([nil, "binary"])},
      {:variable, elements([nil, "1", "2"])},
      {:method, elements([nil, "key", "browser"])},
      {:agent, elements(["acme", "beta"])}
    ])
  end

  def precondition(state, {:call, _, op, [id | _]}) when op in [:change, :begin, :methods],
    do: Map.has_key?(state.set, id)

  def precondition(state, {:call, _, :finish, [id]}), do: Map.has_key?(state.began, id)
  def precondition(state, {:call, _, :damage, [id, _]}), do: Map.has_key?(state.made, id)
  def precondition(state, {:call, _, :sign_out, [id]}), do: Map.has_key?(state.set, id)
  def precondition(state, {:call, _, :remove, [id]}), do: Map.has_key?(state.set, id)
  def precondition(state, {:call, _, :add, [id]}), do: not Map.has_key?(state.set, id)
  def precondition(state, {:call, _, :release, [version]}), do: version != state.version
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :change, [id, {key, value}]}) do
    old = state.set[id]
    state = put_in(state.set[id][key], value)
    # Another agent has nothing of the one before it.
    if key == :agent and value != old.agent, do: dropped(state, id), else: state
  end

  def next_state(state, _result, {:call, _, :begin, [id]}),
    do: put_in(state.began[id], made_with(state.set[id]))

  def next_state(state, _result, {:call, _, :finish, [id]}) do
    {began, state} = pop_in(state.began[id])
    put_in(state.made[id], began)
  end

  def next_state(state, _result, {:call, _, :remove, [id]}),
    do: state |> Map.update!(:set, &Map.delete(&1, id)) |> dropped(id)

  def next_state(state, _result, {:call, _, :add, [id]}),
    do: put_in(state.set[id], settings_of(id))

  def next_state(state, _result, {:call, _, op, [id | _]})
      when op in [:found_signed_out, :damage],
      do: forgotten(state, [id])

  def next_state(state, _result, {:call, _, :sign_out, [id]}) do
    agent = state.set[id].agent
    forgotten(state, for({other, %{agent: ^agent}} <- state.set, do: other))
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | kept: %{}, began: %{}}

  def next_state(state, _result, {:call, _, :methods, [id, answer]}) do
    cond do
      kept(state, id) != nil or answer == :fails or state.set[id].command != nil -> state
      true -> put_in(state.kept[id], {runs(state, id), answer})
    end
  end

  def next_state(state, _result, {:call, _, :release, [version]}), do: %{state | version: version}

  defp forgotten(state, ids), do: Map.update!(state, :made, &Map.drop(&1, ids))

  defp dropped(state, id),
    do: state |> forgotten([id]) |> Map.update!(:kept, &Map.delete(&1, id))

  defp runs(state, id), do: {state.version, made_with(state.set[id])}

  # What a sign-in is made with, of an instance's settings.
  defp made_with(set), do: set && Map.delete(set, :method)

  defp kept(state, id) do
    runs = runs(state, id)

    case state.kept[id] do
      {^runs, answer} when elem(runs, 1).command == nil -> answer
      _ -> nil
    end
  end

  def postcondition(state, {:call, _, op, args} = call, {result, signed_in}) do
    next = next_state(state, nil, call)

    signed_in ==
      Map.new(@ids, &{&1, next.set[&1] != nil and next.made[&1] == made_with(next.set[&1])}) and
      answered?(state, op, args, result)
  end

  defp answered?(state, :methods, [id, answer], {result, asked}) do
    case kept(state, id) do
      nil -> asked and result == answer(answer)
      kept -> not asked and result == answer(kept)
    end
  end

  defp answered?(_state, _op, _args, _result), do: true

  # --- the commands --------------------------------------------------------------------

  def change(id, {key, value}) do
    settings = Map.put(Process.get(:set)[id], key, value)
    Process.put(:set, Map.put(Process.get(:set), id, settings))
    save()
    seen(nil)
  end

  def remove(id) do
    Process.put(:set, Map.delete(Process.get(:set), id))
    save()
    seen(nil)
  end

  def add(id) do
    Process.put(:set, Map.put(Process.get(:set), id, settings_of(id)))
    save()
    seen(nil)
  end

  def begin(id) do
    Process.put({:began, id}, SignIn.made_with(id))
    seen(nil)
  end

  def finish(id) do
    SignIn.confirm(id, Process.get({:began, id}))
    seen(nil)
  end

  def found_signed_out(id), do: seen(SignIn.forget(id))
  def sign_out(id), do: seen(SignIn.forget_login(id))

  # Cut short, as by a full disk.
  def damage(id, size) do
    name = "acp-sign-in-" <> Base.url_encode64(id, padding: false) <> ".json"
    path = Path.join([HalC2.Paths.data_dir(), "provider-auth", name])
    File.write!(path, binary_part(File.read!(path), 0, size))
    seen(nil)
  end

  # What a new MC does not hold: everything but the files.
  def restart do
    for id <- @ids, do: SignIn.forget_methods(id)
    :ok = HalC2.Prop.restart_service(HalC2.Settings)
    seen(nil)
  end

  def methods(id, answer) do
    case = self()
    ref = make_ref()

    result =
      SignIn.methods(id, fn ->
        send(case, ref)
        answer(answer)
      end)

    asked =
      receive do
        ^ref -> true
      after
        0 -> false
      end

    seen({result, asked})
  end

  def release(version) do
    publish(version)
    seen(nil)
  end

  defp answer(:fails), do: {:error, "no"}
  defp answer(name), do: {:ok, [%{"id" => to_string(name)}]}

  # What every instance reads as after a command, with what the command answered.
  defp seen(result), do: {result, Map.new(@ids, &{&1, SignIn.confirmed?(&1)})}

  # --- the case ------------------------------------------------------------------------

  defp start_case do
    HalC2.Prop.scratch_home("acp-sign-in")
    HalC2.Prop.start_services([HalC2.Settings])
    publish("1.0.0")
    Process.put(:set, initial_state().set)
    save()
  end

  defp end_case do
    for id <- @ids, do: SignIn.forget_methods(id)
    HalC2.Prop.stop_services()
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end

  defp publish(version) do
    build = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./prop"}}

    agents =
      for id <- ~w(acme beta),
          do: %{
            "id" => id,
            "name" => id,
            "version" => version,
            "distribution" => %{"binary" => build}
          }

    index = {System.system_time(:millisecond), agents}
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, index)
  end

  # Off, so nothing starts an agent; that has no part in what is remembered.
  defp save do
    instances =
      Map.new(Process.get(:set), fn {id, set} ->
        config =
          for {key, value} <- [
                {"agentId", set.agent},
                {"commandPath", set.command},
                {"distribution", set.distribution},
                {"authMethodId", set.method}
              ],
              value != nil,
              into: %{},
              do: {key, value}

        variables = for value <- List.wrap(set.variable), do: %{"name" => "KEY", "value" => value}

        {id,
         %{
           "driver" => "acpRegistry",
           "enabled" => false,
           "config" => config,
           "environment" => variables
         }}
      end)

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "providerInstances", instances), version)

    :ok
  end
end

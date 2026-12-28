defmodule HalC2.CodexLastCheckPropTest do
  @moduledoc """
  The last check each Codex instance passed (`HalC2.Codex.LastCheck`), against a model of
  what was checked with which settings. Two instances are checked, passing, failing or
  only warning, given other settings, handed to another provider or removed, and the MC
  restarts. An instance is listed as its kept check left it only while nothing has checked
  it since the restart, and only when its last check passed with the settings it has now;
  the other instance's check never stands in for it. The models such a check listed are
  shown under the same terms, until a check of this session lists some, and also when
  this session's check could only warn. A turn finds the options of the models shown, and
  of no others.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.LastCheck
  alias HalC2.Codex.Provider

  @moduletag timeout: :infinity

  @ids ["codex_a", "codex_b"]
  @homes ["/one", "/two"]
  @models ["gpt-one", "gpt-two"]

  property "a kept check is used only for the instance and settings it was made with",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("codex-last-check")
            HalC2.Prop.start_services([HalC2.Settings])
            codex = Path.join(home, "codex")
            File.write!(codex, "#!/bin/sh\necho 'codex-cli 0.142.0'\n")
            File.chmod!(codex, 0o755)
            HalC2.PersistentTerm.put({__MODULE__, :codex}, codex)
            forget_session()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              forget_session()
              Provider.record_models("codex", nil)
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # Per id: driver (nil when there is no such instance) and home, what this session's
  # check found (nil before one) and the model it listed, and the home and model of the
  # kept check, or nil.
  def initial_state do
    none = %{driver: nil, home: nil, session: nil, listed: nil, kept: nil}
    Map.new(@ids, &{&1, none})
  end

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :save, [oneof(@ids), oneof(@homes)]}},
      {6, {:call, __MODULE__, :check, [oneof(@ids), found()]}},
      {4, {:call, __MODULE__, :restart, []}},
      {1, {:call, __MODULE__, :hand_over, [oneof(@ids)]}},
      {1, {:call, __MODULE__, :remove, [oneof(@ids)]}}
    ])
  end

  defp found, do: frequency([{2, {:ok, oneof(@models)}}, {1, :warned}, {1, :failed}])

  # Only a Codex is checked as one.
  def precondition(state, {:call, _, :check, [id, _found]}), do: state[id].driver == "codex"
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :save, [id, home]}),
    do: update(state, id, %{driver: "codex", home: home})

  def next_state(state, _result, {:call, _, :check, [id, {:ok, model}]}),
    do: update(state, id, %{session: :ok, listed: model, kept: {state[id].home, model}})

  def next_state(state, _result, {:call, _, :check, [id, :warned]}),
    do: update(state, id, %{session: :warned})

  def next_state(state, _result, {:call, _, :check, [id, :failed]}),
    do: update(state, id, %{session: :failed, kept: nil})

  # The checks of instances that are no Codex any more are cleared at boot.
  def next_state(state, _result, {:call, _, :restart, []}) do
    Map.new(state, fn {id, instance} ->
      kept = if instance.driver == "codex", do: instance.kept
      {id, %{instance | session: nil, listed: nil, kept: kept}}
    end)
  end

  def next_state(state, _result, {:call, _, :hand_over, [id]}),
    do: update(state, id, %{driver: "claudeAgent"})

  def next_state(state, _result, {:call, _, :remove, [id]}), do: update(state, id, %{driver: nil})

  defp update(state, id, fields), do: Map.update!(state, id, &Map.merge(&1, fields))

  def postcondition(state, call, result) do
    after_call = next_state(state, result, call)
    Enum.all?(@ids, &(listed(&1) == expected(after_call[&1])))
  end

  defp expected(%{driver: "codex"} = instance) do
    kept =
      case instance do
        %{kept: {home, model}, home: home} -> model
        _ -> nil
      end

    {status, kept?} =
      case instance.session do
        nil when kept != nil -> {"ready", true}
        nil -> {"warning", false}
        :ok -> {"ready", false}
        :warned -> {"warning", false}
        :failed -> {"error", false}
      end

    model = instance.listed || kept || "gpt-built-in"
    {status, kept?, model, [model]}
  end

  defp expected(_no_codex), do: nil

  # An instance's status, whether it is the kept check's, its model, and the models a turn
  # finds the options of.
  defp listed(id) do
    if id in HalC2.Settings.instances_of("codex") do
      offered =
        for model <- ["gpt-built-in" | @models],
            Provider.cyber_access_program(id, model, "picked") == "picked",
            do: model

      entry = Provider.entry(id)
      [%{"slug" => model}] = entry["models"]
      {entry["status"], (entry["message"] || "") =~ "when it was last checked", model, offered}
    end
  end

  # --- commands ---------------------------------------------------------------

  def save(id, home) do
    codex = :persistent_term.get({__MODULE__, :codex})
    config = %{"binaryPath" => codex, "homePath" => home}
    put(&Map.put(&1, id, %{"driver" => "codex", "config" => config}))
  end

  def hand_over(id), do: put(&Map.put(&1, id, %{"driver" => "claudeAgent"}))
  def remove(id), do: put(&Map.delete(&1, id))

  defp put(fun) do
    {settings, version} = HalC2.Settings.get()
    instances = fun.(settings["providerInstances"] || %{})
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providerInstances", instances), version)
    :ok
  end

  # What a check records, as `HalC2.Codex.Provider` does once its app-server answered.
  def check(id, {:ok, model}) do
    Provider.record_models(id, models(model))
    Provider.record_check(id, :ok)
    LastCheck.keep(id, LastCheck.runs_with(id), "0.142.0", models(model))
  end

  def check(id, :warned), do: Provider.record_check(id, %{"warning" => "slow to list"})

  def check(id, :failed),
    do: Provider.record_check(id, %{"message" => "signed out", "installed" => true})

  def restart do
    forget_session()
    LastCheck.forget_others(["codex" | HalC2.Settings.instances_of("codex")])
  end

  defp models(slug) do
    programs = %{"id" => "cyberAccessProgram", "options" => [%{"id" => "picked"}]}
    capabilities = %{"optionDescriptors" => [programs]}
    [%{"slug" => slug, "name" => slug, "isDefault" => true, "capabilities" => capabilities}]
  end

  # An instance nothing has listed models for shows the built-in Codex's.
  defp forget_session do
    Provider.record_models("codex", models("gpt-built-in"))

    for id <- @ids do
      Provider.record_check(id, nil)
      Provider.record_models(id, nil)
    end
  end
end

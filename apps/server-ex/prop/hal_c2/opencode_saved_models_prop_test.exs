defmodule HalC2.OpenCodeSavedModelsPropTest do
  @moduledoc """
  The models OpenCode last listed, saved across MC restarts (`HalC2.Acp.SavedModels`,
  upstream #33640), against a model of what is saved and what is offered. Reads of
  OpenCode's own server or an external one list models or none (a cold OpenCode);
  sessions report their model option, empty while OpenCode starts
  (`HalC2.Acp.put_models/2`); the MC restarts, forgetting what it held in memory; and
  the instance is removed. An empty listing never shrinks what is saved or offered:
  a read that lists none gets the list saved from the same server, a session that
  lists none leaves the offered models, and only removing the instance forgets them.
  How a read publishes its answer is the scenario's to prove, in
  `features/providers/opencode.feature`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.SavedModels

  @moduletag timeout: :infinity

  @id "opencode"
  @servers [nil, "http://127.0.0.1:4096"]

  property "an empty OpenCode listing never shrinks the saved or offered models",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("opencode-saved-models")
            HalC2.Prop.start_services([HalC2.Settings])

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              HalC2.Acp.drop(@id)
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # saved: {server, models} on disk, or nil. offered: the models the MC holds in
  # memory, or nil before anything listed them.
  def initial_state, do: %{saved: nil, offered: nil}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :read, [oneof(@servers), listing()]}},
      {4, {:call, __MODULE__, :session, [listing()]}},
      {2, {:call, __MODULE__, :restart, []}},
      {1, {:call, __MODULE__, :remove, []}}
    ])
  end

  # Cold (none), or some of the models OpenCode's providers offer.
  defp listing,
    do:
      oneof([
        [],
        ["openai/gpt-5"],
        ["openai/gpt-5", "anthropic/claude-sonnet-4"],
        ["x/y"]
      ])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :read, [_server, []]}), do: state

  def next_state(state, _result, {:call, _, :read, [server, listed]}),
    do: %{state | saved: {server, listed}}

  # A session listing none leaves offered models be; one that changes them saves them.
  def next_state(%{offered: [_ | _]} = state, _result, {:call, _, :session, [[]]}), do: state

  def next_state(state, _result, {:call, _, :session, [listed]}) do
    saved = if listed != [] and listed != state.offered, do: {nil, listed}, else: state.saved
    %{state | saved: saved, offered: listed}
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | offered: nil}
  def next_state(_state, _result, {:call, _, :remove, []}), do: initial_state()

  def postcondition(state, {:call, _, :read, [server, []]} = call, result) do
    expected =
      case state.saved do
        {^server, [_ | _] = models} -> {:saved, models}
        _ -> :listed
      end

    result == expected and holds?(next_state(state, result, call))
  end

  def postcondition(state, call, result), do: holds?(next_state(state, result, call))

  # What is saved answers an empty read from each server, and what is offered is
  # in memory.
  defp holds?(state) do
    Enum.all?(@servers, fn server ->
      expected =
        case state.saved do
          {^server, models} -> {:saved, models}
          _ -> :listed
        end

      saved(SavedModels.keep(@id, server, [])) == expected
    end) and offered() == state.offered
  end

  defp offered do
    case :persistent_term.get({HalC2.Acp, @id, :models}, nil) do
      nil -> nil
      models -> slugs(models)
    end
  end

  defp slugs(models), do: Enum.map(models, & &1["slug"])

  # --- commands ---------------------------------------------------------------

  # A read of `server` that listed `listed`, as `HalC2.Acp` hands it over: what it
  # offers instead of an empty listing, if anything.
  def read(server, listed),
    do: saved(SavedModels.keep(@id, server, Enum.map(listed, &model/1)))

  defp saved({:saved, models}), do: {:saved, slugs(models)}
  defp saved(:listed), do: :listed

  # A session's model option, as `session/new` or a config update reports it.
  def session(listed) do
    HalC2.Acp.put_models(@id, [
      %{
        "id" => "model",
        "type" => "select",
        "currentValue" => List.first(listed),
        "options" => for(value <- listed, do: %{"value" => value, "name" => value})
      }
    ])
  end

  def restart, do: HalC2.Acp.forget(@id)
  def remove, do: HalC2.Acp.drop(@id)

  defp model(slug), do: %{"slug" => slug, "name" => slug}
end

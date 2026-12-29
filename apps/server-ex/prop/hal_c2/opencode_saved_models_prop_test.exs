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
  A session names the reasoning variants of the one model it is on (none for a model
  without any), and what was said of the others stays, across a restart too.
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

  # #2579 (main check): a session on another of the same models marks that one as the
  # default, which is a change of the list, so it is saved over what a read saved since.
  test "a session on another of the models listed saves the list again" do
    both = ["openai/gpt-5", "anthropic/claude-sonnet-4"]

    steps = [
      session: [["openai/gpt-5"], 1, ["low", "high"]],
      session: [both, 23, []],
      read: [nil, both],
      session: [both, 24, ["low", "high"]]
    ]

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    HalC2.Prop.scratch_home("opencode-saved-models")
    HalC2.Prop.start_services([HalC2.Settings])

    try do
      {history, state, result} = run_commands(__MODULE__, cmds)
      assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
    after
      HalC2.Acp.drop(@id)
      HalC2.Prop.stop_services()
    end
  end

  # --- model ------------------------------------------------------------------

  # A model is {slug, variants}, its variants nil until OpenCode was on it.
  # saved: {server, models} on disk, or nil. offered: the models the MC holds in
  # memory, or nil before anything listed them. on: the one of them marked the default,
  # which is the model the last session was on.
  def initial_state, do: %{saved: nil, offered: nil, on: nil}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :read, [oneof(@servers), listing()]}},
      {6, {:call, __MODULE__, :session, [listing(), nat(), variants()]}},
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

  # The variants of the model a session is on, "default" beside them when it has any.
  defp variants, do: oneof([[], ["high"], ["low", "high"], ["low", "medium", "high"]])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :read, [_server, []]}), do: state

  def next_state(state, _result, {:call, _, :read, [server, listed]}),
    do: %{state | saved: {server, for(slug <- listed, do: {slug, nil})}}

  # A session listing none leaves offered models be; one that changes them, or which of
  # them is the default, saves them.
  def next_state(%{offered: [_ | _]} = state, _result, {:call, _, :session, [[], _, _]}),
    do: state

  def next_state(state, _result, {:call, _, :session, [listed, on, variants]}) do
    known = Map.new(state.offered || saved_locally(state))
    on = current(listed, on)
    offered = for slug <- listed, do: {slug, if(slug == on, do: variants, else: known[slug])}
    changed? = {offered, on} != {state.offered, state.on}
    saved = if offered != [] and changed?, do: {nil, offered}, else: state.saved
    %{state | saved: saved, offered: offered, on: on}
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | offered: nil, on: nil}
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
    end) and offered() == state.offered and default() == state.on
  end

  defp saved_locally(%{saved: {nil, models}}), do: models
  defp saved_locally(_state), do: []

  defp current([], _on), do: nil
  defp current(listed, on), do: Enum.at(listed, rem(on, length(listed)))

  defp offered do
    case :persistent_term.get({HalC2.Acp, @id, :models}, nil) do
      nil -> nil
      models -> known(models)
    end
  end

  defp default do
    models = :persistent_term.get({HalC2.Acp, @id, :models}, nil) || []
    Enum.find_value(models, &(&1["isDefault"] && &1["slug"]))
  end

  defp known(models), do: Enum.map(models, &{&1["slug"], &1["variants"]})

  # --- commands ---------------------------------------------------------------

  # A read of `server` that listed `listed`, as `HalC2.Acp` hands it over: what it
  # offers instead of an empty listing, if anything.
  def read(server, listed),
    do: saved(SavedModels.keep(@id, server, Enum.map(listed, &model/1)))

  defp saved({:saved, models}), do: {:saved, known(models)}
  defp saved(:listed), do: :listed

  # A session's options, as `session/new` or a config update reports them: the models,
  # the one it is on, and that one's variants when it has any.
  def session(listed, on, variants) do
    effort = if listed == [] or variants == [], do: [], else: ["default" | variants]

    HalC2.Acp.put_models(
      @id,
      [select("model", current(listed, on), listed)] ++
        if(effort == [], do: [], else: [select("effort", "default", effort)])
    )
  end

  defp select(id, current, values),
    do: %{
      "id" => id,
      "type" => "select",
      "currentValue" => current,
      "options" => for(value <- values, do: %{"value" => value, "name" => value})
    }

  def restart, do: HalC2.Acp.forget(@id)
  def remove, do: HalC2.Acp.drop(@id)

  defp model(slug), do: %{"slug" => slug, "name" => slug}
end

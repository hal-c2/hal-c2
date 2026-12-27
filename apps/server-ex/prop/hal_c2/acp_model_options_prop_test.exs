defmodule HalC2.AcpModelOptionsPropTest do
  @moduledoc """
  A registry agent whose models each have reasoning levels of their own, over turns that
  pick a model and perhaps a level, which the agent takes, fails to set for now, or refuses
  as invalid. Whatever the order, with status checks between them:

  - a turn that failed so goes with the next one's prompt;
  - a turn whose model is refused fails with nothing set, and the next one starts from the
    model and level the session was on;
  - a turn whose level could not be set for now fails, its prompt is never sent, and the
    next turn that picks the level writes it again;
  - a turn whose level is refused goes on, and the session is not asked for that level on
    that model again;
  - a level is written only when the session is not known to be on it;
  - a turn that goes out runs on its model, at the level last set there;
  - the levels offered with a model are its own, at the one it was last on;
  - an error the agent went idle on before the turn's prompt went out does not fail it.

  Copilot also says each model runs at a level it does not, until it is told one there. So
  it is told its model first, and the level picked after every switch, whatever it says.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.AcpFixtures

  @moduletag timeout: :infinity
  @tid "model-options-thread"
  @registry "acpRegistry_model_options"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  # As in `HalC2.AcpEndingPropTest`: a turn's end waits for git on a busy disk.
  @wait_ms 120_000
  @levels %{"gpt" => ["low", "medium"], "opus" => ["medium", "high", "max"]}
  @start Map.new(@levels, fn {model, levels} -> {model, List.last(levels)} end)
  # What Copilot says instead.
  @claims Map.new(@levels, fn {model, levels} -> {model, hd(levels)} end)

  property "each model keeps its own reasoning levels, and a level is written until it is set or refused",
    numtests: HalC2.Prop.numtests(12),
    max_size: 10 do
    runs(initial_state())
  end

  property "Copilot runs at the level picked, whatever it says it runs at",
    numtests: HalC2.Prop.numtests(12),
    max_size: 10 do
    runs(%{initial_state() | copilot: true, said: @claims, sure: false})
  end

  defp runs(initial) do
    forall cmds <- commands(__MODULE__, initial) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case(initial.copilot)

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model: the level each model of the session is at, what it refused, and the models
  # whose levels were ever reported (`seen`; the agent starts on "gpt"). `on` is the model it
  # is on, `sure` whether the last switch was taken: one it is surely on is not asked for again.
  # `unsent` counts the turns since the last one that was sent. `said` is the level the agent
  # says each model is at, and `told` whether it was told one since its last switch.

  def initial_state do
    %{
      turns: 0,
      at: @start,
      said: @start,
      told: false,
      copilot: false,
      refused: [],
      seen: ["gpt"],
      on: "gpt",
      sure: true,
      unsent: 0
    }
  end

  def command(state) do
    frequency([
      {6,
       {:call, __MODULE__, :turn,
        [state.turns, pick(state.copilot), oneof([:ok, :ok, :fails, :refuses, :no_model])]}},
      {1, {:call, __MODULE__, :check, []}}
    ])
  end

  # Copilot is always given a level: with none picked it is told the one shown.
  defp pick(copilot) do
    let model <- oneof(Map.keys(@levels)) do
      {model, oneof(if(copilot, do: [], else: [nil]) ++ @levels[model])}
    end
  end

  def precondition(state, {:call, _, :turn, [n, _, _]}), do: n == state.turns
  def precondition(_state, _call), do: true

  # The level written for a turn, if any.
  defp written(state, {model, level} = pick) do
    known = not state.copilot or (state.told and not asked_model?(state, model))

    if level != nil and pick not in state.refused and
         not (known and level == state.said[model]),
       do: level
  end

  def next_state(state, _result, {:call, _, :turn, [_, {model, level} = pick, answer]}) do
    unsent = if fails?(state, pick, answer), do: state.unsent + 1, else: 0
    after_it = %{state | turns: state.turns + 1, unsent: unsent}

    if no_model?(state, model, answer) do
      %{after_it | sure: false}
    else
      told = state.told and not asked_model?(state, model)
      seen = Enum.uniq([model | state.seen])
      state = %{after_it | seen: seen, on: model, sure: true, told: told}

      case written(state, pick) && answer do
        :refuses -> %{state | refused: [pick | state.refused]}
        answer when answer in [:ok, :no_model] -> set(state, model, level)
        _ -> state
      end
    end
  end

  def next_state(state, _result, _call), do: state

  defp set(state, model, level) do
    at = Map.put(state.at, model, level)
    %{state | at: at, said: Map.put(state.said, model, level), told: true}
  end

  def postcondition(state, {:call, _, :turn, [_, {model, _} = pick, answer]} = call, result) do
    written = if not no_model?(state, model, answer), do: written(state, pick)
    after_it = next_state(state, nil, call)

    ended =
      if fails?(state, pick, answer),
        do: {"failed", ""},
        else: {"completed", "model: #{model} at #{after_it.at[model]}#{handed(state.unsent)}"}

    result == {ended, List.wrap(written), offered(after_it)}
  end

  def postcondition(state, {:call, _, :check, _}, result), do: result == offered(state)

  defp fails?(state, {model, _level} = pick, answer),
    do: no_model?(state, model, answer) or (answer == :fails and written(state, pick) != nil)

  # What the agent says of the turns it never got, which come with the next one's prompt.
  defp handed(0), do: ""
  defp handed(unsent), do: " with #{unsent} earlier turns"

  # Whether the session is asked for the turn's model, and refuses it.
  defp no_model?(state, model, answer),
    do: answer == :no_model and asked_model?(state, model)

  defp asked_model?(state, model), do: model != state.on or not state.sure

  defp offered(state),
    do: for(model <- Enum.sort(state.seen), do: {model, @levels[model], state.said[model]})

  # --- commands

  # How the turn ended with what the agent said, the levels written for it, and those
  # offered after.
  def turn(n, {model, level}, answer) do
    before = length(writes())
    models = length(asked("model"))
    File.rm(model_error_file())

    File.rm(error_file())

    case answer do
      :ok -> :ok
      :no_model -> File.write!(model_error_file(), "-32602")
      :fails -> File.write!(error_file(), "-32603")
      :refuses -> File.write!(error_file(), "-32602")
    end

    options = if level, do: [%{"id" => "effort", "value" => level}], else: []
    selection = %{"instanceId" => @registry, "model" => model, "options" => options}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "which model",
        "modelSelection" => selection
      })

    ended = ended(n)

    unless answer == :no_model and length(asked("model")) > models,
      do: Process.put(:seen, Enum.uniq([model | Process.get(:seen)]))

    {ended, Enum.drop(writes(), before), offered_now()}
  end

  def check do
    HalC2.Acp.reload(@registry)
    offered_now()
  end

  defp offered_now do
    for model <- Enum.sort(Process.get(:seen)) do
      option =
        Enum.find(HalC2.Acp.session_options(@registry, model), %{}, &(&1["id"] == "effort"))

      {model, Enum.map(option["options"] || [], & &1["id"]), option["currentValue"]}
    end
  end

  defp writes, do: asked("effort")

  # The values the session was asked to set the option `id` to.
  defp asked(id) do
    requests = AcpFixtures.requests(ctx(), "acme", "session/set_config_option")
    for %{"params" => %{"configId" => ^id, "value" => value}} <- requests, do: value
  end

  # How the turn ended, and what the agent said in it.
  defp ended(n) do
    await(fn state ->
      run = Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == "m#{n}"))

      if run["status"] in ~w(completed failed interrupted) do
        said =
          for item <- StreamState.list(state, "turn-item"),
              item["type"] == "assistant_message" and item["runId"] == run["id"],
              do: item["text"]

        {run["status"], Enum.join(said, "\n")}
      end
    end)
  end

  defp ctx, do: %{acp: %{dir: Process.get(:fake_dir)}}
  defp model_error_file, do: Path.join(Process.get(:fake_dir), "acme.model-error")
  defp error_file, do: Path.join(Process.get(:fake_dir), "acme.option-error")

  defp await(find) do
    find.(HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        @wait_ms -> raise "the turn got no further"
      end
  end

  defp start_case(copilot) do
    home = HalC2.Prop.scratch_home("acp-model-options")
    Process.put(:fake_dir, home)
    Process.put(:seen, ["gpt"])
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    idle = %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "error"}

    control = %{
      "beforeSet" => [idle],
      "claimsEffort" => if(copilot, do: @claims, else: %{}),
      "models" => for(model <- ["gpt", "opus"], do: [model, model]),
      "modelOptions" => Map.new(@levels, fn {model, levels} -> {model, [effort(levels)]} end)
    }

    File.write!(Path.join(home, "control.json"), JSON.encode!(%{"acme" => control}))

    Application.put_env(:hal_c2, :acp_commands, %{
      @registry => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    put_registry_agent(if(copilot, do: "github-copilot-cli", else: "acme"))
    HalC2.Acp.drop(@registry)
    HalC2.Acp.reload(@registry)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Options",
        "modelSelection" => %{"instanceId" => @registry, "model" => "gpt"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end

  defp effort(levels) do
    %{
      "id" => "effort",
      "name" => "Effort",
      "category" => "thought_level",
      "type" => "select",
      "currentValue" => List.last(levels),
      "options" => for(level <- levels, do: %{"value" => level, "name" => level})
    }
  end

  # The catalog is in memory, so nothing reaches the network.
  defp put_registry_agent(id) do
    binary = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}

    agent = %{
      "id" => id,
      "name" => "acme",
      "version" => "1.0.0",
      "distribution" => %{"binary" => binary}
    }

    HalC2.PersistentTerm.put(
      {HalC2.Acp.Catalog, :index},
      {System.system_time(:millisecond), [agent]}
    )

    {_, version} = HalC2.Settings.get()

    instance = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => id}
    }

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@registry => instance}}, version)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(@registry)
    Application.delete_env(:hal_c2, :acp_commands)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end
end

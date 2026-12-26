defmodule HalC2.TargetModelsPropTest do
  @moduledoc """
  The model lists a call that names targets goes by (`HalC2.Environment.providers_for_targets/3`),
  while two instances of a provider gain and drop models, fail a read, and Settings
  restarts. A call reads an instance's list again exactly when one of its targets names a
  model that list lacks, once however many do; it then goes by the provider's own list, or
  by the one known when the read fails. Calls at once share or repeat a read, and neither
  goes on with the old list.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Test.Shell, only: [sh: 1]

  @moduletag timeout: :infinity
  @fake Path.expand("../../test/support/fake_muse_msp.py", __DIR__)
  @ids ~w(muse muse_work)

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a call reads a model list again just when it names a model the list lacks",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)
              if result != :ok, do: IO.puts(HalC2.Prop.report(cmds, history, state, result))
              aggregate(result == :ok, command_names(cmds))
            after
              HalC2.Prop.stop_services()
              Enum.each(@ids, &HalC2.Acp.drop/1)
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `offers` is what each provider has now, `known` the list the MC read last. `broken`
  # instances fail their reads, and `held` ones failed the last.
  def initial_state do
    lists = Map.new(@ids, &{&1, ["one"]})
    %{offers: lists, known: lists, broken: [], held: []}
  end

  def command(state) do
    id = oneof(@ids)

    frequency([
      {4, {:call, __MODULE__, :offer, [id, offers()]}},
      {1, {:call, __MODULE__, :break, [id, state.offers]}},
      {1, {:call, __MODULE__, :mend, [id, state.offers]}},
      {1, {:call, __MODULE__, :restart, []}},
      {6, {:call, __MODULE__, :call, [targets(), oneof([nil | @ids])]}},
      {2, {:call, __MODULE__, :calls_at_once, [targets(), targets()]}}
    ])
  end

  defp offers, do: let(more <- sublist(~w(two three)), do: ["one" | more])

  defp sublist(all) do
    let picked <- Enum.map(all, &{boolean(), &1}) do
      for {true, model} <- picked, do: model
    end
  end

  defp targets, do: non_empty(list(target()))

  defp target do
    let {kind, id, model} <-
          {oneof([:none, :inherited, :driver, :instance]), oneof(@ids),
           oneof([nil | ~w(one two three)])} do
      case kind do
        :none -> nil
        :inherited -> %{"model" => model}
        :driver -> %{"driverKind" => "muse", "model" => model}
        :instance -> %{"providerInstanceId" => id, "model" => model}
      end
    end
  end

  def precondition(state, {:call, _, :offer, [id, _]}), do: id not in state.broken

  def precondition(state, {:call, _, :break, [id, offers]}),
    do: id not in state.broken and offers == state.offers

  def precondition(state, {:call, _, :mend, [id, offers]}),
    do: id in state.broken and offers == state.offers

  # A second failed read in a row shows the provider as failed, which is the refresh's rule
  # (`HalC2.ModelRefreshPropTest`), and has the next call probe it.
  def precondition(state, {:call, _, :call, [targets, inherited]}),
    do:
      not Enum.any?(reread(state, targets, inherited), &(&1 in state.held and &1 in state.broken))

  def precondition(state, {:call, _, :calls_at_once, [first, second]}),
    do: not Enum.any?(reread(state, first ++ second, nil), &(&1 in state.broken))

  def precondition(_state, _call), do: true

  def next_state(state, _, {:call, _, :offer, [id, models]}),
    do: put_in(state.offers[id], models)

  def next_state(state, _, {:call, _, :break, [id, _]}),
    do: %{state | broken: [id | state.broken]}

  def next_state(state, _, {:call, _, :mend, [id, _]}),
    do: %{state | broken: state.broken -- [id]}

  def next_state(state, _, {:call, _, :call, [targets, inherited]}),
    do: read(state, reread(state, targets, inherited))

  def next_state(state, _, {:call, _, :calls_at_once, [first, second]}),
    do: read(state, reread(state, first ++ second, nil))

  def next_state(state, _, _call), do: state

  defp read(state, ids) do
    Enum.reduce(ids, state, fn id, state ->
      if id in state.broken,
        do: %{state | held: Enum.uniq([id | state.held])},
        else: %{put_in(state.known[id], state.offers[id]) | held: state.held -- [id]}
    end)
  end

  # The instances one of `targets` names with a model their known list lacks.
  defp reread(state, targets, inherited) do
    for target <- targets,
        model = target["model"],
        id = instance(target, inherited),
        model not in state.known[id],
        uniq: true,
        do: id
  end

  defp instance(%{"providerInstanceId" => id}, _inherited), do: id
  defp instance(%{"driverKind" => "muse"}, inherited), do: inherited || "muse"
  defp instance(_target, inherited), do: inherited

  def postcondition(state, {:call, _, :call, [targets, inherited]}, {reads, lists, statuses}) do
    ids = reread(state, targets, inherited)

    reads == Map.new(@ids, &{&1, if(&1 in ids, do: 1, else: 0)}) and
      lists == read(state, ids).known and Enum.all?(statuses, &(&1 == "ready"))
  end

  def postcondition(state, {:call, _, :calls_at_once, [first, second]}, {reads, one, two}) do
    own = &reread(state, &1, nil)
    ids = own.(first ++ second)

    # What the other call read is not waited for by one that did not need it.
    Enum.all?(@ids, fn id ->
      if id in ids, do: reads[id] in 1..2, else: reads[id] == 0
    end) and
      Enum.all?([{first, one}, {second, two}], fn {targets, lists} ->
        Enum.all?(@ids, fn id ->
          if id in own.(targets),
            do: lists[id] == state.offers[id],
            else: lists[id] in [state.known[id], state.offers[id]]
        end)
      end)
  end

  def postcondition(_state, _call, result), do: result == :ok

  def offer(id, models), do: configure(id, models, false)
  def break(id, offers), do: configure(id, offers[id], true)
  def mend(id, offers), do: configure(id, offers[id], false)
  def restart, do: HalC2.Prop.restart_service(HalC2.Settings)

  def call(targets, inherited) do
    before = reads()
    providers = for_targets(targets, inherited)
    statuses = for %{"instanceId" => id, "status" => status} <- providers, id in @ids, do: status
    {since(before), lists(providers), statuses}
  end

  def calls_at_once(first, second) do
    before = reads()

    [one, two] =
      [first, second]
      |> Enum.map(&Task.async(fn -> &1 |> for_targets(nil) |> lists() end))
      |> Task.await_many(:infinity)

    {since(before), one, two}
  end

  defp for_targets(targets, inherited),
    do: HalC2.Environment.providers_for_targets(nil, targets, inherited)

  defp lists(providers) do
    for %{"instanceId" => id, "models" => models} <- providers, id in @ids, into: %{} do
      {id, Enum.map(models, & &1["slug"])}
    end
  end

  defp since(before), do: Map.new(reads(), fn {id, count} -> {id, count - before[id]} end)

  defp reads do
    Map.new(@ids, fn id ->
      log = id |> dir() |> Path.join("log.jsonl") |> File.read!()
      {id, length(String.split(log, ~s("model/list"))) - 1}
    end)
  end

  defp dir(id), do: Path.join(Application.fetch_env!(:hal_c2, :home), "fake-" <> id)

  defp configure(id, models, broken) do
    models =
      for model <- models,
          do: %{"modelId" => model, "providerId" => "meta", "displayLabel" => model}

    config = %{"models" => models, "modelListExit" => broken}
    File.write!(Path.join(dir(id), "config.json"), JSON.encode!(config))
  end

  defp start_case do
    HalC2.Prop.scratch_home("target-models")
    HalC2.Prop.start_services([HalC2.Settings])

    [muse, work] =
      for id <- @ids do
        File.mkdir_p!(dir(id))
        configure(id, ["one"], false)
        binary = Path.join(dir(id), "muse")

        File.write!(
          binary,
          "#!/bin/sh\nexport FAKE_DIR=#{sh(dir(id))}\nexec python3 -u #{sh(@fake)} \"$@\"\n"
        )

        File.chmod!(binary, 0o755)
        binary
      end

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.merge(settings, %{
          "providers" => %{"muse" => %{"enabled" => true, "binaryPath" => muse}},
          "providerInstances" => %{
            "muse_work" => %{
              "driver" => "muse",
              "enabled" => true,
              "config" => %{"binaryPath" => work}
            }
          }
        })
      end)

    for id <- @ids, do: HalC2.Acp.reload(id)
    ["one"] = lists(HalC2.Environment.providers())["muse_work"]
  end
end

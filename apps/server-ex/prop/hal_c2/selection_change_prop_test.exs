defmodule HalC2.SelectionChangePropTest do
  use ExUnit.Case, async: false
  use PropCheck
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.SelectionChange

  @efforts ~w(low medium high)
  @providers [
    %{
      "instanceId" => "claudeAgent",
      "models" =>
        for {slug, name} <- [{"opus", "Opus 5.5"}, {"sonnet", "Sonnet 5.5"}] do
          options =
            for id <- @efforts,
                do: %{"id" => id, "label" => String.capitalize(id), "isDefault" => id == "high"}

          descriptors = [%{"id" => "effort", "options" => options}]

          %{
            "slug" => slug,
            "name" => name,
            "aliases" => ["claude-" <> slug],
            "capabilities" => %{"optionDescriptors" => descriptors}
          }
        end
    }
  ]

  property "a mark says exactly what differs, and reads the other way round for the way back" do
    forall {was, now} <- {pick(), pick()} do
      mark = SelectionChange.mark(selection(was), selection(now), @providers)
      back = SelectionChange.mark(selection(now), selection(was), @providers)
      {old_model, old_effort} = shown(was)
      {new_model, new_effort} = shown(now)

      expected =
        case {old_model == new_model, old_effort == new_effort} do
          {true, true} -> nil
          {true, false} -> {old_effort, new_effort}
          {false, true} -> {old_model, new_model}
          {false, false} -> {"#{old_model} #{old_effort}", "#{new_model} #{new_effort}"}
        end

      case expected do
        nil -> mark == nil and back == nil
        {old, new} -> mark == "#{old} → #{new}" and back == "#{new} → #{old}"
      end
    end
  end

  # What no provider began, or the user rewound, took no effect: only the last run that did
  # is compared with, in whatever order the runs are read.
  property "a message like the last one a provider began has no mark, whatever came to nothing" do
    forall {began, idle, seed} <-
             {non_empty(list(pick())), list({pick(), oneof([:unstarted, :rolled_back])}),
              integer()} do
      began = for {pick, n} <- Enum.with_index(began, 1), do: run(n, pick, %{})

      idle =
        for {{pick, how}, n} <- Enum.with_index(idle, length(began) + 1) do
          run(
            n,
            pick,
            if(how == :unstarted, do: %{"startedAt" => nil}, else: %{"status" => "rolled_back"})
          )
        end

      runs = Enum.sort_by(began ++ idle, &:erlang.phash2({seed, &1}))
      SelectionChange.since(runs, List.last(began)["modelSelection"]) == nil
    end
  end

  # A thread's messages in the order they come, each run by a provider, refused before one
  # has it, or steered into the running turn, which takes its pick or does not; a run may go
  # on to another turn or be rewound. The state is changed as the runtimes change it.
  property "a message is marked with what it changed from what the provider last ran on" do
    HalC2.Prop.scratch_home("selection-change")
    HalC2.Prop.start_services([HalC2.Settings])
    providers = HalC2.Environment.providers()

    try do
      forall events <- list(event()) do
        {state, model} =
          events
          |> Enum.with_index(1)
          |> Enum.reduce({thread(), %{runs: [], marks: %{}}}, fn {event, n}, acc ->
            play(event, n, acc, providers)
          end)

        marks = for i <- StreamState.list(state, "turn-item"), into: %{}, do: mark_of(i)

        (marks == model.marks)
        |> when_fail(IO.inspect(events: events, marks: marks, expected: model.marks))
        |> aggregate(Enum.map(Map.values(marks), &(&1 != nil)))
      end
    after
      HalC2.Prop.stop_services()
    end
  end

  defp event do
    frequency([
      {4, {:message, pick()}},
      {2, {:refused, pick()}},
      {3, {:steer, pick(), boolean()}},
      {1, :goes_on},
      {1, :rewound}
    ])
  end

  defp mark_of(%{"id" => "turn-item:user:" <> message} = item),
    do: {message, item["selectionChange"]}

  # runs: `{id, the selection the provider took last}` of each run a provider began and the
  # user did not rewind, the newest first; marks: what each message is to be marked with.
  defp play({:message, pick}, n, {state, model}, providers) do
    pick = selection(pick)
    state = state |> sent(n, pick) |> begun("run-#{n}")
    model = marked(model, "m#{n}", pick, providers)
    {state, %{model | runs: [{"run-#{n}", pick} | model.runs]}}
  end

  defp play({:refused, pick}, n, {state, model}, _providers) do
    state = state |> sent(n, selection(pick)) |> set("run", "run-#{n}", %{"status" => "failed"})
    {state, put_in(model.marks["m#{n}"], nil)}
  end

  defp play({:steer, pick, taken?}, n, {state, %{runs: [{run, _} | runs]} = model}, providers) do
    pick = selection(pick)
    state = set(state, "turn-item", "turn-item:user:m#{n}", %{"type" => "user_message"})

    if taken? do
      state = change(state, Orchestration.selection_steered(state, run, "m#{n}", pick))
      {state, %{marked(model, "m#{n}", pick, providers) | runs: [{run, pick} | runs]}}
    else
      {state, put_in(model.marks["m#{n}"], nil)}
    end
  end

  defp play(:goes_on, _n, {state, %{runs: [{run, _} | _]} = model}, _providers),
    do: {begun(state, run), model}

  defp play(:rewound, _n, {state, %{runs: [{run, _} | runs]} = model}, _providers),
    do: {set(state, "run", run, %{"status" => "rolled_back"}), %{model | runs: runs}}

  defp play(_event, _n, acc, _providers), do: acc

  defp marked(%{runs: []} = model, message, _pick, _providers),
    do: put_in(model.marks[message], nil)

  defp marked(%{runs: [{_, was} | _]} = model, message, pick, providers),
    do: put_in(model.marks[message], SelectionChange.mark(was, pick, providers))

  defp thread, do: set(StreamState.new(), "thread", "thread-1", %{})

  # Message `n` with its run, no provider having it yet.
  defp sent(state, n, pick) do
    state
    |> set("turn-item", "turn-item:user:m#{n}", %{"type" => "user_message"})
    |> set("run", "run-#{n}", %{
      "ordinal" => n,
      "status" => "preparing",
      "startedAt" => nil,
      "userMessageId" => "m#{n}",
      "modelSelection" => pick
    })
  end

  # The provider took the run, as the transaction that marks it running records it.
  defp begun(state, run) do
    taken = Orchestration.run_taken(state, run)

    state
    |> set("run", run, %{"status" => "running", "startedAt" => "2026-01-01T00:00:00.000Z"})
    |> change(taken)
  end

  defp set(state, kind, id, fields) do
    fields = Map.put(fields, "id", id)
    change(state, [Orchestration.upsert(state, kind, id, &Map.merge(&1 || %{}, fields))])
  end

  defp change(state, changes),
    do: StreamState.with_changes(state, Enum.reject(changes, &is_nil/1))

  defp pick, do: {oneof(["opus", "sonnet"]), boolean(), oneof([nil | @efforts])}

  defp selection({model, alias?, effort}) do
    %{
      "instanceId" => "claudeAgent",
      "model" => if(alias?, do: "claude-" <> model, else: model),
      "options" => if(effort, do: [%{"id" => "effort", "value" => effort}], else: [])
    }
  end

  defp shown({model, _alias?, effort}),
    do:
      {%{"opus" => "Opus 5.5", "sonnet" => "Sonnet 5.5"}[model],
       String.capitalize(effort || "high")}

  defp run(n, pick, fields) do
    Map.merge(
      %{
        "ordinal" => n,
        "status" => "completed",
        "startedAt" => "2026-01-01T00:00:00.000Z",
        "modelSelection" => selection(pick)
      },
      fields
    )
  end
end

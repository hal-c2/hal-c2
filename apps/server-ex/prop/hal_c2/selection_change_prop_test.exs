defmodule HalC2.SelectionChangePropTest do
  use ExUnit.Case, async: true
  use PropCheck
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

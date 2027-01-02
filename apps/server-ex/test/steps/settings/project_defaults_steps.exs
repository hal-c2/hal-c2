defmodule HalC2.Steps.Settings.ProjectDefaults do
  @moduledoc """
  Project default rows: an environment value, a project's override, and what
  `HalC2.Settings.for_project/1` resolves (the resolving step lives in
  `scopes_and_inheritance_steps.exs`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Orchestration.NewThread
  alias HalC2.Test.Mc.World

  @models %{
    "Sonnet" => %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"},
    "Haiku" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
  }

  step "{string} uses the default workspace {string}", %{args: [environment, mode]} = context do
    assert context.environment_label == environment
    World.update_settings(context, %{"defaultThreadEnvMode" => mode})
  end

  step "{string} overrides the default workspace to {string}",
       %{args: [project, mode]} = context do
    override(context, project, %{"defaultThreadEnvMode" => mode})
  end

  step "the default workspace is {string}", %{args: [mode]} = context do
    assert context.resolved["defaultThreadEnvMode"] == mode
    context
  end

  step "{string} uses the default model {string}", %{args: [environment, name]} = context do
    assert context.environment_label == environment
    World.update_settings(context, %{"defaultModelSelection" => Map.fetch!(@models, name)})
  end

  step "{string} overrides the default model with a model from a disabled provider",
       %{args: [project]} = context do
    context
    |> World.update_settings(%{"providers" => %{"codex" => %{"enabled" => false}}})
    |> override(project, %{
      "defaultModelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
    })
  end

  step "the default model is {string}", %{args: [name]} = context do
    assert context.resolved["defaultModelSelection"] == Map.fetch!(@models, name)
    context
  end

  # Upstream #23615
  step "{string} overrides its default model with {string}",
       %{args: [project, name]} = context do
    # The MC starts settings before the shell; a scenario starts them the other way round.
    :ok = HalC2.Settings.watch(Process.whereis(HalC2.Shell))
    override(context, project, %{"defaultModelSelection" => Map.fetch!(@models, name)})
  end

  step "the user hides {string} in provider preferences", %{args: [name]} = context do
    prefer(context, name, true)
  end

  # What clients read (the project's row and settings) and what a launch and a schedule made
  # for the project run on.
  step "new threads, project Settings, scheduled tasks and MC launches for {string} fall back to {string}",
       %{args: [project, name]} = context do
    assert_default(context, project, name)
  end

  step "unhiding {string} later makes {string}'s stored override active again",
       %{args: [name, project]} = context do
    id = World.project(context, project).id

    assert get_in(HalC2.Settings.settings(), [
             "projectSettingsOverrides",
             id,
             "defaultModelSelection"
           ]) == Map.fetch!(@models, name)

    context |> prefer(name, false) |> assert_default(project, name)
  end

  defp prefer(context, name, hidden) do
    %{"instanceId" => provider, "model" => model} = Map.fetch!(@models, name)
    change = %{"type" => "hidden", "provider" => provider, "model" => model, "hidden" => hidden}

    World.call!(context, "hal-c2.updateModelPreferences", %{"changes" => [change]})
    context
  end

  defp assert_default(context, project, name) do
    selection = Map.fetch!(@models, name)
    id = World.project(context, project).id
    row = World.await_row(id, &(&1["newThreadModelSelection"] == selection))

    assert HalC2.Settings.for_project(id)["defaultModelSelection"] == selection

    assert NewThread.complete(%{"projectId" => id})["modelSelection"] == selection
    assert NewThread.defaults(row)["modelSelection"] == selection

    context
  end

  defp override(context, project, values) do
    id = World.project(context, project).id
    World.update_settings(context, %{"projectSettingsOverrides" => %{id => values}})
  end
end

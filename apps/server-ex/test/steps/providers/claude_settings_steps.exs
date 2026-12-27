defmodule HalC2.Steps.Providers.ClaudeSettings do
  @moduledoc """
  Steps for `features/providers/claude.feature`: what Claude Code's own settings and
  files decide (its effort cap, the settings file of a launch argument, managed skills),
  and the thinking switch of a model nobody lists.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude work"
  @model "claude-opus-5-5"
  @custom "our-own-model"

  # --- the effort cap (upstream #23629) -------------------------------------------------

  step "Claude Code's own settings cap the effort at {string}", %{args: [level]} = context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    config = config_dir(context)
    File.write!(Path.join(config, "settings.json"), JSON.encode!(%{"maxEffortLevel" => level}))
    context
  end

  step "the user opens the effort choices for a Claude model", context do
    World.reset_provider_caches()
    {providers, context} = World.provider_list(context)
    models = entry(providers)["models"]
    Map.put(context, :efforts, effort_choices(models))
  end

  step ~r/^"(?<label>[^"]+)" is marked as capped at "(?<level>[^"]+)"$/,
       %{args: [label, level]} = context do
    cap = Enum.find(context.efforts, &(&1["id"] == level))["label"]
    marked = "#{label} (capped to #{cap})"
    assert %{"id" => _} = Enum.find(context.efforts, &(&1["label"] == marked))
    # Only what is above the cap is marked.
    refute cap =~ "capped"
    assert Enum.find(context.efforts, &(&1["id"] == "high"))["label"] == "High"
    Map.put(context, :capped, marked)
  end

  # A turn shows its effort by the label of the choice it was sent with.
  step ~r/^a turn sent at "(?<label>[^"]+)" is shown as running at "(?<level>[^"]+)"$/,
       %{args: [label, level]} = context do
    id = String.downcase(label)

    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", options(@model, "effort", id))

    state = World.await_runs(context, @thread, ["completed"])
    [run] = StreamState.list(state, "run")

    assert %{"value" => sent} =
             Enum.find(run["modelSelection"]["options"], &(&1["id"] == "effort"))

    shown = Enum.find(context.efforts, &(&1["id"] == sent))["label"]
    assert shown == context.capped
    assert shown =~ Enum.find(context.efforts, &(&1["id"] == level))["label"]
    context
  end

  # --- "~" in a launch argument (upstream #26649) ---------------------------------------

  step "the user sends the first message in a project", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude runs with the settings file in the user's home folder", context do
    # The project has a folder named "~" with the same file: that one is not it.
    assert launch_settings(context)["cleanupPeriodDays"] == 41
    context
  end

  # --- managed skills (upstream #26732) -------------------------------------------------

  step "Claude's system skills include a skill also defined by the user and project", context do
    context = World.fake_providers(context)
    managed = Mc.tmp_dir(context.mc, "claude-managed")
    World.put_app_env(:claude_managed_settings_path, Path.join(managed, "managed-settings.json"))

    for {root, whose} <- [
          {Path.join(managed, ".claude"), "Managed"},
          {config_dir(context), "User's"},
          {Path.join(World.project(context).root, ".claude"), "Project's"}
        ] do
      path = Path.join([root, "skills", "review", "SKILL.md"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "---\ndescription: #{whose} review\n---\nReview it.\n")
    end

    Map.put(context, :managed_skill, Path.join([managed, ".claude/skills/review/SKILL.md"]))
  end

  step "the user chooses that skill in the composer", context do
    cwd = World.project(context).root

    {:ok, _} =
      HalC2.Environment.refresh_providers(%{"instanceId" => "claudeAgent", "cwd" => cwd})

    {providers, context} = World.provider_list(context)
    entry = entry(providers)
    skills = Enum.find(entry["workspaceSnapshots"], &(&1["cwd"] == cwd))["skills"]
    context = World.launch_on(context, @thread, "claudeAgent", "Please $review this")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :offered, Enum.filter(skills, &(&1["name"] == "review")))
  end

  step "the managed version is offered and used", context do
    assert [%{"description" => "Managed review", "path" => path}] = context.offered
    assert path == context.managed_skill

    # Claude is given the skill's name, and runs its own managed one for it.
    assert Enum.any?(inputs(context), fn
             %{"type" => "user", "message" => %{"content" => content}} ->
               JSON.encode!(content) =~ "/review this"

             _ ->
               false
           end)

    context
  end

  # --- thinking on a custom model (upstream #28024) -------------------------------------

  step "a custom Claude model is absent from the model catalogue", context do
    context =
      context
      |> World.fake_providers(claude_version: "999.0.0")
      |> World.put_settings(%{"providers" => %{"claudeAgent" => %{"customModels" => [@custom]}}})

    World.reset_provider_caches()
    {providers, context} = World.provider_list(context)
    models = entry(providers)["models"]
    assert %{"isCustom" => true} = model = Enum.find(models, &(&1["slug"] == @custom))

    # The choice is offered, with neither side picked for the user.
    assert [%{"type" => "boolean"} = thinking] =
             Enum.filter(model["capabilities"]["optionDescriptors"], &(&1["id"] == "thinking"))

    refute Map.has_key?(thinking, "currentValue")
    context
  end

  step "the user explicitly enables or disables thinking", context do
    for {title, choice} <- [{"On", true}, {"Off", false}, {"Unsaid", nil}], reduce: context do
      context ->
        fields =
          if choice == nil, do: options(@custom), else: options(@custom, "thinking", choice)

        before = length(World.provider_log(context, "claude"))
        context = World.launch_on(context, title, "claudeAgent", "hello", fields)
        World.await_runs(context, title, ["completed"])
        Map.update(context, :thinking, %{choice => before}, &Map.put(&1, choice, before))
    end
  end

  step "Claude receives that choice", context do
    chosen = &launch_settings(context, context.thinking[&1])["alwaysThinkingEnabled"]
    assert chosen.(true) == true
    assert chosen.(false) == false
    assert chosen.(nil) == nil
    context
  end

  # --- helpers --------------------------------------------------------------------------

  defp entry(providers), do: Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))

  # Claude's own folder for the scenario, never this machine's.
  defp config_dir(context) do
    dir = Mc.tmp_dir(context.mc, "claude-config")
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    dir
  end

  defp options(model),
    do: %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => model}}

  defp options(model, id, value),
    do: put_in(options(model), ["modelSelection", "options"], [%{"id" => id, "value" => value}])

  defp effort_choices(models) do
    model = Enum.find(models, &(&1["slug"] == @model))

    Enum.find(model["capabilities"]["optionDescriptors"], &(&1["id"] == "effort"))["options"]
  end

  defp inputs(context),
    do: for(%{"in" => sent} <- World.provider_log(context, "claude"), do: sent)

  # The `--settings` of the first session started after `skip` lines of the log.
  defp launch_settings(context, skip \\ 0) do
    context
    |> World.provider_log("claude")
    |> Enum.drop(skip)
    |> Enum.find_value(fn
      %{"argv" => argv} ->
        at = "--include-partial-messages" in argv && Enum.find_index(argv, &(&1 == "--settings"))
        if at, do: JSON.decode!(Enum.at(argv, at + 1))

      _ ->
        nil
    end)
  end
end

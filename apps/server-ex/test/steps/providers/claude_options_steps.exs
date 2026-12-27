defmodule HalC2.Steps.Providers.ClaudeOptions do
  @moduledoc """
  Steps for what a Claude turn is started with, in `features/providers/claude.feature`:
  Ultracode beside the effort, the wait for MCP servers on a resumed session, and a goal
  that names a skill. How Claude was started is read from the fake CLI's log.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude work"
  @nonblocking "MCP_CONNECTION_NONBLOCKING"

  # --- Ultracode beside the effort (upstream #27034, #31717) ------------------------------

  step "the bundled manifest offers Ultracode on Opus 5.5", context do
    assert ultracode?(HalC2.ModelManifest.bundled(), "Opus 5.5")
    context
  end

  # The manifest the MC fetches (a file here, where it would be a URL), edited after this
  # release was cut: Haiku 5.5 has a profile of its own there, which Ultracode joined.
  step "only the downloaded manifest offers Ultracode on Haiku 5.5", context do
    bundled = HalC2.ModelManifest.bundled()
    claude = bundled["providers"]["claudeAgent"]
    profile = claude["profiles"][manifest_model(bundled, "Haiku 5.5")["profile"]]

    without = put_profile(bundled, "Haiku 5.5", levels(profile, &(&1["id"] != "ultracode")))
    refute ultracode?(without, "Haiku 5.5")
    World.put_app_env(:model_manifest_bundled, without)

    with_it = put_profile(bundled, "Haiku 5.5", profile)
    assert ultracode?(with_it, "Haiku 5.5")
    file = Path.join(context.mc.home, "published-models.json")
    File.write!(file, JSON.encode!(Map.put(with_it, "updatedAt", "2099-01-01T00:00:00Z")))
    World.put_app_env(:model_manifest_url, file)
    HalC2.ModelManifest.forget()
    ExUnit.Callbacks.on_exit(&HalC2.ModelManifest.forget/0)

    {_, context} = World.call!(context, "server.refreshProviders", %{})
    context
  end

  step ~r/^the user sends a message to Claude on (?<name>[\w. ]+) at the effort "(?<effort>[^"]+)" with Ultracode (?<ultracode>on|off)$/,
       %{args: [name, effort, ultracode]} = context do
    options = [
      %{"id" => "effort", "value" => effort},
      %{"id" => "ultracode", "value" => ultracode == "on"}
    ]

    {model, context} = served_model(context, name)
    send_first(context, selection(model, options))
  end

  defp manifest_model(manifest, name),
    do:
      Enum.find(
        manifest["providers"]["claudeAgent"]["models"],
        &(&1["name"] == "Claude " <> name)
      )

  # The manifest with a profile of its own for one model.
  defp put_profile(manifest, name, profile) do
    slug = manifest_model(manifest, name)["slug"]

    update_in(manifest, ["providers", "claudeAgent"], fn claude ->
      claude
      |> put_in(["profiles", "own"], profile)
      |> update_in(["models"], fn models ->
        Enum.map(models, &if(&1["slug"] == slug, do: Map.put(&1, "profile", "own"), else: &1))
      end)
    end)
  end

  defp levels(profile, keep?) do
    update_in(profile, ["capabilities", "optionDescriptors"], fn descriptors ->
      Enum.map(descriptors, fn
        %{"id" => "effort"} = effort -> update_in(effort["options"], &Enum.filter(&1, keep?))
        descriptor -> descriptor
      end)
    end)
  end

  # The manifest names Ultracode among a model's effort levels.
  defp ultracode?(manifest, name) do
    profile = manifest_model(manifest, name)["profile"]

    manifest["providers"]["claudeAgent"]["profiles"][profile]["capabilities"]["optionDescriptors"]
    |> Enum.find(&(&1["id"] == "effort"))
    |> Map.fetch!("options")
    |> Enum.any?(&(&1["id"] == "ultracode"))
  end

  defp served_model(context, name) do
    {providers, context} = World.provider_list(context)
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    model = Enum.find(claude["models"], &(&1["name"] == "Claude " <> name))
    assert model, "Claude #{name} is not offered"
    {model, context}
  end

  defp selection(model, options),
    do: %{"instanceId" => "claudeAgent", "model" => model["slug"], "options" => options}

  # The thread's first message; `argv` is how Claude was started for it.
  defp send_first(context, selection) do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed"])
    argv = List.last(starts(context))
    assert Enum.any?(Enum.chunk_every(argv, 2, 1), &match?(["--model", _], &1))
    Map.merge(context, %{argv: argv, model: selection["model"]})
  end

  # The arguments of each start of a turn's Claude, oldest first, without the MC's checks.
  defp starts(context) do
    for %{"argv" => argv} <- World.provider_log(context, "claude"),
        "--include-partial-messages" in argv,
        do: argv
  end

  # --- a selection saved before Ultracode was a switch (upstream #27034) ------------------

  # The thread keeps the selection as an earlier release saved it.
  step "a thread saved with the effort {string} on Opus 5.5", %{args: [effort]} = context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    {model, context} = served_model(context, "Opus 5.5")
    saved = selection(model, [%{"id" => "effort", "value" => effort}])
    Map.put(context, :saved_selection, saved)
  end

  # What the composer reads for the thread: the shared client code over the model and the
  # selection the MC serves.
  step "the composer shows {string} with Ultracode on", %{args: [effort]} = context do
    {model, context} = served_model(context, "Opus 5.5")
    options = World.row(context, @thread)["modelSelection"]["options"]
    assert options == [%{"id" => "effort", "value" => "ultracode"}]

    assert %{"Reasoning" => ^effort, "Ultracode" => "On"} = composer(context, model, options)
    context
  end

  # The options as the shared client code shows them for a model the MC serves and the
  # `options` a thread has: `%{label => shown}`.
  defp composer(context, model, options) do
    file = Path.join(Mc.tmp_dir(context.mc, "composer"), "options.json")

    File.write!(
      file,
      JSON.encode!(%{"capabilities" => model["capabilities"], "options" => options})
    )

    script = Path.expand("../../support/composer_options.ts", __DIR__)
    {out, status} = System.cmd("bun", [script, file], stderr_to_stdout: true)
    assert status == 0, out
    JSON.decode!(out)
  end

  # --- what a model offers (upstream #27034, #30781, #14445) ------------------------------

  # The model is the one "the user opens the options for" read, in `claude_steps.exs`.
  step "Ultracode can be turned on or off at every reasoning level", context do
    options = context.window_model["capabilities"]["optionDescriptors"]
    assert %{"type" => "boolean"} = Enum.find(options, &(&1["id"] == "ultracode"))
    levels = for level <- Enum.find(options, &(&1["id"] == "effort"))["options"], do: level["id"]
    assert Enum.all?(~w(low medium high xhigh max), &(&1 in levels))
    refute "ultracode" in levels

    for level <- levels, on <- [true, false] do
      launch =
        HalC2.Claude.Provider.launch(context.window_model["slug"], %{
          "effort" => level,
          "ultracode" => on
        })

      assert launch.settings["ultracode"] == on
      # One level is asked for in the prompt; the others are Claude's own.
      assert (launch.effort || launch.prompt_effort) == level
    end

    context
  end

  step "there is no Ultracode option", context do
    options = context.window_model["capabilities"]["optionDescriptors"]
    refute Enum.any?(options, &(&1["id"] == "ultracode"))
    levels = Enum.find(options, &(&1["id"] == "effort"))["options"]
    refute Enum.any?(levels, &(&1["id"] == "ultracode"))
    context
  end

  step "the user has not chosen whether Claude Haiku 4.5 thinks", context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    {model, context} = served_model(context, "Haiku 4.5")
    send_first(context, selection(model, []))
  end

  # Settings reads the same options as the composer, for no thread. Claude thinks as shown,
  # and only the user's choice turns it off.
  step "the composer and settings show thinking On for Claude Haiku 4.5", context do
    {model, context} = served_model(context, "Haiku 4.5")
    options = World.row(context, @thread)["modelSelection"]["options"]
    assert options in [nil, []]
    assert %{"Thinking" => "On"} = composer(context, model, [])
    refute settings(context.argv)["alwaysThinkingEnabled"] == false

    off = [%{"id" => "thinking", "value" => false}]
    assert %{"Thinking" => "Off"} = composer(context, model, off)
    context
  end

  # The settings a start of Claude was given.
  defp settings(argv) do
    case Enum.find(Enum.chunk_every(argv, 2, 1), &match?(["--settings", _], &1)) do
      ["--settings", json] -> JSON.decode!(json)
      nil -> %{}
    end
  end

  # --- MCP servers on a resumed session (upstream #34822) ---------------------------------

  # HAL-C2's own tools are an MCP server every session of a turn is given. The first
  # turn's process is let go, so the next turn resumes the conversation in a new one.
  step "a Claude thread is resuming a previous session with MCP servers configured", context do
    # What the developer's own shell sets decides nothing here.
    World.put_os_env(@nonblocking, nil)

    context =
      context
      |> World.fake_providers()
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    assert Enum.any?(World.provider_log(context, "claude"), &mcp_servers?/1)
    argv = List.last(starts(context))
    refute "--resume" in argv
    assert waits(context) == [nil]
    release(context)
    context
  end

  step "the resumed turn starts without MCP_CONNECTION_NONBLOCKING set by the user", context do
    resume(context, 2)
  end

  step "Claude waits for its MCP servers to connect before running the turn", context do
    assert waits(context) == [nil, "0"]
    context
  end

  step "an explicit user MCP_CONNECTION_NONBLOCKING setting is still respected", context do
    release(context)

    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    own = %{"name" => @nonblocking, "value" => "1", "sensitive" => false}

    settings =
      put_in(
        settings,
        [
          Access.key("providerInstances", %{}),
          Access.key("claudeAgent", %{"driver" => "claudeAgent", "enabled" => true}),
          "environment"
        ],
        [own]
      )

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => version
      })

    context = resume(context, 3)
    assert waits(context) == [nil, "0", "1"]
    context
  end

  defp release(context),
    do: assert(:ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread)))

  defp resume(context, turns) do
    context = World.post_message(context, @thread, "and now?")
    World.await_runs(context, @thread, List.duplicate("completed", turns))
    argv = List.last(starts(context))
    assert "--resume" in argv
    context
  end

  # `MCP_CONNECTION_NONBLOCKING` as each start of a turn's Claude had it.
  defp waits(context) do
    for %{"argv" => argv, "env" => env} <- World.provider_log(context, "claude"),
        "--include-partial-messages" in argv,
        do: env[@nonblocking]
  end

  defp mcp_servers?(%{"in" => %{"request" => %{"subtype" => "mcp_set_servers"}}}), do: true
  defp mcp_servers?(_), do: false

  # --- a goal that names a skill (upstream #34818) ----------------------------------------

  step "a Claude thread with the skill {string}", %{args: [name]} = context do
    # Claude's own home for the scenario, so the machine's skills stay out of it.
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-skills-home"))
    context = World.fake_providers(context)
    skill = Path.join([World.project(context).root, ".claude", "skills", name, "SKILL.md"])
    File.mkdir_p!(Path.dirname(skill))
    File.write!(skill, "---\ndescription: Does the #{name}\n---\nReview it.\n")

    Map.put(context, :send_message, fn context, text ->
      World.launch_on(context, @thread, "claudeAgent", text)
    end)
  end

  step "the prompt keeps {string} at the start so Claude sets the goal and runs {string}",
       %{args: [command, skill]} = context do
    goal = "ship the fix using /#{skill}"

    World.await_value(context, @thread, fn state ->
      state
      |> StreamState.list("provider-thread")
      |> Enum.find_value(& &1["goal"])
      |> then(&(&1 && &1["objective"] == goal))
    end)

    # One prompt, one text: Claude reads the command only where the prompt starts.
    assert [content] =
             for(
               %{"in" => %{"type" => "user", "message" => %{"content" => content}}} <-
                 World.provider_log(context, "claude"),
               do: content
             )

    assert content in [
             "#{command} #{goal}",
             [%{"type" => "text", "text" => "#{command} #{goal}"}]
           ]

    context
  end
end

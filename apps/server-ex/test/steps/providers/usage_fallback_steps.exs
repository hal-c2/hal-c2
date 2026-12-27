defmodule HalC2.Steps.Providers.UsageFallback do
  @moduledoc """
  Steps for the Rule "A fallback model for new threads when the default is out of usage"
  in features/providers/usage-limits.feature. The fake Codex and Claude CLIs report the
  limits a step wrote (`FAKE_CODEX_LIMITS_FILE`, `FAKE_CLAUDE_SESSION`), and the MC reads
  them as it reads the real ones. What a client shows in the composer of a new thread is
  the project row's `newThreadModelSelection`, and its notice the row's
  `newThreadFallback`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @models %{
    "GPT-6.1 Sol" => "gpt-6.1-sol",
    "GPT-5.5" => "gpt-5.5",
    "Haiku" => "haiku"
  }
  @codex ["GPT-6.1 Sol", "GPT-5.5"]

  # --- setup ---------------------------------------------------------------------------

  step "the environment's default model is Codex {string}", %{args: [model]} = context do
    context = World.fake_providers(context)

    World.put_env(
      "FAKE_CODEX_MODELS",
      JSON.encode!(
        for name <- @codex,
            do: %{
              "id" => @models[name],
              "model" => @models[name],
              "displayName" => name,
              "isDefault" => name == hd(@codex)
            }
      )
    )

    World.put_env("FAKE_CODEX_LIMITS_FILE", codex_limits(context))
    codex_reports(context, 10)
    Mc.ensure(HalC2.BackgroundPolicy)
    # Settings start after the shell in a scenario, which watches them from its own start.
    :ok = HalC2.Settings.watch(Process.whereis(HalC2.Shell))
    :ok = HalC2.Settings.watch(self())
    World.merge_settings(%{"defaultModelSelection" => selection(model)})
    World.create_project(context, "demo")
  end

  # The first read of the providers only starts Claude's check: a scenario begins once
  # it is known to be installed and signed in.
  step "the fallback model in Settings > Threads is Claude {string}",
       %{args: [model]} = context do
    World.merge_settings(%{"fallbackModelSelection" => selection(model)})
    await_provider("claudeAgent", & &1["installed"])
    context
  end

  step "the fallback model is set to none", context do
    World.merge_settings(%{"fallbackModelSelection" => nil})
    context
  end

  step "Codex reports its session limit 100% used", context do
    codex_reports(context, 100)
    read(["codex"])
    assert used("codex", "primary") == 100
    context
  end

  step ~r/^Claude (?<state>is disabled|is not signed in|reports its own limit 100% used)$/,
       %{args: [state]} = context do
    case state do
      "is disabled" ->
        World.merge_settings(%{"providers" => %{"claudeAgent" => %{"enabled" => false}}})
        await_provider("claudeAgent", &(not &1["enabled"]))
        context

      "is not signed in" ->
        World.put_env("FAKE_CLAUDE_SIGNED_OUT", "1")

        {_, context} =
          World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

        await_provider("claudeAgent", &(&1["auth"]["status"] == "unauthenticated"))
        context

      _ ->
        World.put_env("FAKE_CLAUDE_SESSION", "100")
        read(["claudeAgent"])
        assert used("claudeAgent", "five_hour") == 100
        context
    end
  end

  # --- new threads ---------------------------------------------------------------------

  # A client sends the thread without a model when nobody picked one there.
  step "the user starts a new thread without choosing a model", context do
    launch(context, "unchosen", %{"modelSelection" => nil})
  end

  step "the composer has Claude {string} selected", %{args: [model]} = context do
    row = await_project(& &1["newThreadFallback"])
    assert row["newThreadModelSelection"] == selection(model)
    assert model_of(context, "unchosen") == selection(model)
    context
  end

  step "a notice says the default is out of usage and the fallback is used instead", context do
    %{"windows" => windows} = Limits.get("codex")
    assert %{"resetsAt" => resets_at} = Enum.find(windows, &(&1["id"] == "primary"))

    assert %{"defaultModelSelection" => default, "resetsAt" => until} =
             project()["newThreadFallback"]

    assert default == selection("GPT-6.1 Sol")
    assert {:ok, at, _} = DateTime.from_iso8601(until)
    assert {:ok, ^at, _} = DateTime.from_iso8601(resets_at)
    context
  end

  # --- models something else chose --------------------------------------------------------

  step "the user picked {string} in the composer", %{args: [model]} = context do
    context
    |> launch("picked", %{"modelSelection" => selection(model)})
    |> Map.put(:kept, [{"picked", selection(model)}])
  end

  # Its agent starts one naming no model, and the user forks it.
  step "the new thread carries its model over from the thread it came from", context do
    context = launch_running(context, "source", "GPT-5.5")

    {:ok, %{"threadId" => id}} =
      World.mcp_tool(context, "source", "hal_c2_thread_launch", %{"title" => "by its agent"})

    context = context |> end_turn("source") |> World.fork_thread("source", "forked")

    context
    |> put_in([:threads, "by its agent"], id)
    |> Map.put(:kept, for(t <- ["forked", "by its agent"], do: {t, selection("GPT-5.5")}))
  end

  step "a thread is already running on Codex", context do
    context
    |> launch_running("running", "GPT-6.1 Sol")
    |> end_turn("running")
    |> World.post_message("running", "Go on")
    |> tap(&World.await_runs(&1, "running", ["completed", "completed"]))
    |> Map.put(:kept, [{"running", selection("GPT-6.1 Sol")}])
  end

  step "a scheduled task runs with its stored model", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    {%{"task" => %{"id" => id}}, context} =
      World.call!(context, "scheduledTasks.upsert", %{
        "title" => "Nightly",
        "prompt" => "Hello",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
        "projectId" => project()["id"],
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => selection("GPT-5.5"),
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    {_, context} = World.call!(context, "scheduledTasks.runNow", %{"id" => id})

    context
    |> put_in([:threads, "Nightly"], await_thread_titled("Nightly"))
    |> Map.put(:kept, [{"Nightly", selection("GPT-5.5")}])
  end

  # A client launches one thread for each model.
  step "the user sends to several models at once", context do
    models = ["GPT-6.1 Sol", "GPT-5.5", "Haiku"]

    models
    |> Enum.reduce(context, &launch(&2, &1, %{"modelSelection" => selection(&1)}))
    |> Map.put(:kept, for(model <- models, do: {model, selection(model)}))
  end

  # The notice is about a composer whose model nobody chose, which is what the project's
  # row describes: a thread carries nothing of it.
  step ~r/^the thread keeps (?<model>.+) and no fallback notice is shown$/, context do
    for {title, chosen} <- context.kept do
      assert {title, model_of(context, title)} == {title, chosen}
      refute Map.has_key?(World.row(context, title), "newThreadFallback")
    end

    # One nobody chose a model for does fall back meanwhile.
    context = launch(context, "unchosen", %{"modelSelection" => nil})
    assert model_of(context, "unchosen") == selection("Haiku")
    context
  end

  # --- a fallback that is not used -----------------------------------------------------

  step "a new thread starts from a client or an agent's tool call", context do
    context = launch(context, "by a client", %{"modelSelection" => nil})
    unchosen = %{"modelSelection" => nil}
    assert {{:ok, _}, context} = World.launch_thread(context, "demo", "Hello", unchosen)
    %{authorization: agent} = HalC2.Mcp.outside(project()["id"], "full-access")

    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "hal_c2_thread_launch",
        "arguments" => %{"projectId" => project()["id"], "title" => "by an agent"}
      }
    }

    assert {200, %{"result" => %{"structuredContent" => %{"threadId" => id}}}} =
             HalC2.Mcp.handle(agent, JSON.encode!(request))

    put_in(context, [:threads, "by an agent"], id)
  end

  step "the thread opens on Codex {string}", %{args: [model]} = context do
    assert map_size(context.threads) == 3

    for {title, _} <- context.threads,
        do: assert({title, model_of(context, title)} == {title, selection(model)})

    assert_row_without_fallback(model)
    context
  end

  step "the thread opens on Codex {string} and no fallback notice is shown",
       %{args: [model]} = context do
    assert model_of(context, context.current_thread) == selection(model)
    assert_row_without_fallback(model)
    context
  end

  # --- text generation -------------------------------------------------------------------

  step "the MC writes a thread title with Codex selected for text generation", context do
    context = World.text_writers(context, [:codex, :claude], %{"title" => "Fix the login"})
    World.merge_settings(%{"textGenerationModelSelection" => selection("GPT-5.5")})

    assert {:ok, %{"title" => "Fix the login"}} =
             HalC2.TextGeneration.thread_title(World.project(context).root, "Fix the login form")

    context
  end

  step "the title is written by the next enabled, signed-in provider that has usage left",
       context do
    assert [%{"argv" => argv}] = World.text_calls(context)
    # Codex writes with `codex exec`.
    refute hd(argv) == "exec"
    assert "--model" in argv

    # With usage left, Codex is asked.
    codex_reports(context, 10)
    read(["codex"])
    root = World.project(context).root
    assert {:ok, _} = HalC2.TextGeneration.thread_title(root, "Fix the login form")
    assert [_, %{"argv" => ["exec" | _]}] = World.text_calls(context)
    context
  end

  # --- a turn stopped at its limit ---------------------------------------------------------

  step "Codex's last reading shows its session limit 20% used", context do
    codex_reports(context, 20)
    read(["codex"])
    assert used("codex", "primary") == 20
    context
  end

  # What this turn reports of the session window is 40%: only a check reads the 100%.
  step "a Codex turn fails at its usage limit", context do
    codex_reports(context, 100)
    checks = codex_checks(context)

    context =
      World.launch_titled(context, "stopped", "demo", "hit the usage limit", %{
        "modelSelection" => selection("GPT-6.1 Sol")
      })

    World.await_runs(context, "stopped", ["failed"])
    World.await_row(context.threads["stopped"], &(&1["lastErrorClass"] == "usage_limit"))
    Map.put(context, :checks, checks)
  end

  step "Codex's limits are checked again right away and read 100% used", context do
    await_provider("codex", fn _ -> used("codex", "primary") == 100 end)
    assert codex_checks(context) == context.checks + 1
    context
  end

  step "the next new thread opens on the fallback model", context do
    context = launch(context, "next", %{"modelSelection" => nil})
    assert model_of(context, "next") == selection("Haiku")

    assert await_project(& &1["newThreadFallback"])["newThreadModelSelection"] ==
             selection("Haiku")

    context
  end

  # --- helpers ---------------------------------------------------------------------------

  defp selection(name) do
    instance = if name in @codex, do: "codex", else: "claudeAgent"
    %{"instanceId" => instance, "model" => Map.fetch!(@models, name)}
  end

  defp codex_limits(context), do: Path.join(context.mc.home, "codex-limits.json")

  # What the fake Codex answers its next quota reads with, its windows still running.
  defp codex_reports(context, percent) do
    now = System.system_time(:second)

    File.write!(
      codex_limits(context),
      JSON.encode!(%{
        "limitId" => "codex",
        "planType" => "pro",
        "primary" => %{
          "usedPercent" => percent,
          "windowDurationMins" => 300,
          "resetsAt" => now + 7200
        },
        "secondary" => %{
          "usedPercent" => 14,
          "windowDurationMins" => 10_080,
          "resetsAt" => now + 400_000
        }
      })
    )
  end

  defp codex_checks(context) do
    context
    |> World.provider_log("codex")
    |> Enum.count(&(get_in(&1, ["in", "method"]) == "account/rateLimits/read"))
  end

  # Reads the instances' limits, as a refresh of the providers does.
  defp read(instances) do
    Mc.ensure(Limits)
    :ok = Limits.refresh(instances)
    # The read answers before what it learned of the account is handled.
    _ = :sys.get_state(Limits)
    :ok
  end

  defp used(instance, window) do
    Enum.find_value((Limits.get(instance) || %{})["windows"] || [], fn w ->
      if w["id"] == window, do: w["usedPercent"]
    end)
  end

  # Waits until the MC's entry for `instance` satisfies `fun`, on its provider notices.
  defp await_provider(instance, fun) do
    entry = Enum.find(HalC2.Settings.providers_for(nil), &(&1["instanceId"] == instance))

    unless entry && fun.(entry) do
      receive do
        {:hal_c2_providers_changed, _} -> await_provider(instance, fun)
      after
        HalC2.Test.Wait.ms() -> flunk("#{instance} never changed as expected: #{inspect(entry)}")
      end
    end
  end

  defp project do
    {"project", row} = HalC2.Shell.row(node(), "demo")
    row
  end

  defp await_project(fun), do: World.await_row("demo", fun)

  # Nothing changes on the row of a project that stays on its default, so there is no
  # change to wait for: the shell is given the provider list as its own read ends.
  defp assert_row_without_fallback(model) do
    ref = make_ref()
    providers = HalC2.Environment.providers()
    :sys.replace_state(HalC2.Shell, &%{&1 | providers: nil, providers_read: ref})
    send(HalC2.Shell, {:new_thread_providers, ref, providers})
    :ok = HalC2.Shell.sync()
    assert project()["newThreadModelSelection"] == selection(model)
    refute Map.has_key?(project(), "newThreadFallback")
  end

  # Launches a thread and waits for its first turn, which must run on the thread's model.
  defp launch(context, title, fields) do
    context = World.launch_titled(context, title, "demo", "Hello", fields)
    World.await_runs(context, title, ["completed"])
    context
  end

  # A thread whose first turn runs until `end_turn/2`.
  defp launch_running(context, title, model) do
    fields = %{"modelSelection" => selection(model)}
    context = World.launch_titled(context, title, "demo", "wait", fields)
    World.await_runs(context, title, ["running"])
    context
  end

  # Without a mode of its own a message steers the running turn, which the fake then ends.
  defp end_turn(context, title) do
    World.post_message(context, title, "say done", %{"dispatchMode" => nil})
    World.await_runs(context, title, ["completed"])
    context
  end

  defp model_of(context, title), do: World.thread(context, title)["modelSelection"]

  defp await_thread_titled(title) do
    found =
      Enum.find_value(HalC2.Shell.rows(), fn
        {{_, id}, {"thread", %{"title" => ^title}}} -> id
        _ -> nil
      end)

    found ||
      receive do
        {:hal_c2_shell, _} -> await_thread_titled(title)
      after
        HalC2.Test.Wait.ms() -> flunk("no thread #{inspect(title)} was started")
      end
  end
end

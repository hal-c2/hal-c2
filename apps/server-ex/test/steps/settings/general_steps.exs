defmodule HalC2.Steps.Settings.General do
  @moduledoc """
  General settings the MC itself acts on: auto-settling, response streaming,
  continuing after a restart, where new worktrees start and the text generation
  model. Each scenario's thread is "Ship checkout" in the project "shop".
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Orchestration.{Settlement, TurnWriter}
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Ship checkout"
  @toggles %{
    "Auto-settle merged threads" => "sidebarAutoSettleOnMerge",
    "Start new worktrees from origin" => "newWorktreesStartFromOrigin"
  }

  # --- toggles -------------------------------------------------------------------------

  step ~r/^"(?<name>Auto-settle merged threads|Start new worktrees from origin)" is (?<state>on|off)$/,
       %{args: [name, state]} = context do
    World.update_settings(context, %{@toggles[name] => state == "on"})
  end

  step "\"Auto-settle inactive threads\" is on with {int} days", %{args: [days]} = context do
    World.update_settings(context, %{"sidebarAutoSettleAfterDays" => days})
  end

  step "\"Auto-settle inactive threads\" is off", context do
    World.update_settings(context, %{"sidebarAutoSettleAfterDays" => nil})
  end

  # What a scenario sets, or, after a Given of what the settings hold, what they come to.
  step ~r/^"Continue threads after restarts" is (?<state>on|off) for the project$/,
       %{args: [state]} = context do
    if context[:continuation_given] do
      id = World.project(context, "shop").id
      assert HalC2.Settings.continue_threads?(id) == (state == "on")
      context
    else
      context |> shop() |> continue_in_shop(state == "on")
    end
  end

  # Another setting is saved, so the file is there and says nothing about this one.
  step "the user never changed \"Continue threads after restarts\"", context do
    context
    |> continuation_given()
    |> World.update_settings(%{"timestampFormat" => "24-hour"})
  end

  step "the user turned it off for the environment", context do
    context
    |> continuation_given()
    |> World.update_settings(%{"continueThreadsAfterServerUpdate" => false})
  end

  step "the project turned it off", context do
    context |> continuation_given() |> continue_in_shop(false)
  end

  step "the environment's settings file cannot be read", context do
    context = continuation_given(context)
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    mc = Mc.restart(context.mc, fn -> File.write!(path, "{\"continueThreads") end)
    assert HalC2.Settings.unreadable?()
    %{context | mc: mc, clients: %{}}
  end

  # --- auto-settle -----------------------------------------------------------------------

  step "every pull request linked to a thread has merged after the user last wrote in it",
       context do
    context
    |> ship_checkout()
    |> World.add_message(@thread, "user", "Ship it", World.iso_from_now(-World.days(1)))
    |> pull_request("merged")
  end

  step "every pull request linked to a thread has merged", context do
    context |> ship_checkout() |> pull_request("merged")
  end

  step "a thread has had no activity for {int} day(s)", %{args: [days]} = context do
    at = World.iso_from_now(-World.days(days) - 60_000)

    context
    |> ship_checkout()
    |> World.patch_thread(@thread, %{"createdAt" => at})
    |> World.add_message(@thread, "user", "Ship it", at)
  end

  step "a thread with an open pull request has had no activity for {int} day(s)",
       %{args: [days]} = context do
    at = World.iso_from_now(-World.days(days) - 60_000)

    context
    |> ship_checkout()
    |> World.patch_thread(@thread, %{"createdAt" => at})
    |> World.add_message(@thread, "user", "Ship it", at)
    |> pull_request("open")
  end

  # Settling on the merge would end the scenario's thread, so this asks the MC whether
  # the thread's row would settle now were its pull request merged a moment ago, by the
  # settings as they are with merge settling turned on.
  step "it still settles when its pull requests merge and merge settling is on", context do
    context = World.update_settings(context, %{"sidebarAutoSettleOnMerge" => true})
    row = World.row(context, @thread)
    merged = %{"state" => "merged", "mergedAt" => World.iso_from_now(0)}

    merged_row =
      Map.update!(row, "pullRequests", fn links ->
        Enum.map(
          links,
          &Map.update!(&1, "snapshot", fn snapshot -> Map.merge(snapshot, merged) end)
        )
      end)

    gates = HalC2.PullRequests.Wakes.host_gates_of(row["pullRequests"])
    refute Settlement.settles_now?(row, gates)
    assert Settlement.settles_now?(merged_row, gates)
    context
  end

  step "the user turns \"Keep threads with a PR\" off", context do
    World.update_settings(context, %{"sidebarAutoSettleKeepPullRequests" => false})
  end

  # The settlement service sweeps when the settings it reads change, with no sweep asked for.
  step "the MC sweeps at once and the thread is settled", context do
    World.await_row(World.thread_id(context, @thread), &(&1["settledOverride"] == "settled"))
    context
  end

  step "the MC sweeps threads", context do
    Mc.ensure({Settlement, interval: nil})
    :ok = Settlement.sweep()
    context
  end

  # The sweep dispatches synchronously, so the thread entity already shows any settle.
  step "the thread is not settled for the merge", context do
    refute_settled(context)
  end

  step "the thread is not settled", context do
    refute_settled(context)
  end

  # --- response streaming ----------------------------------------------------------------

  step "the response streaming mode is {string}", %{args: [mode]} = context do
    World.update_settings(context, %{"responseStreamingMode" => mode})
  end

  # The agent's reply streams through the turn writer with the mode the orchestrator
  # resolves for the thread's project, then its 400 ms timer fires once.
  step "the agent writes a long reply", context do
    context = ship_checkout(context)
    id = World.thread_id(context, @thread)
    project = World.project(context, "shop").id

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"turn-item", "reply", %{"s" => %{"id" => "reply", "text" => ""}}}
      ])

    state = %{
      thread_id: id,
      turn: %{
        streaming_mode:
          HalC2.Settings.for_project(project)["responseStreamingMode"] || "paragraph"
      },
      items: %{"a" => %{id: "reply", message: nil, kind: :assistant}},
      buffer: %{},
      flush_timer: nil
    }

    reply = "Plan:\n\n```sh\nmix test\n```\n\nThen the las"
    state = state |> TurnWriter.buffer("a", "text", reply) |> TurnWriter.flush(:timer)
    streamed = reply_text(id)
    _ = TurnWriter.flush(state)

    Map.merge(context, %{streamed: streamed, finished: reply_text(id), reply_text: reply})
  end

  step "the reply appears a finished paragraph or closed code block at a time", context do
    assert context.streamed == "Plan:\n\n```sh\nmix test\n```\n\n"
    assert context.finished == context.reply_text
    context
  end

  step "the reply appears only when a boundary such as a tool call or the turn end comes",
       context do
    assert context.streamed == ""
    assert context.finished == context.reply_text
    context
  end

  # --- continuing after a restart --------------------------------------------------------

  # A codex run mid-turn on a provider thread that can resume, as the MC left it.
  step "a turn was running when the MC stopped", context do
    context = ship_checkout(context)
    id = World.thread_id(context, @thread)
    at = World.iso_from_now(-60_000)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"provider-thread", "pt-1",
         %{
           "s" => %{
             "id" => "pt-1",
             "status" => "active",
             "nativeThreadRef" => %{"nativeId" => "native-1"}
           }
         }},
        {"run", "run-1",
         %{
           "s" => %{
             "id" => "run-1",
             "threadId" => id,
             "ordinal" => 1,
             "status" => "running",
             "requestedAt" => at,
             "providerThreadId" => "pt-1",
             "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
           }
         }}
      ])

    World.await_row(id, &(&1["activeRunId"] == "run-1"))
    context
  end

  step "the thread is asked to continue where it left off", context do
    state = thread_state(context)

    assert %{"status" => "interrupted"} = StreamState.get(state, "run")["run-1"]

    assert %{"text" => "Continue where you left off." <> _, "createdBy" => "agent"} =
             StreamState.get(state, "message")["message:restart-continuation:run-1"]

    context
  end

  step "the thread stays interrupted", context do
    state = thread_state(context)

    assert [%{"id" => "run-1", "status" => "interrupted"}] = StreamState.list(state, "run")
    refute StreamState.get(state, "message")["message:restart-continuation:run-1"]
    context
  end

  # --- worktrees ---------------------------------------------------------------------

  # "shop" has an origin one commit ahead of its local main, not yet fetched.
  step "an agent creates a worktree for a thread without choosing a base", context do
    # The handoff is the agent's own call, so its thread has a turn running.
    context = context |> shop() |> World.launch_titled(@thread, "shop", "wait for it")
    World.await_runs(context, @thread, ["running"])
    context = Map.put(context, :thread, @thread)

    root = World.project(context, "shop").root
    origin = Mc.tmp_dir(context.mc, "origin")
    World.git!(origin, ["clone", "-q", "--bare", root, "."])
    World.git!(root, ["remote", "add", "origin", origin])
    World.git!(root, ~w(fetch -q origin))

    upstream = Mc.tmp_dir(context.mc, "upstream")
    World.git!(upstream, ["clone", "-q", origin, "."])
    World.git!(upstream, ~w(config user.email hal-c2@example.com))
    World.git!(upstream, ~w(config user.name HAL-C2))
    World.git!(upstream, ~w(commit -q --allow-empty -m upstream))
    World.git!(upstream, ~w(push -q origin main))

    {:ok, result} =
      HalC2.Mcp.Tools.call("hal_c2_worktree_handoff", %{"branch" => "hal-c2/ship-checkout"}, %{
        thread_id: World.thread_id(context, @thread),
        instance: "codex"
      })

    Map.merge(context, %{
      worktree: result,
      local_head: World.git!(root, ~w(rev-parse main)),
      origin_head: World.git!(upstream, ~w(rev-parse HEAD))
    })
  end

  step "the worktree starts from the latest matching branch on origin", context do
    assert %{"startedFromOrigin" => true, "baseRef" => "main"} = context.worktree
    assert worktree_head(context) == context.origin_head
    context
  end

  step "the worktree starts from the local branch", context do
    assert %{"startedFromOrigin" => false, "baseRef" => "main"} = context.worktree
    assert worktree_head(context) == context.local_head
    refute context.local_head == context.origin_head
    context
  end

  # --- text generation ---------------------------------------------------------------

  step "the text generation model is set to a model of an installed provider", context do
    context
    |> World.fake_text_clis([:claude, :codex])
    |> World.update_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "codex", "model" => "gpt-text"}
    })
  end

  # The title the MC generates for a new thread's first message (`generate_title`).
  step "the MC names a new thread", context do
    context = shop(context)
    root = World.project(context, "shop").root
    {:ok, title} = HalC2.TextGeneration.thread_title(root, "Fix the checkout total")
    Map.put(context, :title, title)
  end

  step "the title is written by that model", context do
    assert %{"title" => "codex title"} = context.title
    assert [%{"argv" => ["exec" | _] = argv, "prompt" => prompt}] = World.text_calls(context)
    assert Enum.at(argv, Enum.find_index(argv, &(&1 == "--model")) + 1) == "gpt-text"
    assert prompt =~ "Fix the checkout total"
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp continuation_given(context) do
    Mc.ensure(HalC2.Settings)
    context |> shop() |> Map.put(:continuation_given, true)
  end

  defp continue_in_shop(context, on?) do
    World.update_settings(context, %{
      "projectSettingsOverrides" => %{
        World.project(context, "shop").id => %{"continueThreadsAfterServerUpdate" => on?}
      }
    })
  end

  defp shop(context),
    do: if(context.projects["shop"], do: context, else: World.create_project(context, "shop"))

  defp ship_checkout(context) do
    context = shop(context)

    context =
      if context.threads[@thread],
        do: context,
        else: World.create_thread(context, @thread, "shop")

    Map.put(context, :thread, @thread)
  end

  defp pull_request(context, state) do
    id = World.thread_id(context, @thread)
    base = %{"threadId" => id, "host" => "github.com", "repository" => "acme/shop", "number" => 5}

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(base, %{
          "type" => "thread.pull-request.link",
          "url" => "https://github.com/acme/shop/pull/5",
          "source" => "manual"
        })
      )

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(base, %{
          "type" => "thread.pull-request-link.sync",
          "snapshot" => %{
            "state" => state,
            "title" => "PR 5",
            "mergedAt" => if(state == "merged", do: World.iso_from_now(0)),
            "syncedAt" => World.iso_from_now(0)
          },
          "stack" => nil
        })
      )

    World.await_row(id, fn row ->
      Enum.any?(row["pullRequests"] || [], &(&1["snapshot"]["state"] == state))
    end)

    context
  end

  defp refute_settled(context) do
    refute World.thread(context, @thread)["settledOverride"] == "settled"
    refute World.row(context, @thread)["settledOverride"] == "settled"
    context
  end

  defp reply_text(thread_id),
    do:
      StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id)), "turn-item")[
        "reply"
      ][
        "text"
      ]

  defp thread_state(context),
    do: HalC2.Streams.Server.state(HalC2.Streams.ensure(World.thread_id(context, @thread)))

  defp worktree_head(context),
    do: World.git!(context.worktree["worktreePath"], ~w(rev-parse HEAD))
end

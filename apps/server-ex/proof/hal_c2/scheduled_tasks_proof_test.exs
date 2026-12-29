defmodule HalC2.ScheduledTasksProofTest do
  # Commands, ticks and watchers arriving while runs are in flight, and the scheduler
  # crashing with runs out. prop/hal_c2/scheduled_tasks_prop_test.exs settles every run
  # before its next command; this explores every order up to the bounds.
  @plain "changes no task or run: the model leaves it out"

  use HalC2.Proof,
    model: "scheduled_tasks.maude",
    module: "SCHEDULED-TASKS",
    check: "SCHEDULED-TASKS-PROPS",
    code: [
      {:exports, HalC2.ScheduledTasks},
      {:messages, HalC2.ScheduledTasks},
      {:state, HalC2.ScheduledTasks}
    ],
    covers: %{
      "HalC2.ScheduledTasks.upsert/1" => "upsert",
      "HalC2.ScheduledTasks.delete/1" => "delete",
      # Each task bound to a deleted thread, as delete/1 does.
      "HalC2.ScheduledTasks.delete_bound/1" => "delete",
      "HalC2.ScheduledTasks.set_enabled/1" => "set-enabled",
      "HalC2.ScheduledTasks.prune_disable/1" => "set-enabled",
      "HalC2.ScheduledTasks.run_now/1" => ~w(run-now run-now-gone run-now-running),
      "HalC2.ScheduledTasks.put_page_task/1" => "put-page-task",
      "HalC2.ScheduledTasks.put_flow_task/1" => "put-flow-task",
      "HalC2.ScheduledTasks.start/1" => "start",
      "HalC2.ScheduledTasks.reconcile_pages/1" => "reconcile-pages",
      "HalC2.ScheduledTasks.subscribe/2" => "subscribe",
      "HalC2.ScheduledTasks.unsubscribe/2" => "unsubscribe",
      "HalC2.ScheduledTasks handle_call {:delete, _}" => "delete",
      "HalC2.ScheduledTasks handle_call {:set_enabled, _, _}" => "set-enabled",
      "HalC2.ScheduledTasks handle_call {:prune_disable, _}" => "set-enabled",
      "HalC2.ScheduledTasks handle_call {:run_now, _}" =>
        ~w(run-now run-now-gone run-now-running),
      "HalC2.ScheduledTasks handle_call {:put_page_task, _}" => "put-page-task",
      "HalC2.ScheduledTasks handle_call {:put_flow_task, _}" => "put-flow-task",
      "HalC2.ScheduledTasks handle_call {:start, _}" => "start",
      "HalC2.ScheduledTasks handle_call {:reconcile_pages, _}" => "reconcile-pages",
      "HalC2.ScheduledTasks handle_call {:subscribe, _, _}" => "subscribe",
      "HalC2.ScheduledTasks handle_cast {:unsubscribe, _, _}" => "unsubscribe",
      "HalC2.ScheduledTasks handle_info :tick" => "tick",
      "HalC2.ScheduledTasks handle_info {:run_done, _, _}" => ~w(run-done stale),
      "HalC2.ScheduledTasks handle_info {:DOWN, _, :process, _, _}" =>
        ~w(run-down watcher-down stale),
      "HalC2.ScheduledTasks handle_info {:run_timeout, _}" => "run-timeout",
      "HalC2.ScheduledTasks state :tasks" => "tsk",
      "HalC2.ScheduledTasks state :runs" => "run",
      "HalC2.ScheduledTasks state :watchers" => "watching",
      "HalC2.ScheduledTasks state :timer" => "armed"
    },
    abstracts: %{
      "HalC2.ScheduledTasks.start_link/1" => "starts the process crash and restart stand for",
      "HalC2.ScheduledTasks.list/1" => @plain,
      "HalC2.ScheduledTasks.page_tasks/0" => @plain,
      "HalC2.ScheduledTasks.flow_tasks/0" => @plain,
      "HalC2.ScheduledTasks.run_timeout_ms/0" => @plain,
      "HalC2.ScheduledTasks.not_found/0" => "words a refusal: #{@plain}",
      # A scheduled task is a flow now; its save builds and edits that flow
      # in the caller and arms this process through `put-flow-task`, which the
      # model's `upsert` stands for (covers, on `upsert/1` above). The timer
      # records the model reasons about change only through the modelled
      # calls. The view functions below only re-tell watchers what the flows
      # hold, and the migration ones turn one saved prompt record into its
      # flow's timer keeping its next run and history: a rename of one record,
      # once, before anything runs.
      "HalC2.ScheduledTasks.prompt_tasks/0" => @plain,
      "HalC2.ScheduledTasks.refresh_flow/1" => @plain,
      "HalC2.ScheduledTasks.refresh_all/0" => @plain,
      "HalC2.ScheduledTasks.migrated/3" =>
        "turns a saved prompt record into its flow's timer keeping its aim and history, before any run; one identity per task is all the model has",
      "HalC2.ScheduledTasks handle_call :prompt_tasks" => @plain,
      "HalC2.ScheduledTasks handle_call {:migrated, _, _, _}" =>
        "the same renaming of one record as migrated/3",
      "HalC2.ScheduledTasks handle_call :view_generation" => @plain,
      "HalC2.ScheduledTasks handle_call {:refresh_view, _, _}" => @plain,
      "HalC2.ScheduledTasks handle_call {:put_view, _, _}" => @plain,
      "HalC2.ScheduledTasks handle_call :page_tasks" => @plain,
      "HalC2.ScheduledTasks handle_call :flow_tasks" => @plain,
      "HalC2.ScheduledTasks state :view" =>
        "the tasks as their flows shape them, told to watchers with each record's next run and history merged in; no task or run is decided from it but the thread a stopped run's prompt is cleaned up in",
      "HalC2.ScheduledTasks state :view_generation" =>
        "counts the view's changes so a whole-view snapshot taken before one is refused as stale instead of overwriting it; no task or run is decided from it",
      "HalC2.ScheduledTasks.next_run/2" => "aims a run; the model counts ticks",
      "HalC2.ScheduledTasks handle_info _" => "ignores what it does not know, as stale does",
      "HalC2.ScheduledTasks state :unsettled" =>
        "Spaces to reconcile again on a tick; `reconcile-pages` may already come at any time",
      "HalC2.ScheduledTasks state :silent" =>
        "Spaces not to wait on when showing a page's task: it only puts off writing the page's view, and the model has no view; no task or run reads it",
      "HalC2.ScheduledTasks state :path" =>
        "where the tasks are saved; the model keeps them across a crash without a file",
      "HalC2.ScheduledTasks.changeable/0" =>
        "refuses a user's change while the saved tasks cannot be read or written, before it reaches any modelled call; the model has no file",
      "HalC2.ScheduledTasks handle_call :changeable" => "the same refusal as changeable/0",
      "HalC2.ScheduledTasks handle_call :file_error" => @plain,
      "HalC2.ScheduledTasks state :file_error" =>
        "why the saved tasks cannot be read or written; the model keeps its tasks without a file",
      "HalC2.ScheduledTasks state :loaded" =>
        "whether the saved tasks were taken in; the model's are always in memory, and the property checks taking them in late",
      "HalC2.ScheduledTasks state :unreadable" =>
        "saved records this MC cannot read, written back as they are and never run; the model has only tasks it can read",
      # A webhook request starts a run as `run-now` does, in one call and only when
      # the task has no run (else it answers busy), but answers at once and leaves no
      # caller waiting on the run; the run itself is the modelled one from there on. One
      # whose duplicate key cannot be saved starts none, and changes no task or run.
      # prop/hal_c2/scheduled_task_webhooks_prop_test.exs checks what it lets through.
      "HalC2.ScheduledTasks.deliver/3" =>
        "starts a run under run-now's guard with no caller waiting; its checks are the webhook property's",
      "HalC2.ScheduledTasks handle_call {:deliver, _, _}" =>
        "the same start as deliver/3: run-now's guard, no caller waiting on the run",
      # Requests grouped into a window start its run on a tick, with the run's guard, and
      # the run is the modelled one from there on. The property above checks that a window
      # runs once, at its deadline, across edits and restarts, and that its request goes.
      "HalC2.ScheduledTasks handle_info {:run_taken, _}" =>
        "a window's run was taken by its flow, so its window goes; the run is still in flight and ends as any other",
      "HalC2.ScheduledTasks handle_info {:run_prompt, _, _}" =>
        "notes in the run log the prompt a window's run was filled in from: #{@plain}",
      "HalC2.ScheduledTasks state :window_files" =>
        "the windows whose request is on disk, to delete those no task has: no task or run is decided from it",
      "HalC2.ScheduledTasks.webhook/2" => "reads a task and its URL token: #{@plain}",
      "HalC2.ScheduledTasks.webhook_deliveries/1" => @plain,
      "HalC2.ScheduledTasks.webhook_url/1" => @plain,
      "HalC2.ScheduledTasks.rotate_webhook_token/1" =>
        "replaces a task's URL token among the MC's secrets: #{@plain}",
      "HalC2.ScheduledTasks handle_cast :tell" =>
        "sends the watchers the view they hold, after a new URL token: #{@plain}",
      # A thread tells how a task's run ended once it was stopped, cancelled or
      # rolled back: the task's last status turns failed, or a running run carries
      # it to its end. No run starts or ends by it, and the model has no statuses;
      # prop/hal_c2/scheduled_tasks_prop_test.exs checks it never overwrites a newer run.
      "HalC2.ScheduledTasks.run_ended/2" =>
        "tells the task how a run it sent ended after the fact: no run starts or ends",
      "HalC2.ScheduledTasks handle_cast {:outcome, _, _, _}" =>
        "records the late outcome run_ended/2 sends as the task's last status; no run starts or ends",
      "HalC2.ScheduledTasks.outside_git?/1" =>
        "reads whether a project's folder has a repository, to save a worktree as the folder: #{@plain}",
      "HalC2.ScheduledTasks state :webhook_hits" =>
        "counts a webhook task's requests this minute, to refuse more; no run is started or ended by it",
      "HalC2.ScheduledTasks state :webhook_logged" =>
        "counts a webhook task's ignored requests written this minute; no task or run reads it"
    },
    environment: %{
      "fire" => "fire/3 returns: the prompt is sent",
      "fire-dies" => "the run's process exits, perhaps once the prompt was sent",
      "advance" => "the clock moves on",
      "crash" => "the scheduler stops: its runs table and timer go, and its runs with it",
      "restart" =>
        "the supervisor starts it again; init/1 fails the runs it was in the middle of",
      "watcher-dies" => "a client socket that watches exits"
    },
    scenarios: %{
      "settings/scheduled-tasks.feature" => [
        "A task that is already running cannot be started again",
        "Deleting a task during its run ends the run",
        "A run cut off by shutdown is marked failed",
        "A run that never finishes is timed out after an hour",
        "The user runs a task now",
        "Pausing a task stops its runs and resuming schedules it again",
        "Editing a task that no longer exists fails",
        "The user deletes a task"
      ],
      "mc/orchestration/scheduled-tasks.feature" => [
        "An MC without automatic actions skips a due run",
        "An MC without automatic actions still runs a task now"
      ]
    }

  # Two tasks, each due soon; a task alone, with more of everything else; and a task its
  # page holds, lets go of, starts and deletes.
  @starts ["one(3, 1, 4)", "seeded(1, 1, 2)", "paged(3, 1, 2)"]

  # Rules the code's own steps do not need; the fair ones are the code's. `fire`
  # (the prompt is sent) is not one of them: a run that never returns is ended
  # by the scheduler's own `run-timeout`, which is fair, so nothing below
  # assumes a prompt is ever sent.
  @fair ~w(tick run-done run-down run-timeout stale restart watcher-down unsubscribe)

  for init <- @starts do
    test "a run's result is applied only to the task record that started it, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "mixed", [])
    end

    # Two searches, two tests: each gets its own Maude, so neither pays for the
    # states the other explored (HalC2.Proof's setup), and neither can starve
    # the other of the test's time budget on a slow runner.
    test "a task never has two runs at once in the table, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "twoEntries", [])
    end

    test "a task never has two runs at once as processes, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "twoRunners", [])
    end

    test "a task marked running always has a run in the table, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "stuckRunning", [])
    end

    test "a fire_key fires at most once, given a prompt takes longer than the clock's unit, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "refired", [])
    end

    test "a run_now caller never gets two replies, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "twiceAnswered", [])
    end
  end

  test "an MC without automatic actions starts no run nobody asked for", %{proof: proof} do
    refute_reachable(proof, "hushed(3, 1, 4)", "unasked", [])
  end

  test "an MC without automatic actions still answers a run_now caller, even if its prompt is never sent",
       %{proof: proof} do
    assert_ltl(proof, "hushed(1, 1, 2)", "[] (waiting(1) -> <> answered(1))", fair: @fair)
  end

  test "a run_now caller waiting on a run gets its reply, even if its prompt is never sent",
       %{proof: proof} do
    assert_ltl(proof, "one(1, 1, 2)", "[] (waiting(1) -> <> answered(1))", fair: @fair)
  end

  test "a started run is recorded in the end, even if its prompt is never sent", %{proof: proof} do
    formula = "[] (entered(1) -> <> ~ entered(1)) /\\ [] (entered(2) -> <> ~ entered(2))"
    assert_ltl(proof, "one(1, 1, 2)", formula, fair: @fair)
  end

  test "a due task starts in the end: the timer is armed again after every change",
       %{proof: proof} do
    assert_ltl(proof, "one(1, 1, 2)", "[] (due(1) -> <> ~ due(1))", fair: @fair)
  end

  test "a watcher that exits is dropped in the end", %{proof: proof} do
    for watcher <- 1..2 do
      assert_ltl(proof, "watched(0, 1, 0)", "[] (lost(#{watcher}) -> <> ~ lost(#{watcher}))",
        fair: @fair
      )
    end
  end
end

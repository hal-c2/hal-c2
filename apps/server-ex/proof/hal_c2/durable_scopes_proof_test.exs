defmodule HalC2.DurableScopesProofTest do
  @moduledoc """
  Model checks the boot scope reap and durable survivor protocol across
  `HalC2.Subprocess.Scopes`, `HalC2.Subprocess.Orphans`, and `HalC2.Subprocess.Durable`
  (hal-c2/hal-c2#1480).
  """

  @outside "outside the boot scope reap / durable survivor protocol"
  @naming "pure unit/slice naming and parser helpers"
  @fallback "non-scope process-group / mark fallback path"
  @macos_jobs "macOS's stand-in for the mark sweep, by parentage, where there is no scope"
  @durable_io "durable log, checkpoint, and socket I/O mechanics"

  use HalC2.Proof,
    model: "durable_scopes.maude",
    module: "DURABLE-SCOPES",
    check: "DURABLE-SCOPES-PROPS",
    code: [
      {:exports, HalC2.Subprocess.Scopes},
      {:exports, HalC2.Subprocess.Orphans},
      {:messages, HalC2.Subprocess.Orphans},
      {:exports, HalC2.Subprocess.Durable}
    ],
    covers: %{
      # Scopes
      "HalC2.Subprocess.Scopes.probe!/0" => ~w(mcBoot),
      "HalC2.Subprocess.Scopes.list/1" => ~w(reapNonSurvivor reapDone listFail retryReap),
      "HalC2.Subprocess.Scopes.stop/2" =>
        ~w(reapNonSurvivor reapFail dropUncheckpointed dropFails rejectFails stopSession
           retryStop retryReap dropFailsUnmarked rejectFailsUnmarked),
      "HalC2.Subprocess.Scopes.watcher_killer/0" =>
        ~w(watcherGiveUpSnap watcherGiveUpNoSnap watcherNeverSnap watcherNeverNoSnap),

      # Orphans
      "HalC2.Subprocess.Orphans.start_link/1" => ~w(mcBoot reapDone orphansRestartDone),
      "HalC2.Subprocess.Orphans.track/4" => ~w(adoptSurvivor),
      "HalC2.Subprocess.Orphans.watch_durable/2" => ~w(adoptSurvivor),
      "HalC2.Subprocess.Orphans.available?/0" => ~w(retryOpen),
      "HalC2.Subprocess.Orphans.scopes_unreaped/1" => ~w(reapFail dropFails rejectFails),
      "HalC2.Subprocess.Orphans.scope_unmarked/1" => ~w(dropFailsUnmarked rejectFailsUnmarked),
      "HalC2.Subprocess.Orphans handle_call {:refuse, _, _}" =>
        ~w(reapFail dropFails rejectFails dropFailsUnmarked rejectFailsUnmarked),
      "HalC2.Subprocess.Orphans handle_call :retry_setup" =>
        ~w(mcBoot reapDone retryStop retryReap retryOpen),
      "HalC2.Subprocess.Orphans handle_cast {:watch, _, _}" => ~w(adoptSurvivor),
      "HalC2.Subprocess.Orphans handle_cast {:watch, _, _, _}" => ~w(adoptSurvivor),
      "HalC2.Subprocess.Orphans handle_cast {:watch_durable, _, _}" => ~w(adoptSurvivor),
      "HalC2.Subprocess.Orphans handle_info {:DOWN, _, :process, _, _}" => ~w(stopSession),

      # Durable
      "HalC2.Subprocess.Durable.all_scopes/0" => ~w(reapNonSurvivor reapDone),
      "HalC2.Subprocess.Durable.survivors/0" =>
        ~w(dropUncheckpointed adoptSurvivor rejectSurvivor recoveryDone),
      "HalC2.Subprocess.Durable.kill_dir/1" =>
        ~w(dropUncheckpointed dropFails rejectSurvivor rejectFails retryStop dropFailsUnmarked
           rejectFailsUnmarked),
      "HalC2.Subprocess.Durable.retry_unstopped/0" => ~w(retryStop retryOpen),
      "HalC2.Subprocess.Durable.stop/2" => ~w(stopSession),
      # The user's Force stop: the thread's durable sessions stop, killed.
      "HalC2.Subprocess.Durable.kill_thread/1" => ~w(stopSession),
      "HalC2.Subprocess.Durable.stop_scope/2" => ~w(stopSession)
    },
    abstracts: %{
      # Scopes helpers
      "HalC2.Subprocess.Scopes.available?/0" => @naming,
      "HalC2.Subprocess.Scopes.status/0" => "diagnostics read of probe result",
      "HalC2.Subprocess.Scopes.reset/0" => "cache reset on Orphans terminate",
      "HalC2.Subprocess.Scopes.slice/1" => @naming,
      "HalC2.Subprocess.Scopes.new_unit/1" => @naming,
      "HalC2.Subprocess.Scopes.terminal_unit/1" => @naming,
      "HalC2.Subprocess.Scopes.slice_properties/1" =>
        "the slice's memory, CPU and task limits, set once at probe",
      "HalC2.Subprocess.Scopes.oom_killed?/1" =>
        "reads why a session's scope ended; reports, never stops or reaps",
      "HalC2.Subprocess.Scopes.wrap_argv/2" => "systemd-run argv wrapping at spawn",
      "HalC2.Subprocess.Scopes.argv/6" => "systemd-run argv wrapping at spawn",
      "HalC2.Subprocess.Scopes.expand_environment_flag?/1" =>
        "systemd-run version check at spawn",
      "HalC2.Subprocess.Scopes.isolated/2" =>
        "runs systemctl and systemd-run off the caller's links and mailbox",

      # Orphans fallback & helper functions
      "HalC2.Subprocess.Orphans.ask_moved/3" =>
        "the SIGTERM ahead of the mark sweep's kill, where no scope holds the program",
      "HalC2.Subprocess.Orphans.dir/0" => @fallback,
      "HalC2.Subprocess.Orphans.descendants/2" => @macos_jobs,
      "HalC2.Subprocess.Orphans.end_started/1" => @macos_jobs,
      "HalC2.Subprocess.Orphans.end_started/2" => @macos_jobs,
      "HalC2.Subprocess.Orphans.parse_ps_table/1" => @macos_jobs,
      "HalC2.Subprocess.Orphans.started_by/1" => @macos_jobs,
      "HalC2.Subprocess.Orphans.gone?/1" => @fallback,
      "HalC2.Subprocess.Orphans.holds_own?/3" => @fallback,
      "HalC2.Subprocess.Orphans.kill_program/1" =>
        "the user's Force stop of a program this MC runs now; no boot reap or survivor",
      "HalC2.Subprocess.Orphans.kill_args/2" => @fallback,
      "HalC2.Subprocess.Orphans.left_behind/3" =>
        "looks for what a cancelled clone's git left running; signals and reaps nothing",
      "HalC2.Subprocess.Orphans.log_left/2" =>
        "names in the log what a failed stop left running; signals and reaps nothing",
      "HalC2.Subprocess.Orphans.member/3" => @fallback,
      "HalC2.Subprocess.Orphans.new_mark/0" => @fallback,
      "HalC2.Subprocess.Orphans.older?/2" => @fallback,
      "HalC2.Subprocess.Orphans.parse_ps/1" => @fallback,
      "HalC2.Subprocess.Orphans.parse_ps_members/2" => @fallback,
      "HalC2.Subprocess.Orphans.parse_stat/1" => @fallback,
      "HalC2.Subprocess.Orphans.parse_stat/2" => @fallback,
      "HalC2.Subprocess.Orphans.ps_args/1" => @fallback,
      "HalC2.Subprocess.Orphans.ps_group_members/1" => @fallback,
      "HalC2.Subprocess.Orphans.ps_outcome/1" => @fallback,
      "HalC2.Subprocess.Orphans.ps_process_result/1" => @fallback,
      "HalC2.Subprocess.Orphans.stamp/0" => @fallback,
      "HalC2.Subprocess.Orphans.start_time/1" => @fallback,
      "HalC2.Subprocess.Orphans.started/1" => @fallback,
      "HalC2.Subprocess.Orphans.sweep_group/4" => @fallback,
      "HalC2.Subprocess.Orphans.unreadable_stat/1" => @fallback,
      "HalC2.Subprocess.Orphans handle_info _" => "catch-all ignores unexpected messages",

      # Durable I/O & checkpoint mechanics
      "HalC2.Subprocess.Durable.stderr_counter/1" =>
        "reads how large a program's kept stderr is, for the log; stops and reaps nothing",
      "HalC2.Subprocess.Durable.attach_args/3" => @durable_io,
      "HalC2.Subprocess.Durable.attachable?/1" => @durable_io,
      "HalC2.Subprocess.Durable.checkpoint/4" => @durable_io,
      "HalC2.Subprocess.Durable.enabled?/0" => @outside,
      "HalC2.Subprocess.Durable.deaf?/1" => @durable_io,
      "HalC2.Subprocess.Durable.flushed/2" => @durable_io,
      "HalC2.Subprocess.Durable.folders/1" => @durable_io,
      "HalC2.Subprocess.Durable.lapsed/2" => @durable_io,
      "HalC2.Subprocess.Durable.launch/3" => @durable_io,
      "HalC2.Subprocess.Durable.leaving/2" => @durable_io,
      "HalC2.Subprocess.Durable.mark/1" => @durable_io,
      "HalC2.Subprocess.Durable.new_dir/1" => @durable_io,
      "HalC2.Subprocess.Durable.undelivered?/1" => @durable_io,
      "HalC2.Subprocess.Durable.programs/0" =>
        "read-only list of what is on record, for who started a local server",
      "HalC2.Subprocess.Durable.restored/4" => @durable_io,
      "HalC2.Subprocess.Durable.revoked/2" => @durable_io,
      "HalC2.Subprocess.Durable.root/0" => @durable_io,
      "HalC2.Subprocess.Durable.running?/1" => @durable_io,
      "HalC2.Subprocess.Durable.sandboxes/0" =>
        "read-only lookup of the agent sandbox each program started in; the restart rule is in the agent sandbox property",
      "HalC2.Subprocess.Durable.save_due/2" => @durable_io,
      "HalC2.Subprocess.Durable.scope/1" => @durable_io,
      "HalC2.Subprocess.Durable.start_link/1" => @outside,
      "HalC2.Subprocess.Durable.stderr_tail/2" => @durable_io,
      "HalC2.Subprocess.Durable.unlapsed/2" => @durable_io,
      "HalC2.Subprocess.Durable.status/1" => @durable_io,
      "HalC2.Subprocess.Durable.stop_all/1" => @outside,
      "HalC2.Subprocess.Durable.survivors_peek/0" => @durable_io
    },
    environment: %{
      "orphansCrash" =>
        "an in-VM Orphans GenServer crash and supervisor restart while the MC stays live"
    },
    scenarios: %{
      "mc/platform/agent-containment.feature" => [
        "Restarting the MC ends what agents left behind, except the sessions it takes back",
        "Two MCs on one machine do not stop each other's agents",
        "An agent whose MC never comes back ends with everything it started"
      ]
    }

  test "restarting one MC never stops scopes in another MC's slice", %{proof: proof} do
    refute_reachable(proof, "initial", "badOtherMc", [])
  end

  test "no dead-MC non-survivor scope remains active once recovery or normal runs start",
       %{proof: proof} do
    refute_reachable(proof, "initial", "badLeakedOrphan", [])
  end

  test "boot reap never kills a checkpointed durable survivor", %{proof: proof} do
    refute_reachable(proof, "initial", "badReapedSurvivor", [])
  end

  test "threads never resume while a durable survivor is still undecided", %{proof: proof} do
    refute_reachable(proof, "initial", "badPrematureResume", [])
  end

  test "model reaches full recovery with survivor adopted, orphans reaped, and other MC untouched",
       %{proof: proof} do
    assert_reachable(proof, "initial", "goodAdopted", [])
  end

  test "when the MC never returns, durable watchers stop their scopes without touching another MC",
       %{proof: proof} do
    refute_reachable(proof, "initialNeverReturns", "badOtherMc", [])
    assert_reachable(proof, "initialNeverReturns", "goodAbandonedStopped", [])
    # Watcher steps never undo, so every order of them ends (in deadlock) with both
    # scopes stopped, not only the one order the witness finds.
    refute_deadlock(proof, "initialNeverReturns", "goodAbandonedStopped", [])
  end

  test "starts never run while a scope a stop failed on still runs", %{proof: proof} do
    refute_reachable(proof, "initial", "badOpenUnstopped", [])
  end

  test "a failed stop that cannot be marked holds starts refused", %{proof: proof} do
    assert_reachable(proof, "initial", "goodHeld", [])
  end

  test "a failed stop or listing refuses starts, and a retry that ends it runs them again",
       %{proof: proof} do
    assert_reachable(proof, "initial", "goodRefused", [])
    assert_reachable(proof, "initial", "goodRetried", [])
  end
end

defmodule HalC2.PluginSettingsProofTest do
  # A plugin's settings saved from two clients, one save out per client, each showing
  # the MC's listing with its own saves laid over it, as the Snap Shot capture
  # controller does on the phone (SnapShotPendingSettings) and the desktop
  # (snap_shot/plugin_settings.rs). The MC answers a save and lists it from different
  # processes, so a client hears the two in either order; requests from the two clients
  # reach the MC in any order. One client also takes the device's old settings over with
  # a fillMissing save, which goes before or after its user's save as each was started,
  # and its user also saves other keys, so a save can be queued when the take-over starts.
  #
  # The model has one key; the MC's merge of a save over the keys it holds is per key,
  # so a second adds states but no behaviour. Refused saves stand for every refusal,
  # validation's included.
  @lifecycle "the plugin lifecycle and the rest of the host: plugins_proof_test.exs models it; it changes no plugin's settings"
  @reads "answers from the plugin tables; changes nothing the model keeps"

  use HalC2.Proof,
    model: "plugin_settings.maude",
    module: "PLUGIN-SETTINGS",
    check: "PLUGIN-SETTINGS-PROPS",
    code: [
      {:messages, HalC2.Plugins}
    ],
    covers: %{
      # Takes the save, a fill dropping the keys the plugin holds, moves settingsRevision
      # on (put_settings/2), answers with the plugin's entry and pushes the listing.
      "HalC2.Plugins handle_call {:save_settings, _, _, _}" => "save",
      # The shape a release upgrade can find queued, answered as a save without the shell.
      "HalC2.Plugins handle_call {:save_settings, _, _}" => "save"
    },
    abstracts: %{
      "HalC2.Plugins handle_info {:hal_c2_settings, _, _}" =>
        "the settings document edited by hand: lists the plugin at the revision it has, a listing like any other; the model's values come from saves only",
      "HalC2.Plugins handle_info {:hal_c2_providers_changed, _}" =>
        "tells the plugins that start agents that the providers changed; no plugin's settings go through it",
      "HalC2.Plugins handle_call {:set_enabled, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_call {:restart, _}" => @lifecycle,
      "HalC2.Plugins handle_call :rescan" => @lifecycle,
      "HalC2.Plugins handle_call {:install, _}" => @lifecycle,
      "HalC2.Plugins handle_info {_, _}" => @lifecycle,
      "HalC2.Plugins handle_call {:subscribe, _, _}" =>
        "a client following the list; the model's clients follow it from the start",
      "HalC2.Plugins handle_cast {:worker, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:worker, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:unsubscribe, _, _}" => @lifecycle,
      "HalC2.Plugins handle_info {:DOWN, _, :process, _, _}" => @lifecycle,
      "HalC2.Plugins handle_call {:setting, _, _}" => @reads,
      "HalC2.Plugins handle_call {:compile_target, _}" => @reads,
      "HalC2.Plugins handle_call {:checked, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_info {:sandbox_specs, _, _}" => @lifecycle,
      "HalC2.Plugins handle_info {:sandbox_down, _, _}" => @lifecycle,
      "HalC2.Plugins handle_call :list" => @reads,
      "HalC2.Plugins handle_call :installed" => @reads,
      "HalC2.Plugins handle_call {:running, _}" => @reads,
      "HalC2.Plugins handle_call {:running?, _}" => @reads,
      "HalC2.Plugins handle_call {:context, _}" => @reads,
      "HalC2.Plugins handle_call {:context, _, _, _}" => @reads,
      "HalC2.Plugins handle_call {:file, _, _}" => @reads,
      "HalC2.Plugins handle_call {:subscribe_topic, _, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:unsubscribe_topic, _, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:publish, _, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:forget_flow, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:denied, _, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:provider_account, _}" => @lifecycle,
      "HalC2.Plugins handle_cast {:provider_models, _}" => @lifecycle,
      "HalC2.Plugins handle_cast :sync_provider_routes" => @lifecycle,
      "HalC2.Plugins handle_info _" => "ignores what it does not know",
      "HalC2.Plugins handle_info :resync_after_code_change" =>
        "writes the tables readers see from the host's own state after an upgrade in place; starts and stops nothing",
      "HalC2.Plugins handle_info :release_instances" =>
        "saves a plugin's provider instances out of its settings; leaves settingsRevision and the listed settings as they are"
    },
    environment: %{
      "edit" => "a user saves the setting, or other settings (save() on the client)",
      "takeOver" =>
        "the client takes the device's old setting over, having read that nothing is saved for it (takeOver())",
      "send" => "the client sends its next save once the one out is listed (nextSave())",
      "answer" => "the client hears the answer to its save (answered())",
      "listed" => "the client hears a listing of the plugin (listed())",
      "refuse" => "the MC refuses a save, changing nothing",
      "coalesce" => "a client hears only the newer of two listings, as after a resubscribe"
    },
    scenarios: %{
      "plugins/snapshot.feature" => [
        "The take-over keeps what another device saved meanwhile",
        "A listing older than a save does not show through it",
        "A setting changed while the take-over is out keeps its new value"
      ]
    }

  # The rules the code takes while it can; users, the take-over, refusals and
  # coalescing may or may not happen.
  @faults ~w(edit takeOver refuse coalesce)
  @fair ~w(send save answer listed)

  # start(c1's saves of the key, c1's saves of other keys, c1's take-overs, c2's saves, cfg)
  @inits [
    "start(1, 0, 1, 1, fix)",
    "start(2, 0, 1, 1, fix)",
    "start(2, 0, 0, 1, fix)",
    "start(1, 0, 0, 2, fix)",
    "start(1, 1, 1, 1, fix)"
  ]

  for init <- @inits do
    test "a client never shows a value older than one it heard the MC hold, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "stale", [])
    end

    test "a take-over never replaces a value the MC holds when it takes it, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "clobber", [])
    end

    test "a client shows its own value only while a save not yet taken carries it, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unbacked", [])
    end

    test "once nothing is out, every client shows what the MC holds, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "apart", [])
    end

    test "no save is left waiting, from #{init}", %{proof: proof} do
      refute_deadlock(proof, unquote(init), "done", besides: @faults)
    end

    test "every save settles, given the code takes its steps, from #{init}", %{proof: proof} do
      assert_ltl(proof, unquote(init), "<> [] settled", fair: @fair)
    end
  end

  test "the check is not vacuous: a take-over that writes every key it carries replaces another device's save",
       %{proof: proof} do
    assert_reachable(proof, "start(0, 0, 1, 1, fillOff)", "clobber")
  end

  test "the check is not vacuous: settling on any listing after the answer shows an older value",
       %{proof: proof} do
    assert_reachable(proof, "start(1, 0, 0, 1, revOff)", "stale")
  end

  test "the check is not vacuous: forgetting a listing heard before the answer leaves the save waiting",
       %{proof: proof} do
    assert_raise ExUnit.AssertionError, fn ->
      refute_deadlock(proof, "start(1, 0, 0, 0, heardOff)", "done", besides: @faults)
    end

    assert_raise ExUnit.AssertionError, fn ->
      assert_ltl(proof, "start(1, 0, 0, 0, heardOff)", "<> [] settled", fair: @fair)
    end
  end

  test "the check is not vacuous: the fill and a save of the key go in either order",
       %{proof: proof} do
    assert_reachable(proof, "start(1, 1, 1, 0, fix)", "plainFirst")
    assert_reachable(proof, "start(1, 1, 1, 0, fix)", "fillFirst")
  end

  test "the check is not vacuous: a refused save whose key the fill carries keeps showing its value",
       %{proof: proof} do
    assert_reachable(proof, "start(1, 1, 1, 0, refusedOff)", "unbacked")
  end

  test "the check is not vacuous: a taken save whose key the fill carries shows it over a newer listing",
       %{proof: proof} do
    assert_reachable(proof, "start(1, 1, 1, 1, takenOff)", "stale")
  end
end

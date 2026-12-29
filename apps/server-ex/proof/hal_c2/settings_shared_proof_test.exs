defmodule HalC2.SettingsSharedProofTest do
  # Shared settings between two or three MCs: records cast in any order, lost when the
  # receiving process is down, connections dropping and coming back, processes crashing
  # with their records saved, documents edited while their MC is down or
  # broken at any time, and clocks that disagree. prop/hal_c2/settings_shared_prop_test.exs
  # checks the merge and convergence over many members and writes; this explores every
  # interleaving up to the bounds.
  @members "the member table; cluster.maude models it, and the model's MCs are all members"
  @watch "tells watchers of something else; no part of the shared records"
  @reads "reads; changes nothing"
  @names "names an MC or where it keeps its files; the model names MCs by id"

  use HalC2.Proof,
    model: "settings_shared.maude",
    module: "SETTINGS-SHARED",
    check: "SETTINGS-SHARED-PROPS",
    # A search takes under a minute on a fast machine; a slow runner needs several times that.
    timeout: 900_000,
    code: [
      {:exports, HalC2.Settings.Shared},
      {:messages, HalC2.Settings},
      {:state, HalC2.Settings},
      {:messages, HalC2.Cluster}
    ],
    covers: %{
      "HalC2.Settings.Shared.local/5" => ~w(local put restart),
      "HalC2.Settings.Shared.merge/2" => ~w(merge),
      "HalC2.Settings.Shared.stamp/2" => "stamp",
      "HalC2.Settings.Shared.newest/1" => "stamp",
      "HalC2.Settings.Shared.apply/2" => "merge",
      "HalC2.Settings handle_call {:put, _, _, _}" => "put",
      "HalC2.Settings handle_call {:put, _, _}" => "put",
      "HalC2.Settings handle_call {:update, _}" => "put",
      "HalC2.Settings handle_call {:edit_keybindings, _}" => "put",
      "HalC2.Settings handle_cast {:merge_shared, _}" => ~w(put merge),
      "HalC2.Settings handle_info :check" => "put",
      "HalC2.Settings state :settings" => "mc",
      "HalC2.Settings state :shared" => "mc",
      "HalC2.Settings state :held" => "mc",
      "HalC2.Cluster handle_cast :share_settings" => "share",
      "HalC2.Cluster handle_cast {:settings, _, _}" => "merge",
      "HalC2.Cluster handle_info {:nodeup, _}" => "nodeup",
      "HalC2.Cluster handle_info :gossip" => "gossip",
      "HalC2.Cluster handle_call :peers" => "connect"
    },
    abstracts: %{
      "HalC2.Settings.Shared.units/0" =>
        "names the shared keys; the model has one, as keys merge one by one",
      "HalC2.Settings.Shared.document_keys/0" =>
        "names the shared keys; the model has one, as keys merge one by one",
      "HalC2.Settings.Shared.sealed_keys/0" =>
        "names the keys never shared, which a compile-time check keeps out of the list",
      "HalC2.Settings.Shared.sanitize/1" =>
        "drops what a member sends that this MC does not share or cannot hold; the model's records are all well formed",
      "HalC2.Settings.Shared.current_value/2" =>
        "reads a retired value as its nearest and keeps its stamp; the model's values are only compared",
      "HalC2.Settings handle_call {:watch, _, _}" => @watch,
      "HalC2.Settings handle_cast {:unwatch, _, _}" => @watch,
      "HalC2.Settings handle_cast :providers_changed" => @watch,
      "HalC2.Settings handle_info :providers_changed" => @watch,
      "HalC2.Settings handle_cast :seal_provider_settings" =>
        "moves providers' secrets out of the document and deletes those it no longer names; provider settings are never shared",
      "HalC2.Settings handle_info :seal_provider_settings" =>
        "tries that again; provider settings are never shared",
      "HalC2.Settings handle_cast {:usage_limit_sources_changed, _}" => @watch,
      "HalC2.Settings handle_cast {:upgraded, _}" => @watch,
      "HalC2.Settings handle_cast :themes_changed" => @watch,
      "HalC2.Settings handle_cast :discovered" => @watch,
      "HalC2.Settings handle_info {:DOWN, _, :process, _, _}" => @watch,
      "HalC2.Settings handle_info {:\"ETS-TRANSFER\", _, _, _}" =>
        "the watchers table claimed back from the heir; no part of the shared records",
      "HalC2.Settings state :path" => @names,
      "HalC2.Settings state :id" => @names,
      "HalC2.Settings state :watchers" => @watch,
      "HalC2.Settings state :version" =>
        "advances on every save, a merged one included; the stale check is settings_prop_test's",
      "HalC2.Settings state :stamp" =>
        "the hash of the file last taken up, which the check and a merge compare and every write goes over; put stands for an edit being taken up",
      "HalC2.Settings state :gone" =>
        "whether the last check found settings.json missing, which the next one takes up; the model's edits are whole",
      "HalC2.Settings state :missing" =>
        "whether there has been no settings.json since the start, which is when no provider secret is deleted; provider settings are never shared",
      "HalC2.Settings state :keybindings" =>
        "what was last taken up of keybindings.json: its hash, which the check compares, the rules and issues clients are given, and whether the last check found it unusable or empty; the model's one document and its hold stand for that file too",
      "HalC2.Settings state :document_at" =>
        "the settings file's time when this MC started, at which start_shared stamps an offline edit; the model's edit carries its own time into restart",
      "HalC2.Cluster handle_call :status" => @reads,
      "HalC2.Cluster handle_call :fingerprint" => @reads,
      "HalC2.Cluster handle_call {:removed?, _}" => @reads,
      "HalC2.Cluster handle_call :entry" => @members,
      "HalC2.Cluster handle_call {:admit, _}" => @members,
      "HalC2.Cluster handle_call {:joined, _, _, _}" => @members,
      "HalC2.Cluster handle_call {:remove, _}" => @members,
      "HalC2.Cluster handle_call {:switch, _, _}" => @members,
      "HalC2.Cluster handle_call :identity" =>
        "reads this MC's key for the join handshake, which cluster_join.maude models",
      "HalC2.Cluster handle_call {:join_admit, _}" => @members,
      "HalC2.Cluster handle_call _" => @members,
      "HalC2.Cluster handle_cast {:merge, _}" => @members,
      "HalC2.Cluster handle_cast :version_changed" => @members,
      "HalC2.Cluster handle_cast _" =>
        "drops what this version does not know, as an older MC drops {:settings, _, _}",
      "HalC2.Cluster handle_info {:nodedown, _}" =>
        "does nothing; the connection dropping is disconnect"
    },
    environment: %{
      "crash" => "an MC's processes die, and their mailboxes with them; connections stay",
      "disconnect" => "a connection drops, and the casts in flight on it",
      "edit" =>
        "settings.json or keybindings.json is edited or broken while its MC is down, or broken while it runs",
      "clock" => "time passes",
      "pick" => "draws records for the laws of merge/2"
    },
    scenarios: %{
      "connections/cluster.feature" => [
        "A shared setting changed on one member reaches the others",
        "A shared setting reset on one member is reset on the others",
        "A setting changed while a member was offline reaches it when it is back",
        "Changes made apart converge on the newer one"
      ]
    }

  @fair ~w(merge share nodeup gossip connect restart)

  test "merging records does not depend on their order, grouping or repetition",
       %{proof: proof} do
    refute_reachable(proof, "laws", "broken", [])
  end

  # One search per start refutes all three: no MC takes back a change it held, a
  # running MC's document says what its record does, and every write outranks what its
  # MC had held. The gossip timers fire in any order here.
  for init <- ["two(any, 2, 2, 1, 1, 1)", "three(any, 1, 1, 1, 0, 0)"] do
    test "no change is taken back, torn from its document or misordered, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  # A document broken for good is held, and takes nothing until a write mends it, so
  # the starts break none.
  for init <- ["two(a, 2, 1, 1, 0, 1)", "three(a, 1, 1, 1, 0, 0)"] do
    test "every member ends up with the newest change, from #{init}", %{proof: proof} do
      assert_ltl(proof, unquote(init), "<> [] agreed", fair: @fair)
    end
  end
end

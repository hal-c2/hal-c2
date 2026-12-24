defmodule HalC2.SettingsPropTest do
  @moduledoc """
  `HalC2.Settings` against a model of its document: the settings, the version the
  next `put/2` must name, what settings.json holds, and the notifications a watcher
  is owed. Commands write through the RPC a client uses (validate, then a versioned
  put), merge and drop keys with `update/1`, edit the file from outside as
  `mix hal_c2.theme` does, edit it by hand just before a client saves the document it
  read (the save keeps every setting the client left alone, nested ones too), save
  over a provider value its manifest now refuses (held values are kept, a changed
  one is refused), save snooze options (none, more than eight, or ones no client reads, are
  refused), break it,
  and restart the MC, which must keep the
  document but starts counting versions again. A crash of the server alone leaves its
  heir holding the watchers and the settings last published, and so does a restart of
  its supervisor (the root heir holds them then): readers in the gap read what was
  published, and a watcher stays one, is sent the document and the keybinding rules
  the next run read, and hears every later change. Some keys are shared with the cluster
  (`HalC2.Settings.Shared`), and so are the keybinding rules: every change to one is
  stamped, and members' records arrive in any order, from clocks behind or ahead of
  this one, and win only when newer; a keybinding edit queued behind them is made on
  top of them. keybindings.json is edited by hand too, checked at once or only later, with
  entries that are no rules and keys the MC does not know, emptied, removed or left as
  something that is no list, then put back as it was, or saved between a member's rules
  being read against it and written: whatever comes next (a client's edit, a member's
  rules, a check, a restart), what the user wrote is still there, a file that is no list
  takes no change and empties no record, and watchers are told exactly the rules the file
  came to hold, none once two checks found it unusable, and never the ones they have.
  Clients connect at any of those moments, are given the rules the others were told, and
  all hold what the file says once it is left alone. While the document cannot be read the shared keys stand in for it,
  so a write then resets none it left alone. Providers that change together are told
  to a watcher once. A second property races writers on one version, and clients
  adding provider instances through the MC's add (`HalC2.ProviderInstanceIds.add/2`):
  an add never writes over an instance, so of two adding one id only one is told it
  was added (#2272), and of two adding by the same label each gets an id of its own,
  numbered past the taken ones. Clients change model preferences one model at a time
  (`hal-c2.updateModelPreferences`): two changing different models at once both keep
  theirs, a device's lists move in only while the environment has none and are refused
  when one is not a list, and lists settings.json holds that are not lists heal on the
  next change to them. A client older than the MC decodes the document it read and
  drops the project overrides it does not know: its write keeps those as they are, and
  still resets the ones it knows (`HalC2.Settings.KnownKeys`). A save that cannot be
  written, whichever of its files fails, changes neither the document nor a secret.
  What an older version left is carried over as the MC starts
  (`HalC2.Settings.CarryOver`): the agent threads used is turned on once, and never over
  a choice, whether the MC is killed on the way, a save is refused or the store cannot be
  read; settings kept per project become overrides where there are none. A streaming mode
  this version retired reads as its nearest wherever it comes from.
  """

  defmodule Client do
    @moduledoc """
    A client's socket: subscribed first and then given the config, it goes by the last
    rules it was given or told.
    """
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(_) do
      :ok = HalC2.Settings.watch(self())
      config = HalC2.Keybindings.config()
      {:ok, %{given: config, rules: config.rules}}
    end

    @impl true
    def handle_call(asked, _from, state), do: {:reply, Map.fetch!(state, asked), state}

    @impl true
    def handle_info({:hal_c2_keybindings, _node, rules}, state),
      do: {:noreply, %{state | rules: rules}}

    def handle_info(_other, state), do: {:noreply, state}
  end

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Prop.Generators

  alias HalC2.Settings
  alias HalC2.Test.AfterRead

  @moduletag timeout: :infinity

  # A few shared keys, and two members whose ids sort either side of this MC's, so a
  # tie in time goes either way.
  @shared ~w(defaultRuntimeMode worktreeSubmodules responseStreamingMode)
  # Every shared key the model stamps: the ones above, which documents and members carry
  # freely, and the snooze options, which only `put_snooze_options/1` writes.
  @stamped @shared ++ ["snoozeOptions"]
  @snooze_days ~w(today tomorrow monday sunday)
  @snooze_times ["09:00", "18:00", "23:59"]
  @own "mc-m"
  # Members' clocks are far behind (1..3) or far ahead (from here) of this one's.
  @future 4_000_000_000_000
  # Claude's auto-compact window as saved before its manifest declared a pattern
  # (the runtime reads "0300000" as 300000), and a change to one it refuses.
  @legacy_provider %{"providers" => %{"claudeAgent" => %{"autoCompactWindow" => "0300000"}}}
  @changed_provider %{"autoCompactWindow" => "0400000"}
  # Overrides of two projects: every client knows the first, and each client some more.
  @first_override "newWorktreesStartFromOrigin"
  @overrides ~w(defaultAutoPull threadTitleInstructions providerInstances)
  @folded %{"projectSettingsFolded" => false}

  setup do
    previous = :persistent_term.get({HalC2.Environment, :id}, nil)
    HalC2.PersistentTerm.put({HalC2.Environment, :id}, @own)

    on_exit(fn ->
      if previous,
        do: HalC2.PersistentTerm.put({HalC2.Environment, :id}, previous),
        else: :persistent_term.erase({HalC2.Environment, :id})
    end)
  end

  property "settings are versioned, merged, notified in order and survive restart",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "writers racing on one version: one wins, nothing is lost",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- parallel_commands(__MODULE__.Parallel) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {sequential, parallel, result} = run_parallel_commands(__MODULE__.Parallel, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, sequential, parallel, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "a member's rules placed in the user's file lose nothing else the user wrote",
    numtests: HalC2.Prop.numtests(300) do
    forall {entries, keys} <- {rule_entries(), list(rule_key())} do
      rules = Enum.map(keys, &rule/1)
      placed = HalC2.Keybindings.place(entries, rules)

      commented = fn entries, rule ->
        Enum.count(entries, &(rule_of(&1) == rule and Map.has_key?(&1, "comment")))
      end

      HalC2.Keybindings.rules(placed) == rules and
        Enum.reject(placed, &rule_of/1) == Enum.reject(entries, &rule_of/1) and
        HalC2.Keybindings.place(entries, rules_in(entries)) == entries and
        Enum.all?(Enum.uniq(rules), fn rule ->
          # Each rule still wanted as often as the file has it keeps its own entry.
          Enum.count(rules, &(&1 == rule)) < Enum.count(rules_in(entries), &(&1 == rule)) or
            commented.(placed, rule) == commented.(entries, rule)
        end)
    end
  end

  # The file check is driven by hand (`check/0`), never by a timer.
  defp setup do
    disconnect_all()
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    home = HalC2.Prop.scratch_home("settings")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Heir,
      Settings
    ])
  end

  # --- model ------------------------------------------------------------------

  # file: what settings.json holds, a document or :garbage, and exists whether there is
  # one at all. pending: the documents a watcher has been sent and not yet drained,
  # newest first. records: the shared keys' records, a local stamp taken from the
  # clock as :local. held: the document could not be read at start, so members'
  # records wait. rules_file: what keybindings.json holds, `{:list, entries}`, :garbage, :blank
  # or :missing, and taken what of it the server last took up, which is what every client was
  # told or, connecting since, given; doubted: the :garbage, :blank or :missing the last
  # check found, which the next one takes up. rules_pending: as pending, for the rules.
  # clients: how many are connected beside the watcher.
  # link and rules_link: settings.json and keybindings.json are links into a dotfiles folder.
  # ran: the agents threads ran on, and whether a sidebar row says so yet. kept: the
  # agents threads used have been carried over.
  def initial_state,
    do: %{
      doc: %{},
      version: 0,
      file: %{},
      exists: false,
      watching: false,
      pending: [],
      parallel: false,
      records: %{},
      held: false,
      rules_file: :missing,
      taken: :missing,
      doubted: nil,
      rules_pending: [],
      clients: 0,
      link: false,
      rules_link: false,
      secret: "",
      ran: %{},
      kept: false
    }

  def command(state) do
    frequency(
      [
        {6, {:call, __MODULE__, :put_retry, [doc()]}},
        {4,
         {:call, __MODULE__, :add_instance, [oneof(["codex_work", "fresh"]), oneof(["a", "b"])]}},
        {3, {:call, __MODULE__, :add_labelled, [oneof(["Work", "work!"])]}},
        {1, {:call, __MODULE__, :put_queued_before_upgrade, [doc()]}},
        {3, {:call, __MODULE__, :put_stale, [stale_version(state), doc()]}},
        {2, {:call, __MODULE__, :put_invalid, [doc()]}},
        {3, {:call, __MODULE__, :merge, [doc()]}},
        {2, {:call, __MODULE__, :drop, [resize(3, list(field()))]}},
        {2, {:call, __MODULE__, :update_raises, []}},
        {4, {:call, __MODULE__, :read, []}},
        {5, {:call, __MODULE__, :model_change, [model_change()]}}
      ] ++
        if state.parallel do
          []
        else
          [
            {2, {:call, __MODULE__, :external_edit, [doc(), boolean()]}},
            {3, {:call, __MODULE__, :put_over_hand_edit, [edits(), edits()]}},
            {1, {:call, __MODULE__, :merge, [@legacy_provider]}},
            {1, {:call, __MODULE__, :merge, [poisoned_preferences()]}},
            {2, {:call, __MODULE__, :merge, [overridden()]}},
            {5, {:call, __MODULE__, :put_by_client, [knows(), override_edits()]}},
            {2, {:call, __MODULE__, :put_secret, [secret_value()]}},
            {2,
             {:call, __MODULE__, :put_secret_unwritable,
              [oneof([:settings, :secret]), secret_value()]}},
            {2, {:call, __MODULE__, :secret, []}},
            {3, {:call, __MODULE__, :merge, [left_by_older()]}},
            {2, {:call, __MODULE__, :thread_ran, [oneof(["grok", "codex"]), boolean()]}},
            {5,
             {:call, __MODULE__, :carry_over, [oneof([:done, :killed, :unwritable, :no_store])]}},
            {2, {:call, __MODULE__, :put_on_read, [doc()]}},
            {5, {:call, __MODULE__, :put_snooze_options, [snooze_options()]}},
            {1, {:call, __MODULE__, :put_provider_changed, []}},
            {1, {:call, __MODULE__, :external_garbage, [oneof(["{not json", "[]", "7", ""])]}},
            {2, {:call, __MODULE__, :saved, []}},
            {1, {:call, __MODULE__, :link_settings, [oneof([:direct, :climbing])]}},
            {3, {:call, __MODULE__, :link_intact, []}},
            {1, {:call, __MODULE__, :link_rules, [oneof([:direct, :climbing])]}},
            {3, {:call, __MODULE__, :rules_link_intact, []}},
            {2, {:call, __MODULE__, :watch, []}},
            {2, {:call, __MODULE__, :providers_burst, [range(1, 6)]}},
            {1, {:call, __MODULE__, :unwatch, []}},
            {4, {:call, __MODULE__, :drain, []}},
            {2, {:call, __MODULE__, :restart, []}},
            {2, {:call, __MODULE__, :crash, [gap()]}},
            {2, {:call, __MODULE__, :restart_supervisor, [gap()]}},
            {1, {:call, __MODULE__, :restart_unreadable_then_removed, []}},
            {4, {:call, __MODULE__, :gossip, [incoming()]}},
            {2, {:call, __MODULE__, :gossip_unwritable, [unwritable(), incoming()]}},
            {4, {:call, __MODULE__, :gossip, [changed_by_member(state)]}},
            {3, {:call, __MODULE__, :gossip_edited_meanwhile, [incoming(), rules_text()]}},
            {2, {:call, __MODULE__, :records, []}},
            {2, {:call, __MODULE__, :bind, [rule_key()]}},
            {2, {:call, __MODULE__, :bind_racing, [rule_key(), incoming_rules()]}},
            {1, {:call, __MODULE__, :bind_unwritable, [rule_key()]}},
            {2, {:call, __MODULE__, :bind_held, [rule_key(), range(0, 25)]}},
            {2, {:call, __MODULE__, :unbind, [rule_key()]}},
            {10, {:call, __MODULE__, :edit_rules, [rules_file(), boolean()]}},
            {4, {:call, __MODULE__, :look, []}},
            {3, {:call, __MODULE__, :drain_rules, []}},
            {3, {:call, __MODULE__, :rules, []}},
            {3, {:call, __MODULE__, :connect, []}},
            {3, {:call, __MODULE__, :settle, []}}
          ] ++ after_hand_edit(state)
        end
    )
  end

  # A hand edit is mostly found by a check or a member's rules before the next one is made
  # over it, or what either makes of it would hardly ever be seen. An editor that emptied
  # the file or wrote half of it often leaves it as it was, and clients connect meanwhile.
  defp after_hand_edit(%{rules_file: file, taken: file}), do: []

  defp after_hand_edit(state) do
    [
      {30, {:call, __MODULE__, :look, []}},
      {20, {:call, __MODULE__, :gossip, [incoming_rules()]}},
      {15, {:call, __MODULE__, :connect, []}},
      {10, {:call, __MODULE__, :settle, []}}
    ] ++
      if state.taken == :garbage,
        do: [],
        else: [{15, {:call, __MODULE__, :edit_rules, [state.taken, boolean()]}}]
  end

  # What happens while the server is down.
  defp gap, do: oneof([:keep, :watch, :unwatch, :connect])

  # Versions only grow while a server runs, so -1 is stale whatever races with it.
  defp stale_version(%{parallel: true}), do: -1

  defp stale_version(%{version: version}),
    do: oneof([-1, version + 1, version + 7] ++ if(version > 0, do: [version - 1], else: []))

  # Documents sometimes carry the subagents choice, which `Settings.hal_c2_subagents?/0` reads.
  defp doc do
    let {entity, shared, choice} <-
          {resize(4, entity()), resize(2, map(oneof(@shared), shared_value())),
           oneof([:unset, "provider", "hal-c2"])} do
      doc = Map.merge(entity, shared)
      if choice == :unset, do: doc, else: Map.put(doc, "nativeSubagents", choice)
    end
  end

  # "token" is a streaming mode this version retired, and any other key's own value.
  defp shared_value, do: oneof(["x", "y", true, "token"])

  # What an older version's document says, or does not, of Grok and of its projects.
  defp left_by_older do
    let {grok, pulls, folded} <-
          {oneof([%{}, %{"enabled" => false}, %{"enabled" => true}, %{"customModels" => []}]),
           map(oneof(["p1", "p2"]), oneof([true, false])), oneof([%{}, %{}, @folded])} do
      Map.merge(folded, %{"providers" => %{"grok" => grok}, "projectAutoPullOverrides" => pulls})
    end
  end

  # A client's snooze options: a few, or at and past the cap of eight, sometimes with one that
  # is not an option at all; none, which is refused; or a reset, which drops the key.
  defp snooze_options do
    oneof([
      :reset,
      [],
      let {n, bad} <-
            {frequency([{1, range(1, 3)}, {4, range(8, 10)}]),
             frequency([{3, []}, {1, [bad_snooze_option()]}])} do
        let options <- vector(n, snooze_option()), do: options ++ bad
      end
    ])
  end

  defp snooze_option do
    oneof([
      let(minutes <- oneof([1, 60, 180, 43_200]), do: %{"kind" => "after", "minutes" => minutes}),
      let {day, time} <- {oneof(@snooze_days), oneof(@snooze_times)} do
        %{"kind" => "at", "day" => day, "time" => time}
      end
    ])
  end

  defp bad_snooze_option do
    oneof([
      %{"kind" => "after", "minutes" => 0},
      %{"kind" => "after", "minutes" => 43_201},
      %{"kind" => "after", "minutes" => "60"},
      %{"kind" => "at", "day" => "someday", "time" => "09:00"},
      %{"kind" => "at", "day" => "today", "time" => "24:00"},
      %{"kind" => "soon"},
      "In 1 hour"
    ])
  end

  # What a client may keep: one to eight options, each a span or a time on a day.
  defp snooze_options_kept?(:reset), do: true

  defp snooze_options_kept?(options),
    do: length(options) in 1..8 and Enum.all?(options, &snooze_option?/1)

  defp snooze_option?(%{"kind" => "after", "minutes" => minutes}),
    do: is_integer(minutes) and minutes in 1..43_200

  defp snooze_option?(%{"kind" => "at", "day" => day, "time" => time}),
    do: day in @snooze_days and time in @snooze_times

  defp snooze_option?(_option), do: false

  defp with_snooze_options(doc, :reset), do: Map.delete(doc, "snoozeOptions")
  defp with_snooze_options(doc, options), do: Map.put(doc, "snoozeOptions", options)

  # One change a client's model picker sends, over two providers and two models.
  defp model_change do
    provider = oneof(["claudeAgent", "codex"])
    model = oneof(["opus", "haiku"])

    oneof([
      let {p, m, on} <- {provider, model, boolean()} do
        %{"type" => "favorite", "provider" => p, "model" => m, "favorite" => on}
      end,
      let {p, m, on} <- {provider, model, boolean()} do
        %{"type" => "hidden", "provider" => p, "model" => m, "hidden" => on}
      end,
      let {p, order} <- {provider, resize(2, list(model))} do
        %{"type" => "order", "provider" => p, "modelOrder" => order}
      end,
      # Some devices send a list that is not one (r4989114095), which is refused.
      let {favorites, preferences} <- {
            oneof([nil, [], [%{"provider" => "claudeAgent", "model" => "opus"}], "opus"]),
            oneof([
              nil,
              %{},
              %{"codex" => %{"hiddenModels" => ["haiku"], "modelOrder" => []}},
              let {hidden, order} <- {not_a_list(), oneof([[], not_a_list()])} do
                %{"codex" => %{"hiddenModels" => hidden, "modelOrder" => order}}
              end
            ])
          } do
        %{
          "type" => "migrate",
          "favorites" => favorites,
          "providerModelPreferences" => preferences
        }
      end
    ])
  end

  defp not_a_list, do: oneof([nil, "haiku", 7])

  # Model preferences settings.json holds that are not lists, from a hand edit or an MC
  # that took a device's `null` in: the next change to them heals them.
  defp poisoned_preferences do
    let {provider, hidden, order, favorites} <-
          {oneof(["claudeAgent", "codex"]), not_a_list(), oneof([[], not_a_list()]),
           oneof([[], ["opus", nil]])} do
      %{
        "favorites" => favorites,
        "providerModelPreferences" => %{
          provider => %{"hiddenModels" => hidden, "modelOrder" => order}
        }
      }
    end
  end

  defp secret_value, do: oneof(["sk-1", "sk-2"])

  # What a client knows of the overrides: all it was built with, or `:all` for one that
  # edits the JSON as it is.
  defp knows, do: oneof([:all, let(more <- list(oneof(@overrides)), do: Enum.uniq(more))])

  defp override_value, do: oneof([true, false, "x", %{"codex" => %{"enabled" => false}}])

  defp overridden do
    let entries <-
          map(oneof(["p1", "p2"]), map(oneof([@first_override | @overrides]), override_value())) do
      %{"projectSettingsOverrides" => Map.reject(entries, fn {_id, entry} -> entry == %{} end)}
    end
  end

  # What a client's user sets or resets, of what it knows (`put_by_client/2` skips others).
  defp override_edits do
    resize(
      3,
      list(
        {oneof(["p1", "p2"]), oneof([@first_override | @overrides]),
         oneof([override_value(), :reset])}
      )
    )
  end

  # Settings set or removed, at the top or inside `nest`'s objects, as a hand edit or a
  # client changes them.
  defp edits do
    path =
      frequency([
        {1, ["h1"]},
        {1, ["h2"]},
        {4, ["nest", oneof(["p", "q"]), oneof(["x", "y"])]}
      ])

    resize(3, list({path, oneof([1, 2, "v", :delete])}))
  end

  # What a member sends: a record per shared key, some of them resets, and sometimes
  # its keybinding rules.
  defp incoming do
    let {settings, rules} <- {incoming_settings(), oneof([%{}, incoming_rules()])},
        do: Map.merge(settings, rules)
  end

  defp incoming_settings do
    let pairs <-
          resize(
            3,
            list(
              {oneof(@shared), oneof([range(1, 3), range(@future, @future + 3)]),
               oneof(["mc-a", "mc-z"]), oneof([:unset, false, shared_value()])}
            )
          ) do
      Map.new(pairs, fn
        {key, at, by, :unset} -> {key, %{"at" => at, "by" => by}}
        {key, at, by, value} -> {key, %{"at" => at, "by" => by, "value" => value}}
      end)
    end
  end

  defp unwritable, do: oneof(["keybindings.json", "settings.json", "settings-shared.json"])

  defp rule_key, do: oneof(["k", "j", "p"])
  defp rule(key), do: %{"key" => "mod+" <> key, "command" => "c"}

  # A member's keybinding rules, or their reset.
  defp incoming_rules do
    let {at, by, value} <-
          {oneof([range(1, 3), range(@future, @future + 3)]), oneof(["mc-a", "mc-z"]),
           oneof([:unset, list(rule_key())])} do
      case value do
        :unset -> %{"keybindings" => %{"at" => at, "by" => by}}
        keys -> %{"keybindings" => %{"at" => at, "by" => by, "value" => rules(keys)}}
      end
    end
  end

  # The rules of the user's file with one key bound or unbound by a member since.
  defp changed_by_member(state) do
    let {at, key, change} <- {range(1, 3), rule_key(), oneof([:bound, :unbound])} do
      rules = rules_of(state.rules_file)
      value = if change == :bound, do: bound(rules, key), else: unbound(rules, key)
      %{"keybindings" => %{"at" => @future + 3 + at, "by" => "mc-z", "value" => value}}
    end
  end

  # What `HalC2.Keybindings.upsert/1` makes of keys bound one after another.
  defp rules(keys), do: Enum.reduce(keys, [], &bound(&2, &1))

  # A key bound in the user's list: last, with the comment of the rule it replaces, and
  # everything else where it was.
  defp bound(entries, key) do
    {old, kept} = Enum.split_with(entries, &(rule_of(&1) == rule(key)))
    kept ++ [Enum.find(old, rule(key), &Map.has_key?(&1, "comment"))]
  end

  defp unbound(entries, key), do: Enum.reject(entries, &(rule_of(&1) == rule(key)))

  # What the user leaves in keybindings.json: a list, some of it no rules or with keys the MC
  # does not know; nothing; no file; or something that is no list (half a save, an object).
  defp rules_file, do: frequency([{11, rules_text()}, {2, :missing}])

  defp rules_text do
    frequency([
      {6, let(entries <- rule_entries(), do: {:list, entries})},
      {2, :blank},
      {3, {:garbage, oneof([~s([{"key": "mod+k", "comm), ~s({"key": "mod+k"}), "7", "null"])}}
    ])
  end

  defp rule_entries do
    resize(
      5,
      list(
        frequency([
          {3, let(key <- rule_key(), do: rule(key))},
          {2, let(key <- rule_key(), do: Map.put(rule(key), "comment", "mine"))},
          {2, oneof(["// a note", 7, nil, %{"key" => "mod+k"}, %{"command" => "c", "key" => 1}])}
        ])
      )
    )
  end

  # The rule an entry the model writes is, or nil.
  defp rule_of(%{"key" => "mod" <> _, "command" => "c"} = entry), do: Map.delete(entry, "comment")
  defp rule_of(_entry), do: nil

  defp rules_in(entries), do: for(entry <- entries, rule = rule_of(entry), do: rule)

  # The entries of the file for a change to be made on, or nil where it takes none.
  defp entries({:list, entries}), do: entries
  defp entries(:garbage), do: nil
  defp entries(blank_or_missing) when blank_or_missing in [:blank, :missing], do: []

  # The rules a file means: none where it is no list.
  defp rules_of(file), do: rules_in(entries(file) || [])

  # What is wrong with a file, as a client is told it.
  defp issues_of(:garbage), do: [{"keybindings.malformed-config", nil}]

  defp issues_of(file) do
    for {entry, index} <- Enum.with_index(entries(file)),
        rule_of(entry) == nil,
        do: {"keybindings.invalid-entry", index}
  end

  # The user's `entries` once a member's `rules` are in the file, each of them once per time
  # the member has it. Those the file has in the member's order stay where they are, as does
  # all that is no rule. The rest go last, with what the user wrote in them.
  defp placed(entries, rules) do
    numbered = Enum.with_index(entries)

    {in_place, last} =
      Enum.reduce_while(1..length(rules)//1, {[], rules}, fn _, {in_place, [rule | rest]} ->
        after_last = List.first(in_place, -1)

        case Enum.find(numbered, fn {e, at} -> at > after_last and rule_of(e) == rule end) do
          {_entry, at} -> {:cont, {[at | in_place], rest}}
          nil -> {:halt, {in_place, [rule | rest]}}
        end
      end)

    {stay, left} =
      Enum.split_with(numbered, fn {e, at} -> rule_of(e) == nil or at in in_place end)

    {moved, _left} =
      Enum.map_reduce(last, Enum.map(left, &elem(&1, 0)), fn rule, left ->
        entry = Enum.find(left, rule, &(rule_of(&1) == rule))
        {entry, List.delete(left, entry)}
      end)

    Enum.map(stay, &elem(&1, 0)) ++ moved
  end

  def precondition(state, {:call, _, :put_over_hand_edit, _}), do: state.file != :garbage

  def precondition(state, {:call, _, :link_settings, _}),
    do: state.exists and state.file != :garbage and not state.link and not state.held

  def precondition(state, {:call, _, :link_intact, _}), do: state.link

  def precondition(state, {:call, _, :link_rules, _}),
    do: state.rules_file != :missing and not state.rules_link

  def precondition(state, {:call, _, :rules_link_intact, _}), do: state.rules_link

  # Held, the server lets a member's records go without a look at the rules.
  def precondition(state, {:call, _, :gossip_edited_meanwhile, _}), do: not state.held

  def precondition(state, {:call, _, op, _})
      when op in [
             :put_on_read,
             :put_snooze_options,
             :put_provider_changed,
             :add_instance,
             :add_labelled,
             :put_by_client,
             :put_secret,
             :put_secret_unwritable
           ],
      do: state.file != :garbage and not state.held

  # A shrunk sequence can leave a version that is no longer stale.
  def precondition(%{parallel: false} = state, {:call, _, :put_stale, [version, _]}),
    do: version != state.version

  def precondition(state, {:call, _, :providers_burst, _}), do: state.watching

  def precondition(_state, _call), do: true

  # settings.json as a symbolic link (into a dotfiles repository) stays one through every
  # save, restart and crash; only a file put over it from outside (an editor's atomic
  # replace) or the user removing it ends it. keybindings.json likewise, through every
  # edit and member's rules.
  def next_state(state, result, call), do: state |> advance(result, call) |> link_after(call)

  defp link_after(state, {:call, _, :link_settings, _}), do: %{state | link: true}
  defp link_after(state, {:call, _, :link_rules, _}), do: %{state | rules_link: true}

  defp link_after(state, {:call, _, :edit_rules, [file, in_place?]}),
    do: %{state | rules_link: state.rules_link and in_place? and file != :missing}

  defp link_after(state, {:call, _, :external_edit, [_doc, in_place?]}),
    do: %{state | link: state.link and in_place?}

  defp link_after(state, {:call, _, op, _})
       when op in [:external_garbage, :put_over_hand_edit, :restart_unreadable_then_removed],
       do: %{state | link: false}

  defp link_after(state, _call), do: state

  # A file the user left unreadable is not written over: every save is refused until
  # they repair it.
  defp advance(%{file: :garbage} = state, _result, {:call, _, op, _})
       when op in [:put_retry, :put_queued_before_upgrade, :merge, :drop, :model_change],
       do: state

  defp advance(state, _result, {:call, _, :model_change, [change]}) do
    if refused?(change), do: state, else: accepted(state, preferred(state.doc, change))
  end

  defp advance(state, _result, {:call, _, op, [doc]})
       when op in [:put_retry, :put_queued_before_upgrade],
       do: accepted(state, doc)

  defp advance(state, _result, {:call, _, :add_instance, [id, name]}) do
    if Map.has_key?(instances(state.doc), id),
      do: state,
      else:
        accepted(
          state,
          Map.put(
            state.doc,
            "providerInstances",
            Map.put(instances(state.doc), id, instance(name))
          )
        )
  end

  defp advance(state, _result, {:call, _, :add_labelled, [label]}),
    do:
      accepted(
        state,
        Map.put(
          state.doc,
          "providerInstances",
          Map.put(instances(state.doc), labelled_id(state.doc), instance(label))
        )
      )

  defp advance(state, _result, {:call, _, op, [patch]}) when op in [:merge, :put_on_read],
    do: accepted(state, Map.merge(state.doc, patch))

  # The overrides the client does not know are not its to change; the rest are as its
  # user left them.
  defp advance(state, _result, {:call, _, :put_by_client, [knows, edits]}) do
    entries =
      for {project, key, value} <- edits,
          knows?(knows, key),
          reduce: overrides(state.doc) do
        entries ->
          entry = entries[project] || %{}
          entry = if value == :reset, do: Map.delete(entry, key), else: Map.put(entry, key, value)
          Map.put(entries, project, entry)
      end

    entries = Map.reject(entries, fn {_project, entry} -> entry == %{} end)

    # A client that decodes with a schema writes the map even when nothing is in it, and
    # so does one that sets an override.
    doc =
      if entries == %{} and not Map.has_key?(state.doc, "projectSettingsOverrides"),
        do: state.doc,
        else: Map.put(state.doc, "projectSettingsOverrides", entries)

    accepted(state, doc)
  end

  defp advance(state, _result, {:call, _, :put_secret, [value]}) do
    doc = Map.put(state.doc, "providers", %{"opencode" => %{"serverPassword" => "••••••"}})
    %{accepted(state, doc) | secret: value}
  end

  defp advance(state, _result, {:call, _, :put_snooze_options, [options]}) do
    if snooze_options_kept?(options),
      do: accepted(state, with_snooze_options(state.doc, options)),
      else: state
  end

  defp advance(state, _result, {:call, _, :drop, [keys]}),
    do: accepted(state, Map.drop(state.doc, keys))

  defp advance(state, _result, {:call, _, :external_edit, [doc, _in_place?]}) do
    state =
      if current(doc) == state.doc and not state.held,
        do: %{state | file: doc, exists: true},
        else: state |> accepted(doc) |> Map.put(:file, doc)

    followed(state, :check)
  end

  defp advance(state, _result, {:call, _, :external_garbage, [text]}) do
    case JSON.decode(text) do
      {:ok, %{}} -> state
      _ -> followed(%{state | file: :garbage, exists: true}, :check)
    end
  end

  # An edit by hand is the server's to find: at its next check, a member's records, or a
  # client's edit, which is made on what the file holds.
  defp advance(state, _result, {:call, _, :edit_rules, [file, _in_place?]}),
    do: %{state | rules_file: on_disk(file)}

  defp advance(state, _result, {:call, _, :look, []}),
    do: %{followed(state, :check) | rules_pending: []}

  defp advance(state, _result, {:call, _, :drain_rules, []}), do: %{state | rules_pending: []}

  defp advance(state, _result, {:call, _, :connect, []}),
    do: %{state | clients: state.clients + 1}

  defp advance(state, _result, {:call, _, :settle, []}),
    do: state |> followed(:check) |> followed(:check)

  defp advance(%{held: true} = state, _result, {:call, _, :gossip, _}), do: state
  defp advance(state, _result, {:call, _, :gossip, [incoming]}), do: gossiped(state, incoming)

  # A merge is all or nothing: one file it changes that this MC cannot write lets go of
  # everything the member sent.
  defp advance(%{held: true} = state, _result, {:call, _, :gossip_unwritable, _}), do: state

  defp advance(state, _result, {:call, _, :gossip_unwritable, [file, incoming]}) do
    # What the user changed by hand was taken up before it.
    state = followed(state, :merge)
    merged = gossiped(state, incoming)

    written? =
      case file do
        "keybindings.json" -> merged.rules_file != state.rules_file
        "settings.json" -> merged.doc != state.doc
        "settings-shared.json" -> merged.records != state.records
      end

    if written?, do: state, else: merged
  end

  # Rules read against a file the user has saved since are not written over it, and
  # everything else the member sent waits with them. Where the merge had no rules to
  # write, or the save left the file as it was, it is made.
  defp advance(state, _result, {:call, _, :gossip_edited_meanwhile, [incoming, file]}) do
    state = followed(state, :merge)
    merged = gossiped(state, incoming)
    file = on_disk(file)

    cond do
      merged.rules_file == state.rules_file -> %{merged | rules_file: file}
      file == state.rules_file -> merged
      true -> %{state | rules_file: file}
    end
  end

  defp advance(state, _result, {:call, _, :bind, [key]}), do: bound_rules(state, key)
  defp advance(state, _result, {:call, _, :unbind, [key]}), do: changed(state, &unbound(&1, key))

  # A program holding keybindings.json (Windows) is waited out for up to 20 tries; held
  # longer, the edit fails and nothing changes.
  defp advance(state, _result, {:call, _, :bind_held, [key, holds]}) when holds <= 20,
    do: bound_rules(state, key)

  defp advance(state, _result, {:call, _, :bind_held, _}), do: state

  # The member's rules are taken up first, and the edit is made on whatever they leave.
  defp advance(%{held: true} = state, _result, {:call, _, :bind_racing, [key, _incoming]}),
    do: bound_rules(state, key)

  defp advance(state, _result, {:call, _, :bind_racing, [key, incoming]}),
    do: state |> gossiped(incoming) |> bound_rules(key)

  # Every setting the client changed from what it read is its; the rest is the hand
  # edit's, setting by setting, inside `nest` too.
  defp advance(state, _result, {:call, _, :put_over_hand_edit, [hand, client]}) do
    state = accepted(state, nested(state.doc))
    {base, disk, client} = {state.doc, change(state.doc, hand), change(state.doc, client)}

    saved =
      for path <- Enum.uniq(Map.keys(leaves(client)) ++ Map.keys(leaves(base))),
          Map.fetch(leaves(client), path) != Map.fetch(leaves(base), path),
          reduce: disk do
        doc ->
          case Map.fetch(leaves(client), path) do
            {:ok, value} -> put_in(doc, path, value)
            :error -> doc |> pop_in(path) |> elem(1)
          end
      end

    accepted(state, saved)
  end

  defp advance(state, _result, {:call, _, :watch, []}), do: %{state | watching: true}
  defp advance(state, _result, {:call, _, :unwatch, []}), do: %{state | watching: false}
  defp advance(state, _result, {:call, _, :drain, []}), do: %{state | pending: []}

  # Records outlive a restart, unless their file is gone: then the machine learns them
  # from the members again. A document that cannot be read is stood in for by the shared
  # keys' records.
  defp advance(state, _result, {:call, _, :restart, []}) do
    records = if state.exists, do: state.records, else: Map.take(state.records, ["keybindings"])

    doc =
      if state.file == :garbage,
        do:
          for(
            {key, %{"value" => value}} <- Map.take(records, @stamped),
            into: %{},
            do: {key, value}
          ),
        else: current(state.file)

    # The rules file is read afresh, a missing or empty one too.
    %{
      state
      | doc: doc,
        version: 0,
        watching: false,
        clients: 0,
        held: state.file == :garbage,
        records: records
    }
    |> taken_up()
  end

  # The server alone, or its supervisor with the root heir kept: watchers stay kept across
  # the restart, and a watch or unwatch in the gap takes effect before the next run
  # pushes what it read.
  defp advance(state, result, {:call, _, :restart_supervisor, [mode]}),
    do: advance(state, result, {:call, __MODULE__, :crash, [mode]})

  defp advance(state, result, {:call, _, :crash, [mode]}) do
    restarted = advance(state, result, {:call, __MODULE__, :restart, []})
    watching = watching_after_crash(state.watching, mode)

    %{
      restarted
      | watching: watching,
        clients: if(mode == :connect, do: state.clients + 1, else: state.clients),
        pending: if(watching, do: [restarted.doc | state.pending], else: state.pending),
        rules_pending: []
    }
  end

  # Started on a file with nothing to read, which is then removed: a machine starting
  # over, as a deleted file is.
  defp advance(state, _result, {:call, _, :restart_unreadable_then_removed, []}) do
    restarted =
      advance(%{state | file: :garbage, exists: true}, nil, {:call, __MODULE__, :restart, []})

    %{
      restarted
      | doc: %{},
        file: %{},
        exists: false,
        held: false,
        version: 1,
        records: Map.take(restarted.records, ["keybindings"])
    }
  end

  defp advance(state, _result, {:call, _, :thread_ran, [agent, row?]}),
    do: %{state | ran: Map.update(state.ran, agent, row?, &(&1 or row?))}

  # Each half is saved by itself, or not at all: a save that is refused changes nothing.
  defp advance(state, _result, {:call, _, :carry_over, [how]}) do
    refused? = state.file == :garbage or how == :unwritable
    state = carried(state, per_project(state.doc), refused?)

    if state.kept or how == :no_store do
      state
    else
      used = grok_kept(state.doc, state.ran["grok"] == true)
      done? = used == state.doc or not refused?
      every_row? = Enum.all?(state.ran, fn {_agent, row?} -> row? end)

      %{
        carried(state, used, refused?)
        | kept: done? and every_row? and how != :killed
      }
    end
  end

  defp advance(state, _result, _call), do: state

  defp on_disk({:garbage, _text}), do: :garbage
  defp on_disk(file), do: file

  # What the server makes of keybindings.json changed by hand since it last looked. One found
  # empty, gone or no list can be an editor halfway through a save: it is taken up at the
  # second check in a row that finds it so, and a member's records arriving wait for that.
  defp followed(%{rules_file: file, taken: file} = state, _by), do: %{state | doubted: nil}

  defp followed(%{rules_file: file} = state, by)
       when file in [:garbage, :blank, :missing] and (by == :merge or state.doubted != file),
       do: if(by == :merge, do: state, else: %{state | doubted: file})

  defp followed(state, _by), do: state |> taken_up() |> announced(rules_of(state.taken))

  # A file that cannot be used means no rules, and its record stays; one that is gone is a
  # machine starting over, which forgets its record; any other is stamped where it says
  # something else.
  defp taken_up(%{rules_file: file} = state) do
    records =
      case file do
        :garbage -> state.records
        :missing -> Map.delete(state.records, "keybindings")
        _ -> stamp(state.records, rules_value(rules_of(file)), ["keybindings"])
      end

    %{state | taken: file, doubted: nil, records: records}
  end

  # The watcher's mail once the rules it `had` are others.
  defp announced(%{watching: false} = state, _had), do: state

  defp announced(state, had) do
    rules = rules_of(state.taken)
    if rules == had, do: state, else: %{state | rules_pending: [rules | state.rules_pending]}
  end

  defp rules_value([]), do: %{}
  defp rules_value(rules), do: %{"keybindings" => rules}

  defp carried(state, doc, refused?),
    do: if(doc == state.doc or refused?, do: state, else: accepted(state, doc))

  # A version that has the overrides wrote the older map only to repeat them.
  defp per_project(%{"projectSettingsFolded" => _} = doc), do: doc

  defp per_project(%{"projectAutoPullOverrides" => pulls} = doc) when pulls != %{} do
    entries =
      for {project, on} <- pulls, reduce: overrides(doc) do
        entries ->
          entry = Map.merge(%{"defaultAutoPull" => on}, entries[project] || %{})
          Map.put(entries, project, entry)
      end

    doc |> Map.delete("projectAutoPullOverrides") |> Map.put("projectSettingsOverrides", entries)
  end

  defp per_project(doc), do: doc

  defp grok_kept(doc, used?) do
    providers = if is_map(doc["providers"]), do: doc["providers"], else: %{}
    grok = providers["grok"] || %{}

    if used? and not Map.has_key?(grok, "enabled"),
      do: Map.put(doc, "providers", Map.put(providers, "grok", Map.put(grok, "enabled", true))),
      else: doc
  end

  defp current(%{"responseStreamingMode" => "token"} = doc),
    do: %{doc | "responseStreamingMode" => "paragraph"}

  defp current(doc), do: doc

  defp overrides(doc) do
    case doc["projectSettingsOverrides"] do
      %{} = entries -> entries
      _ -> %{}
    end
  end

  defp knows?(:all, _key), do: true
  defp knows?(knows, key), do: key == @first_override or key in knows

  # A member's records taken up: the newer ones win, the document takes their keys,
  # and the rules file their rules, unless it holds something the user has to repair or was
  # just emptied: then the member's rules wait for its next gossip.
  defp gossiped(state, incoming) do
    state = followed(state, :merge)

    # No rules arrive as an unset, as this MC records them.
    incoming =
      Map.new(incoming, fn
        {"keybindings", %{"value" => []} = record} ->
          {"keybindings", Map.delete(record, "value")}

        {"responseStreamingMode", %{"value" => "token"} = record} ->
          {"responseStreamingMode", %{record | "value" => "paragraph"}}

        other ->
          other
      end)

    incoming =
      if state.rules_file == :garbage or state.rules_file != state.taken,
        do: Map.delete(incoming, "keybindings"),
        else: incoming

    records =
      Map.merge(state.records, incoming, fn _key, ours, theirs ->
        if order(theirs) > order(ours), do: theirs, else: ours
      end)

    doc =
      Enum.reduce(Map.take(records, @stamped), state.doc, fn
        {key, %{"value" => value}}, doc -> Map.put(doc, key, value)
        {key, _reset}, doc -> Map.delete(doc, key)
      end)

    rules = (records["keybindings"] || %{})["value"] || []

    state =
      if records["keybindings"] == state.records["keybindings"] or
           rules == rules_of(state.rules_file),
         do: state,
         else: written(state, placed(entries(state.rules_file), rules))

    state = %{state | records: records}
    if doc == state.doc, do: state, else: accepted(state, doc)
  end

  defp bound_rules(state, key), do: changed(state, &bound(&1, key))

  # A client's change to the rules, made on what the file holds now. A file that is no list
  # takes none.
  defp changed(%{rules_file: :garbage} = state, _fun), do: state

  defp changed(state, fun) do
    state = written(state, fun.(entries(state.rules_file)))
    rules = rules_value(rules_of(state.rules_file))
    %{state | records: stamp(state.records, rules, ["keybindings"])}
  end

  defp written(state, entries) do
    file = {:list, entries}
    announced(%{state | rules_file: file, taken: file, doubted: nil}, rules_of(state.taken))
  end

  # The environment's model preferences after one change: a favourite is in the list
  # once, where it was first added; a hidden model is in its provider's list once; a
  # device's list is taken only where the document has none, and only if it has items.
  defp preferred(doc, %{"type" => "favorite", "favorite" => on} = change) do
    entry = Map.take(change, ["provider", "model"])
    list = if is_list(doc["favorites"]), do: Enum.filter(doc["favorites"], &is_map/1), else: []

    Map.put(
      doc,
      "favorites",
      if(on and entry not in list,
        do: list ++ [entry],
        else: if(on, do: list, else: list -- [entry])
      )
    )
  end

  defp preferred(doc, %{"type" => "hidden", "provider" => p, "model" => m, "hidden" => on}) do
    provider(doc, p, fn entry ->
      hidden = entry["hiddenModels"] -- [m]
      %{entry | "hiddenModels" => if(on, do: hidden ++ [m], else: hidden)}
    end)
  end

  defp preferred(doc, %{"type" => "order", "provider" => p, "modelOrder" => order}),
    do: provider(doc, p, &%{&1 | "modelOrder" => order})

  defp preferred(doc, %{"type" => "migrate"} = change) do
    for {key, unset?, empty} <- [
          {"favorites", &(not is_list(&1)), []},
          {"providerModelPreferences", &(not is_map(&1)), %{}}
        ],
        unset?.(doc[key]) and change[key] not in [nil, empty],
        reduce: doc,
        do: (doc -> Map.put(doc, key, change[key]))
  end

  defp provider(doc, p, fun) do
    all =
      if is_map(doc["providerModelPreferences"]), do: doc["providerModelPreferences"], else: %{}

    entry =
      for key <- ["hiddenModels", "modelOrder"],
          not is_list(all[p][key]),
          reduce: all[p] || %{},
          do: (entry -> Map.put(entry, key, []))

    Map.put(doc, "providerModelPreferences", Map.put(all, p, fun.(entry)))
  end

  # A device's list that is there but is not a list is refused, and nothing changes.
  defp refused?(%{"type" => "migrate"} = change) do
    preferences =
      if is_map(change["providerModelPreferences"]),
        do: change["providerModelPreferences"],
        else: %{}

    not (is_nil(change["favorites"]) or is_list(change["favorites"])) or
      Enum.any?(preferences, fn {_p, entry} ->
        Enum.any?(entry, fn {_key, list} -> not is_list(list) end)
      end)
  end

  defp refused?(_change), do: false

  # A change that was accepted: the document, the file, the version, the watcher's mail,
  # and a stamp on every shared key whose value is not the one its record holds.
  defp accepted(state, doc) do
    doc = current(doc)

    %{
      state
      | doc: doc,
        file: doc,
        exists: true,
        held: false,
        version: state.version + 1,
        pending: if(state.watching, do: [doc | state.pending], else: state.pending),
        records: stamp(state.records, doc, @stamped)
    }
  end

  # A document with `nest`'s two objects, which the edits work inside.
  defp nested(%{"nest" => %{"p" => %{}, "q" => %{}}} = doc), do: doc
  defp nested(doc), do: Map.put(doc, "nest", %{"p" => %{}, "q" => %{}})

  defp change(doc, edits) do
    Enum.reduce(edits, doc, fn
      {path, :delete}, doc -> doc |> pop_in(path) |> elem(1)
      {path, value}, doc -> put_in(doc, path, value)
    end)
  end

  # Each setting by its path: the top-level ones, and those inside `nest`'s objects.
  defp leaves(doc) do
    for {key, value} <- doc, reduce: %{} do
      acc when key == "nest" ->
        for {object, settings} <- value,
            {name, v} <- settings,
            into: acc,
            do: {[key, object, name], v}

      acc ->
        Map.put(acc, [key], value)
    end
  end

  defp stamp(records, values, units) do
    # After the latest time held when that is a member's clock running ahead.
    at =
      case for(%{"at" => at} when is_integer(at) and at >= @future <- Map.values(records), do: at) do
        [] -> :local
        ahead -> Enum.max(ahead) + 1
      end

    Enum.reduce(units, records, fn key, acc ->
      held = Map.fetch(acc[key] || %{}, "value")

      case Map.fetch(values, key) do
        ^held -> acc
        {:ok, value} -> Map.put(acc, key, %{"at" => at, "by" => @own, "value" => value})
        :error -> Map.put(acc, key, %{"at" => at, "by" => @own})
      end
    end)
  end

  # A clock behind this MC's, this MC's, a clock ahead; then the writer; then the rest.
  defp order(%{"at" => :local} = record), do: {1, 0, record["by"], record}
  defp order(%{"at" => at} = record) when at >= @future, do: {2, at, record["by"], record}
  defp order(%{"at" => at} = record), do: {0, at, record["by"], record}

  def postcondition(%{file: :garbage}, {:call, _, op, _}, result)
      when op in [:put_retry, :put_queued_before_upgrade, :merge, :drop, :model_change],
      do: match?({:error, _}, result)

  def postcondition(state, {:call, _, op, _}, result)
      when op in [:put_retry, :put_queued_before_upgrade],
      do: result == {:ok, state.version + 1}

  # Added only while the id was free; told it is taken otherwise.
  def postcondition(state, {:call, _, :add_instance, [id, _]}, result),
    do:
      result ==
        if(Map.has_key?(instances(state.doc), id), do: :taken, else: {:ok, state.version + 1})

  # Both labels name `codex_work`; a taken one is numbered past.
  def postcondition(state, {:call, _, :add_labelled, _}, result),
    do: result == {:ok, labelled_id(state.doc), state.version + 1}

  def postcondition(state, {:call, _, :put_over_hand_edit, _}, result),
    do: result == {:ok, state.version + 2}

  def postcondition(state, {:call, _, op, _}, result)
      when op in [:merge, :drop, :put_on_read, :put_by_client, :put_secret],
      do: result == {:ok, state.version + 1}

  def postcondition(_state, {:call, _, :put_secret_unwritable, _}, result),
    do: match?({:error, %{"_tag" => "ServerSettingsError"}}, result)

  # The password the document redacts is the last one saved.
  def postcondition(state, {:call, _, :secret, _}, result),
    do: result == if(password(state.doc) == nil, do: nil, else: state.secret)

  def postcondition(state, {:call, _, :model_change, [change]}, result) do
    if refused?(change),
      do: match?({:error, _}, result),
      else: result == {:ok, state.version + 1}
  end

  # Options a client cannot read, or more than eight, are refused and nothing changes.
  def postcondition(state, {:call, _, :put_snooze_options, [options]}, result) do
    if snooze_options_kept?(options),
      do: result == {:ok, state.version + 1},
      else: match?({:error, %{"_tag" => "ServerSettingsError"}}, result)
  end

  def postcondition(_state, {:call, _, :put_provider_changed, _}, result),
    do: match?({:error, %{"_tag" => "ServerSettingsError"}}, result)

  # However many providers change at once, a watcher is told once.
  def postcondition(_state, {:call, _, :providers_burst, _}, result), do: result == 1

  def postcondition(_state, {:call, _, :put_stale, _}, result),
    do: result == {:error, :stale}

  def postcondition(_state, {:call, _, :put_invalid, _}, result),
    do: match?({:error, %{"_tag" => "ServerSettingsError"}}, result)

  # The server survives a function that raises, and keeps the document as it was.
  def postcondition(_state, {:call, _, :update_raises, _}, result),
    do: match?({:error, _}, result)

  # A rules file that is no list takes no change, whoever makes it.
  def postcondition(%{rules_file: :garbage}, {:call, _, op, _}, result)
      when op in [:bind, :unbind, :bind_held],
      do: match?({:error, _}, result)

  def postcondition(state, {:call, _, op, [key | _]}, {:ok, %{"rules" => rules}})
      when op in [:bind, :unbind] do
    change = if op == :bind, do: &bound/2, else: &unbound/2
    rules == state.rules_file |> entries() |> change.(key) |> rules_in()
  end

  def postcondition(state, {:call, _, :bind_racing, [key, incoming]}, result) do
    state = if state.held, do: state, else: gossiped(state, incoming)

    case entries(state.rules_file) do
      nil ->
        match?({:error, _}, result)

      entries ->
        match?({:ok, _}, result) and elem(result, 1)["rules"] == rules_in(bound(entries, key))
    end
  end

  def postcondition(_state, {:call, _, :bind_held, [_key, holds]}, result),
    do: if(holds <= 20, do: match?({:ok, _}, result), else: match?({:error, _}, result))

  # Likewise a rules file it cannot write, and keeps the rules and their record.
  def postcondition(_state, {:call, _, :bind_unwritable, _}, result),
    do: match?({:error, _}, result)

  # `settings/0` reads the table a second time, and so does `hal_c2_subagents?/0`, so a
  # racing writer can land in between.
  def postcondition(
        state,
        {:call, _, :read, _},
        {{doc, version}, via_settings, alive?, hal_c2_subagents?, unreadable?}
      ) do
    alive? and doc == state.doc and version == state.version and
      (state.parallel or
         (via_settings == state.doc and
            hal_c2_subagents? == (state.doc["nativeSubagents"] == "hal-c2") and
            unreadable? == state.held))
  end

  def postcondition(state, {:call, _, :saved, _}, result) do
    case state.file do
      :garbage -> match?({:error, _}, result)
      file -> result == {:ok, current(file)}
    end
  end

  # The rules a client is given and what it is told is wrong with the file, as the server last
  # took it up, and the file.
  def postcondition(state, {:call, _, :rules, _}, {config, file}),
    do: given?(state, config) and file == state.rules_file

  def postcondition(state, {:call, _, :connect, _}, config), do: given?(state, config)

  # Left alone for two checks, the file is what every client goes by, whenever it connected.
  def postcondition(state, {:call, _, :settle, _}, held),
    do: held == List.duplicate(rules_of(state.rules_file), state.clients)

  def postcondition(state, {:call, _, :drain_rules, _}, result),
    do: result == Enum.reverse(state.rules_pending)

  def postcondition(state, {:call, _, :drain, _}, result),
    do: result == Enum.reverse(state.pending)

  def postcondition(state, {:call, _, :records, _}, result), do: recorded?(result, state)

  # What a check made of the rules file: the watcher's mail, and the record.
  def postcondition(state, {:call, _, :look, _}, {told, records}) do
    state = followed(state, :check)
    told == Enum.reverse(state.rules_pending) and recorded?(records, state)
  end

  # What a member's records leave in the rules file.
  def postcondition(%{held: true} = state, {:call, _, :gossip, _}, file),
    do: file == state.rules_file

  def postcondition(state, {:call, _, :gossip, [incoming]}, file),
    do: file == gossiped(state, incoming).rules_file

  # What a merge leaves of a rules file saved while it was made, its record, and nothing
  # beside the files it wrote.
  def postcondition(state, {:call, _, :gossip_edited_meanwhile, _} = call, result) do
    {made?, file, records, staged} = result
    state = advance(state, result, call)
    made? and file == state.rules_file and recorded?(records, state) and staged == []
  end

  # In the gap readers read the settings and rules last published. The rules a restart
  # sends: once to a watcher it kept (or added while down), and nothing else.
  def postcondition(state, {:call, _, restart, [mode]}, {gap, rules})
      when restart in [:crash, :restart_supervisor] do
    {settings, config} = gap

    settings == {:ok, {state.doc, state.version}} and given?(state, config) and
      rules ==
        if(watching_after_crash(state.watching, mode),
          do: [rules_of(state.rules_file)],
          else: []
        )
  end

  # A merge that failed on the rules wrote nothing beside the settings, so a file the
  # user had there stays; one whose rules were unchanged staged the settings over it.
  def postcondition(state, {:call, _, :gossip_unwritable, [file, incoming]}, {result, kept?}) do
    state = if state.held, do: state, else: followed(state, :merge)

    result == :ok and
      (kept? or
         (file == "keybindings.json" and not state.held and
            gossiped(state, incoming).rules_file == state.rules_file))
  end

  # The link is still there, and the file it leads to holds what the model says.
  def postcondition(state, {:call, _, :link_intact, _}, result),
    do: result == {true, state.file}

  def postcondition(state, {:call, _, :rules_link_intact, _}, result),
    do: result == {true, state.rules_file}

  def postcondition(_state, _call, result), do: result in [:ok, true]

  defp given?(state, config) do
    config.rules == rules_of(state.taken) and
      Enum.map(config.issues, &{&1["kind"], &1["index"]}) == issues_of(state.taken)
  end

  # A local stamp is this MC's clock: only its writer and value are known.
  defp recorded?(records, state) do
    Map.keys(records) == Map.keys(state.records) and
      Enum.all?(state.records, fn
        {key, %{"at" => :local} = record} ->
          %{"at" => at, "by" => by} = records[key]

          is_integer(at) and at < @future and by == @own and
            Map.fetch(records[key], "value") == Map.fetch(record, "value")

        {key, record} ->
          records[key] == record
      end)
  end

  defp watching_after_crash(watching, mode) when mode in [:keep, :connect], do: watching
  defp watching_after_crash(_watching, :watch), do: true
  defp watching_after_crash(_watching, :unwatch), do: false

  # --- system under test --------------------------------------------------------

  # What a client does: validate, then put with the version it read.
  defp write(doc, version),
    do: HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => doc, "version" => version})

  # A writer that reads the version and writes, again if another writer got in between.
  def put_retry(doc) do
    {_, version} = Settings.get()

    case write(doc, version) do
      {:ok, %{"version" => version}} -> {:ok, version}
      {:error, %{"_tag" => "StaleSettings"}} -> put_retry(doc)
      {:error, %{"_tag" => "ServerSettingsError"}} = refused -> refused
    end
  end

  # A client's Settings saving the snooze options into the document it read.
  def put_snooze_options(options) do
    {doc, _version} = Settings.get()
    put_retry(with_snooze_options(doc, options))
  end

  # An add under the id the user confirmed: refused when the document has it, else
  # added at the version read; a stale write reads and checks again.
  def add_instance(id, name) do
    case HalC2.ProviderInstanceIds.add(
           %{"driver" => "codex", "instanceId" => id, "label" => name},
           fn -> [] end
         ) do
      {:ok, %{"instanceId" => ^id, "version" => version}} -> {:ok, version}
      {:error, %{"message" => "An instance named '" <> _}} -> :taken
      {:error, _} = refused -> refused
    end
  end

  # An add by label alone: the MC derives the id.
  def add_labelled(label) do
    case HalC2.ProviderInstanceIds.add(%{"driver" => "codex", "label" => label}, fn -> [] end) do
      {:ok, %{"instanceId" => id, "version" => version}} -> {:ok, id, version}
      {:error, _} = refused -> refused
    end
  end

  # The first of codex_work, codex_work_2, ... the document does not hold.
  defp labelled_id(doc) do
    ["codex_work" | Enum.map(2..100, &"codex_work_#{&1}")]
    |> Enum.find(&(not Map.has_key?(instances(doc), &1)))
  end

  defp instances(doc) do
    case doc["providerInstances"] do
      %{} = instances -> instances
      _ -> %{}
    end
  end

  defp instance(name),
    do: %{"driver" => "codex", "enabled" => true, "displayName" => String.trim(name)}

  # The same writer, as the release before writers were named sent it, still queued when
  # an in-place upgrade loads this one.
  def put_queued_before_upgrade(doc) do
    {_, version} = Settings.get()

    case GenServer.call(Settings, {:put, doc, version}) do
      {:ok, version} -> {:ok, version}
      {:error, :stale} -> put_queued_before_upgrade(doc)
      {:error, %{"_tag" => "ServerSettingsError"}} = refused -> refused
    end
  end

  def put_stale(version, doc) do
    case write(doc, version) do
      {:error, %{"_tag" => "StaleSettings"}} -> {:error, :stale}
      other -> other
    end
  end

  # A provider variable name no shell accepts.
  def put_invalid(doc) do
    {_, version} = Settings.get()

    bad = %{
      "providerInstances" => %{
        "p" => %{
          "environment" => [%{"name" => Enum.random(["1x", "a b", "a-b"]), "value" => "v"}]
        }
      }
    }

    write(Map.merge(doc, bad), version)
  end

  def merge(patch), do: Settings.update(&Map.merge(&1, patch))

  # A client's model picker: one change, applied by the MC on the document it holds.
  # What it changed is lists in the document after it (racing changes only heal them).
  def model_change(change) do
    case HalC2.Rpc.handle("hal-c2.updateModelPreferences", %{"changes" => [change]}) do
      {:ok, %{"version" => version}} ->
        {doc, _version} = Settings.get()
        if lists?(doc, change), do: {:ok, version}, else: {:not_lists, doc}

      other ->
        other
    end
  end

  defp lists?(doc, %{"type" => "favorite"}), do: is_list(doc["favorites"])

  defp lists?(doc, %{"type" => type, "provider" => p}) when type in ["hidden", "order"] do
    entry = doc["providerModelPreferences"][p]
    is_list(entry["hiddenModels"]) and is_list(entry["modelOrder"])
  end

  defp lists?(_doc, _migrate), do: true

  # A client's save of the document it read with `patch` over it: a provider
  # value held from before its manifest's pattern (`@legacy_provider`) is
  # kept, never a reason to refuse the rest.
  def put_on_read(patch) do
    {base, version} = Settings.get()

    case write(Map.merge(base, patch), version) do
      {:ok, %{"version" => version}} -> {:ok, version}
      other -> other
    end
  end

  # A client's save of the overrides its user edited. One that `knows` only some decodes
  # what it reads: the others, and a project's entry left empty, are not in its write.
  def put_by_client(knows, edits) do
    {:ok, %{"settings" => read, "version" => version}} =
      HalC2.Rpc.handle("hal-c2.readSettings", %{})

    # What the MC fills in for the client is not this model's.
    read = Map.drop(read, ~w(idleCompaction compactIdleThreads))

    entries =
      for {id, entry} <- read["projectSettingsOverrides"], into: %{} do
        {id, Map.filter(entry, fn {key, _value} -> knows?(knows, key) end)}
      end

    entries =
      for {project, key, value} <- edits, knows?(knows, key), reduce: entries do
        entries ->
          entry = entries[project] || %{}
          entry = if value == :reset, do: Map.delete(entry, key), else: Map.put(entry, key, value)
          Map.put(entries, project, entry)
      end

    entries = Map.reject(entries, fn {_project, entry} -> entry == %{} end)

    case write(Map.put(read, "projectSettingsOverrides", entries), version) do
      {:ok, %{"version" => version}} -> {:ok, version}
      other -> other
    end
  end

  # A client's save of an OpenCode server password, which goes to the secret store.
  def put_secret(value),
    do: put_on_read(%{"providers" => %{"opencode" => %{"serverPassword" => value}}})

  # The same when settings.json, or the secret, cannot be written: a directory is where
  # the MC stages it.
  def put_secret_unwritable(which, value) do
    tmp = if which == :settings, do: tmp_beside("settings.json"), else: password_path() <> ".tmp"
    File.mkdir_p!(tmp)
    # A value no save stored, so there is always one to write.
    put_secret(value <> "-refused")
  after
    File.rm_rf!(tmp_beside("settings.json"))
    File.rm_rf!(password_path() <> ".tmp")
  end

  def secret,
    do:
      HalC2.ProviderSecrets.server_password(
        {:provider, "opencode"},
        password(Settings.settings())
      )

  # A thread that ran on `agent`, whose sidebar row says so, or is not stored yet.
  def thread_ran(agent, row?) do
    id = "t-" <> agent
    {:ok, seq} = HalC2.Store.append([{:thread, id, [{"thread", id, %{"s" => %{"id" => id}}}]}])
    row = %{"id" => id, "providerInstanceHistory" => [agent]}
    if row?, do: HalC2.Store.put_shell(id, seq, {"thread", row}), else: :ok
  end

  # The step the MC starts with, killed before it is marked done, with a settings.json
  # that cannot be written, or without a store to read.
  def carry_over(how) do
    kept = "settings:used-providers-kept"
    marked? = HalC2.Store.meta(HalC2.Store.path(), kept) != nil
    if how == :unwritable, do: File.mkdir_p!(tmp_beside("settings.json"))
    if how == :no_store, do: HalC2.Prop.stop_service(HalC2.Store)
    {result, _log} = ExUnit.CaptureLog.with_log(&HalC2.Settings.CarryOver.run/0)
    if how == :no_store, do: HalC2.Prop.start_service(HalC2.Store)
    if how == :killed and not marked?, do: HalC2.Store.delete_meta(kept)
    result
  after
    File.rm_rf!(tmp_beside("settings.json"))
  end

  defp password(doc) do
    with %{"opencode" => %{"serverPassword" => password}} <- doc["providers"],
         do: password,
         else: (_ -> nil)
  end

  defp password_path do
    name = "server-password-#{Base.url_encode64("provider-opencode", padding: false)}.bin"
    Path.join([HalC2.Paths.data_dir(), "secrets", name])
  end

  # A save that changes Claude's auto-compact window to one its pattern refuses.
  def put_provider_changed do
    {base, version} = Settings.get()
    write(put_in(base, [Access.key("providers", %{}), "claudeAgent"], @changed_provider), version)
  end

  def drop(keys), do: Settings.update(&Map.drop(&1, keys))

  def update_raises do
    Settings.update(fn _ -> raise "boom" end)
  catch
    :exit, reason -> {:exit, reason}
  end

  def read do
    server = Process.whereis(Settings)

    {Settings.get(), Settings.settings(), is_pid(server) and Process.alive?(server),
     Settings.hal_c2_subagents?(), Settings.unreadable?()}
  end

  def saved, do: Settings.saved()

  # The file moves into a dotfiles folder and settings.json becomes a link to it: by
  # its full path, or climbing out of another link (`hop/../settings.json`, `hop` leading
  # to a folder inside dotfiles), which the system reads as dotfiles/settings.json, not
  # as the settings.json the link itself is.
  def link_settings(how), do: link("settings.json", how)

  # The same for keybindings.json, which an edit and a member's rules both write.
  def link_rules(how), do: link("keybindings.json", how)

  defp link(file, how) do
    config = HalC2.Paths.config_dir()
    path = Path.join(config, file)
    target = Path.join([config, "dotfiles", file])
    File.mkdir_p!(Path.join([config, "dotfiles", "sub"]))
    File.rename!(path, target)

    case how do
      :direct ->
        File.ln_s!(target, path)

      :climbing ->
        File.rm(Path.join(config, "hop"))
        File.ln_s!("dotfiles/sub", Path.join(config, "hop"))
        File.ln_s!("hop/../" <> file, path)
    end

    :ok
  end

  def link_intact do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")

    link? = match?({:ok, %{type: :symlink}}, File.lstat(path))

    file =
      with {:ok, text} <- File.read(path),
           {:ok, %{} = doc} <- JSON.decode(text) do
        doc
      else
        _ -> :garbage
      end

    {link?, file}
  end

  def rules_link_intact do
    link? = match?({:ok, %{type: :symlink}}, File.lstat(HalC2.Keybindings.path()))
    {link?, rules_on_disk()}
  end

  defp rules_on_disk do
    case File.read(HalC2.Keybindings.path()) do
      {:error, :enoent} ->
        :missing

      {:ok, ""} ->
        :blank

      {:ok, text} ->
        with({:ok, [_ | _] = list} <- JSON.decode(text), do: {:list, list}) |> listed()
    end
  end

  defp listed({:list, _} = list), do: list
  defp listed({:ok, []}), do: {:list, []}
  defp listed(_), do: :garbage

  # The user's editor: over the file in place, or a new file put over it. Nothing looks yet.
  def edit_rules(:missing, _in_place?) do
    File.rm(HalC2.Keybindings.path())
    :ok
  end

  def edit_rules(file, in_place?), do: write_file(text(file), in_place?, "keybindings.json")

  defp text({:list, entries}), do: JSON.encode!(entries)
  defp text({:garbage, text}), do: text
  defp text(:blank), do: ""

  # A client joins, and answers with the config it was given.
  def connect do
    {:ok, client} = Client.start_link([])
    Process.put(:clients, [client | Process.get(:clients, [])])
    GenServer.call(client, :given)
  end

  defp disconnect_all,
    do: for(client <- Process.put(:clients, []) || [], do: GenServer.stop(client))

  # The rules each client goes by once the file was left alone for two checks.
  def settle do
    check()
    check()

    for client <- Process.get(:clients, []), do: GenServer.call(client, :rules)
  end

  # The MC's own look at its files, what it told of the rules, and its records after.
  def look do
    :ok = check()
    {rules_sent(), Settings.shared_records()}
  end

  def drain_rules, do: rules_sent()

  # What `mix hal_c2.theme` does beside a live MC, replacing the file atomically, or
  # an editor that writes over it in place.
  def external_edit(doc, in_place?) do
    write_file(JSON.encode!(doc), in_place?)
    check()
  end

  # A save making sure `nest` holds its objects, then a hand edit the file check has not
  # read, then a client's save of the document it read before the edit.
  def put_over_hand_edit(hand, client) do
    {:ok, _} = Settings.update(&nested/1)
    {base, version} = Settings.get()
    write_file(JSON.encode!(change(base, hand)), false)

    case write(change(base, client), version) do
      {:ok, %{"version" => version}} -> {:ok, version}
      other -> other
    end
  end

  def external_garbage(text) do
    write_file(text, false)
    check()
  end

  defp write_file(text, in_place?, name \\ "settings.json") do
    path = Path.join(HalC2.Paths.config_dir(), name)
    File.mkdir_p!(Path.dirname(path))

    if in_place? do
      File.write!(path, text)
    else
      File.write!(path <> ".ext", text)
      File.rename!(path <> ".ext", path)
    end
  end

  # The file check, run now and waited for: a call after it is handled after it.
  defp check do
    send(Settings, :check)
    :sys.get_state(Settings)
    :ok
  end

  def watch, do: Settings.watch(self())

  def unwatch do
    Settings.unwatch(self())
    :sys.get_state(Settings)
    :ok
  end

  # `n` providers change while the server is busy, so their notices wait together;
  # the tellings the watcher gets, counted once the server has sent them all.
  def providers_burst(n) do
    :ok = :sys.suspend(Settings)
    for _ <- 1..n, do: Settings.notify_providers()
    :ok = :sys.resume(Settings)

    receive do
      {:hal_c2_providers_changed, _node} ->
        :sys.get_state(Settings)
        1 + providers_told()
    after
      10_000 -> 0
    end
  end

  defp providers_told do
    receive do
      {:hal_c2_providers_changed, _node} -> 1 + providers_told()
    after
      0 -> 0
    end
  end

  def drain, do: drain([])

  defp drain(acc) do
    receive do
      {:hal_c2_settings, _node, settings} -> drain([settings | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The MC stopping and starting: the root heir goes too, and the tables with it.
  def restart do
    disconnect_all()
    HalC2.Prop.restart_service(Settings, &restart_root_heir/0)
  end

  defp restart_root_heir, do: HalC2.Prop.restart_service(HalC2.Heir)

  # Stops the server under its heir's supervisor, optionally watching or unwatching in
  # the gap, and returns what a reader read in the gap and the keybinding rules a watcher
  # was sent once the next run started.
  def crash(mode) do
    restart_settings(
      fn -> :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings) end,
      fn -> {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings) end,
      mode
    )
  end

  # The same for a restart of `HalC2.Settings.Supervisor` with its heir (Settings over its
  # restart limit, or that heir exiting), as the application's supervisor restarts it.
  def restart_supervisor(mode) do
    restart_settings(
      fn -> HalC2.Prop.stop_service(Settings) end,
      fn -> HalC2.Prop.start_service(Settings) end,
      mode
    )
  end

  defp restart_settings(stop, start, mode) do
    rules_sent()
    stop.()
    gap = {Settings.try_get(), HalC2.Keybindings.config()}

    case mode do
      :keep -> :ok
      :watch -> :ok = Settings.watch(self())
      :unwatch -> :ok = Settings.unwatch(self())
      :connect -> connect()
    end

    start.()
    :sys.get_state(Settings)
    {gap, rules_sent()}
  end

  defp rules_sent(acc \\ []) do
    receive do
      {:hal_c2_keybindings, _node, rules} -> rules_sent([rules | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A directory at settings.json reads as an error with no bytes to stamp.
  def restart_unreadable_then_removed do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.rm_rf!(path)
    File.mkdir_p!(path)
    restart()
    held? = Settings.unreadable?()
    File.rmdir!(path)
    check()
    held? and not Settings.unreadable?()
  end

  # What `HalC2.Cluster` hands on from a member, waited for.
  def gossip(records) do
    :ok = merge_shared(records)
    rules_on_disk()
  end

  defp merge_shared(records) do
    Settings.merge_shared(records)
    :sys.get_state(Settings)
    :ok
  end

  # A member's records arriving when one of the files a merge writes cannot be written:
  # `<file>.hal-c2.tmp` is a directory. When that is the rules, which are staged first, a file
  # of the user's already beside the settings (a dotfiles folder's) is there too, and
  # says whether the failed merge left it: it never staged the settings over it.
  def gossip_unwritable(file, records) do
    tmp = tmp_beside(file)
    File.mkdir_p!(tmp)
    theirs = if file == "keybindings.json", do: tmp_beside("settings.json")
    if theirs, do: File.write!(theirs, "the user's")
    {result, _log} = ExUnit.CaptureLog.with_log(fn -> merge_shared(records) end)
    {result, theirs == nil or File.read(theirs) == {:ok, "the user's"}}
  after
    File.rm_rf!(tmp_beside(file))
    if file == "keybindings.json", do: File.rm(tmp_beside("settings.json"))
  end

  # A member's records arriving, and the user's editor saving keybindings.json in place right
  # after the merge has read it.
  def gossip_edited_meanwhile(records, file) do
    path = HalC2.Keybindings.path()
    File.mkdir_p!(Path.dirname(path))
    edit = AfterRead.write(Process.whereis(Settings), path, text(file))
    {:ok, _log} = ExUnit.CaptureLog.with_log(fn -> merge_shared(records) end)
    made? = AfterRead.made?(edit)

    staged =
      for file <- ["keybindings.json", "settings.json", "settings-shared.json"],
          File.exists?(tmp_beside(file)),
          do: file

    {made?, rules_on_disk(), Settings.shared_records(), staged}
  end

  # A save writes beside the file it replaces, and settings.json may be a link to another.
  defp tmp_beside(file),
    do: HalC2.Paths.canonical(Path.join(HalC2.Paths.config_dir(), file), 40) <> ".hal-c2.tmp"

  def records, do: Settings.shared_records()

  def bind(key), do: HalC2.Keybindings.upsert(rule(key))
  def unbind(key), do: HalC2.Keybindings.remove(rule(key))

  # A member's rules reach the server just ahead of a client's edit.
  def bind_racing(key, incoming) do
    :ok = :sys.suspend(Settings)
    Settings.merge_shared(incoming)
    edit = Task.async(fn -> HalC2.Keybindings.upsert(rule(key)) end)
    :ok = :sys.resume(Settings)
    Task.await(edit)
  end

  # A client's edit when the rules cannot be written: `<path>.hal-c2.tmp` is a directory,
  # beside where a link leads.
  def bind_unwritable(key) do
    File.mkdir_p!(tmp_beside("keybindings.json"))
    HalC2.Keybindings.upsert(rule(key))
  after
    File.rm_rf!(tmp_beside("keybindings.json"))
  end

  # A client's edit while a program holds keybindings.json on a stand-in Windows host: its
  # rename fails `holds` times, with no wait between tries.
  def bind_held(key, holds) do
    left = :counters.new(1, [])
    :counters.put(left, 1, holds)
    Application.put_env(:hal_c2, :os_type, {:win32, :nt})
    Application.put_env(:hal_c2, :hold_wait_ms, 0)

    Application.put_env(:hal_c2, :file_rename, fn tmp, path ->
      if :counters.get(left, 1) > 0 do
        :counters.add(left, 1, -1)
        {:error, :ebusy}
      else
        File.rename(tmp, path)
      end
    end)

    HalC2.Keybindings.upsert(rule(key))
  after
    for key <- [:os_type, :hold_wait_ms, :file_rename], do: Application.delete_env(:hal_c2, key)
  end

  def rules, do: {HalC2.Keybindings.config(), rules_on_disk()}

  defmodule Parallel do
    @moduledoc false
    # The same model with the commands that race: no restarts, no mailbox.
    alias HalC2.SettingsPropTest, as: Model

    def initial_state, do: %{Model.initial_state() | parallel: true}

    defdelegate command(state), to: Model
    defdelegate precondition(state, call), to: Model
    defdelegate next_state(state, result, call), to: Model
    defdelegate postcondition(state, call, result), to: Model
  end
end

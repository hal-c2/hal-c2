defmodule HalC2.Steps.Navigation.KeybindingCustomisation do
  @moduledoc """
  Steps for `features/navigation/keybinding-customisation.feature` and the MC's rows of
  `features/navigation/keybinding-settings.feature`. Clients add and
  remove rules with `server.upsertKeybinding` and `server.removeKeybinding`; the
  MC's rules are `HalC2.Keybindings.rules/0` and `<home>/keybindings.json`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  # --- the MC stores custom rules --------------------------------------------------

  step "the MC has no custom keybindings", context do
    assert HalC2.Keybindings.rules() == []
    refute File.exists?(file(context))
    context
  end

  step "a client adds the rule {string} for {string}", %{args: [key, command]} = context do
    add(context, rule(key, command))
  end

  step "a client adds the rule {string} for {string} again", %{args: [key, command]} = context do
    add(context, rule(key, command))
  end

  step "a client adds the rule {string} for {string} replacing the old rule",
       %{args: [key, command]} = context do
    add(context, rule(key, command), %{"replace" => context.rule})
  end

  step "the MC's keybindings include that rule", context do
    assert {:ok, %{"rules" => rules}} = context.reply
    assert context.rule in rules
    assert context.rule in HalC2.Keybindings.rules()
    context
  end

  step "keybindings.json contains that rule", context do
    assert context.rule in JSON.decode!(File.read!(file(context)))
    context
  end

  step "the MC has the rule {string} for {string}", %{args: [key, command]} = context do
    Mc.ensure(HalC2.Settings)
    rule = rule(key, command)
    assert {:ok, _} = HalC2.Keybindings.upsert(rule)
    Map.put(context, :rule, rule)
  end

  step "the MC has exactly one such rule", context do
    assert Enum.count(HalC2.Keybindings.rules(), &(&1 == context.rule)) == 1
    context
  end

  step "the MC's keybindings include {string} for {string}",
       %{args: [key, command]} = context do
    assert rule(key, command) in HalC2.Keybindings.rules()
    context
  end

  step "they no longer include {string} for {string}", %{args: [key, command]} = context do
    refute rule(key, command) in HalC2.Keybindings.rules()
    context
  end

  step "a client removes that rule", context do
    {reply, context} = World.call(context, "server.removeKeybinding", context.rule)
    assert {:ok, _} = reply
    Map.put(context, :reply, reply)
  end

  step "the MC's keybindings no longer include it", context do
    refute context.rule in HalC2.Keybindings.rules()
    refute context.rule in JSON.decode!(File.read!(file(context)))
    context
  end

  step "the MC has {int} custom rules", %{args: [count]} = context do
    rules = for i <- 1..count, do: rule("mod+shift+#{i}", "terminal.new")
    File.write!(file(context), JSON.encode!(rules))
    assert length(HalC2.Keybindings.rules()) == count
    Map.merge(context, %{oldest: hd(rules), rule_count: count})
  end

  step "a client adds one more rule", context do
    add(context, rule("mod+alt+n", "chat.new"))
  end

  step "the MC keeps {int} rules", %{args: [count]} = context do
    rules = HalC2.Keybindings.rules()
    assert length(rules) == count
    assert List.last(rules) == context.rule
    context
  end

  step "the oldest rule is gone", context do
    refute context.oldest in HalC2.Keybindings.rules()
    context
  end

  step "one client adds a keybinding rule", context do
    Mc.ensure(HalC2.Settings)
    context = World.put_client(context, "second", Mc.config(World.client(context, "second")))
    add(context, rule("mod+shift+t", "terminal.new"), %{}, "first")
  end

  step "the other client receives the updated keybindings", context do
    {frame, client} =
      Mc.await(
        World.client(context, "second"),
        &(&1["t"] == "config.keybindings" and context.rule in &1["rules"])
      )

    assert frame["rules"] == HalC2.Keybindings.rules()
    World.put_client(context, "second", client)
  end

  # Whether it was saved is for the scenario to say.
  step "a client adds a keybinding rule", context do
    try_add(context, rule("mod+shift+t", "terminal.new"))
  end

  # Replaced in one step: a new file is renamed over the old one, so the path
  # names a new inode after every write and no partial file is left beside it.
  step "keybindings.json is replaced in one step", context do
    assert {:ok, _} = context.reply
    %{inode: before} = File.stat!(file(context))
    context = add(context, rule("mod+shift+y", "terminal.new"))
    %{inode: after_write} = File.stat!(file(context))

    assert after_write != before
    assert context.rule in JSON.decode!(File.read!(file(context)))

    assert File.ls!(Path.dirname(file(context))) |> Enum.filter(&(&1 =~ "keybindings")) == [
             "keybindings.json"
           ]

    context
  end

  step "keybindings.json contains a rule and a bare string", context do
    rule = rule("mod+j", "terminal.toggle")
    File.write!(file(context), JSON.encode!([rule, "mod+k"]))
    Map.put(context, :rule, rule)
  end

  step "the MC reads the keybindings", context do
    client =
      Mc.sub(World.client(context), 1, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await(client, &(&1["t"] == "config"))

    context
    |> World.put_client(client)
    |> Map.put(:read_rules, frame["config"]["keybindingRules"])
  end

  step "only the rule is returned", context do
    assert context.read_rules == [context.rule]
    context
  end

  step "keybindings.json holds a valid rule and then an entry with no command", context do
    rule = rule("mod+j", "terminal.toggle")
    File.write!(file(context), JSON.encode!([rule, %{"key" => "mod+k"}]))
    Map.put(context, :rule, rule)
  end

  step "a client reads the MC's keybindings", context do
    client =
      Mc.sub(World.client(context), 1, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await(client, &(&1["t"] == "config"))
    context |> World.put_client(client) |> Map.put(:read_config, frame["config"])
  end

  step "the valid rule is returned", context do
    assert context.read_config["keybindingRules"] == [context.rule]
    context
  end

  # Positions count from 0 on the wire, as `ServerConfigIssue` in @hal-c2/contracts has them.
  step "the client is told the second entry is invalid", context do
    assert [%{"kind" => "keybindings.invalid-entry", "index" => 1, "message" => message}] =
             context.read_config["issues"]

    assert message =~ "Entry 2"
    assert message =~ "the command is missing"
    context
  end

  # --- the file edited by hand -------------------------------------------------------

  step "the user saves a new rule into keybindings.json with a text editor", context do
    rule = rule("mod+shift+e", "editor.openFavorite")
    edit_file(context, JSON.encode!([rule]))
    Map.merge(context, %{rule: rule, server: Process.whereis(HalC2.Settings)})
  end

  step "the client receives the updated keybindings without the MC restarting", context do
    {frame, _client} =
      Mc.await(World.client(context, "subscriber"), &(&1["t"] == "config.keybindings"))

    assert frame["rules"] == [context.rule]
    assert Process.whereis(HalC2.Settings) == context.server
    context
  end

  step "keybindings.json has already been loaded by connected clients", context do
    Mc.ensure(HalC2.Settings)
    context = add(context, rule("mod+j", "terminal.toggle"))

    for name <- ["first", "second"], reduce: context do
      context -> World.put_client(context, name, Mc.config(World.client(context, name)))
    end
  end

  # Checked as it is, touched, and written again with other spacing.
  step "the MC revalidates keybindings.json and its resolved rules have not changed", context do
    text = File.read!(file(context))
    edit_file(context, text)
    File.touch!(file(context), 1_000_000_000)
    check()
    edit_file(context, "[\n  " <> JSON.encode!(context.rule) <> "\n]\n")
    assert HalC2.Keybindings.rules() == [context.rule]
    context
  end

  # Whatever the checks sent is on the socket ahead of the answer to a ping.
  step "no redundant keybindings change event is broadcast to clients", context do
    for name <- ["first", "second"] do
      client = WsClient.send_json(World.client(context, name), %{"t" => "ping"})
      {_pong, skipped, _client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 30_000)
      assert Enum.filter(skipped, &(&1["t"] == "config.keybindings")) == []
    end

    context
  end

  # One check finds the file so; the next finds the save done.
  step "the MC finds keybindings.json half written by an editor", context do
    text = File.read!(file(context))
    edit_file(context, binary_part(text, 0, div(byte_size(text), 2)))
    context
  end

  step "it is given the rules the connected clients have, and told of nothing wrong", context do
    assert context.read_config["keybindingRules"] == [context.rule]
    assert context.read_config["issues"] == []
    context
  end

  step "the editor finishes the save with one more rule", context do
    both = [context.rule, rule("mod+shift+e", "editor.openFavorite")]
    edit_file(context, JSON.encode!(both))
    Map.put(context, :both, both)
  end

  step "every client is sent both rules, and nothing before them", context do
    for name <- ["first", "second", "default"], reduce: context do
      context -> sent(context, name, context.both)
    end
  end

  # Left so: two checks in a row find it.
  step "the user leaves keybindings.json as something that is not a list of rules", context do
    text = File.read!(file(context))
    edit_file(context, ~s({"mod+j": "terminal.toggle"}\n))
    check()
    Map.put(context, :text, text)
  end

  step "the connected clients are sent no custom rules", context do
    for name <- ["first", "second"], reduce: context do
      context -> sent(context, name, [])
    end
  end

  step "a client that connects now is given none either, and told the file is malformed",
       context do
    client =
      Mc.sub(World.client(context, "late"), 1, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {%{"config" => config}, client} = Mc.await(client, &(&1["t"] == "config"))
    assert config["keybindingRules"] == []
    assert [%{"kind" => "keybindings.malformed-config", "message" => message}] = config["issues"]
    assert message =~ "keybindings.json is malformed"
    World.put_client(context, "late", client)
  end

  step "the user puts keybindings.json back as it was", context do
    edit_file(context, context.text)
    context
  end

  step "every client is sent the earlier rules again", context do
    for name <- ["first", "second", "late"], reduce: context do
      context -> sent(context, name, [context.rule])
    end
  end

  step "the user binds a command to {string} in keybindings.json", %{args: [key]} = context do
    Mc.ensure(HalC2.Settings)
    client = Mc.config(World.client(context, "subscriber"))
    rule = rule(key, "commandPalette.toggle")
    context = World.put_client(context, "subscriber", client)
    edit_file(context, JSON.encode!([rule]))
    Map.put(context, :rule, rule)
  end

  # To a client connected while it changed, and to one that connects later.
  step "the MC sends the resolved keybindings to a client", context do
    {frame, _client} =
      Mc.await(World.client(context, "subscriber"), &(&1["t"] == "config.keybindings"))

    late =
      Mc.sub(World.client(context, "late"), 1, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {config, late} = Mc.await(late, &(&1["t"] == "config"))

    context
    |> World.put_client("late", late)
    |> Map.merge(%{pushed_rules: frame["rules"], read_config: config["config"]})
  end

  # The MC's half: the key arrives as written, never trimmed, and nothing says to fall back.
  step "the client keeps the {string} binding and does not revert to the default keybindings",
       %{args: [key]} = context do
    kept = [rule(key, "commandPalette.toggle")]
    assert context.pushed_rules == kept
    assert context.read_config["keybindingRules"] == kept
    assert context.read_config["issues"] == []
    context
  end

  # --- a change that cannot be saved ---------------------------------------------------

  step "keybindings.json holds a document that is not a list of rules", context do
    text = ~s({"mod+j": "terminal.toggle", "mod+k": "commandPalette.toggle"}\n)
    File.write!(file(context), text)
    Map.put(context, :text, text)
  end

  step "a client removes a keybinding rule", context do
    Mc.ensure(HalC2.Settings)

    {reply, context} =
      World.call(context, "server.removeKeybinding", rule("mod+j", "terminal.toggle"))

    Map.put(context, :reply, reply)
  end

  step "the MC refuses the change saying the file is malformed", context do
    assert {:error, message, _detail} = context.reply
    assert message =~ "keybindings.json is malformed"
    context
  end

  step "keybindings.json is left exactly as it was", context do
    assert File.read!(file(context)) == context.text
    context
  end

  # The rules are written to `<path>.hal-c2.tmp` first; a directory there refuses them.
  step "keybindings.json cannot be written", context do
    earlier = [rule("mod+j", "terminal.toggle")]
    File.write!(file(context), JSON.encode!(earlier))
    File.mkdir_p!(file(context) <> ".hal-c2.tmp")
    Map.merge(context, %{earlier: earlier, text: JSON.encode!(earlier)})
  end

  step "the client is told the keybindings could not be saved", context do
    assert {:error, message, _detail} = context.reply
    assert message =~ "could not write"
    assert message =~ "keybindings.json"
    context
  end

  step "keybindings.json still holds the earlier rules", context do
    assert File.read!(file(context)) == context.text
    assert HalC2.Keybindings.rules() == context.earlier
    context
  end

  # The settings server is held until both edits wait for it, so neither saw the other's.
  step "both add a different keybinding rule at the same moment", context do
    Mc.ensure(HalC2.Settings)
    server = Process.whereis(HalC2.Settings)

    edits = [
      {"first", 71, rule("mod+shift+t", "terminal.new")},
      {"second", 72, rule("mod+shift+y", "chat.new")}
    ]

    :ok = :sys.suspend(server)
    :erlang.trace(server, true, [:receive])

    context =
      for {name, id, rule} <- edits, reduce: context do
        context ->
          client = World.client(context, name)
          environment = context.mc.environment
          client = Mc.rpc(client, environment, id, "server.upsertKeybinding", rule)
          assert_receive {:trace, ^server, :receive, {:"$gen_call", _, _}}, 30_000
          World.put_client(context, name, client)
      end

    :erlang.trace(server, false, [:receive])
    :ok = :sys.resume(server)

    for {name, id, _rule} <- edits do
      {frame, _client} = Mc.await(World.client(context, name), Mc.reply?(id))
      assert frame["t"] == "rpc.result"
    end

    Map.put(context, :both, for({_name, _id, rule} <- edits, do: rule))
  end

  step "keybindings.json holds both rules", context do
    assert Enum.sort(JSON.decode!(File.read!(file(context)))) == Enum.sort(context.both)
    context
  end

  # --- a program holding the file (Windows) --------------------------------------------

  # The program holds keybindings.json for the first `@held` tries to put a file over it:
  # the rename the save goes through fails as Windows fails it, and does not wait.
  @held 5

  step "a virus scanner holds keybindings.json open for half a second", context do
    World.put_app_env(:hold_wait_ms, 0)
    holder(@held)
    context
  end

  step "the rule is saved once the scanner lets go", context do
    assert {:ok, _} = context.reply
    assert :counters.get(Application.fetch_env!(:hal_c2, :holds), 1) == 0
    assert context.rule in JSON.decode!(File.read!(file(context)))
    assert context.rule in HalC2.Keybindings.rules()
    context
  end

  # Someone else saves the file while the first save is held back.
  step "a save that finds keybindings.json changed by someone else meanwhile fails and keeps their change",
       context do
    Mc.ensure(HalC2.Settings)
    theirs = rule("mod+j", "terminal.toggle")
    holder(@held, fn -> File.write!(file(context), JSON.encode!([theirs])) end)

    {reply, context} =
      World.call(context, "server.upsertKeybinding", rule("mod+shift+u", "terminal.new"))

    assert {:error, message, _detail} = reply
    assert message =~ "changed meanwhile"
    assert JSON.decode!(File.read!(file(context))) == [theirs]

    assert File.ls!(Path.dirname(file(context))) |> Enum.filter(&(&1 =~ "keybindings")) == [
             "keybindings.json"
           ]

    context
  end

  # --- Settings › Keybindings, over a file written by hand -------------------------------

  # The page holds the MC's config, and hears of every change to the rules. Its saves go
  # over another connection here: waiting for a reply lets go of what came before it.
  step "the user is in Settings › Keybindings", context do
    Mc.ensure(HalC2.Settings)
    World.put_client(context, "page", Mc.config(World.client(context, "page")))
  end

  step "the keybindings file binds {string} with the key {string} and the condition {string}",
       %{args: [command, key, condition]} = context do
    rule = spelled(command, key, condition)
    edit_file(context, "[\n  " <> JSON.encode!(rule) <> "\n]\n")
    assert HalC2.Keybindings.rules() == [rule]
    Map.put(context, :rule, rule)
  end

  # The page names the rule as it shows it, not as the file has it.
  step ~r/^the user (?<action>removes|rebinds to (?<key>\S+)) that binding in Settings$/,
       %{args: [action | key]} = context do
    %{"key" => written, "command" => command} = context.rule

    shown =
      case {written, context.rule["when"]} do
        {"Shift+Cmd+R", nil} ->
          rule("shift+meta+r", command)

        {"escape", "terminalFocus&&!previewFocus"} ->
          Map.put(rule("escape", command), "when", "terminalFocus && !previewFocus")
      end

    {reply, context} =
      case {action, key} do
        {"removes", _} ->
          World.call(context, "server.removeKeybinding", shown)

        {_, [key]} ->
          input = Map.put(rule(key, command), "replace", shown)
          World.call(context, "server.upsertKeybinding", input)
      end

    assert {:ok, _} = reply
    context
  end

  step "the keybindings file no longer holds the rule as it was written", context do
    refute context.rule in JSON.decode!(File.read!(file(context)))
    refute File.read!(file(context)) =~ JSON.encode!(context.rule["key"])
    context
  end

  step ~r/^"(?<command>[^"]+)" is bound to (?:(?<key>\S+) alone|nothing)$/,
       %{args: [command | key]} = context do
    bound = for rule <- HalC2.Keybindings.rules(), rule["command"] == command, do: rule["key"]
    assert bound == Enum.reject(key, &(&1 in [nil, ""]))
    context
  end

  step "the keybindings file holds a rule for a command this version does not know", context do
    unknown = ~s({ "key" : "Mod+Shift+9",   "command": "hologram.open", "note": "later" })
    known = ~s({"key": "mod+shift+d", "command": "diff.toggle"})
    last = ~s({"key": "mod+j", "command": "terminal.toggle"})
    edit_file(context, "[\n\t#{unknown},\n\n\t#{known},\n\t#{last}\n]\n")
    Map.merge(context, %{unknown: unknown, rule: JSON.decode!(known), last: last})
  end

  step "the user rebinds {string} to mod+shift+y in Settings", %{args: [command]} = context do
    input = Map.put(rule("mod+shift+y", command), "replace", context.rule)
    {reply, context} = World.call(context, "server.upsertKeybinding", input)
    assert {:ok, _} = reply
    Map.put(context, :rebound, rule("mod+shift+y", command))
  end

  # The whole file: the rule that changed is the only thing in it that did.
  step "the keybindings file still holds that rule, as it was written and where it was",
       context do
    assert File.read!(file(context)) ==
             "[\n\t#{context.unknown},\n\t#{context.last},\n\t#{JSON.encode!(context.rebound)}\n]\n"

    context
  end

  # The MC's half: which commands there are is the client's to know, so the MC keeps giving
  # it the rule, to those connected and to one that connects now, for it to say so.
  step "the user is still told the rule cannot be read", context do
    unknown = context.unknown |> JSON.decode!() |> Map.delete("note")

    {frame, client} =
      Mc.await(
        World.client(context, "page"),
        &(&1["t"] == "config.keybindings" and context.rebound in &1["rules"])
      )

    assert hd(frame["rules"]) == unknown

    late =
      Mc.sub(World.client(context, "late"), 1, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {%{"config" => config}, late} = Mc.await(late, &(&1["t"] == "config"))
    assert hd(config["keybindingRules"]) == unknown
    context |> World.put_client("page", client) |> World.put_client("late", late)
  end

  # --- limits ----------------------------------------------------------------------------

  step ~r/^a client adds a rule whose (?<part>key|condition|script id) is (?<size>.+)$/,
       %{args: [part, size]} = context do
    rule =
      case {part, size} do
        {"key", "longer than 64 characters"} ->
          rule("mod+" <> String.duplicate("k", 61), "terminal.new")

        {"condition", "longer than 256 characters"} ->
          Map.put(
            rule("mod+g", "diff.toggle"),
            "when",
            Enum.join(List.duplicate("terminalFocus", 20), " && ")
          )

        {"condition", "nested deeper than 64 levels"} ->
          condition = String.duplicate("(", 65) <> "terminalFocus" <> String.duplicate(")", 65)
          Map.put(rule("mod+g", "diff.toggle"), "when", condition)

        {"script id", "longer than 24 characters"} ->
          rule("mod+alt+r", "script.#{String.duplicate("a", 25)}.run")

        {"script id", "starting with a dash"} ->
          rule("mod+alt+r", "script.-test.run")
      end

    {reply, context} = World.call(context, "server.upsertKeybinding", rule)
    Map.merge(context, %{rule: rule, reply: reply})
  end

  step "the rule is rejected", context do
    assert {:error, error, _detail} = context.reply
    assert error =~ "Invalid keybinding rule"
    refute context.rule in HalC2.Keybindings.rules()
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp file(context), do: Path.join(context.mc.home, "keybindings.json")

  defp rule(key, command), do: %{"key" => key, "command" => command}

  defp spelled(command, key, ""), do: rule(key, command)
  defp spelled(command, key, condition), do: Map.put(rule(key, command), "when", condition)

  # The rename of a save, held for `count` tries. `during` runs on the first.
  defp holder(count, during \\ fn -> :ok end) do
    holds = :counters.new(1, [])
    :counters.put(holds, 1, count)
    World.put_app_env(:holds, holds)

    World.put_app_env(:file_rename, fn tmp, path ->
      if :counters.get(holds, 1) == count, do: during.()

      case :counters.get(holds, 1) do
        0 ->
          File.rename(tmp, path)

        left ->
          :counters.put(holds, 1, left - 1)
          {:error, :eacces}
      end
    end)
  end

  defp add(context, rule, extra \\ %{}, client \\ "default") do
    context = try_add(context, rule, extra, client)
    assert {:ok, _} = context.reply
    context
  end

  # The settings server makes the edit, in turn with a member's rules.
  defp try_add(context, rule, extra \\ %{}, client \\ "default") do
    Mc.ensure(HalC2.Settings)

    {reply, context} =
      World.call(context, "server.upsertKeybinding", Map.merge(rule, extra), client)

    Map.merge(context, %{rule: rule, reply: reply})
  end

  # The next rules the named client is sent are `rules`.
  defp sent(context, name, rules) do
    {frame, client} =
      Mc.await(World.client(context, name), &(&1["t"] == "config.keybindings"))

    assert frame["rules"] == rules
    World.put_client(context, name, client)
  end

  # An editor's save, and the MC's next look at its files.
  defp edit_file(context, text) do
    File.write!(file(context), text)
    check()
  end

  defp check do
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
    :ok
  end
end

defmodule HalC2.Steps.Navigation.KeybindingCustomisation do
  @moduledoc """
  Steps for `features/navigation/keybinding-customisation.feature`. Clients add and
  remove rules with `server.upsertKeybinding` and `server.removeKeybinding`; the
  MC's rules are `HalC2.Keybindings.rules/0` and `<home>/keybindings.json`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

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

  step "a client adds a keybinding rule", context do
    add(context, rule("mod+shift+t", "terminal.new"))
  end

  # Replaced in one step: a new file is renamed over the old one, so the path
  # names a new inode after every write and no partial file is left beside it.
  step "keybindings.json is replaced in one step", context do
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

  # The settings server makes the edit, in turn with a member's rules.
  defp add(context, rule, extra \\ %{}, client \\ "default") do
    Mc.ensure(HalC2.Settings)

    {reply, context} =
      World.call(context, "server.upsertKeybinding", Map.merge(rule, extra), client)

    assert {:ok, _} = reply
    Map.merge(context, %{rule: rule, reply: reply})
  end
end

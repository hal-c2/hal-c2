defmodule HalC2.Keybindings do
  @moduledoc """
  The user's keybinding rules (`<home>/keybindings.json`), as written: `key`,
  `command`, and optional `when`. Clients merge them with the defaults and
  compile them (`@hal-c2/shared/keybindings`), so the MC only stores rules and
  says when they change (`{:hal_c2_keybindings, mc, rules}` to settings watchers).
  """

  alias HalC2.Keybindings.Spelling

  @rule_keys ~w(key command when)
  @max 256
  @max_key 64
  @max_when 256
  @max_depth 64
  @script ~r/^script\.([a-z0-9][a-z0-9-]*)\.run$/
  @max_script_id 24

  @doc """
  The rules clients go by (`config/0`), skipping entries that are not rules; a null `when` is
  left out. None once the file cannot be used, which its issues tell apart from a file with
  no rules.
  """
  def rules, do: config().rules

  @doc "The rules among `entries`, the list `parse/1` reads."
  def rules(entries), do: for(entry <- entries, rule = as_rule(entry), do: rule)

  @doc """
  What clients go by: the rules and, as `issues` in @hal-c2/contracts' server config has it,
  what is wrong with the file. That is what `HalC2.Settings` last took up of the file, the
  same for a client connecting now as for those connected; the file itself is read only
  where no settings server runs.
  """
  def config, do: HalC2.Settings.keybindings() || path() |> File.read() |> parse() |> config()

  @doc """
  The same of a file `parse/1` read. The issues are that it cannot be used, or the position
  (from 0) of each entry skipped.
  """
  def config({:ok, entries}), do: %{rules: rules(entries), issues: entry_issues(entries)}
  def config({:error, message}), do: %{rules: [], issues: [malformed(message)]}

  defp malformed(message), do: %{"kind" => "keybindings.malformed-config", "message" => message}

  defp entry_issues(entries) do
    for {entry, index} <- Enum.with_index(entries), as_rule(entry) == nil do
      reason = if is_map(entry), do: invalid(rule(entry)), else: "it is not a rule"

      %{
        "kind" => "keybindings.invalid-entry",
        "index" => index,
        "message" => "Entry #{index + 1} of keybindings.json is ignored: #{reason}"
      }
    end
  end

  @doc """
  What `file`, a `File.read/1` of `path/0`, holds: `{:ok, entries}`, the user's list as
  written, or `{:error, message}` for one that cannot be read or is not a list. Only a
  file that is missing or empty (`blank?/1`) means no entries: a caller that took the
  others for that would lose what the user wrote.
  """
  def parse(file) do
    with false <- blank?(file),
         {:ok, text} <- file,
         {:ok, entries} when is_list(entries) <- decode(text) do
      {:ok, entries}
    else
      true -> {:ok, []}
      {:ok, _other} -> {:error, "#{path()} is malformed: it is not a list of rules"}
      {:malformed, detail} -> {:error, "#{path()} is malformed: #{detail}"}
      {:error, reason} -> {:error, "#{path()} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  @doc "Whether `file`, a `File.read/1` of `path/0`, is missing or empty."
  def blank?({:ok, text}), do: text |> HalC2.TextJSON.drop_bom() |> String.trim() == ""
  def blank?({:error, reason}), do: reason == :enoent

  # A byte order mark the file starts with is let go: an edit writes the list without one, as
  # a save of settings.json does.
  defp decode(text) do
    case HalC2.TextJSON.decode_file(text) do
      {:ok, value} ->
        {:ok, value}

      {:error, {:unexpected_end, _at}} ->
        {:malformed, "the JSON ends too early"}

      {:error, reason} ->
        # Counted from the start of the file, a byte order mark included.
        mark = byte_size(text) - byte_size(HalC2.TextJSON.drop_bom(text))
        at = mark + elem(reason, 1)
        {:malformed, "the JSON is invalid at byte #{at}"}
    end
  end

  @doc """
  `server.upsertKeybinding`: adds a rule, replacing an equal one or `replace`, in whatever
  spelling the file has them (`HalC2.Keybindings.Spelling`).
  """
  def upsert(input) do
    rule = rule(input)
    replaced = [rule | List.wrap(input["replace"] && rule(input["replace"]))]

    case invalid(rule) do
      nil ->
        HalC2.Settings.edit_keybindings(fn entries ->
          {old, kept} = Enum.split_with(entries, &binds?(&1, replaced))
          # What else the user wrote in a rule stays with it.
          newest(kept ++ [Enum.reduce(old, %{}, &Map.merge(&2, extras(&1))) |> Map.merge(rule)])
        end)

      reason ->
        {:error,
         %{
           "_tag" => "KeybindingRuleInvalidError",
           "message" => "Invalid keybinding rule: #{reason}"
         }}
    end
  end

  @doc "`server.removeKeybinding`: removes a rule, in whatever spelling the file has it."
  def remove(input) do
    target = rule(input)

    HalC2.Settings.edit_keybindings(fn entries ->
      Enum.reject(entries, &binds?(&1, [target]))
    end)
  end

  @doc """
  `entries` changed to hold exactly `rules`, in their order: a member's rules, taken up
  into this MC's file. The entries that are not rules stay, and so does what else the
  user wrote in a rule that stays.
  """
  def place(entries, rules) do
    {kept, {left, moved}} =
      Enum.flat_map_reduce(entries, {rules, []}, fn entry, {left, moved} ->
        rule = as_rule(entry)

        cond do
          rule == nil -> {[entry], {left, moved}}
          rule == List.first(left) -> {[entry], {tl(left), moved}}
          true -> {[], {left, [{rule, entry} | moved]}}
        end
      end)

    {added, _moved} =
      Enum.map_reduce(left, Enum.reverse(moved), fn rule, moved ->
        case List.keytake(moved, rule, 0) do
          {{_rule, entry}, moved} -> {entry, moved}
          nil -> {rule, moved}
        end
      end)

    kept ++ added
  end

  @doc """
  The text of `file`, a read of keybindings.json `parse/1` took for a list, once it holds
  `entries`: every entry that stays is as the user wrote it, and where they did. It is
  written without the byte order mark it may start with, as a save of settings.json is.
  """
  def written(file, entries) do
    text = if blank?(file), do: "[]", else: file |> elem(1) |> HalC2.TextJSON.drop_bom()
    HalC2.Keybindings.ListText.put(text, entries)
  end

  # Whether an entry of the file is one of `rules`, however it is spelled.
  defp binds?(entry, rules) do
    rule = as_rule(entry)
    rule != nil and Spelling.meaning(rule) in Enum.map(rules, &Spelling.meaning/1)
  end

  # Without the oldest rules past `@max`. Entries that are not rules do not count.
  defp newest(entries) do
    {entries, _over} =
      Enum.flat_map_reduce(entries, length(rules(entries)) - @max, fn entry, over ->
        if over > 0 and as_rule(entry), do: {[], over - 1}, else: {[entry], over}
      end)

    entries
  end

  # The rule an entry of the file is, or nil.
  defp as_rule(%{"key" => key, "command" => command} = entry)
       when is_binary(key) and is_binary(command) do
    if entry["when"] == nil or is_binary(entry["when"]), do: rule(entry)
  end

  defp as_rule(_entry), do: nil

  defp rule(input),
    do: input |> Map.take(@rule_keys) |> Map.reject(fn {_, v} -> v == nil end)

  # The keys of an entry the MC does not know.
  defp extras(entry), do: Map.drop(entry, @rule_keys)

  # The limits of `KeybindingRule` in @hal-c2/contracts. A condition nested past
  # the parser's depth could never apply, so it is refused here rather than
  # stored and dropped by every client.
  defp invalid(rule) do
    key = rule["key"]
    command = rule["command"]
    condition = rule["when"]

    cond do
      not is_binary(key) or String.trim(key) == "" or String.length(String.trim(key)) > @max_key ->
        "the key must be 1 to #{@max_key} characters"

      not is_binary(command) or String.trim(command) == "" ->
        "the command is missing"

      String.starts_with?(command, "script.") and not script_command?(command) ->
        "a script id is 1 to #{@max_script_id} lowercase letters, digits and dashes, not starting with a dash"

      condition != nil and
          (not is_binary(condition) or String.trim(condition) == "" or
             String.length(String.trim(condition)) > @max_when) ->
        "the condition must be 1 to #{@max_when} characters"

      condition != nil and depth(condition) > @max_depth ->
        "the condition is nested deeper than #{@max_depth} levels"

      true ->
        nil
    end
  end

  defp script_command?(command) do
    case Regex.run(@script, command) do
      [_, id] -> String.length(id) <= @max_script_id
      _ -> false
    end
  end

  # The deepest parenthesis nesting or run of negations in a condition.
  defp depth(condition) do
    condition
    |> String.replace(~r/\s+/, "")
    |> String.graphemes()
    |> Enum.reduce({0, 0, 0}, fn
      "(", {open, _nots, deepest} -> {open + 1, 0, max(deepest, open + 1)}
      ")", {open, _nots, deepest} -> {open - 1, 0, deepest}
      "!", {open, nots, deepest} -> {open, nots + 1, max(deepest, nots + 1)}
      _, {open, _nots, deepest} -> {open, 0, deepest}
    end)
    |> elem(2)
  end

  @doc """
  Where the rules are kept. Only `HalC2.Settings` writes them, for an edit or a member's
  newer rules (`HalC2.Settings.Shared`), so the file is read and written one change at a
  time, and like settings.json it is saved owner-only where a link to it leads.
  """
  def path, do: Path.join(HalC2.Paths.config_dir(), "keybindings.json")
end

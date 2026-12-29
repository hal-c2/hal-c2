defmodule HalC2.KeybindingsFilePropTest do
  @moduledoc """
  The laws of a change to keybindings.json, a file the user writes by hand.

  `HalC2.Keybindings.ListText`: whatever a list holds and however it is laid out, the text
  comes to hold exactly the entries asked for, those that stay keep the bytes they were
  written with, one that is added and taken away again leaves the file as it was, and a
  change that changes nothing writes the same file.

  `HalC2.Keybindings.Spelling`: two spellings of one shortcut and condition are the same
  rule, and rules that bind something else never are.

  Plain `forall`s: both are pure.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Keybindings.{ListText, Spelling}

  property "a change to the list writes only the entries it is about",
    numtests: HalC2.Prop.numtests(300) do
    forall {file, gone, ahead, added} <-
             {file(), resize(3, list(entry())), resize(2, list(added())),
              resize(2, list(added()))} do
      {text, written} = file
      entries = JSON.decode!(text)
      # Entries that say the same go together, as a rule of the user's does.
      gone = Enum.map(gone, &JSON.decode!/1)
      kept = Enum.reject(written, &(JSON.decode!(&1) in gone))
      wanted = ahead ++ Enum.map(kept, &JSON.decode!/1) ++ added
      changed = ListText.put(text, wanted)
      grown = ListText.put(text, entries ++ [%{"new" => true}])

      conjunction(
        holds: JSON.decode!(changed) == wanted,
        kept: ahead != [] or in_order?(changed, kept),
        same: ListText.put(text, entries) == text,
        undone: ListText.put(grown, entries) == text
      )
    end
  end

  property "a rule is one rule however it is spelled, and no other",
    numtests: HalC2.Prop.numtests(300) do
    forall {one, other} <- {rule(), rule()} do
      forall {first, second, third} <- {spelled(one), spelled(one), spelled(other)} do
        Spelling.meaning(first) == Spelling.meaning(second) and
          Spelling.meaning(first) == Spelling.meaning(third) == (one == other)
      end
    end
  end

  # --- the file ------------------------------------------------------------------

  # A list as somebody lays it out, and the text of each of its entries.
  defp file do
    let {start, written, gaps, stop, last} <-
          {space(), resize(6, list(entry())), vector(6, {space(), space()}), space(), space()} do
      listed =
        written
        |> Enum.zip(gaps)
        |> Enum.with_index(fn
          {text, _gap}, 0 -> text
          {text, {before, behind}}, _ -> before <> "," <> behind <> text
        end)

      {start <> "[" <> Enum.join(listed) <> stop <> "]" <> last, written}
    end
  end

  defp space, do: oneof(["", " ", "\n", "\n\n  ", "\t", "\r\n  "])

  # Text a JSON encoder would write otherwise, with brackets and commas in its strings.
  defp entry do
    oneof([
      ~s({ "key" : "mod+k",  "command":"c" }),
      ~s({"command": "c", "key": "mod+k"}),
      ~s({"key":"mod+[","command":"a],b","size":1.0}),
      ~s({"key": "\\u006dod+\\"", "command": "c", "more": [1, {"a": [ ]}]}),
      ~s("// a, note]"),
      "7",
      "1.50",
      "null",
      "[ ]"
    ])
  end

  defp added, do: oneof([%{"key" => "mod+k", "command" => "c"}, %{"key" => "mod+p"}, "x"])

  defp in_order?(_text, []), do: true

  defp in_order?(text, [written | rest]) do
    case :binary.split(text, written) do
      [_before, left] -> in_order?(left, rest)
      _ -> false
    end
  end

  # --- rules ---------------------------------------------------------------------

  @modifiers %{
    "meta" => ["cmd", "Meta"],
    "ctrl" => ["ctrl", "Control"],
    "shift" => ["shift", "SHIFT"],
    "alt" => ["alt", "Option"],
    "mod" => ["mod", "Mod"]
  }
  @keys %{
    "k" => ["k", "K"],
    "escape" => ["esc", "Escape"],
    " " => ["space", "Space"],
    "+" => [""]
  }

  # What a rule binds: its modifiers, its key and the tree of its condition.
  defp rule do
    let {modifiers, key, condition} <-
          {resize(3, list(oneof(Map.keys(@modifiers)))), oneof(Map.keys(@keys)),
           oneof([nil, condition(2)])},
        do: {modifiers |> Enum.uniq() |> Enum.sort(), key, condition}
  end

  defp condition(0), do: oneof(["terminalFocus", "previewOpen"])

  defp condition(depth) do
    oneof([
      condition(0),
      {:not, condition(depth - 1)},
      {oneof([:and, :or]), condition(depth - 1), condition(depth - 1)}
    ])
  end

  defp spelled({modifiers, key, condition}) do
    let {order, names, name, blank, tight?} <-
          {vector(5, integer()), vector(5, range(0, 1)), oneof(@keys[key]), oneof(["", " "]),
           boolean()} do
      written =
        modifiers
        |> Enum.zip(names)
        |> Enum.zip(order)
        |> Enum.sort_by(&elem(&1, 1))
        |> Enum.map(fn {{modifier, at}, _} -> Enum.at(@modifiers[modifier], at) end)

      # The plus key ends the text with its own plus.
      key =
        if name == "",
          do: Enum.join(written ++ [""], "+") <> "+",
          else: Enum.join(written ++ [name], blank <> "+" <> blank)

      rule = %{"key" => key, "command" => "chat.new"}
      if condition, do: Map.put(rule, "when", shown(condition, tight?)), else: rule
    end
  end

  # Every parenthesis and space, or only those that are needed.
  defp shown(name, _tight?) when is_binary(name), do: name
  defp shown({:not, tree}, tight?), do: "!" <> grouped(tree, tight?, [:and, :or])

  defp shown({:and, left, right}, tight?),
    do:
      grouped(left, tight?, [:or]) <> between("&&", tight?) <> grouped(right, tight?, [:or, :and])

  defp shown({:or, left, right}, tight?),
    do: shown(left, tight?) <> between("||", tight?) <> grouped(right, tight?, [:or])

  defp between(operator, tight?), do: if(tight?, do: operator, else: "  #{operator} ")

  defp grouped(tree, true, needed) do
    text = shown(tree, true)
    if is_tuple(tree) and elem(tree, 0) in needed, do: "(#{text})", else: text
  end

  defp grouped(tree, false, _needed), do: "( #{shown(tree, false)})"
end

defmodule HalC2.PullRequestOpenedPropTest do
  @moduledoc """
  `HalC2.PullRequests.Opened.urls/2` over generated scripts and what they print. A script
  is a list of commands, each knowing which pull requests it created and which others it
  printed, joined by the shell's separators, some of them inside `bash -lc '...'`.

  - An address no create command printed is never given, whatever else the script runs.
  - When nothing else in the script may print an address the rule cannot place, every
    address its creates printed is given, in order.
  - Text that only looks like a create (quoted, a comment, a heredoc's) changes neither.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.PullRequests.Opened

  # New pull requests are numbered from here, and older ones below: a host never gives a
  # number twice, and gives them in order.
  @new 1_000

  property "only what a create command printed is given, and all of it when that is known",
    numtests: HalC2.Prop.numtests(400) do
    forall {commands, separators, wrapped} <-
             {non_empty(list(command())), vector(12, separator()), boolean()} do
      {commands, _} =
        Enum.map_reduce(commands, @new, fn command, number ->
          command = place(command, number)
          {command, number + length(command.created)}
        end)

      script = script(commands, separators)
      script = if wrapped, do: "/bin/bash -lc " <> quote_word(script), else: script
      output = commands |> Enum.flat_map(& &1.printed) |> Enum.map_join(&(&1 <> "\n"))

      created = Enum.flat_map(commands, & &1.created)
      given = Opened.urls(script, output)

      sound? = given -- created == []
      complete? = Enum.any?(commands, & &1.unplaced) or given == created

      (sound? and complete?)
      |> when_fail(
        IO.puts("script:\n#{script}\n\noutput:\n#{output}\n\ngiven: #{inspect(given)}")
      )
      |> collect({length(created) > 0, given != []})
    end
  end

  # What the generator draws, and what it is once its place gives a create its number:
  # its text, the lines it prints, the new addresses among them, and whether it may show
  # a pull request the script does not name.
  defp place({:create, before, flags}, number) do
    url = url(number)
    printed = ["Creating pull request for feature/tax into main in acme/shop", "", url]
    command("#{before}#{flags}", printed, [url], false)
  end

  defp place({:named, text, old}, _number),
    do: command(String.replace(text, "N", "#{old}"), [url(old)], [], false)

  defp place({:unplaced, text, old}, _number), do: command(text, [url(old)], [], true)
  defp place({:quiet, text}, _number), do: command(text, ["ok"], [], false)

  defp command(text, printed, created, unplaced),
    do: %{text: text, printed: printed, created: created, unplaced: unplaced}

  defp command do
    frequency([
      {4, {:create, elements(creates()), elements(flags())}},
      {2, {:named, elements(named()), old()}},
      {1, {:unplaced, elements(unplaced()), old()}},
      {4, {:quiet, elements(quiet())}}
    ])
  end

  defp old, do: integer(1, 99)

  defp creates do
    [
      "gh pr create",
      "gh pr new",
      "hub pull-request",
      "GH_HOST=github.com gh pr create",
      "env -u GH_TOKEN A='b c' timeout 60 /usr/bin/gh pr create",
      "cd shop && gh pr -R acme/shop create"
    ]
  end

  # With text in them that is a command anywhere else.
  defp flags do
    [
      "",
      " --fill",
      " --title 'fix: 7 things; gh pr list' --body \"don't \\\"gh pr view\\\"\"",
      " --body \"$(cat <<'EOF'\nIt's `gh pr list` | \"gh pr status\"; see #5.\nEOF\n)\"",
      " \\\n  --draft 2>&1"
    ]
  end

  defp named do
    [
      "gh pr view N --json url --jq .url",
      "gh pr view https://github.com/acme/shop/pull/N --json url --jq .url",
      "gh pr edit N --add-label tax",
      "echo 'https://github.com/acme/shop/pull/N'",
      "echo \"$(gh pr view N --json url --jq .url)\""
    ]
  end

  defp unplaced do
    [
      "gh pr list --json url --jq '.[].url'",
      "gh pr status",
      "gh pr create#typo",
      "gh api repos/acme/shop/pulls --jq '.[].html_url'",
      "gh pr view develop --json url --jq .url"
    ]
  end

  defp quiet do
    [
      "git push -u origin HEAD 2>&1 | tail -2",
      "echo \"gh pr create\"",
      "echo 'gh pr list; gh pr create --fill'",
      "cat > notes.md <<'EOF'\ngh pr create --fill\ndon't\nEOF\ntrue",
      "true # then gh pr create; gh pr list\ntrue",
      "if ! git diff --quiet; then git commit -am x; fi"
    ]
  end

  defp separator, do: elements([" && ", "; ", "\n", " || ", " & "])

  defp script([%{text: text}], _separators), do: text

  defp script([%{text: text} | rest], [separator | separators]),
    do: text <> separator <> script(rest, separators ++ [separator])

  defp quote_word(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  defp url(number), do: "https://github.com/acme/shop/pull/#{number}"
end

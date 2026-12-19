defmodule HalC2.StepsShellQuotingTest do
  use ExUnit.Case, async: true

  # A step that writes a `#!` script pastes test-derived text (a temp path holds the
  # scenario's name, `'` included) into shell, so each `#{...}` in such a heredoc goes
  # through `HalC2.Test.Shell.sh/1`. `inspect/1` is for the embedded Python's strings.
  # The rest interpolate shell code that quotes what it holds itself (`line` is
  # provider_setup_steps' `echo` text, with its own `sh`-quoted `$(cat ...)`) or a
  # constant. A bare name is matched whole: "line}" is `#{line}`, not `#{line_two}`.
  @allowed [
    "sh(",
    "inspect(",
    "upgrades(",
    "String.trim(exec_body)",
    "if context[:bun_holds]",
    "@pi_latest",
    "line}"
  ]

  test "steps quote what they interpolate into shell scripts" do
    offenders =
      for file <- Path.wildcard(Path.join(__DIR__, "steps/**/*.exs")),
          {line, number} <- script_lines(File.read!(file)),
          [expr] <- Regex.scan(~r/#\{((?:[^{}]|\{[^{}]*\})*)\}/, line, capture: :all_but_first),
          not Enum.any?(@allowed, &String.starts_with?(expr <> "}", &1)),
          do: "#{Path.relative_to(file, __DIR__)}:#{number}: \#{#{expr}}"

    assert offenders == [],
           "wrap these in sh/1 (import HalC2.Test.Shell):\n" <> Enum.join(offenders, "\n")
  end

  # The numbered lines of every `"""` heredoc that holds a `#!` line.
  defp script_lines(source) do
    lines = source |> String.split("\n") |> Enum.with_index(1)

    {blocks, _} =
      Enum.reduce(lines, {[], nil}, fn {line, number}, {done, open} ->
        trimmed = String.trim(line)

        cond do
          open == nil and String.ends_with?(trimmed, ~s(""")) and
              not String.starts_with?(trimmed, "#") ->
            {done, []}

          open != nil and String.starts_with?(trimmed, ~s(""")) ->
            {[Enum.reverse(open) | done], nil}

          open != nil ->
            {done, [{line, number} | open]}

          true ->
            {done, open}
        end
      end)

    for block <- blocks,
        Enum.any?(block, fn {line, _} -> String.contains?(line, "#!/") end),
        entry <- block,
        do: entry
  end
end

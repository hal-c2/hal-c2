defmodule HalC2.StepsShellQuotingTest do
  use ExUnit.Case, async: true

  # A step that writes a `#!` script pastes test-derived text (a temp path holds the
  # scenario's name, `'` included) into shell, so each `#{...}` in such a heredoc, in a
  # single-line `"#!/...\n..."` string, in a string `<>`-joined to one, or in a body
  # handed to a helper that adds the shebang (`@script_helpers`) goes
  # through `HalC2.Test.Shell.sh/1`. `inspect/1` is for the embedded Python's strings.
  # The rest interpolate shell code that quotes what it holds itself (`line` is
  # provider_setup_steps' `echo` text, with its own `sh`-quoted `$(cat ...)`) or a
  # constant. A bare name is matched whole: "line}" is `#{line}`, not `#{line_two}`.
  @allowed [
    "sh(",
    "inspect(",
    ~s[Enum.map_join(names, " ", &sh/1)],
    "upgrades(",
    "String.trim(exec_body)",
    "if context[:bun_holds]",
    "@pi_latest",
    "line}",
    "script}",
    "answer}",
    "version_line}"
  ]

  test "steps quote what they interpolate into shell scripts" do
    offenders =
      for file <- Path.wildcard(Path.join(__DIR__, "steps/**/*.exs")),
          {line, number} <-
            script_lines(File.read!(file)) ++
              string_script_lines(File.read!(file)) ++ helper_body_lines(File.read!(file)),
          [expr] <- Regex.scan(~r/#\{((?:[^{}]|\{[^{}]*\})*)\}/, line, capture: :all_but_first),
          not Enum.any?(@allowed, &String.starts_with?(expr <> "}", &1)),
          do: "#{Path.relative_to(file, __DIR__)}:#{number}: \#{#{expr}}"

    assert offenders == [],
           "wrap these in sh/1 (import HalC2.Test.Shell):\n" <> Enum.join(offenders, "\n")
  end

  # The numbered lines of every single-line string holding `#!/`, and of the lines
  # `<>`-joined after it. A script built from a variable first (`head <> "..."`) is not
  # followed; the scripts here start with their shebang.
  defp string_script_lines(source) do
    {found, _} =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({[], false}, fn {line, number}, {found, chained} ->
        script? = chained or String.contains?(line, ~s("#!/))
        joined? = String.ends_with?(String.trim_trailing(line), "<>")

        {if(script?, do: [{line, number} | found], else: found), script? and joined?}
      end)

    Enum.reverse(found)
  end

  # Helpers that put the shebang on a body their callers pass in, so the body holds no
  # `#!/` for the scanners above to find.
  @script_helpers ["npm_update(", "npm_on_path(", "dying_codex(", "stand_in("]

  # The numbered lines of every call to a `@script_helpers` helper (not its `defp`), and
  # of the lines after one left open on `(` up to its closing `)`.
  defp helper_body_lines(source) do
    {found, _} =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({[], false}, fn {line, number}, {found, open} ->
        trimmed = String.trim(line)

        call? =
          not String.starts_with?(trimmed, "defp ") and
            Enum.any?(@script_helpers, &String.contains?(line, &1))

        cond do
          open and trimmed == ")" -> {found, false}
          open -> {[{line, number} | found], true}
          call? -> {[{line, number} | found], String.ends_with?(trimmed, "(")}
          true -> {found, false}
        end
      end)

    Enum.reverse(found)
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

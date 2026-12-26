# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: The TokenEconomizer authors (microsoft/TokenEconomizer); HAL-C2 contributors
# Ported from tokeneconomizer/loopguard/state.py (microsoft/TokenEconomizer@cb42207e3e09),
# into Elixir for HAL-C2's MC. Changed: the state is a map; `completed_calls` and
# `state_from_trajectory` are not ported (the MC hears calls already paired), nor is
# `edit_order`, which nothing reads.

defmodule HalC2Plugins.TokenEconomizer.LoopGuard.State do
  @moduledoc """
  What the loop guard reads off a turn: a per-call fold of its failure-loop signals.

  The state is updated once per completed tool call (`update/5`) and keeps only counts
  and a short, leakage-safe action log: edits per file, error outputs, verification
  runs, and how often a failure repeats one seen before (`stagnation/1`, the signal
  that separates a loop from a hard but productive grind).
  """

  alias HalC2Plugins.TokenEconomizer.LoopGuard.ShellEdits

  # An output that ran code to verify behaviour (the test step of the edit-test loop).
  @test_run ~r/(runtests(\.py)?|\bpytest\b|py\.test|manage\.py\s+test|python\s+-m\s+unittest|\btox\b|\bnox\b|\btrial\b|python\d?\s+-c\b)/i
  # Other ecosystems' failing-test summaries, which name no error: TAP (`node --test`)
  # `# fail 2` and `not ok 3`, mocha's and rspec's counts, JUnit's, and Go's
  # `--- FAIL: T` and `FAIL<tab>pkg` (not unittest's `FAIL: test_x`, which would change
  # the line a Python failure is known by, and so which failures count as repeats), and
  # Qt Test's `FAIL!  : tst_Links::opens()`.
  @error ~r/(Traceback \(most recent call last\)|\b\w*Error\b|\bFAILED\b|\bassert\b|Exception|errors during collection|^# fail [1-9]|^not ok \d|\b[1-9]\d* (?:failing|failures?)\b|Failures: [1-9]|^(?-i:--- FAIL: |FAIL\t|FAIL$|(?:FAIL!|XPASS)  *: ))/im
  # Lines that say nothing failed, whatever words they hold: what the harness adds after a
  # command, and the tests Qt Test and ctest say passed.
  @no_failure ~r/^(?:Shell cwd was reset to |PASS   : )|\.{3} +Passed +\d/
  # A count of no failures, `0 failed`, `0 tests failed`, `failures=0`.
  @none_failed ~r/(?<![\d.])0 (?:tests? )?(?:failed|failing|failures?|errors?|exceptions?)\b|\b(?:failed|failures?|errors?)[:=] ?0\b/i
  # The words of the lines that say a run failed without saying what did: a runner's
  # tally (`Totals: 49 passed, 3 failed`, `50% tests passed, 1 tests failed out of 2`), a
  # heading (`The following tests FAILED:`), a bare status (`Error: Exit code 1`).
  @tally_words MapSet.new(~w(
    a above all and build cases code command count details did doctest doctests elapsed
    elifecycle err error errors example examples excluded exit exited expected fail failed
    failing failure failures features file files filtered finished flaky following for
    ignored in invalid measured min more ms ninja no not of ok out pass passed passing
    pending properties property ran result results retried run running s scenario scenarios
    sec seconds see skipped spec specs status step steps stopped subcommand suite suites
    summary test tests the time todo total totals warning warnings were while with xfailed
    xpassed blacklisted cancelled ctest
  ))
  @heading ~r/^\s*(?:Traceback \(most recent call last\):?|Assertion with \S+ failed\b.*|match \(=\) failed\b.*)\s*$/
  # A longer line is not a tally.
  @tally_bytes 400
  # What differs between two runs that count the same: durations and times of day.
  @duration ~r/\d+(?:[:.]\d+)+|\d+ ?(?:ms|s|secs?|seconds?|m|min|h)\b/
  @edit_tools ~w(edit str_replace create)
  # Tools whose output is the content of files, not the outcome of running anything: a
  # test file full of `assert` read back is not a failure, nor is reading it twice a
  # repeated one.
  @content_tools ~w(view grep glob)
  # Agents' tool names, normalised to the names the fold keys on. Unknown names pass
  # through unchanged.
  @canon %{
    "bash" => "bash",
    "shell" => "bash",
    "read" => "view",
    "view" => "view",
    "grep" => "grep",
    "glob" => "glob",
    "edit" => "edit",
    "multiedit" => "edit",
    "str_replace" => "edit",
    "apply_patch" => "edit",
    "write" => "create",
    "create" => "create"
  }
  @recent 40
  # A shell word's value: quoted (`'...'`, `$'...'`, `"..."`) or bare, in parts.
  @value ~S{(?:\$'(?:\\.|[^'\\])*'|'[^']*'|"(?:\\.|[^"\\])*"|\\.|[^\s;&|()'"\\])}
  # A quoted string, which a newline in it shows to be text (a commit message's body, a
  # file's lines), not a word.
  @quoted ~S{\$'(?:\\.|[^'\\])*'|'[^']*'|"(?:\\.|[^"\\])*"}
  # The pieces a command line splits into, as the shell reads it: a run of blanks (a
  # backslash-newline among them), a newline or an operator, which ends a command, or a
  # word, whose quoted parts (`'...'`, `$'...'`, `"..."`) and escapes keep their text in
  # it. A quote left open runs to the end. Joined, they give the line back.
  @word_part ~S{\$'(?:\\.|[^'\\])*'?|'[^']*'?|"(?:\\.|[^"\\])*"?|\\.?|[^\s;&|()`'"\\]}
  @piece Regex.compile!("(?:[^\\S\\n]|\\\\\\n)+|[\\n;&|()`]|(?:#{@word_part})+", "s")
  @word_parts Regex.compile!(@word_part, "s")
  @quoted_whole Regex.compile!("^(?:#{@quoted})$", "s")
  # `NAME=value`, set before a command, by `export` or `env`, or passed to one (`make
  # TOKEN=...`): any of them may be a secret. A flag's (`--maxfail=1`) is not one. A
  # word that is one is masked whole; in a quoted word's text (`-m 'set TOKEN=...'`,
  # `sh -c "TOKEN=... run"`) only up to that text's end, never past its closing quote.
  @assignment_word ~r/^[A-Za-z_]\w*=/
  @assignment Regex.compile!("(^|[\\s;&|(`])([A-Za-z_]\\w*)=#{@value}*")
  # A here-string's text, `<<< '...'`.
  @here_string Regex.compile!("<<<\\s*#{@value}+")
  # What names a secret when a flag, a header or a query pair carries one: the
  # word itself or a longer name it is part of (`--api-key`, `--client-secret`,
  # `--auth-token`). Over-masking a word that only looks like one loses a word
  # of the digest; under-masking sends the secret to the judge.
  @secret_word ~S{(?:password|passwd|pass(?![a-z])|token|secret|api[-_]?key|auth(?![a-z])|credential|cookie|session|bearer|private[-_]?key|access[-_]?key)}
  @flag_equals Regex.compile!("(?i)(--[\\w-]*#{@secret_word}[\\w-]*=)#{@value}+")
  @flag_space Regex.compile!("(?i)(--[\\w-]*#{@secret_word}[\\w-]*\\s+)#{@value}+")
  # A header that may carry one, by any name with a secret's word in it
  # (`-H "Authorization: Bearer ..."`, a cookie, `X-Custom-Token: ...`,
  # `X-Session-Id: ...`): everything after its colon. Inside a quoted word that
  # is the rest of the word (a Digest header's every field); unquoted, every word
  # up to the next flag or the end of the command. Broader than `@secret_word` on
  # purpose (`key`, `auth` and `pass` anywhere in the name), since a custom header
  # names its secret freely. `@header` matches each quoted word whole, so an
  # unquoted header is never looked for inside one; `@header_quoted` masks the
  # header in a quoted word's text.
  @header_name ~S{\b([\w-]*(?:token|key|secret|auth|session|cookie|pass)[\w-]*)}
  @header Regex.compile!(
            "(?i)(#{@quoted})|#{@header_name}([ \\t]*:[ \\t]*)#{@value}+(?:[ \\t]+(?!-)#{@value}+)*"
          )
  @header_quoted Regex.compile!("(?is)#{@header_name}(\\s*:\\s*)\\S.*")
  @bearer ~r{(?i)\b(Bearer\s+)[^\s"']+}
  # Credentials in a URL (`https://user:token@host/...`) and in its query.
  @userinfo ~r{(\b[a-zA-Z][a-zA-Z0-9+.\-]*://)[^\s/@'"]+@}
  @query_secret Regex.compile!("(?i)([?&][\\w-]*#{@secret_word}[\\w-]*=)[^\\s&'\"]+")
  # Short flags that carry a secret only for the programs that read one there: a
  # word as a program (`mysql`, `/usr/bin/curl`), then, anywhere short of the command's
  # end, the flag. Elsewhere `-u` and `-p` are other things (`sort -u`, `ssh -p2222`,
  # `docker run -u 1000`), and a user name is no secret (`mysql -u alice`), so they keep
  # their values and the digest tells them apart. The flag may close a group of short
  # flags (`curl -fsSu user:...`, `sshpass -ep ...`), whose letters before it are kept;
  # what follows it in its word is its value (`-uuser:...`, `-fsSuuser:...`), as getopt
  # reads it. That masks a word too many when an earlier letter takes a value of its own
  # (`mysql -hpg.example.com`), never one too few.
  #
  # `user:password` (`user,password` for lftp, `user%password` for smbclient), by `-u`,
  # `-U`, `--user` or `--proxy-user`, attached or as the next word: `curl -u user:...`.
  # `sshpass -p ... ssh host`, attached or not. The mysql family's password, only ever
  # attached (`-p secret` asks, and `secret` is the database): `mysql -u root -p...`.
  # mongosh's and the old mongo shell's `-p` or `--password`, and redis-cli's `-a` or
  # `--pass`, attached or as the next word: `mongosh -u admin -p ...`, `redis-cli -a ...`.
  @credential_flags %{
    user: {~r/^(-[A-Za-z0-9]*?[uU]|--(?:proxy-)?user(?:=|$))(.*)$/s, :next_word},
    sshpass: {~r/^(-[A-Za-z0-9]*?p)(.*)$/s, :next_word},
    mysql: {~r/^(-[A-Za-z0-9]*?p)(.*)$/s, :attached},
    mongo: {~r/^(-p|--password(?:=|$))(.*)$/s, :next_word},
    redis: {~r/^(-a|--pass(?:=|$))(.*)$/s, :next_word}
  }
  @mysql ~r/^(?:mysql\w*|mariadb[\w-]*)$/

  def test_run_re, do: @test_run

  @doc "A fresh state."
  def new do
    %{
      turns: 0,
      edit_counts: %{},
      error_outputs: 0,
      test_runs: 0,
      fail_sigs: %{},
      repeated_fail_sigs: 0,
      recent: []
    }
  end

  @doc "The fold's name for a tool: `Bash` and `shell` are `bash`, `Read` is `view`, ..."
  def canon_tool(name) when is_binary(name) and name != "",
    do: Map.get(@canon, String.downcase(name), name)

  def canon_tool(_), do: "?"

  @doc "The last part of a path."
  def basename(nil), do: ""
  def basename(""), do: ""
  def basename(path), do: path |> String.trim_trailing("/") |> String.split("/") |> List.last()

  def edit_churn(%{edit_counts: counts}) when counts == %{}, do: 0
  def edit_churn(%{edit_counts: counts}), do: counts |> Map.values() |> Enum.max()

  def distinct_edit_files(%{edit_counts: counts}), do: map_size(counts)

  @doc """
  The share of failing outputs that repeat an earlier identical failure: the agent
  edited, but the same failure came back. 0 when nothing failed.
  """
  def stagnation(%{fail_sigs: sigs, repeated_fail_sigs: repeated}) do
    case sigs |> Map.values() |> Enum.sum() do
      0 -> 0.0
      total -> repeated / total
    end
  end

  @doc "Whether an output's own markers say something failed."
  def failing?(text), do: failure_lines(text) != []

  @doc """
  A normalised signature of a failing output: numbers, addresses and absolute paths
  dropped from the first line that names what failed, so two runs that fail the same way
  hash alike. An output that names nothing, only that something did (a runner's tally, a
  bare exit status), has said the same of every failure there is: it is known by `cmd`,
  the command that gave it, and by its counts, so another command's is another failure
  and a count that moved is not a repeat. A hash, never the content.
  """
  def failure_sig(text, cmd \\ nil) do
    case failure_lines(text) do
      [] ->
        nil

      [first | _] = lines ->
        norm =
          case Enum.find(lines, &(not tally?(&1))) do
            nil -> "#{String.replace(first, @duration, "")}\n#{if is_binary(cmd), do: cmd}"
            line -> String.replace(line, ~r/0x[0-9a-f]+|\d+|(?<![\w.\-])\/\S+/, "")
          end

        :crypto.hash(:md5, String.trim(norm))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 10)
    end
  end

  defp failure_lines(text) when is_binary(text) do
    if Regex.match?(@error, text),
      do: text |> String.split(~r/\r\n|\n|\r/) |> Enum.filter(&failure_line?/1),
      else: []
  end

  defp failure_lines(_), do: []

  defp failure_line?(line) do
    Regex.match?(@error, line) and not Regex.match?(@no_failure, line) and
      Regex.match?(@error, String.replace(line, @none_failed, ""))
  end

  defp tally?(line) do
    Regex.match?(@heading, line) or
      (byte_size(line) <= @tally_bytes and
         line
         |> String.split(~r/[^A-Za-z]+/, trim: true)
         |> Enum.all?(&(String.downcase(&1) in @tally_words)))
  end

  @doc """
  Folds one completed tool call into the state. `failed` is what the agent reported
  of the call (true for a non-zero exit or a tool error, false for success, nil when it
  did not say) and decides whether its output can be a failing one: a call known to
  have succeeded is not, a content tool only when the tool itself failed, and otherwise
  the output's own markers decide.
  """
  def update(state, tool_name, args, result, failed \\ nil) do
    turns = state.turns + 1
    args = if is_map(args), do: args, else: %{}
    tool = canon_tool(tool_name)
    state = %{state | turns: turns}

    {state, action} =
      if tool in @edit_tools do
        case basename(args["path"] || args["filePath"] || args["file_path"]) do
          "" ->
            {state, tool}

          b ->
            {%{state | edit_counts: Map.update(state.edit_counts, b, 1, &(&1 + 1))}, "edit #{b}"}
        end
      else
        {state, tool}
      end

    cmd = if tool == "bash", do: args["command"] || "", else: ""

    {state, action} =
      cond do
        is_binary(cmd) and cmd != "" ->
          short =
            cmd |> shown() |> String.trim() |> String.replace(~r/\s+/, " ") |> String.slice(0, 90)

          state =
            if Regex.match?(@test_run, cmd),
              do: %{state | test_runs: state.test_runs + 1},
              else: state

          {state, "$ #{short}"}

        tool in ["grep", "glob"] ->
          {state, "#{tool} #{String.slice(text(args["pattern"]), 0, 40)}"}

        tool == "view" ->
          {state, "view #{basename(args["path"] || args["file_path"])}"}

        true ->
          {state, action}
      end

    can_fail = if tool in @content_tools, do: failed == true, else: failed != false

    # What gave the output: the command, or the tool where there is none.
    source = if is_binary(cmd) and cmd != "", do: cmd, else: tool
    fail = if can_fail, do: failure_sig(result, source)

    state =
      if fail do
        repeated = if Map.has_key?(state.fail_sigs, fail), do: 1, else: 0

        %{
          state
          | error_outputs: state.error_outputs + 1,
            repeated_fail_sigs: state.repeated_fail_sigs + repeated,
            fail_sigs: Map.update(state.fail_sigs, fail, 1, &(&1 + 1))
        }
      else
        state
      end

    # A rolling, leakage-safe action log: tool, command, search or error signature only,
    # never file contents, edit bodies or what a view showed.
    tag = if fail, do: "  [err##{fail}]", else: ""
    line = "#{String.pad_leading(Integer.to_string(turns), 3)}: #{action}#{tag}"
    %{state | recent: Enum.take(state.recent ++ [line], -@recent)}
  end

  @doc """
  A compact, leakage-safe digest of the agent's recent process (its last `n` actions)
  for the judge. `envelope`, how long this project's turns that ended well usually run,
  is given as context, so the judge can tell an abnormally long turn.
  """
  def recent_digest(state, n \\ 24, envelope \\ nil) do
    head =
      "turns=#{state.turns} edit_churn=#{edit_churn(state)} " <>
        "distinct_edit_files=#{distinct_edit_files(state)} " <>
        "error_outputs=#{state.error_outputs} test_runs=#{state.test_runs} " <>
        "repeated_identical_failures=#{state.repeated_fail_sigs} " <>
        "stagnation=#{fixed(stagnation(state), 2)}"

    head =
      if envelope && envelope != 0 do
        ratio = state.turns / envelope

        head <>
          "\nrepo_context: tasks here usually RESOLVE within ~#{fixed(envelope, 0)} " <>
          "turns; this trajectory is at #{state.turns} turns = #{fixed(ratio, 1)}x that " <>
          "typical length. Tests are still NOT green. A trajectory far past " <>
          "the typical resolved length with recurring failures is likely a " <>
          "dead-end loop, even if it touches many files."
      else
        head
      end

    head <> "\nRecent actions (oldest->newest):\n" <> Enum.join(Enum.take(state.recent, -n), "\n")
  end

  @doc "The signals, as an ended-green turn's record keeps them."
  def snapshot(state) do
    %{
      "turns" => state.turns,
      "edit_churn" => edit_churn(state),
      "distinct_edit_files" => distinct_edit_files(state),
      "error_outputs" => state.error_outputs,
      "test_runs" => state.test_runs,
      "stagnation" => Float.round(stagnation(state) * 1.0, 3),
      "repeated_fail_sigs" => state.repeated_fail_sigs
    }
  end

  @doc "Counts `names` as edits, and says so in the action log."
  def fold_shell_edits(state, []), do: state

  def fold_shell_edits(state, names) do
    counts = Enum.reduce(names, state.edit_counts, &Map.update(&2, &1, 1, fn n -> n + 1 end))

    recent =
      case state.recent do
        [] ->
          []

        recent ->
          shown =
            Enum.join(Enum.take(names, 4), ", ") <> if(length(names) > 4, do: ", ...", else: "")

          List.update_at(recent, -1, &"#{&1}  [edits #{shown}]")
      end

    %{state | edit_counts: counts, recent: recent}
  end

  # What the action log keeps of a command: nothing of one whose every character this
  # does not read as the shell does (`ShellEdits.legible?/1`), for any of its words may
  # be what it writes; never a heredoc's body, a here-string's text, a quoted string over
  # several lines, the value a variable is set to (`API_TOKEN=... pytest`) or a secret
  # a flag, a header or a URL carries (`--password=...`, `-H "Authorization: ..."`,
  # `https://user:token@host`); and of a
  # command that writes a file, source or not, or runs code this does not read
  # (`ShellEdits.opaque?/1`: `node -e '...'`, `sh -c '...'`, `... | python3`), only the programs it
  # runs, for any of its words may be what it writes (`printf '...' > a.py`, `echo
  # SECRET=1 > Main.qml`, `sed -i 's/x/y/' a.py`). `fold_shell_edits/2` names the source
  # files it wrote.
  defp shown(cmd) do
    script = ShellEdits.script(cmd)

    cond do
      not ShellEdits.legible?(cmd) ->
        "<shell command>"

      ShellEdits.writes?(script) or ShellEdits.opaque?(script) ->
        Enum.join(ShellEdits.programs(script), "; ") <> " …"

      true ->
        verbatim(script)
    end
  end

  defp verbatim(script) do
    {shell, _} = ShellEdits.split_heredocs(script)

    shell =
      Regex.replace(~r/#{@quoted}/, shell, fn q ->
        if String.contains?(q, "\n"), do: String.last(q) <> "…" <> String.last(q), else: q
      end)

    shell = Regex.replace(@here_string, shell, "<<< …")
    shell = mask_words(shell)
    shell = Regex.replace(@userinfo, shell, "\\1…@")
    shell = Regex.replace(@header, shell, &mask_header/4)
    shell = Regex.replace(@bearer, shell, "\\1…")
    shell = Regex.replace(@flag_equals, shell, "\\1…")
    shell = Regex.replace(@flag_space, shell, "\\1…")
    Regex.replace(@query_secret, shell, "\\1…")
  end

  # Masks, word by word, a `NAME=value`'s value and a credential a short flag carries
  # for its program (`@credential_flags`). `next` says what the next word is: the
  # credential (`:mask`) or another flag's value (`:keep`).
  defp mask_words(shell) do
    @piece
    |> Regex.scan(shell)
    |> Enum.map(&hd/1)
    |> mask_pieces(nil, nil, [])
  end

  defp mask_pieces([], _, _, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp mask_pieces([piece | rest], program, next, acc) do
    cond do
      String.match?(piece, ~r/^(?:[^\S\n]|\\\n)/) ->
        mask_pieces(rest, program, next, [piece | acc])

      String.match?(piece, ~r/^[\n;&|()`]/) ->
        mask_pieces(rest, nil, nil, [piece | acc])

      next == :mask ->
        mask_pieces(rest, program, nil, ["…" | acc])

      next == :keep ->
        mask_pieces(rest, program, nil, [piece | acc])

      true ->
        {shown, program, next} = mask_word(piece, program)
        mask_pieces(rest, program, next, [shown | acc])
    end
  end

  defp mask_word(word, program) do
    {flag, takes} = Map.get(@credential_flags, program, {nil, nil})

    cond do
      name = Regex.run(@assignment_word, word) ->
        {hd(name) <> "…", program, nil}

      flag && Regex.match?(flag, word) ->
        case Regex.run(flag, word, capture: :all_but_first) do
          [shown, ""] -> {shown, program, if(takes == :next_word, do: :mask)}
          [shown, _value] -> {shown <> "…", program, nil}
        end

      # sshpass reads its options up to the command it runs (`sshpass -f pw ssh -p 22`).
      program == :sshpass and word in ["-f", "-d", "-P"] ->
        {word, program, :keep}

      program == :sshpass and not String.starts_with?(word, "-") ->
        {word, credential_program(word), nil}

      true ->
        shown = Regex.replace(@word_parts, word, &mask_quoted/1)
        {shown, credential_program(word) || program, nil}
    end
  end

  defp credential_program(word) do
    case word |> String.split("/") |> List.last() do
      name when name in ["curl", "lftp", "smbclient"] -> :user
      "sshpass" -> :sshpass
      name when name in ["mongosh", "mongo"] -> :mongo
      "redis-cli" -> :redis
      name -> if Regex.match?(@mysql, name), do: :mysql
    end
  end

  # A quoted part of a word keeps its quotes, and of its text all but an assignment's
  # value. A part left open has no closing quote to keep.
  defp mask_quoted(part) do
    open =
      cond do
        String.starts_with?(part, "$'") -> 2
        String.starts_with?(part, ["'", "\""]) -> 1
        true -> 0
      end

    if open == 0 do
      part
    else
      close = if Regex.match?(@quoted_whole, part), do: 1, else: 0
      {head, rest} = String.split_at(part, open)
      {text, tail} = String.split_at(rest, String.length(rest) - close)
      head <> Regex.replace(@assignment, text, "\\1\\2=…") <> tail
    end
  end

  # A quoted word keeps its quotes, and of its text all but a header's value.
  defp mask_header(word, "", name, sep), do: if(name == "", do: word, else: name <> sep <> "…")

  defp mask_header(word, _quoted, _, _) do
    open = if String.starts_with?(word, "$'"), do: 2, else: 1
    {head, rest} = String.split_at(word, open)
    {text, close} = String.split_at(rest, -1)
    head <> Regex.replace(@header_quoted, text, "\\1\\2…") <> close
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: inspect(value)

  defp fixed(x, digits), do: :erlang.float_to_binary(x * 1.0, decimals: digits)
end

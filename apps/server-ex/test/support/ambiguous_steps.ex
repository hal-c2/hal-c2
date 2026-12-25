defmodule HalC2.Test.AmbiguousSteps do
  @moduledoc """
  Finds step lines that two or more MC step definitions match, and definitions written twice.

  The cucumber library matches a step against the registry only when its scenario
  runs, so a new definition that also matches an older one's line (#2322's
  `^"(?<id>[^"]+)" is off$` against `"Auto-settle inactive threads" is off`) fails
  with `Cucumber.AmbiguousStepError` in someone else's scenario. This reads the
  definitions and matches every `@mc` step line against them without running
  anything: no MC, no database. `mix features.ambiguous` runs it over the ledger
  (`mise run features:check` does).
  """

  alias Cucumber.Discovery

  @doc """
  Lines matched by two or more definitions, as
  `%{text: step text, step: {feature file, line}, definitions: [{pattern, file, line}]}`.

  `steps` are `{feature file, line, text}`; `registry` is a discovery step registry.
  """
  def find(steps, registry, parameter_types \\ %{}) do
    index = index(registry)

    ambiguous =
      steps
      |> Enum.map(&elem(&1, 2))
      |> Enum.uniq()
      # In chunks: each task is sent the index, which is not small.
      |> Enum.chunk_every(700)
      |> Task.async_stream(
        fn texts -> for text <- texts, do: {text, matching(text, index, parameter_types)} end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, matches} ->
        for {text, [_, _ | _] = keys} <- matches, do: {text, keys}
      end)
      |> Map.new()

    for {file, line, text} <- steps, keys = ambiguous[text] do
      %{
        text: text,
        step: {file, line},
        definitions: keys |> Enum.map(&definition(&1, registry)) |> Enum.sort()
      }
    end
  end

  # Matching every line against every definition is minutes of work. A definition that
  # opens with a plain word can only match a line that opens with it; one that opens with
  # a parameter still needs its longest plain stretch in the line. Both cut the definitions
  # tried to a handful, and only cut: whatever they keep is matched for real.
  defp index(registry) do
    {words, wild} =
      Enum.split_with(registry, fn {key, _} -> first_word(key) != nil end)

    by_word =
      words
      |> Enum.group_by(fn {key, _} -> first_word(key) end)
      |> Map.new(fn {word, definitions} -> {word, Map.new(definitions)} end)

    {by_word, Enum.map(wild, fn {key, definition} -> {key, definition, stretch(key)} end)}
  end

  defp first_word({:expression, source}), do: word(source)

  defp first_word({:regex, {source, opts}}) when opts in ["", []],
    do: source |> String.trim_leading("^") |> word()

  defp first_word({:regex, _}), do: nil

  defp word(source) do
    case Regex.run(~r/\A([A-Za-z0-9_']+)(?: |\z)/, source) do
      [_, word] -> word
      nil -> nil
    end
  end

  # The longest run of plain text in a cucumber expression, or nil when it has none to
  # trust: an escape, or only short words. Parameters, optional text and alternatives
  # (`a/b`) are what it is cut around.
  defp stretch({:expression, source}) do
    if String.contains?(source, "\\") do
      nil
    else
      source
      |> String.split(~r/\{[^}]*\}|\([^)]*\)|\S*\/\S*/)
      |> Enum.max_by(&String.length/1)
      |> String.trim()
      |> then(&if String.length(&1) >= 4, do: &1)
    end
  end

  defp stretch({:regex, _}), do: nil

  defp matching(text, {words, wild}, parameter_types) do
    [word | _] = String.split(text <> " ", " ", parts: 2)

    candidates =
      for {key, definition, stretch} <- wild,
          stretch == nil or String.contains?(text, stretch),
          into: Map.get(words, word, %{}),
          do: {key, definition}

    Cucumber.Runtime.matching_definition_keys(text, candidates, parameter_types)
  end

  defp definition({_kind, pattern} = key, registry) do
    {_module, %{file: file, line: line}} = Map.fetch!(registry, key)
    {display(pattern), file, line}
  end

  defp display({source, _opts}), do: "~r/#{source}/"
  defp display(source), do: source

  @doc """
  Every distinct step line of the `@mc` scenarios (backlog ones too: they become
  scenarios the day the MC grows the behaviour) in `features`, outline rows filled in.
  Background steps count once per scenario, so they are reported at their own line.
  """
  def steps(features) do
    features
    |> Enum.flat_map(fn feature ->
      feature |> Gherkin.Pickles.compile() |> Map.fetch!(:pickles)
    end)
    |> Enum.flat_map(fn pickle ->
      for step <- pickle.steps, do: {pickle.uri, step.step.line, step.text}
    end)
    |> Enum.uniq()
  end

  @doc """
  The `@mc` features under `globs` (relative to `features/`), parsed.
  """
  def features(globs) do
    patterns = Enum.map(globs, &Path.join(HalC2.Test.Features.root(), &1))

    Discovery.discover(features: patterns, steps: [], support: []).features
    |> Enum.map(&HalC2.Test.Features.select_mc_scenarios(&1, true))
    |> Enum.reject(&(&1.scenarios == [] and &1.rules == []))
    |> Enum.map(
      &%{&1 | file: Path.relative_to(&1.file, Path.dirname(HalC2.Test.Features.root()))}
    )
  end

  @doc """
  The step definitions in `files`, as a discovery step registry. They are read as
  source, not compiled: the step files reach for fixtures and the JS contract at
  compile time, and a pattern is a literal, or the body of a `for` over a literal list.

  Raises when one pattern is defined twice, as the cucumber library does: it then loads
  no step at all, so every scenario fails, not only the ones with that step.
  """
  def registry(files) do
    definitions =
      for file <- files, {pattern, line} <- patterns(file) do
        {Discovery.registry_key(pattern), {nil, %{file: Path.relative_to_cwd(file), line: line}}}
      end

    twice =
      for {{_kind, pattern}, [_, _ | _] = places} <-
            Enum.group_by(definitions, &elem(&1, 0), &elem(&1, 1)) do
        lines = for {nil, %{file: file, line: line}} <- places, do: "    #{file}:#{line}"
        Enum.join(["  #{display(pattern)}" | Enum.sort(lines)], "\n")
      end

    if twice != [],
      do:
        raise(
          "steps defined more than once, so no scenario can load:\n" <>
            Enum.join(Enum.sort(twice), "\n")
        )

    Map.new(definitions)
  end

  # `step` calls in the file with the line each is on. One written inside a `for` over a
  # literal list (a family of steps that differ in a word) is worked out by running that
  # `for` on its own, with the pattern as the body: one definition per element.
  defp patterns(file) do
    {_ast, {_loops, found}} =
      file
      |> File.read!()
      |> Code.string_to_quoted!(file: file)
      |> Macro.traverse(
        {[], []},
        fn
          {:for, _, args} = node, {loops, found} ->
            {node, {[Enum.drop(args, -1) | loops], found}}

          # `def step(state, event)` is a function, not a definition.
          {kind, meta, [{:step, _, _} | rest]}, acc when kind in [:def, :defp] ->
            {{kind, meta, [:skipped | rest]}, acc}

          {:step, meta, [pattern | _]} = node, {loops, found} ->
            {node, {loops, patterns_of(pattern, loops, file, meta[:line]) ++ found}}

          node, acc ->
            {node, acc}
        end,
        fn
          {:for, _, _} = node, {[_ | loops], found} -> {node, {loops, found}}
          node, acc -> {node, acc}
        end
      )

    found
  end

  defp patterns_of(pattern, loops, file, line) do
    case literal(pattern) do
      {:ok, literal} ->
        [{literal, line}]

      :error ->
        generators = loops |> Enum.reverse() |> Enum.concat()

        if generators == [] or not Enum.all?(generators, &literal_generator?/1),
          do:
            raise(
              "#{file}:#{line}: step pattern is not a literal, nor in a `for` over literals, " <>
                "so it cannot be checked"
            )

        # Not all of the loop's variables are in the pattern: the compiler's warning is not ours.
        {{patterns, _}, _diagnostics} =
          Code.with_diagnostics(fn ->
            Code.eval_quoted({:for, [], generators ++ [[do: pattern]]})
          end)

        for pattern <- patterns, do: {pattern, line}
    end
  end

  defp literal_generator?({:<-, _, [_pattern, values]}), do: known_values?(values)
  defp literal_generator?(_filter_or_option), do: false

  # A generator whose values are known without running any step code: a literal list, a `~w`
  # without interpolation, or a range of integer literals. The first two are checked by shape
  # and then evaluated; no other call is ever evaluated.
  defp known_values?(values) do
    cond do
      Macro.quoted_literal?(values) and is_list(values) ->
        true

      match?(
        {sigil, _, [{:<<>>, _, [text]}, _]}
        when sigil in [:sigil_w, :sigil_W] and is_binary(text),
        values
      ) ->
        true

      range?(values) ->
        true

      true ->
        false
    end
  end

  defp range?({op, _, [first, last]}) when op == :.., do: integer_literals?([first, last])
  defp range?({:..//, _, [first, last, step]}), do: integer_literals?([first, last, step])
  defp range?(_values), do: false

  defp integer_literals?(nodes), do: Enum.all?(nodes, &integer_literal?/1)
  defp integer_literal?(n) when is_integer(n), do: true
  defp integer_literal?({:-, _, [n]}) when is_integer(n), do: true
  defp integer_literal?(_node), do: false

  defp literal(pattern) when is_binary(pattern), do: {:ok, pattern}

  defp literal({sigil, _, [{:<<>>, _, [text]}, []]})
       when sigil in [:sigil_s, :sigil_S] and is_binary(text),
       do: {:ok, text}

  defp literal({:sigil_r, _, [{:<<>>, _, [source]}, opts]}) when is_binary(source),
    do: {:ok, Regex.compile!(source, List.to_string(opts))}

  defp literal(_pattern), do: :error

  @doc "A finding as the lines `mix features.ambiguous` prints."
  def format(%{text: text, step: {file, line}, definitions: definitions}) do
    [
      "#{file}:#{line}: step #{inspect(text)} matches #{length(definitions)} definitions:"
      | for(
          {pattern, def_file, def_line} <- definitions,
          do: "    #{pattern}  #{def_file}:#{def_line}"
        )
    ]
    |> Enum.join("\n")
  end
end

defmodule Mix.Tasks.Features.Ambiguous do
  @shortdoc "Fails on step lines that two MC step definitions match"
  @moduledoc """
  `mix features.ambiguous [glob ...]` (globs relative to `features/`, default all).
  See `HalC2.Test.AmbiguousSteps`. Runs in the test environment; starts nothing.
  """
  use Mix.Task

  alias HalC2.Test.AmbiguousSteps

  @impl true
  def run(args) do
    Mix.Task.run("compile")

    steps =
      AmbiguousSteps.steps(
        AmbiguousSteps.features(if args == [], do: ["**/*.feature"], else: args)
      )

    registry = AmbiguousSteps.registry(Path.wildcard("test/steps/**/*_steps.exs"))

    case AmbiguousSteps.find(steps, registry) do
      [] ->
        Mix.shell().info("#{length(steps)} step lines, none matched by two definitions")

      found ->
        Enum.each(found, &Mix.shell().error(AmbiguousSteps.format(&1)))
        Mix.raise("#{length(found)} ambiguous step line(s)")
    end
  end
end

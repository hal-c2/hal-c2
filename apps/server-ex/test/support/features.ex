defmodule HalC2.Test.Features do
  @moduledoc """
  Runs the repo's Gherkin specification (`features/`) against this MC.

  Only scenarios tagged `@mc` and not `@dropped` become tests; the rest belong
  to other surfaces. `@backlog` and `@backlog-mc` scenarios (and example tables)
  are left out unless `backlog: true` (`mix features --backlog`), since they name
  behaviour the MC does not have yet. Step definitions live in `test/steps/`, one file per feature
  directory, on the harness in `HalC2.Test.Mc`. `mix features` runs them, or
  `HAL_C2_FEATURES=<globs> mix test --only cucumber`; globs are relative to `features/`.
  """

  @root Path.expand("../../../../features", __DIR__)

  @doc "The feature directory the specification lives in."
  def root, do: @root

  @doc "Compiles the selected `@mc` scenarios into ExUnit modules."
  def compile!(globs, opts \\ []) do
    backlog? = Keyword.get(opts, :backlog, false)
    patterns = Enum.map(globs, &Path.join(@root, &1))

    %Cucumber.Discovery.DiscoveryResult{
      features: features,
      step_registry: step_registry,
      hook_modules: hook_modules,
      parameter_types: parameter_types
    } =
      discover!(
        features: patterns,
        steps: ["test/steps/**/*_steps.exs"],
        support: ["test/steps/support/**/*.exs"]
      )

    features =
      features
      |> Enum.map(&select_mc_scenarios(&1, backlog?))
      |> Enum.reject(&(&1.scenarios == [] and &1.rules == []))
      # Module names come from the file path: `Features.Threads.SettleTest`.
      |> Enum.map(&%{&1 | file: Path.relative_to(&1.file, Path.dirname(@root))})
      |> Enum.map(&skip_without_fuse/1)
      |> Enum.map(&skip_without_sandbox/1)

    Cucumber.RunCoordinator.ensure_started()

    Cucumber.Compiler.compile_all!(
      features,
      step_registry,
      hook_modules,
      parameter_types,
      Application.get_env(:cucumber, :messages)
    )
  end

  @doc """
  `Cucumber.Discovery.discover/1`, except that a step or support file reading a module
  attribute that is not set yet fails the load (#2485). Elixir only warns, and the warning
  scrolls past while the step reads `nil`: a scenario can pass without testing anything.
  """
  def discover!(opts) do
    {result, diagnostics} =
      Code.with_diagnostics([log: true], fn -> Cucumber.Discovery.discover(opts) end)

    case Enum.filter(diagnostics, &unset_attribute?/1) do
      [] ->
        result

      unset ->
        raise "a step file reads a module attribute before it is set (it reads nil):\n" <>
                Enum.map_join(unset, "\n", fn %{message: message, file: file, position: position} ->
                  "  #{Path.relative_to_cwd(to_string(file))}:#{line(position)}: #{message}"
                end)
    end
  end

  defp unset_attribute?(%{severity: :warning, message: message}),
    do: String.contains?(message, "undefined module attribute")

  defp unset_attribute?(_diagnostic), do: false

  defp line({line, _column}), do: line
  defp line(line), do: line

  @doc false
  def select_mc_scenarios(feature, backlog?) do
    select = fn scenarios, inherited ->
      scenarios
      |> Enum.filter(&mc?(&1, inherited))
      |> Enum.flat_map(&without_dropped_examples/1)
      |> Enum.flat_map(&without_backlog(&1, inherited, backlog?))
      |> Enum.map(&name_examples/1)
    end

    rules =
      feature.rules
      |> Enum.map(&%{&1 | scenarios: select.(&1.scenarios, feature.tags ++ &1.tags)})
      |> Enum.reject(&(&1.scenarios == []))

    %{feature | scenarios: select.(feature.scenarios, feature.tags), rules: rules}
  end

  defp without_backlog(scenario, _inherited, true), do: [scenario]

  defp without_backlog(scenario, inherited, false) do
    cond do
      backlog?(inherited) or backlog?(scenario.tags) ->
        []

      examples = Map.get(scenario, :examples) ->
        case Enum.reject(examples, &backlog?(&1.tags)) do
          [] when examples != [] -> []
          kept -> [%{scenario | examples: kept}]
        end

      true ->
        [scenario]
    end
  end

  # A `@dropped` Examples table leaves its outline's other tables running.
  defp without_dropped_examples(scenario) do
    case Map.get(scenario, :examples) do
      [_ | _] = examples ->
        case Enum.reject(examples, &("dropped" in &1.tags)) do
          [] -> []
          kept -> [%{scenario | examples: kept}]
        end

      _ ->
        [scenario]
    end
  end

  defp backlog?(tags), do: "backlog" in tags or "backlog-mc" in tags

  # Test names carry the Examples name, so two kept tables of one outline that
  # share a name (usually both unnamed) would define the same test twice and
  # ExUnit would refuse the whole file. Name the unnamed tables by position,
  # but only then: a single kept table keeps today's test names. A position's name
  # that a kept table already has moves on to the next free one.
  defp name_examples(scenario) do
    case Map.get(scenario, :examples) do
      examples when is_list(examples) and length(examples) > 1 ->
        if examples |> Enum.map(& &1.name) |> Enum.uniq() |> length() == length(examples) do
          scenario
        else
          {named, _taken} =
            examples
            |> Enum.with_index(1)
            |> Enum.map_reduce(MapSet.new(examples, & &1.name), fn
              {%{name: name} = table, _position}, taken when is_binary(name) and name != "" ->
                {table, taken}

              {table, position}, taken ->
                name = free_name(position, taken)
                {%{table | name: name}, MapSet.put(taken, name)}
            end)

          %{scenario | examples: named}
        end

      _ ->
        scenario
    end
  end

  defp free_name(position, taken) do
    name = "table #{position}"
    if MapSet.member?(taken, name), do: free_name(position + 1, taken), else: name
  end

  # These mount another machine's folder with FUSE and the machine-files helper
  # (`HalC2.MachineFiles.Helper`); a machine without them skips them, saying why.
  @fuse ~w(features/files/files-on-another-machine.feature)

  defp skip_without_fuse(feature) do
    with true <- feature.file in @fuse,
         {:error, reason} <- HalC2.MachineFiles.Helper.available() do
      IO.puts(
        :stderr,
        "skipping #{feature.file}: it needs /dev/fuse, fusermount3 and the helper " <>
          "(mise run build:machine-files): #{reason}"
      )

      %{feature | tags: ["skip" | feature.tags]}
    else
      _ -> feature
    end
  end

  # These run in a real sandbox: agents in `HalC2.AgentSandbox.Bubblewrap` or a
  # microVM (`HalC2.AgentSandbox.MicroVM`), a plugin's pure code in
  # `HalC2.Plugins.Sandbox`. A machine that cannot make one skips them, saying why
  # (no KVM; or Ubuntu 24.04's AppArmor refusing user namespaces, hal-c2/hal-c2#1909).
  defp skip_without_sandbox(feature) do
    case sandbox_check(feature.file) do
      {:error, reason} ->
        IO.puts(:stderr, "skipping #{feature.file}: #{reason}")
        %{feature | tags: ["skip" | feature.tags]}

      _ ->
        feature
    end
  end

  defp sandbox_check("features/settings/agent-sandbox.feature"),
    do: HalC2.AgentSandbox.Bubblewrap.check()

  defp sandbox_check("features/flows/sandbox.feature"), do: HalC2.Plugins.Sandbox.check()

  defp sandbox_check("features/plugins/plugin-sandbox.feature"),
    do: HalC2.Plugins.Sandbox.check()

  defp sandbox_check("features/settings/agent-microvm.feature"),
    do: HalC2.AgentSandbox.MicroVM.check()

  defp sandbox_check(_file), do: :ok

  # Example tables carry tags too; an outline runs when any of its tables is a
  # MC table. (No feature uses per-table surface tags today.) A dropped table is
  # left out by `without_dropped_examples/1`, not with its outline.
  defp mc?(scenario, inherited) do
    tags =
      inherited ++
        scenario.tags ++
        Enum.flat_map(Map.get(scenario, :examples) || [], & &1.tags)

    "mc" in tags and "dropped" not in (inherited ++ scenario.tags)
  end
end

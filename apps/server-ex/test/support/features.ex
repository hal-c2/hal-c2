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
  `Cucumber.Discovery.discover/1`, except that a compiler warning from a step or support
  file fails the load, as `--warnings-as-errors` does for `lib/` (#2997). The one that
  mattered most was a module attribute read before it is set (#2485): the step reads `nil`
  and a scenario can pass without testing anything.
  """
  def discover!(opts) do
    patterns = [
      Keyword.get(opts, :support, []) |> List.wrap(),
      Keyword.get(opts, :steps, []) |> List.wrap()
    ]

    %{compile_warnings: compile, runtime_warnings: runtime} =
      Cucumber.Discovery.preload(patterns)

    case compile ++ runtime do
      [] ->
        Cucumber.Discovery.discover(opts)

      warnings ->
        raise "a step or support file has compiler warnings:\n" <>
                Enum.map_join(warnings, "\n", fn %{
                                                   message: message,
                                                   file: file,
                                                   position: position
                                                 } ->
                  "  #{Path.relative_to_cwd(to_string(file))}:#{line(position)}: #{message}"
                end)
    end
  end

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
  # These scenarios in such files stand in for the sandbox, and run on every machine.
  @no_sandbox [
    "A force-stopped microVM agent leaves no run folder behind",
    "The MC's start removes a killed launch's run folder and spares a running one"
  ]

  # One file with scenarios that need no sandbox and some that review in the built-in one.
  @reviews "features/source-control/agent-code-review.feature"
  @built_in "the plugin's sandbox backend is the built-in sandbox"

  defp skip_without_sandbox(%{file: @reviews} = feature) do
    case HalC2.AgentSandbox.Bubblewrap.check() do
      {:error, reason} ->
        IO.puts(:stderr, "skipping the built-in sandbox's scenarios of #{@reviews}: #{reason}")
        skip = &Enum.map(&1, fn scenario -> skip_built_in(scenario) end)
        rules = Enum.map(feature.rules, &update_in(&1.scenarios, skip))
        %{feature | scenarios: skip.(feature.scenarios), rules: rules}

      _ ->
        feature
    end
  end

  defp skip_without_sandbox(feature) do
    case sandbox_check(feature.file) do
      {:error, reason} ->
        IO.puts(:stderr, "skipping #{feature.file}: #{reason}")
        skip_all_but(feature, @no_sandbox)

      _ ->
        feature
    end
  end

  defp skip_all_but(feature, names) do
    if Enum.any?(feature.scenarios, &(&1.name in names)) do
      update_in(feature.scenarios, fn scenarios ->
        Enum.map(scenarios, &if(&1.name in names, do: &1, else: skip(&1)))
      end)
    else
      skip(feature)
    end
  end

  defp skip_built_in(scenario) do
    if Enum.any?(scenario.steps, &String.ends_with?(&1.text, @built_in)),
      do: skip(scenario),
      else: scenario
  end

  defp skip(tagged), do: %{tagged | tags: ["skip" | tagged.tags]}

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

defmodule Mix.Tasks.Features.Compile do
  @shortdoc "Compiles every MC step and support file, failing on a warning"
  @moduledoc """
  `mix features.compile` compiles `test/steps/**` as `mix features` loads it, without
  running a scenario, and fails on any compiler warning. The step files are scripts
  (`.exs`), so `mix compile --warnings-as-errors` never sees them: a call to a removed
  function in one surfaced only when a scenario ran that step (#2691).

  A call into a plugin module (`HalC2Plugins.*`) declares it with `@compile {:no_warn_undefined, ...}`:
  scenarios load those at run time. Runs in the test environment; starts nothing.
  """
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("compile")

    # The files are compiled together, so a module one defines and another calls is
    # known to the compiler's checks, as it is when `mix features` loads them.
    files =
      Enum.uniq(
        Path.wildcard("test/steps/support/**/*.exs") ++ Path.wildcard("test/steps/**/*_steps.exs")
      )

    # Reading the rpc contract takes bun and the JS workspace, which this check has none
    # of and has no use for (`test/steps/parity/rpc_steps.exs`). Restored afterwards, so a
    # `mix do features.compile, features ...` still reads the contract.
    previous = System.get_env("HAL_C2_STEPS_COMPILE_ONLY")
    System.put_env("HAL_C2_STEPS_COMPILE_ONLY", "1")

    try do
      case Kernel.ParallelCompiler.compile(files, return_diagnostics: true) do
        {:ok, _modules, %{compile_warnings: compile, runtime_warnings: runtime}} ->
          check(files, compile ++ runtime)

        {:error, errors, _warnings} ->
          Mix.raise("#{length(errors)} error(s) compiling the step files")
      end
    after
      if previous,
        do: System.put_env("HAL_C2_STEPS_COMPILE_ONLY", previous),
        else: System.delete_env("HAL_C2_STEPS_COMPILE_ONLY")
    end
  end

  defp check(files, warnings) do
    Enum.each(warnings, fn %{file: file, message: message} ->
      Mix.shell().error("warning: #{Path.relative_to_cwd(to_string(file))}: #{message}")
    end)

    if warnings == [],
      do: Mix.shell().info("#{length(files)} step and support files compile with no warning"),
      else: Mix.raise("#{length(warnings)} warning(s) in the step files")
  end
end

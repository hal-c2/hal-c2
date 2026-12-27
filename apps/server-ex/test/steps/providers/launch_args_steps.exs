defmodule HalC2.Steps.Providers.LaunchArgs do
  @moduledoc """
  Steps for `features/providers/provider-instances.feature` on how a provider's launch
  arguments are read: Claude and Codex are the scripted fakes of
  `World.fake_providers/2`, which log the arguments they were started with.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  step ~r/^Claude's launch arguments are `(?<text>.+)`$/, %{args: [text]} = context do
    context |> World.fake_providers() |> launch_args("claudeAgent", text)
  end

  step "HAL-C2 reads the settings Claude was launched with", context do
    {options, words} = context |> argv("claudeAgent") |> Enum.split_while(&(&1 != "--"))
    Map.merge(context, %{options: options, words: words})
  end

  # The CLI goes by the last one it is given.
  step "the effort is {string}", %{args: [effort]} = context do
    given = for ["--effort", value] <- Enum.chunk_every(context.options, 2, 1), do: value
    assert List.last(given) == effort
    context
  end

  step "{string} is passed on as plain words", %{args: [text]} = context do
    assert context.words == ["--" | String.split(text)]
    context
  end

  # Every provider with launch arguments of its own: Pi's are read without starting it,
  # as it takes none of these.
  step ~r/^a provider's launch arguments are `(?<text>.+)`$/, %{args: [text]} = context do
    context = World.fake_providers(context)

    ~w(claudeAgent codex pi)
    |> Enum.reduce(context, &launch_args(&2, &1, text))
    |> Map.put(:launch_text, text)
  end

  step "the provider starts", context do
    Map.put(context, :started, %{
      "claudeAgent" => argv(context, "claudeAgent"),
      "codex" => argv(context, "codex")
    })
  end

  step "it is given {string}, {string} and {string} as three arguments",
       %{args: args} = context do
    for {provider, argv} <- context.started do
      assert args in Enum.chunk_every(argv, 3, 1),
             "#{provider} was not given them: #{inspect(argv)}"
    end

    assert {:ok, ^args} = HalC2.Pi.resolve_launch_args(context.launch_text)
    context
  end

  defp launch_args(context, provider, text) do
    context =
      World.put_settings(context, %{"providers" => %{provider => %{"launchArgs" => text}}})

    World.reset_provider_caches()
    context
  end

  # What `provider` was started with for a thread of its own.
  defp argv(context, provider) do
    context = World.launch_on(context, provider, provider, "hello")
    World.await_runs(context, provider, ["completed"])
    log = if provider == "codex", do: "codex", else: "claude"
    argvs = for %{"argv" => argv} <- World.provider_log(context, log), do: argv
    assert argvs != []
    List.last(argvs)
  end
end

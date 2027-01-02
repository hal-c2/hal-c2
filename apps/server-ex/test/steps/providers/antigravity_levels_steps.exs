defmodule HalC2.Steps.Providers.AntigravityLevels do
  @moduledoc """
  Steps for `features/providers/antigravity.feature` on the thinking levels of each model, on
  the environment and the helpers of `HalC2.Steps.Providers.Antigravity`: the scripted fake
  reports the levels of the model its session is on alone, as Antigravity 1.4 does.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @instance "antigravity"
  @models %{
    "Claude Opus 5.5" => {"claude-opus-5-5", ~w(low high), "low"},
    "Gemini 3.8 Flash" => {"gemini-3.8-flash", ~w(low medium high), "high"}
  }

  step ~r/^the user picks the Antigravity model "(?<name>[^"]+)"$/, %{args: [name]} = context do
    context = read_models(context)
    thread(context, name, nil)
  end

  step ~r/^the thinking levels offered are the ones Antigravity reports for "(?<name>[^"]+)"$/,
       %{args: [name]} = context do
    {_slug, levels, _own} = @models[name]
    assert Enum.map(offered(context)["options"], & &1["id"]) == levels
    context
  end

  step ~r/^"(?<own>[^"]+)" is selected until the user picks another$/,
       %{args: [own]} = context do
    option = offered(context)
    assert [%{"label" => ^own, "id" => id}] = Enum.filter(option["options"], & &1["isDefault"])
    assert option["currentValue"] == id

    # A turn nothing was picked for is told no level: the model is on its own.
    context = FakeAcp.send_message(context, "hello")
    FakeAcp.await_runs(context, 1)
    assert [_ | _] = asked = told(context)
    assert for({"thinking_level", level} <- asked, do: level) == []
    context
  end

  step "the turn runs with the thinking level the user picked", context do
    {slug, levels, own} = @models[context.picked]
    other = Enum.find(levels, &(&1 != own))
    runs_at(context, slug, other, 2)
  end

  step ~r/^an Antigravity thread on "(?<name>[^"]+)" with the thinking level "(?<level>[^"]+)"$/,
       %{args: [name, level]} = context do
    context |> read_models() |> thread(name, String.downcase(level))
  end

  # What the clients draw an effort from: the model's one reasoning option.
  step ~r/^the composer shows "(?<level>[^"]+)" the way it shows other providers' effort$/,
       %{args: [level]} = context do
    option = offered(context)
    assert %{"role" => "reasoning", "type" => "select"} = option
    picked = String.downcase(level)
    assert %{"label" => ^level} = Enum.find(option["options"], &(&1["id"] == picked))
    assert [%{"id" => id, "value" => ^picked}] = selection(context)["options"]
    assert id == option["id"]
    context
  end

  step "the effort shortcut changes the thinking level", context do
    {slug, _levels, _own} = @models[context.picked]
    runs_at(context, slug, "low", 1)
  end

  step "the thread details name the thinking level as its effort", context do
    assert [%{"id" => "thinking_level", "value" => "low"}] = selection(context)["options"]
    context
  end

  # --- the account's models ---------------------------------------------------------------

  # The fake's session starts on a third model, so each one's levels are its own to learn.
  defp read_models(context) do
    model = %{
      "id" => "model",
      "name" => "Model",
      "type" => "select",
      "category" => "model",
      "currentValue" => "gemini-3.5-pro",
      "options" => [
        %{"value" => "gemini-3.5-pro", "name" => "Gemini 3.5 Pro"}
        | for({name, {slug, _, _}} <- @models, do: %{"value" => slug, "name" => name})
      ]
    }

    own =
      for {_name, {slug, levels, level}} <- @models,
          into: %{},
          do: {slug, [option(levels, level)]}

    FakeAcp.configure(context, fn config ->
      Map.merge(config, %{
        "configOptions" => [model, option(~w(medium), "medium")],
        "modelOptions" => own
      })
    end)

    context = Steps.signed_in(context)
    input = %{"instanceId" => @instance, "refreshModels" => true}
    {_, context} = World.call!(context, "server.refreshProviders", input)
    Map.put(context, :read, length(told(context)))
  end

  defp option(levels, level) do
    %{
      "id" => "thinking_level",
      "name" => "Thinking Level",
      "type" => "select",
      "category" => "thought_level",
      "currentValue" => level,
      "options" => for(id <- levels, do: %{"value" => id, "name" => String.capitalize(id)})
    }
  end

  defp thread(context, name, level) do
    {slug, _levels, _own} = @models[name]

    context
    |> FakeAcp.thread("Work", "full-access", %{"modelSelection" => select(slug, level)})
    |> Map.put(:picked, name)
  end

  defp select(slug, nil), do: %{"instanceId" => @instance, "model" => slug}

  defp select(slug, level),
    do: Map.put(select(slug, nil), "options", [%{"id" => "thinking_level", "value" => level}])

  defp offered(context) do
    {slug, _levels, _own} = @models[context.picked]
    model = Enum.find(FakeAcp.entry(@instance)["models"], &(&1["slug"] == slug))
    assert [option] = model["capabilities"]["optionDescriptors"]
    option
  end

  defp selection(context) do
    [thread] = HalC2.StreamState.list(World.stream(context, "Work"), "thread")
    thread["modelSelection"]
  end

  # --- a turn -----------------------------------------------------------------------------

  # Run `n` of the thread, for which `level` is picked, is told it before its prompt.
  defp runs_at(context, slug, level, n) do
    fields = %{"modelSelection" => select(slug, level)}
    context = FakeAcp.send_message(context, "go on", nil, fields)
    state = FakeAcp.await_runs(context, n)
    assert Enum.all?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))
    assert [{"thinking_level", ^level}, :prompt] = Enum.take(told(context), -2)
    context
  end

  # What the thread's sessions were asked for, in order; those that read the models left out.
  defp told(context) do
    for %{"recv" => %{"method" => method, "params" => params}} <- FakeAcp.log(context),
        method in ["session/set_config_option", "session/prompt"] do
      if method == "session/prompt", do: :prompt, else: {params["configId"], params["value"]}
    end
    |> Enum.drop(context[:read] || 0)
  end
end

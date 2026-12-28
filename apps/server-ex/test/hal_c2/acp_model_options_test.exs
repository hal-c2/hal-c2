defmodule HalC2.Acp.ModelOptionsTest do
  # The options that go with a registry agent's model rather than with its session
  # (`HalC2.Acp.ModelOptions`), and what a thread does with them.
  use ExUnit.Case, async: false

  alias HalC2.Acp.ModelOptions
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  defp effort(levels, current \\ nil) do
    %{
      "id" => "effort",
      "name" => "Effort",
      "category" => "thought_level",
      "type" => "select",
      "currentValue" => current || List.last(levels),
      "options" => for(level <- levels, do: %{"value" => level, "name" => level})
    }
  end

  defp model(name), do: %{"id" => "model", "currentValue" => name}
  defp tone, do: %{"id" => "tone", "type" => "select", "currentValue" => "dry"}
  defp values(option), do: for(%{"value" => value} <- option["options"], do: value)

  defp advertised(models) do
    ModelOptions.advertise(%ModelOptions{}, %{
      "availableModels" => for({id, meta} <- models, do: %{"modelId" => id, "_meta" => meta})
    })
  end

  describe "what is kept" do
    test "a model's own options stay with it, and the session's are everyone's" do
      fast = %{"id" => "fast", "category" => "model_config", "type" => "boolean"}
      on_opus = [model("opus"), effort(["high", "max"]), tone(), fast]
      on_gpt = [model("gpt"), effort(["low"]), tone()]

      held =
        %ModelOptions{} |> ModelOptions.learn(on_opus, nil) |> ModelOptions.learn(on_gpt, nil)

      assert held.current == "gpt"
      assert ModelOptions.for_model(held, on_gpt, "gpt") == on_gpt

      # In the order the session has them, with what only Opus has after.
      assert ModelOptions.for_model(held, on_gpt, "opus") ==
               [model("gpt"), effort(["high", "max"]), tone(), fast]

      # Nothing is known of a model no session ran on.
      assert ModelOptions.for_model(held, on_gpt, "new") == on_gpt
    end

    test "options that name no model go with the one the session is on, or with none" do
      held = ModelOptions.learn(%ModelOptions{}, [effort(["low"])], "gpt")
      assert %{current: "gpt", learned: %{"gpt" => [_]}} = held
      assert %{current: nil, learned: %{"gpt" => [_]}} = ModelOptions.learn(held, [tone()], nil)
    end

    test "a value set on a model is its own, also on one no session had reported" do
      options = [model("gpt"), effort(["low", "high"]), tone()]
      held = ModelOptions.learn(%ModelOptions{}, options, nil)
      held = ModelOptions.set(held, options, "opus", "effort", "low")

      level = fn model ->
        held |> ModelOptions.for_model(options, model) |> Enum.at(1) |> Map.get("currentValue")
      end

      assert {level.("opus"), level.("gpt")} == {"low", "high"}
    end

    test "an agent that names models without end fills no more than the cap" do
      held =
        Enum.reduce(1..300, %ModelOptions{}, fn n, held ->
          ModelOptions.learn(held, [effort(["low"])], "model-#{n}")
        end)

      assert map_size(held.learned) == 256
      # One it has is still kept up to date.
      held = ModelOptions.learn(held, [effort(["high"])], "model-1")
      assert [%{"currentValue" => "high"}] = held.learned["model-1"]

      many = for n <- 1..300, do: {"model-#{n}", %{"supportsReasoningEffort" => false}}
      # The first it lists, which are the ones offered.
      first = for n <- 1..256, do: "model-#{n}"
      assert Enum.sort(Map.keys(advertised(many).advertised)) == Enum.sort(first)
    end
  end

  describe "the levels an agent advertises" do
    test "are offered as the option its session names for them" do
      held =
        advertised(%{
          "opus" => %{
            "reasoningEfforts" => [%{"value" => "high", "label" => "High"}, %{"value" => "max"}],
            "reasoningEffort" => "max"
          },
          "lite" => %{"supportsReasoningEffort" => false}
        })

      options = [model("gpt"), effort(["low"]), tone()]
      held = ModelOptions.learn(held, options, nil)

      assert [_, %{"id" => "effort", "currentValue" => "max"} = option, _] =
               ModelOptions.for_model(held, options, "opus")

      assert values(option) == ["high", "max"]
      assert ModelOptions.for_model(held, options, "lite") == [model("gpt"), tone()]

      # The one a session on it was last put on goes first, while it is still advertised.
      on_opus = [model("opus"), effort(["high", "max"], "high")]
      held = held |> ModelOptions.learn(on_opus, nil) |> ModelOptions.learn(options, nil)
      assert [_, %{"currentValue" => "high"}, _] = ModelOptions.for_model(held, options, "opus")

      # On a model without levels, another's option says what to set. With none known,
      # none is offered.
      on_lite = [model("lite"), tone()]
      held = ModelOptions.learn(held, on_lite, nil)
      assert [_, _, %{"id" => "effort"}] = ModelOptions.for_model(held, on_lite, "opus")
      assert ModelOptions.for_model(%{held | learned: %{}}, on_lite, "opus") == on_lite
    end

    test "are none when what it says of them is malformed" do
      odd = [
        %{},
        %{"reasoningEfforts" => []},
        %{"reasoningEfforts" => "high"},
        %{"reasoningEfforts" => ["high", %{"value" => 3}, %{"value" => ""}]}
      ]

      for meta <- odd, do: assert(advertised(%{"opus" => meta}).advertised == %{})

      for models <- [nil, "x", %{}, %{"availableModels" => "x"}, %{"availableModels" => ["x"]}],
          do: assert(ModelOptions.advertise(%ModelOptions{}, models).advertised == %{})
    end
  end

  describe "a registry agent" do
    setup %{tmp_dir: dir} do
      ctx =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> Acp.ready()
        |> Acp.serve_registry()

      agents = [Acp.acme_agent(ctx), Acp.acme_agent(ctx, id: "github-copilot-cli")]
      %{ctx: ctx |> Acp.publish(agents) |> Acp.run_as("acme", "acme")}
    end

    @models [["gpt", "GPT"], ["opus", "Opus"]]
    @options %{"gpt" => ["low", "medium"], "opus" => ["high", "max"]}

    test "is checked on what the thread's own session offers, not the last one's", %{ctx: ctx} do
      ctx = ctx |> acme(by_model()) |> launch("One", "opus", %{})
      ctx = launch(ctx, "Two", "gpt", %{})
      assert "completed" = say(ctx, "One", "opus", %{"effort" => "high"})
      assert "completed" = say(ctx, "Two", "gpt", %{"effort" => "low"})
      assert said(ctx, "One") =~ "opus at high"
      assert said(ctx, "Two") =~ "gpt at low"
      assert {current("opus"), current("gpt")} == {"high", "low"}

      # A level only the other model has is refused before the agent hears of it.
      assert "failed" = say(ctx, "One", "opus", %{"effort" => "low"})
    end

    test "that does not say what it offers on the new model is told every pick", %{ctx: ctx} do
      meta = %{"opus" => %{"reasoningEfforts" => [%{"value" => "high"}, %{"value" => "max"}]}}
      control = Map.merge(by_model(), %{"legacyModels" => true, "modelMeta" => meta})
      # An option without an id is none anyone can set.
      control = Map.put(control, "sessionOptions", [%{"name" => "No id"}])
      ctx = acme(ctx, control)
      Acp.check("acme")
      ctx = launch(ctx, "One", "gpt", %{"effort" => "low"})

      assert "completed" = say(ctx, "One", "opus", %{"effort" => "max"})
      assert "completed" = say(ctx, "One", "gpt", %{"effort" => "low"})
      assert "completed" = say(ctx, "One", "gpt", %{"effort" => "low"})
      assert said(ctx, "One") =~ ~r/gpt at low.*opus at max.*gpt at low.*gpt at low/s
      assert efforts(ctx, "acme") == ["low", "max", "low"]
    end

    test "that refuses a mode as invalid is sent no prompt in another", %{ctx: ctx} do
      ctx = ctx |> acme(%{"modes" => ["ask", "code"]}) |> launch("One", "default", %{})
      File.write!(Path.join(Acp.dir(ctx), "acme.option-error"), "-32602")
      assert "failed" = say(ctx, "One", "default", %{"mode" => "code"})
      assert [_] = Acp.requests(ctx, "acme", "session/prompt")
    end

    test "that switches models the older way says itself why it refused one", %{ctx: ctx} do
      control = %{
        "models" => @models,
        "legacyModels" => true,
        "resumeWithoutModels" => true,
        "refuseModels" => ["opus"],
        "refuseCode" => -32602
      }

      ctx = ctx |> acme(control) |> launch("One", "gpt", %{}) |> stop_agent("One")
      assert "failed" = say(ctx, "One", "opus", %{})
      assert List.last(Acp.runs(ctx.threads["One"]))["failure"] =~ "(model not available)"
    end

    test "that lists its models with no object around them is checked and runs", %{ctx: ctx} do
      control = %{"models" => @models, "legacyModels" => true, "modelsAsList" => true}
      ctx = acme(ctx, control)
      Acp.check("acme")
      # No model of the list is offered, only the agent's own default.
      assert %{"status" => "ready", "models" => [%{"slug" => "default"}]} =
               HalC2.Acp.entry("acme")

      ctx = launch(ctx, "One", "default", %{})
      assert "completed" = say(ctx, "One", "default", %{})
    end

    test "whose session is taken up without a word on its options still offers them",
         %{ctx: ctx} do
      ctx = ctx |> acme(Map.put(by_model(), "quietResume", true)) |> launch("One", "opus", %{})
      ctx = stop_agent(ctx, "One")
      assert "completed" = say(ctx, "One", "opus", %{})
      assert [_] = Acp.requests(ctx, "acme", "session/resume")
      assert {current("opus"), current("gpt")} == {"max", "medium"}
    end

    test "keeps each model's options over a new status check, not over another agent",
         %{ctx: ctx} do
      ctx = ctx |> acme(by_model()) |> launch("One", "opus", %{"effort" => "high"})
      assert "completed" = say(ctx, "One", "opus", %{"effort" => "high"})

      HalC2.Acp.forget("acme")
      Acp.check("acme")
      assert {current("opus"), current("gpt")} == {"high", "medium"}

      HalC2.Acp.drop("acme")
      Acp.check("acme")
      # No session was on Opus since, so it is offered what the one of the check is.
      assert current("opus") == "medium"
    end

    test "Copilot is told the effort the user picked, not the one shown before", %{ctx: ctx} do
      ctx = Acp.run_as(ctx, "copilot", "copilot")
      Acp.control(ctx, "copilot", Map.put(by_model(), "claims", "opus"))
      Acp.add_registry_instance("copilot", "github-copilot-cli")
      Acp.check("copilot")

      ctx = Acp.launch(ctx, "One", "copilot", "which model", opts("opus", %{"effort" => "high"}))
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["One"], 1)
      assert said(ctx, "One") == "model: opus at high"
      assert sets(ctx, "copilot") == [{"model", "opus"}, {"effort", "high"}]

      # The session is known to be on both from then on.
      assert "completed" = say(ctx, "One", "opus", %{}, "copilot")
      assert length(sets(ctx, "copilot")) == 2
    end

    test "Copilot is told the effort of a model it says it already runs at", %{ctx: ctx} do
      ctx = Acp.run_as(ctx, "copilot", "copilot")
      # It runs Opus at max and GPT at medium.
      claims = %{"claims" => "opus", "claimsEffort" => %{"opus" => "high", "gpt" => "low"}}
      Acp.control(ctx, "copilot", Map.merge(by_model(), claims))
      Acp.add_registry_instance("copilot", "github-copilot-cli")
      Acp.check("copilot")

      ctx = Acp.launch(ctx, "One", "copilot", "which model", opts("opus", %{"effort" => "high"}))
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["One"], 1)
      assert said(ctx, "One") == "model: opus at high"

      # The next turn, on another model of the same session.
      assert "completed" = say(ctx, "One", "gpt", %{"effort" => "low"}, "copilot")
      assert said(ctx, "One") =~ "gpt at low"
      assert efforts(ctx, "copilot") == ["high", "low"]

      # Told once, it is not told again.
      assert "completed" = say(ctx, "One", "gpt", %{"effort" => "low"}, "copilot")
      assert efforts(ctx, "copilot") == ["high", "low"]
    end

    test "Copilot that answers a switch with another effort than the one picked is told it",
         %{ctx: ctx} do
      ctx = Acp.run_as(ctx, "copilot", "copilot")
      claims = %{"claims" => "opus", "claimsEffort" => %{"opus" => "max", "gpt" => "medium"}}
      Acp.control(ctx, "copilot", Map.merge(by_model(), claims))
      Acp.add_registry_instance("copilot", "github-copilot-cli")
      Acp.check("copilot")

      ctx = Acp.launch(ctx, "One", "copilot", "which model", opts("opus", %{"effort" => "high"}))
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["One"], 1)
      assert "completed" = say(ctx, "One", "gpt", %{"effort" => "low"}, "copilot")
      assert said(ctx, "One") =~ ~r/opus at high.*gpt at low/s
      assert efforts(ctx, "copilot") == ["high", "low"]
    end
  end

  describe "an effort shown for a model the agent refused" do
    setup %{tmp_dir: dir} do
      ctx =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> Acp.ready()
        |> Acp.serve_registry()

      ctx =
        ctx
        |> Acp.publish([Acp.acme_agent(ctx, id: "github-copilot-cli")])
        |> Acp.run_as("copilot", "copilot")

      # Both models offer every level, so none is left out for not being offered.
      levels = ["low", "medium", "high"]
      own = %{"gpt" => [effort(levels, "medium")], "opus" => [effort(levels, "high")]}
      meta = Map.new(own, fn {model, [option]} -> {model, advertises(option)} end)

      Acp.control(ctx, "copilot", %{
        "models" => @models ++ [["pro", "Pro"]],
        "modelOptions" => Map.put(own, "pro", [effort(levels, "low")]),
        "modelMeta" => Map.put(meta, "pro", advertises(effort(levels, "low"))),
        "refuseModels" => ["opus", "pro"],
        "refuseCode" => -32602
      })

      Acp.add_registry_instance("copilot", "github-copilot-cli")
      Acp.check("copilot")
      %{ctx: ctx}
    end

    test "is not the one the next model runs at", %{ctx: ctx} do
      assert shown("copilot", "gpt") == "medium"
      ctx = Acp.launch(ctx, "One", "copilot", "which model", opts("opus", %{}))
      assert [%{"status" => "failed"}] = Acp.await_runs(ctx.threads["One"], 1)
      # Nothing is written for a model the session is not on.
      assert sets(ctx, "copilot") == [{"model", "opus"}]

      # Nor is the second one's, also refused, by way of the first.
      assert "failed" = say(ctx, "One", "pro", %{}, "copilot")
      assert shown("copilot", "gpt") == "medium"
      assert "completed" = say(ctx, "One", "gpt", %{}, "copilot")
      assert said(ctx, "One") =~ "gpt at medium"
      assert for({"effort", level} <- sets(ctx, "copilot"), do: level) in [[], ["medium"]]
    end
  end

  test "a mode is for planning by its name or the end of its address" do
    address = "https://agentclientprotocol.com/protocol/session-modes#"
    for mode <- ["plan", "architect", address <> "plan"], do: assert(HalC2.Acp.plan_mode?(mode))

    for mode <- ["agent", address <> "agent", "plan#agent", "planner", nil, 3],
        do: refute(HalC2.Acp.plan_mode?(mode))
  end

  defp by_model do
    own = Map.new(@options, fn {model, levels} -> {model, [effort(levels)]} end)
    %{"models" => @models, "modelOptions" => own}
  end

  defp acme(ctx, control) do
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    ctx
  end

  defp opts(model, options),
    do: [model: model, options: for({id, value} <- options, do: %{"id" => id, "value" => value})]

  defp launch(ctx, title, model, options) do
    ctx = Acp.launch(ctx, title, "acme", "which model", opts(model, options))
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads[title], 1)
    ctx
  end

  # Sends a message with a model and options, and says how its turn ended.
  defp say(ctx, title, model, options, instance \\ "acme") do
    thread = ctx.threads[title]
    count = length(Acp.runs(thread))
    selection = Map.new([{"instanceId", instance} | string_keys(opts(model, options))])
    Acp.follow_up(ctx, title, "which model", %{"modelSelection" => selection})
    List.last(Acp.await_runs(thread, count + 1))["status"]
  end

  defp string_keys(opts), do: for({key, value} <- opts, do: {to_string(key), value})

  defp said(ctx, title), do: Acp.assistant_text(ctx.threads[title])

  defp sets(ctx, agent) do
    for %{"params" => set} <- Acp.requests(ctx, agent, "session/set_config_option"),
        do: {set["configId"], set["value"]}
  end

  defp efforts(ctx, agent), do: for({"effort", value} <- sets(ctx, agent), do: value)

  defp advertises(option),
    do: %{"reasoningEfforts" => option["options"], "reasoningEffort" => option["currentValue"]}

  # The level the composer shows for a model.
  defp current(model), do: shown("acme", model)

  defp shown(agent, model) do
    option = Enum.find(HalC2.Acp.session_options(agent, model), &(&1["id"] == "effort"))
    option["currentValue"]
  end

  defp stop_agent(ctx, title) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, ctx.threads[title])
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    ctx
  end
end

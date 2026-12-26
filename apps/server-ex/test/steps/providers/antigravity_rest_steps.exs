defmodule HalC2.Steps.Providers.AntigravityRest do
  @moduledoc """
  More steps for `features/providers/antigravity.feature`, on the environment and the
  helpers of `HalC2.Steps.Providers.Antigravity`: Google's runtime is the scripted fake
  (`HalC2.Test.FakeAcp` with `googleAuth`), and nothing reaches the network.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.Antigravity
  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @instance "antigravity"

  # --- signing in without global skills folders ----------------------------------------

  @skills [["config", "skills"], ["antigravity-cli", "skills"]]

  # A slash is an alternative in a step's plain text, so the ones with paths are patterns.
  step ~r{^the user has no .gemini/config/skills or .gemini/antigravity-cli/skills folder$},
       context do
    home = Mc.Host.home(context)
    for rel <- @skills, do: refute(File.exists?(Path.join([home, ".gemini" | rel])))
    Map.put(context, :user_home, home)
  end

  step "the user signs in to Antigravity", context do
    context = Steps.start_sign_in(context)
    assert Steps.browser(context.flow, %{"code" => "google-code"}) =~ "Sign-in succeeded"
    Steps.await_auth(context, ["succeeded", "failed"])
  end

  step "the session starts and its models load", context do
    assert %{"phase" => "succeeded"} = context.auth
    entry = Steps.await_signed_in(context, @instance)
    assert [%{"slug" => "fake/one"}] = entry["models"]
    context
  end

  step "a global skills folder created later is read on the next start", context do
    profile = Antigravity.profile(@instance)

    for rel <- @skills do
      skill = Path.join([context.user_home, ".gemini" | rel] ++ ["deploy"])
      File.mkdir_p!(skill)
      File.write!(Path.join(skill, "SKILL.md"), "---\nname: deploy\n---\nShip it.\n")
    end

    context = context |> FakeAcp.thread("Work") |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")

    for rel <- @skills,
        do: assert(File.read!(Path.join([profile | rel] ++ ~w(deploy SKILL.md))) =~ "Ship it.")

    context
  end

  # --- a model saved with its level ----------------------------------------------------

  # The account lists the family, whose levels are the session's own option.
  @families [
    %{
      "id" => "model",
      "name" => "Model",
      "type" => "select",
      "category" => "model",
      "currentValue" => "gemini-3.5-pro",
      "options" => [
        %{"value" => "gemini-3.5-pro", "name" => "Gemini 3.5 Pro"},
        %{"value" => "gemini-3.8-flash", "name" => "Gemini 3.8 Flash"}
      ]
    },
    %{
      "id" => "level",
      "name" => "Thinking",
      "type" => "select",
      "category" => "thought_level",
      "currentValue" => "HIGH",
      "options" => [
        %{"value" => "LOW", "name" => "Low"},
        %{"value" => "HIGH", "name" => "High"}
      ]
    }
  ]

  step ~r/^an Antigravity thread was saved with the model "(?<model>[^"]+)"$/,
       %{args: [model]} = context do
    FakeAcp.configure(context, &Map.put(&1, "configOptions", @families))
    context = Steps.signed_in(context)
    Antigravity.put_account(@instance, HalC2.Acp.session_models(%{"configOptions" => @families}))

    FakeAcp.thread(context, "Work", "full-access", %{
      "modelSelection" => %{"instanceId" => @instance, "model" => model}
    })
  end

  step "the thread sends its next message", context do
    context = FakeAcp.send_message(context, "hello")
    FakeAcp.await_runs(context, 1)
    context
  end

  step ~r/^the turn runs on "(?<model>[^"]+)" with the thinking level "(?<level>[^"]+)"$/,
       %{args: [model, level]} = context do
    state = FakeAcp.await_run(context, "completed")
    [models, levels] = @families
    named = fn option, name -> Enum.find(option["options"], &(&1["name"] == name))["value"] end

    # What the agent was told before the prompt, in order.
    calls =
      for %{"recv" => %{"method" => method, "params" => params}} <- FakeAcp.log(context),
          method in ["session/set_config_option", "session/prompt"],
          do: {params["configId"], params["value"]}

    assert calls == [
             {"model", named.(models, model)},
             {"level", named.(levels, level)},
             {nil, nil}
           ]

    # The thread says nothing of another model: it is the one saved, by its new name.
    assert [run] = HalC2.StreamState.list(state, "run")
    assert run["appliedModel"] == named.(models, model)
    refute Enum.any?(Steps.turn_items(state), &(&1["type"] == "system_notice"))
    context
  end

  # --- reads HAL-C2 served -------------------------------------------------------------

  step ~r/^an Antigravity subagent asks HAL-C2 to read "(?<path>[^"]+)"$/,
       %{args: [path]} = context do
    subagent = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "batch-1",
      "title" => "Running start_subagent",
      "status" => "in_progress"
    }

    read = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "read-1",
      "title" => "Read #{path}",
      "kind" => "read",
      "status" => "in_progress",
      "locations" => [%{"path" => Path.join(World.project(context).root, path)}]
    }

    failed = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "read-1",
      "status" => "failed",
      "content" => [
        %{
          "type" => "content",
          "content" => %{"type" => "text", "text" => "Tool execution failed"}
        }
      ]
    }

    # What the subagent does once it has its answer.
    looked = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "look-1",
      "title" => "git status",
      "kind" => "execute",
      "status" => "completed",
      "rawInput" => %{"command" => "git status"}
    }

    context
    |> Steps.script_turn(%{
      "match" => "check the cart",
      "steps" => [
        %{"update" => subagent},
        %{"update" => read},
        %{"request" => %{"method" => "fs/read_text_file", "params" => %{"path" => path}}},
        %{"update" => looked},
        %{"waitFile" => "fail-read"},
        %{"update" => failed},
        %{"text" => "Done."}
      ]
    })
    |> Map.put(:read_path, path)
  end

  step ~r/^HAL-C2 (?<served>served it|refused it as outside the workspace)$/,
       %{args: [served]} = context do
    root = World.project(context).root
    dir = Path.join(root, Path.dirname(context.read_path))

    if served == "served it" do
      File.mkdir_p!(dir)
    else
      File.ln_s!(Mc.tmp_dir(context.mc, "outside"), dir)
    end

    File.write!(Path.join(root, context.read_path), "export const cart = []\n")
    context = Steps.run_turn(context, "check the cart")
    thread = World.thread_id(context, "Work")

    state =
      World.await_stream(thread, fn state ->
        if Enum.any?(Steps.turn_items(state), &(&1["type"] == "command_execution")), do: state
      end)

    assert [answer] = FakeAcp.answers(context)
    assert Map.has_key?(answer, "result") == (served == "served it")
    Map.put(context, :served_read, read_item(state))
  end

  step ~r/^Antigravity later reports the read failed with "(?<error>[^"]+)"$/, context do
    context = Steps.release_file(context, "fail-read")
    Map.put(context, :turn_state, FakeAcp.await_run(context, "completed"))
  end

  step "the read is shown completed from the moment it was served, without the error",
       context do
    assert %{"status" => "completed", "completedAt" => at} = context.served_read
    assert is_binary(at)
    assert read_item(context.turn_state) == context.served_read
    refute inspect(Steps.turn_items(context.turn_state)) =~ "Tool execution failed"
    context
  end

  step "the read is shown failed", context do
    assert %{"status" => "running"} = context.served_read
    assert %{"status" => "failed"} = read_item(context.turn_state)
    context
  end

  defp read_item(state) do
    assert [read] = Enum.filter(Steps.turn_items(state), &(&1["type"] == "file_search"))
    read
  end
end

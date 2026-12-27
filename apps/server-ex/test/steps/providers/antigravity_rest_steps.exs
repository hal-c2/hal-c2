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

  # --- how a turn ends -------------------------------------------------------------------

  step "Antigravity is started once for it", context do
    FakeAcp.await_run(context, "failed")
    assert [_] = FakeAcp.starts(context)
    context
  end

  step "the turn fails at once asking the user to sign in from Settings", context do
    state = FakeAcp.await_run(context, "failed")
    assert Steps.last_error(state) =~ Antigravity.sign_in_required()
    assert [_] = HalC2.StreamState.list(state, "run")
    # Nothing was tried again: no more than one session was asked for.
    assert length(FakeAcp.received(context, "session/new")) <= 1
    assert Steps.prompts(context) == []
    context
  end

  step "Google ends an Antigravity turn on a rate limit that names a retry delay of 90 seconds",
       context do
    Steps.recorded_turn(
      context,
      "Error 429, Message: Resource has been exhausted (e.g. check quota)., " <>
        "Status: RESOURCE_EXHAUSTED, Details: [map[reason:RATE_LIMIT_EXCEEDED] " <>
        "map[@type:type.googleapis.com/google.rpc.RetryInfo retryDelay:90s]]"
    )
  end

  step "the thread is limited until 90 seconds after the answer", context do
    Steps.limited_for(context, "Resource has been exhausted", 90_000)
  end

  step "it resumes on its own once the limit clears", context do
    row = context.limited_row
    {:ok, reset, _} = DateTime.from_iso8601(row["usageLimitResetAt"])

    recovery = %{
      "runId" => row["latestRunId"],
      "resetAt" => row["usageLimitResetAt"],
      "autoResume" => true
    }

    resume = fn ms ->
      HalC2.Orchestration.LimitRecovery.command(
        Map.put(row, "limitRecovery", recovery),
        true,
        DateTime.to_unix(reset, :millisecond) + ms
      )
    end

    assert resume.(-1_000) == nil
    assert %{"type" => "message.dispatch"} = resume.(1_000)
    context
  end

  @recorded %{
    "a spent quota" =>
      {"usage_limit", "You have reached your Antigravity quota for this period.",
       "Error 429, Message: Quota exhausted for test model., Status: RESOURCE_EXHAUSTED, " <>
         "Details: [map[metadata:map[quotaResetDelay:3600s] reason:QUOTA_EXHAUSTED]]"},
    "an invalid request" =>
      {"provider_error", "Request contains an invalid argument.",
       "Error 400, Message: Request contains an invalid argument., " <>
         "Status: INVALID_ARGUMENT, Details: []"}
  }

  step ~r/^Antigravity ends a turn normally after recording (?<error>.+)$/,
       %{args: [error]} = context do
    {class, message, recorded} = Map.fetch!(@recorded, error)
    context |> Steps.recorded_turn(recorded) |> Map.put(:recorded, {class, message})
  end

  step "the turn fails with that error", context do
    {class, message} = context.recorded
    state = FakeAcp.await_run(context, "failed")
    assert Steps.last_error(state) == message

    assert %{"failure" => %{"class" => ^class, "message" => ^message}} =
             Enum.find(Steps.turn_items(state), &(&1["type"] == "error"))

    # What Antigravity said is still the turn's reply.
    assert inspect(Steps.turn_items(state)) =~ "I could not go on."
    context
  end

  # --- a turn that says nothing ------------------------------------------------------------

  step "an Antigravity turn has sent nothing and waits on no question, tool or subagent",
       context do
    World.put_app_env(:antigravity_silence_timeout_ms, 1_000)
    context |> Steps.hang_turn() |> Steps.await_prompt() |> Map.put(:antigravity_silent, true)
  end

  # "15 minutes pass" (`HalC2.Steps.Settings.ScheduledTasks`): the limit is a second here,
  # from the prompt on.
  @doc false
  def silence_passes(context),
    do: Map.put(context, :run_state, FakeAcp.await_run(context, "failed"))

  step "the turn fails and the stalled runtime is stopped", context do
    assert Steps.last_error(context.run_state) =~ "Antigravity stopped responding"
    assert Steps.wait_for(fn -> Steps.process_stopped?(context) end)
    context
  end

  step "the next message starts a fresh runtime", context do
    assert [%{"pid" => stalled}] = FakeAcp.starts(context)
    context = FakeAcp.send_message(context, "hello")
    FakeAcp.await_run(context, "completed")
    assert [%{"pid" => ^stalled}, %{"pid" => fresh}] = FakeAcp.starts(context)
    assert fresh != stalled
    context
  end

  step "an Antigravity turn is waiting for the user to answer a request", context do
    ask = %{"toolCallId" => "cmd-1", "title" => "npm test", "kind" => "execute"}
    context = waiting_turn(context, [%{"permission" => ask}], "approval-required")
    FakeAcp.await_request(context)
    context
  end

  step "an Antigravity turn is running a tool", context do
    call = %{"toolCallId" => "cmd-1", "title" => "npm test", "kind" => "execute"}
    context |> waiting_turn([started(call), %{"hang" => true}]) |> await_item("command_execution")
  end

  step "an Antigravity turn is running a subagent", context do
    call = %{"toolCallId" => "sub-1", "title" => "Running start_subagent", "kind" => "other"}
    context |> waiting_turn([started(call), %{"hang" => true}]) |> await_item("subagent")
  end

  # The limit runs out as the turn waits, and again and again after that.
  step "15 minutes pass without output", context do
    limit = 50
    World.put_app_env(:antigravity_silence_timeout_ms, limit)
    pid = Steps.runtime(context)

    %{turn: %{heard_at: from, ids: %{run: run}}} =
      :sys.replace_state(pid, &update_in(&1.turn.heard_at, fn at -> at - limit end))

    send(pid, {:antigravity_silence, run})

    assert Steps.wait_for(fn ->
             case :sys.get_state(pid) do
               %{turn: %{heard_at: at}} -> at > from + 3 * limit
               %{turn: nil} -> :ended
             end
           end)

    Map.put(context, :antigravity_waited, true)
  end

  # "the turn is still running" (`HalC2.Steps.Providers.Antigravity`).
  @doc false
  def still_running(context) do
    assert %{turn: %{}, prompt: true, conn: conn} = :sys.get_state(Steps.runtime(context))
    assert Process.alive?(conn)
    assert [%{"status" => status}] = World.runs(context, "Work")
    assert status in ~w(running waiting)
    context
  end

  # --- Stop and what runs in the background ------------------------------------------------

  @dev %{
    "toolCallId" => "cmd-dev",
    "title" => "npm run dev",
    "kind" => "execute",
    "rawInput" => %{"command" => "npm run dev"}
  }

  step "Antigravity's turn ended while a command it started is still running in the background",
       context do
    context =
      context
      |> Map.put(:antigravity_command, true)
      |> waiting_turn([started(@dev), %{"text" => "Started it."}])

    FakeAcp.await_run(context, "completed")
    in_background(context)
  end

  step "the user stops that command", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Work")
      })

    context
  end

  step "the command is no longer shown as running in the background", context do
    World.await_row(
      World.thread_id(context, "Work"),
      &((&1["runningBackgroundTasks"] || []) == [])
    )

    context
  end

  step "the Antigravity process is closed", context do
    assert Steps.wait_for(fn -> Steps.process_stopped?(context) end)
    context
  end

  step "an Antigravity turn is running with a command it started in the background", context do
    context
    |> Map.put(:antigravity_command, true)
    |> waiting_turn([started(@dev), %{"waitCancel" => true}])
    |> await_command("running")
  end

  step "the turn is cancelled", context do
    FakeAcp.await_run(context, "interrupted")
    assert [_] = FakeAcp.received(context, "session/cancel")
    context
  end

  @doc false
  def command_kept(context) do
    context = context |> await_command("running") |> in_background()
    assert %{conn: conn} = :sys.get_state(Steps.runtime(context))
    assert is_pid(conn) and Process.alive?(conn)
    context
  end

  # --- /compact ------------------------------------------------------------------------------

  step ~r{^the user sends "/compact" with no attachments$}, context do
    context = FakeAcp.send_message(context, "/compact")
    Map.put(context, :run_state, FakeAcp.await_run(context, "failed"))
  end

  step "the user is told Antigravity cannot compact its conversation", context do
    assert %{"title" => "Cannot compact this conversation", "failure" => failure} =
             Enum.find(Steps.turn_items(context.run_state), &(&1["type"] == "error"))

    assert failure["message"] == "This provider does not support context compaction."
    # Antigravity would have answered it as any message.
    assert [_] = Steps.prompts(context)
    context
  end

  step "the work log does not show \"Context compacted\"", context do
    refute Enum.any?(Steps.turn_items(context.run_state), &(&1["type"] == "compaction"))
    context
  end

  # --- helpers ------------------------------------------------------------------------------

  # A thread whose turn runs `steps`.
  defp waiting_turn(context, steps, mode \\ "full-access") do
    context
    |> Steps.script_turn(%{"match" => "long task", "steps" => steps})
    |> Steps.signed_in()
    |> FakeAcp.thread("Work", mode)
    |> FakeAcp.send_message("long task")
  end

  defp started(call) do
    %{"update" => Map.merge(call, %{"sessionUpdate" => "tool_call", "status" => "in_progress"})}
  end

  defp await_item(context, type, status \\ "running") do
    World.await_stream(World.thread_id(context, "Work"), fn state ->
      Enum.any?(Steps.turn_items(state), &(&1["type"] == type and &1["status"] == status))
    end)

    context
  end

  @doc false
  def await_command(context, status), do: await_item(context, "command_execution", status)

  defp in_background(context) do
    World.await_row(World.thread_id(context, "Work"), fn row ->
      row["activeRunId"] == nil and match?([_], row["runningBackgroundTasks"])
    end)

    context
  end
end

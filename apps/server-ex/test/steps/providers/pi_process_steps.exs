defmodule HalC2.Steps.Providers.PiProcess do
  @moduledoc """
  Steps for the Pi process and its session across stops, for the scenarios of
  `features/providers/pi.feature` about what a stopped, released or restarted Pi leaves.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  defp install(context, config), do: FakeAcp.install_pi(context, config, enabled: true)

  defp with_turns(context, turns),
    do: install(context, %{"turns" => turns ++ FakeAcp.pi_turns()})

  # Sends `text` and waits for the run it started, the thread's newest, to complete.
  defp turn(context, text, title \\ nil) do
    title = title || context.thread
    before = for run <- runs(context, title), do: run["id"]
    context = FakeAcp.send_message(context, text, title)

    run =
      World.await_stream(World.thread_id(context, title), fn state ->
        state
        |> StreamState.list("run")
        |> Enum.find(&(&1["id"] not in before and &1["status"] in ~w(completed failed)))
      end)

    assert run["status"] == "completed"
    context
  end

  defp runs(context, title) do
    context |> World.stream(title) |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
  end

  defp replies(context, title) do
    for m <-
          context
          |> World.stream(title)
          |> StreamState.list("message")
          |> Enum.sort_by(& &1["createdAt"]),
        m["role"] == "assistant",
        do: m["text"]
  end

  # The file Pi keeps the thread's conversation in, as the thread names it.
  defp session_file(context) do
    state = World.stream(context, context.thread)
    thread = StreamState.get(state, "thread")[World.thread_id(context, context.thread)]
    provider_thread = StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]
    get_in(provider_thread, ["nativeThreadRef", "nativeId"])
  end

  # The Pi processes that served threads, not those that read models or copied a session.
  defp served(context) do
    Enum.filter(
      FakeAcp.starts(context),
      &("rpc" in &1["argv"] and "--no-session" not in &1["argv"] and "--fork" not in &1["argv"])
    )
  end

  # Lets go of the thread's idle Pi, as `HalC2.Orchestration.IdleSessions` does.
  defp release(context) do
    [{runtime, _}] =
      Registry.lookup(HalC2.Pi.Registry, World.thread_id(context, context.thread))

    GenServer.call(runtime, :release)
  end

  # Waits until a process the fake named at its start is gone. Its end reaches nobody here,
  # as the MC that waited on it may be gone too, so it is asked for.
  defp gone(pid, tries \\ 200) do
    case System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true) do
      {_, 0} when tries > 0 ->
        receive(do: (:never -> :ok), after: (50 -> gone(pid, tries - 1)))

      {_, 0} ->
        flunk("Pi (pid #{pid}) is still running")

      _ ->
        :ok
    end
  end

  # --- stopping ---

  # Pi as the MC runs it outside the tests, where it outlives the MC.
  step "a Pi extension does work of its own when its session shuts down", context do
    Application.put_env(:hal_c2, :durable_programs, true)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
    context |> install(%{"shutdownWork" => 0.7}) |> FakeAcp.thread() |> turn("hello Pi")
  end

  step "the Pi session is stopped", context do
    assert :ok = release(context)
    [%{"pid" => pid}] = served(context)

    gone(pid)
    context
  end

  step "Pi is asked to stop before its input is closed", context do
    assert [%{"input_open" => true}] =
             for(%{"shutdown" => "asked"} = asked <- FakeAcp.log(context), do: asked)

    context
  end

  step "the extension's shutdown work finishes before Pi exits", context do
    assert ["asked", "done"] = for(%{"shutdown" => at} <- FakeAcp.log(context), do: at)
    context
  end

  # --- what Pi's commands know ---

  step "two Pi threads work in the same folder", context do
    name = %{
      "match" => "name your thread",
      "steps" => [%{"shell" => ~s(printf %s "$HAL_C2_THREAD_ID")}]
    }

    context = context |> with_turns([name]) |> FakeAcp.thread("One") |> FakeAcp.thread("Two")
    context = context |> turn("hello Pi", "One") |> turn("hello Pi", "Two")
    assert [%{"cwd" => folder}, %{"cwd" => folder}] = served(context)
    context
  end

  step "each launches a command", context do
    context |> turn("name your thread", "One") |> turn("name your thread", "Two")
  end

  step "each command inherits its own thread identifier in the environment", context do
    ids = for title <- ["One", "Two"], do: World.thread_id(context, title)
    assert ids == Enum.uniq(ids)
    assert ids == for(title <- ["One", "Two"], do: List.last(replies(context, title)))
    context
  end

  # --- a prompt no agent turn comes from ---

  step "a Pi extension registers an input handler that consumes a prompt without starting an agent turn",
       context do
    # The idle checks that settle such a turn, which are seconds apart, come quickly.
    Application.put_env(:hal_c2, :pi_turn_watchdog_ms, 100)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :pi_turn_watchdog_ms) end)

    context |> install(%{"handledCommands" => ["note to self"]}) |> FakeAcp.thread()
  end

  step "the user sends a prompt that the handler consumes", context do
    FakeAcp.send_message(context, "note to self: buy milk")
  end

  # The same Pi then answers the next message, in a run of its own.
  step "the run settles cleanly instead of remaining in the Running state", context do
    FakeAcp.await_runs(context, 1)
    assert [%{"status" => "completed"}] = runs(context, context.thread)

    items = context |> World.stream(context.thread) |> StreamState.list("turn-item")
    assert Enum.filter(items, &(&1["type"] == "error" or &1["status"] == "failed")) == []

    context = turn(context, "hello again")
    assert List.last(replies(context, context.thread)) =~ "Reply to hello again"
    assert [_] = served(context)
    context
  end

  # --- dialogs without a title ---

  # Each dialog, and the heading and the question it is to show.
  @untitled [
    {%{"title" => ""}, "Question", "Question"},
    {%{"title" => " \t\n"}, "Question", "Question"},
    {%{}, "Question", "Question"},
    {%{"title" => "  ", "placeholder" => "feature/…"}, "Question", "feature/…"}
  ]

  step "a Pi extension sends an input dialog whose title is blank or whitespace", context do
    steps =
      for {fields, _heading, _question} <- @untitled,
          do: %{"ui" => Map.put(fields, "method", "input"), "say" => "Got: "}

    context |> with_turns([%{"match" => "ask me", "steps" => steps}]) |> FakeAcp.thread()
  end

  step "the MC turns that dialog into a user input request", context do
    context = FakeAcp.send_message(context, "ask me")
    Map.put(context, :pending_request, FakeAcp.await_request(context))
  end

  step "the request uses {string} for any missing heading or prompt text and stays answerable without failing the turn",
       %{args: ["Question"]} = context do
    for {{_fields, heading, asked}, at} <- Enum.with_index(@untitled, 1) do
      item =
        World.await_stream(World.thread_id(context, context.thread), fn state ->
          items = StreamState.list(state, "turn-item")
          asks = Enum.filter(items, &(&1["type"] == "user_input_request"))
          if length(asks) == at, do: Enum.max_by(asks, & &1["ordinal"])
        end)

      assert [%{"id" => id, "header" => ^heading, "question" => ^asked}] = item["questions"]

      FakeAcp.respond(context, item["requestId"], %{"answers" => %{id => "answer #{at}"}})
    end

    FakeAcp.await_run(context, "completed")

    assert for(%{"ui_answer" => %{"value" => value}} <- FakeAcp.log(context), do: value) ==
             for(at <- 1..length(@untitled), do: "answer #{at}")

    context
  end

  # --- sessions ---

  defp three_turns(context) do
    context = context |> install(%{}) |> FakeAcp.thread()
    context = Enum.reduce(~w(first second third), context, &turn(&2, &1))
    Map.merge(context, %{current_thread: context.thread, pi_session: session_file(context)})
  end

  # The MC and the thread's Pi are both gone; the next one starts with nothing open.
  defp restart(context) do
    pids = for %{"pid" => pid} <- served(context), do: pid
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    Enum.each(pids, &gone/1)
    context
  end

  step "a Pi thread with three turns whose Pi session was released", context do
    context = three_turns(context)
    assert :ok = release(context)
    assert Registry.lookup(HalC2.Pi.Registry, World.thread_id(context, context.thread)) == []
    context
  end

  step "a Pi thread that was reverted to its first turn", context do
    context = three_turns(context)
    context = World.rollback(context, context.thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  # The MC keeps the thread's history itself; Pi's file is read again when the thread's
  # next turn opens it.
  step "the MC restarts and the thread is read back from Pi's session file", context do
    context = context |> restart() |> turn("where are we")
    assert [_, _] = served(context)
    context
  end

  step "only the turns on Pi's current branch are shown", context do
    branch =
      for %{"id" => id, "message" => %{"role" => "user", "content" => text}} <-
            JSON.decode!(File.read!(session_file(context)))["entries"],
          do: {id, text}

    assert ["first", "where are we"] = for({_id, text} <- branch, do: text)

    state = World.stream(context, context.thread)
    shown = for run <- runs(context, context.thread), run["status"] != "rolled_back", do: run
    turns = StreamState.list(state, "provider-turn")

    natives =
      for run <- shown do
        turn = Enum.find(turns, &(&1["nodeId"] == run["rootNodeId"]))
        get_in(turn, ["nativeTurnRef", "nativeId"])
      end

    assert natives == for({id, _text} <- branch, do: id)
    assert session_file(context) != context.pi_session

    assert List.last(replies(context, context.thread)) ==
             "Reply to where are we after [first]"

    context
  end
end

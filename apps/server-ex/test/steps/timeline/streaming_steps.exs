defmodule HalC2.Steps.Timeline.Streaming do
  @moduledoc """
  Steps for `features/timeline/streaming.feature`. The fake Codex writes its reply in
  pieces ("stream paragraphs", "stream a reply") and waits at a gate between pieces
  until the step has seen what the MC wrote so far, so every intermediate state of
  the reply is observed without timers.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step ~r/^the project streams responses by (?<mode>paragraph|turn)$/,
       %{args: [mode]} = context do
    stream_responses_by(context, mode)
  end

  step "the agent writes a reply of three paragraphs", context do
    texts =
      follow(context, "stream paragraphs", fn state, texts ->
        case reply(state) do
          "One.\n\n" -> World.open_gate(context, "go-1")
          "One.\n\nTwo.\n\n" -> World.open_gate(context, "go-2")
          _ -> :ok
        end

        record(state, texts)
      end)

    Map.put(context, :texts, texts)
  end

  step "each paragraph appears once it is finished", context do
    assert ["One.\n\n", "One.\n\nTwo.\n\n", "One.\n\nTwo.\n\n```\ncode\n```\n\nThree."] =
             Enum.reject(context.texts, &(&1 == ""))

    context
  end

  step "an unfinished code block is held back until it closes", context do
    for text <- context.texts,
        String.contains?(text, "```\ncode"),
        do: assert(String.contains?(text, "code\n```"))

    context
  end

  # --- a pause --------------------------------------------------------------------------

  # Codex writes a paragraph, says nothing more of it, and waits at the gate "go-1".
  step "the agent has written a paragraph and stopped writing mid-turn", context do
    # Until the next step the pause is not over, however slow this machine is.
    World.put_app_env(:paragraph_pause_ms, :timer.hours(1))
    title = World.current(context)
    {{:ok, _}, context} = World.send_message(context, title, "stream and pause")
    World.await_state(context, title, &(reply(&1) == "First.\n\n"))

    {_pid, runtime} = World.codex_runtime(context, title)
    assert Map.values(runtime.buffer) == ["The second one."]
    context
  end

  # The clock is moved, not waited for: the runtime last heard text 800 ms ago as its
  # flush timer goes off.
  step "about 800 milliseconds pass with nothing new", context do
    Application.delete_env(:hal_c2, :paragraph_pause_ms)
    {pid, _runtime} = World.codex_runtime(context, World.current(context))

    :sys.replace_state(pid, fn state ->
      %{state | heard_at: Map.new(state.heard_at, fn {key, at} -> {key, at - 800} end)}
    end)

    send(pid, :flush)
    :sys.get_state(pid)
    context
  end

  step "the paragraph is shown while the turn is still running", context do
    title = World.current(context)
    state = World.state(context, title)
    assert reply(state) == "First.\n\nThe second one."
    assert [%{"status" => "running"}] = StreamState.list(state, "run")

    # Nothing is held, so the thread has no timer; what follows goes on where it stopped.
    {_pid, runtime} = World.codex_runtime(context, title)
    assert %{buffer: held, flush_timer: nil} = runtime
    assert held == %{}
    World.open_gate(context, "go-1")
    done? = &match?([%{"status" => "completed"}], StreamState.list(&1, "run"))
    state = World.await_state(context, title, done?)
    assert reply(state) == "First.\n\nThe second one. It goes on.\n\nThird."
    context
  end

  # --- the MC's clock --------------------------------------------------------------------
  # The client's half (reading the clock, painting the time) is each client's own; here a
  # client an hour behind counts with nothing but what the MC sent it.

  step "the client's clock is an hour behind the MC", context do
    # The MC is this test's own process, so its clock is the test's.
    clock = fn -> DateTime.add(DateTime.utc_now(), -1, :hour) end
    Mc.ensure(HalC2.Settings)

    client =
      World.client(context)
      |> Mc.sub(9, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await_config(client, 9)
    {:ok, mc_time, 0} = DateTime.from_iso8601(frame["config"]["serverTime"])
    ahead = DateTime.diff(mc_time, clock.(), :millisecond)

    context
    |> World.put_client(client)
    |> Map.put(:mc_now, fn -> DateTime.add(clock.(), ahead, :millisecond) end)
  end

  step "a turn has been running for thirty seconds on the MC", context do
    World.numbered_run(context, World.current(context), 1, "running", %{
      "startedAt" => World.iso_from_now(-30_000)
    })
  end

  step "the thread shows thirty seconds of work and keeps counting", context do
    [run] = World.entities(context, World.current(context), "run")
    {:ok, started, 0} = DateTime.from_iso8601(run["startedAt"])
    first = DateTime.diff(context.mc_now.(), started, :millisecond)

    # Thirty seconds and what the scenario itself took, never an hour more or less.
    assert first in 29_000..90_000
    assert DateTime.diff(context.mc_now.(), started, :millisecond) >= first
    context
  end

  # --- timeline/markdown.feature: a line that starts with inline triple-backtick code ---

  step "response streaming is set to paragraph mode", context do
    stream_responses_by(context, "paragraph")
  end

  step "an assistant streams a paragraph whose line starts with inline triple-backtick code followed by more paragraphs",
       context do
    Map.put(context, :texts, follow_releasing(context, "stream inline code"))
  end

  step "that line is not treated as an opening code fence", context do
    assert hd(context.texts) == "```npm ci``` installs it.\n\n"
    context
  end

  step "subsequent paragraphs continue streaming incrementally as they arrive", context do
    first = "```npm ci``` installs it.\n\n"
    assert context.texts == [first, first <> "Two.\n\n", first <> "Two.\n\nThree."]
    context
  end

  # The fake writes "Intro." and the title "## Plan", pauses, writes the plan's two lines
  # and the title "**Risks**", pauses, then writes the text under it. Each new reply text
  # the step sees lets the agent go on.
  step "the agent writes a section title and pauses before its paragraph", context do
    Map.put(context, :texts, follow_releasing(context, "stream titles"))
  end

  step "the title does not appear on its own", context do
    for text <- context.texts,
        do: refute(Regex.match?(~r/(## Plan|\*\*Risks\*\*)\n*$/, text), inspect(text))

    context
  end

  step "the title appears with the first lines of its paragraph", context do
    assert Enum.find(context.texts, &String.contains?(&1, "## Plan")) =~
             "## Plan\n\nFirst step.\nSecond step."

    assert Enum.find(context.texts, &String.contains?(&1, "**Risks**")) =~ "**Risks**\n\nNone."
    context
  end

  step "the agent writes a section title and then finishes the turn", context do
    Map.put(context, :texts, follow_releasing(context, "stream a title last"))
  end

  # Held while the turn ran, then written when it ended.
  step "the title appears", context do
    assert context.texts == ["Done.\n\n", "Done.\n\n## Next steps\n\n"]
    context
  end

  step "the agent writes a reply", context do
    texts =
      follow(context, "stream a reply", fn state, texts ->
        tool =
          Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "command_execution"))

        plan = Enum.find(StreamState.list(state, "plan"), & &1["steps"])

        # The command's output and the plan are already there; the text is not.
        if tool && tool["outputSize"] == 6 && plan && texts[:during_tool] == nil do
          World.open_gate(context, "go-1")
          record(state, Map.put(texts, :during_tool, reply(state)))
        else
          record(state, texts)
        end
      end)

    Map.put(context, :texts, texts)
  end

  step "no reply text appears until the agent finishes writing it", context do
    assert Enum.reject(context.texts.seen, &(&1 == "")) == [
             "Working on it.\n\nStill going.\n\nDone."
           ]

    context
  end

  step "tool calls and plans still appear as they happen", context do
    # Seen while the command ran and the plan was set: the reply had no text yet.
    assert Map.fetch!(context.texts, :during_tool) in [nil, ""]
    context
  end

  # What a pause shows is `the agent has written a paragraph…`'s; here the agent waits at
  # its gates, which on a slow machine must not count as one.
  defp stream_responses_by(context, mode) do
    World.put_app_env(:paragraph_pause_ms, :timer.hours(1))
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    project = World.project(context).id
    overrides = %{project => %{"responseStreamingMode" => mode}}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    context
  end

  # Sends `text` and calls `fun.(state, acc)` on every commit to the thread until its
  # run completes; `record/2` keeps the distinct reply texts in order.
  defp follow(context, text, fun) do
    title = World.current(context)
    {{:ok, _}, context} = World.send_message(context, title, text)
    id = World.thread_id(context, title)
    loop(id, World.stream(context, title), fun, %{seen: []})
  end

  # Follows `text`'s reply, opening the gate "go-N" once the step has seen N distinct
  # non-empty reply texts.
  defp follow_releasing(context, text) do
    shown = &length(Enum.reject(&1, fn text -> text == "" end))

    context
    |> follow(text, fn state, acc ->
      %{seen: seen} = next = record(state, acc)
      if shown.(seen) > shown.(acc.seen), do: World.open_gate(context, "go-#{shown.(seen)}")
      next
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp loop(id, state, fun, acc) do
    acc = fun.(state, acc)

    if Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "completed")) do
      if Map.keys(acc) == [:seen], do: acc.seen, else: acc
    else
      receive do
        {:hal_c2_stream, ^id, _} ->
          loop(id, HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), fun, acc)
      after
        5_000 -> flunk("the reply stopped at #{inspect(acc)}")
      end
    end
  end

  defp record(state, texts) when is_list(texts), do: record(state, %{seen: texts})[:seen]

  defp record(state, %{seen: seen} = acc) do
    text = reply(state)

    if text in [nil, List.last(seen)],
      do: acc,
      else: %{acc | seen: seen ++ [text]}
  end

  defp reply(state) do
    Enum.find_value(
      StreamState.list(state, "message"),
      &(&1["role"] == "assistant" && &1["text"])
    )
  end
end

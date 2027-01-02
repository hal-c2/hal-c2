defmodule HalC2.ProviderHandoffPropTest do
  @moduledoc """
  The law `HalC2.Orchestration.Handoff.room/3` promises, which the room check of
  `Handoff.plan/6` stands on (#1232, proof/models/provider_handoff.maude): it never
  takes a conversation to be emptier than it is.

  A thread's runs alternate between a provider thread and another one. The provider
  thread's conversation was replaced once (`nativeSinceRunOrdinal`): the runs before
  that are in an old conversation whose usage reports say nothing of the new one. Each
  run in the new conversation sends some tokens and takes one or more provider turns
  (a Codex goal goes on by itself), each answered with no more than the reserve and
  its usage report reaching the MC or lost; a report that arrives late is in the
  stream the same as one on time, and the turns are listed in whatever order their ids
  give, not the order they started in. The conversation then holds what each of
  its runs sent and was answered, and `held` is never less than that. A run that ended
  before its turn began sent nothing, and takes nothing from the room. A run the
  provider never started a turn for (#1735) sent its prompt into the conversation
  and was answered nothing, so it holds only what it sent and keeps no reserve; a run
  that may have started keeps the reserve for an answer that may still be counted
  by a report that never comes. When the newest
  run's last turn reported, `held` is exactly that report, so the check refuses no handoff
  that fits; and what the message takes is its text, a fixed share per image, and for a
  file a token per 4 bytes up to a cap (the cap when its size is not known). Only the
  text is the message's own (`text`): what the attachments take is an estimate.
  Not every report names the window (Claude's count after compacting does not): the
  window is the one the provider thread's reports named, whichever conversation they
  came from, and the assumed one only when none did (`reported` says which). Then each
  run is answered with up to the reserve of its own model's window, whatever model the
  next message is for.

  And a law of the work a provider runs on in the background (`Handoff.left_busy/2`,
  `restart_busy/3`, `settings_busy/4`): a thread has worked on some providers, each of
  whose processes was started with its own folder, access mode and selection and may still
  run something. A change of what the thread runs with is refused exactly when the change
  is what would end such work with the next message, and a message that would end some is
  refused whatever the thread's settings were changed to before.

  A plain `forall`: both are pure over the thread's state and the settings, which name a
  second instance of every provider and one of an agent from the ACP registry.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{Entities, Handoff, LiveSession}
  alias HalC2.Orchestration.TurnWriter
  alias HalC2.StreamState

  @own "pthread-1"
  @other "pthread-2"
  @next %{text: "next", attachments: []}
  # The registry has no instance of its own, only those the settings add.
  @registry "acpRegistry_custom"
  @drivers ~w(claudeAgent codex cursor opencode grok antigravity #{@registry} pi muse)

  setup_all do
    HalC2.Prop.scratch_home_for_module("provider-handoff")
    start_supervised!(HalC2.Settings)

    instances =
      for driver <- @drivers,
          instance <- [driver <> "-2" | List.wrap(if driver == @registry, do: driver)],
          into: %{},
          do: {instance, %{"driver" => if(driver == @registry, do: "acpRegistry", else: driver)}}

    {:ok, _} =
      HalC2.Settings.put(%{"providerInstances" => instances}, elem(HalC2.Settings.get(), 1))

    :ok
  end

  property "the room never takes a conversation to be emptier than it is",
    numtests: HalC2.Prop.numtests(300) do
    forall {window, windows, old, current, since_set?, message, silent?} <-
             {integer(8_000, 300_000), windows(), list(old_run()), list(current_run()), boolean(),
              message(), boolean()} do
      unreported_window = windows["picked"] || 128_000

      # A run's answers stay within the smallest reserve the room can use for it: its
      # model's while no report names a window, and the reported one's once one may.
      answer_cap = fn model ->
        own = windows[model] || 128_000
        reserve(if silent?, do: own, else: min(window, own))
      end

      window = if not silent?, do: window

      {state, provider_thread, occupancy, newest, named?} =
        thread(window, old, current, since_set?, answer_cap)

      provider_thread = Map.put(provider_thread, "modelWindows", windows)
      room = Handoff.room(state, provider_thread, Map.put(message, :model, "picked"))

      exact? =
        case newest do
          {:reported, used} -> room.held == used
          :unreported -> true
        end

      expected_text = div(String.length(message.text) + 3, 4)

      expected_message =
        expected_text + Enum.sum_by(message.attachments, &attachment_tokens/1)

      expected_window = if named?, do: window, else: unreported_window

      (room.held >= occupancy and exact? and room.message == expected_message and
         room.text == expected_text and room.window == expected_window and
         room.reported == named?)
      |> when_fail(
        IO.puts(
          "held #{room.held} < occupancy #{occupancy}, or newest #{inspect(newest)}, " <>
            "or window not #{expected_window}; " <>
            "room #{inspect(room)}"
        )
      )
    end
  end

  # The reserve is for an answer: after a report, a run known never to have started
  # holds the conversation only by what it sent, and a run that may have started by
  # that and a reserve more, however many of each follow (#1735).
  property "a run the provider never started keeps no reserve for its answer",
    numtests: HalC2.Prop.numtests(300) do
    forall {window, used, sent} <-
             {integer(8_000, 2_000_000), integer(0, 100_000),
              non_empty(list({integer(0, 40_000), boolean()}))} do
      provider_thread = %{"id" => @own}

      later =
        sent
        |> Enum.with_index(2)
        |> Enum.flat_map(fn {{tokens, never?}, ordinal} ->
          [
            if(never?,
              do: never_started_run(ordinal, tokens),
              else: run(ordinal, @own, tokens, "failed")
            ),
            turn(ordinal, @own, nil, nil)
          ]
        end)

      state =
        apply_all([
          {"provider-thread", provider_thread},
          run(1, @own, 0),
          turn(1, @own, used, window) | later
        ])

      held = Handoff.room(state, provider_thread, @next).held

      expected =
        used +
          Enum.sum_by(sent, fn {tokens, never?} ->
            tokens + if(never?, do: 0, else: reserve(window))
          end)

      (held == expected)
      |> when_fail(
        IO.puts(
          "held #{held} is not the report #{used} and what followed it (#{expected}); " <>
            "window #{window}, sent #{inspect(sent)}"
        )
      )
    end
  end

  # The law of the unconfirmed mark (#1233): a provider thread whose last handoff may
  # not have reached it is never resumed from where the MC took it to be. Runs go to
  # its conversation and another provider's, each completing, failing (its runtime
  # crashed or the prompt was lost) or being stopped; the provider thread's last run
  # is one whose confirmation never came, through which it was known to hold the
  # thread up to its run before. Whatever the next run's plan, it hands over every
  # run after that one; it starts a new conversation unless background work runs in
  # the old one, and then with the whole thread; it keeps no later point as the one
  # the conversation holds; and a late confirmation of any other run leaves the mark.
  # A marked run that ended before its turn began sent nothing: the conversation it
  # would have gone into goes on, handed what other providers did since the point the
  # mark kept (the run's own words never reached it, and are not sent again).
  property "a new conversation is told of the thread, or the run is refused",
    numtests: HalC2.Prop.numtests(300) do
    forall {requests, chars, window, image?} <-
             {integer(1, 4), integer(0, 12_000), oneof([nil, integer(400, 6_000)]), boolean()} do
      runs =
        for n <- 1..requests,
            row <- [
              {"run", "run-#{n}", %{"id" => "run-#{n}", "ordinal" => n, "status" => "completed"}},
              {"message", "message-#{n}",
               %{
                 "id" => "message-#{n}",
                 "runId" => "run-#{n}",
                 "role" => "user",
                 "text" => "asked #{n}",
                 "createdAt" => "2026-10-01T10:0#{n}:00Z"
               }}
            ],
            do: row

      # What the provider last said of a conversation it no longer has.
      thread = %{
        "id" => @own,
        "driver" => "codex",
        "contextUsage" => %{"usedTokens" => 0, "maxTokens" => window}
      }

      state =
        for {kind, id, entity} <- [{"provider-thread", @own, thread} | runs],
            reduce: %StreamState{} do
          state -> StreamState.with_changes(state, [{kind, id, HalC2.Patch.diff(nil, entity)}])
        end

      files = if image?, do: [%{"type" => "image"}], else: []
      message = %{text: String.duplicate("x", chars), attachments: files}
      run = requests + 1
      ids = %{driver: "codex", run: "run-#{run}", thread: "t", provider_thread: @own}
      plan = Handoff.plan(state, thread, ids, run, "2026-10-01T10:09:00Z", message)
      room = Handoff.room(state, thread, message)
      text_left = room.window - room.reserve - room.text

      ok? =
        case plan.refusal do
          %{"code" => "context_window_exceeded"} -> window != nil and text_left < 0
          # No room for the note of some 600 characters and the tags around it.
          %{"code" => "conversation_too_large"} -> window != nil and text_left in 0..300
          nil -> plan.handed_history or window == nil or image?
        end

      ok?
      |> when_fail(IO.inspect({requests, chars, window, image?, plan.refusal, room}))
      |> aggregate([(plan.refusal || %{})["code"] || plan.handed_history])
    end
  end

  property "a provider thread that may have lost its handoff is never resumed past it",
    numtests: HalC2.Prop.numtests(300) do
    forall {before, mark_status, others, background?, native?, started?} <-
             {list(marked_run()), oneof(["failed", "interrupted"]), list(other_run()), boolean(),
              boolean(), boolean()} do
      runs =
        Enum.map(before, fn {owner, status} -> {owner, status} end) ++
          [{"pt", mark_status}] ++ Enum.map(others, &{"po", &1})

      runs = Enum.with_index(runs, 1)
      {_, marked} = Enum.find(Enum.reverse(runs), fn {{owner, _}, _} -> owner == "pt" end)

      since =
        Enum.find_value(Enum.reverse(runs), 0, fn {{owner, _}, ordinal} ->
          owner == "pt" and ordinal < marked and ordinal
        end)

      next = length(runs) + 1
      state = marked_thread(runs, marked, since, background?, native?, started?)
      provider_thread = StreamState.get(state, "provider-thread")["pt"]
      ids = %{driver: "claudeAgent", run: "run-#{next}", thread: "t", provider_thread: "pt"}
      plan = Handoff.plan(state, provider_thread, ids, next, "2026-10-01T11:00:00Z", @next)

      context = plan.context || ""
      missed = requests(Handoff.transcript(state, next, since))
      whole = requests(Handoff.transcript(state, next))

      late_acks =
        for {_, ordinal} <- runs,
            ordinal != marked,
            change <- TurnWriter.confirmed(state, %{ids | run: "run-#{ordinal}"}),
            do: {ordinal, change}

      handed = if started?, do: missed, else: missed -- ["req-#{marked}."]

      (plan.refusal == nil and Enum.all?(handed, &String.contains?(context, &1)) and
         if(started?,
           do: background? or plan.new_conversation,
           else: not (native? and plan.new_conversation)
         ) and
         (not plan.new_conversation or Enum.all?(whole, &String.contains?(context, &1))) and
         plan.unconfirmed_since <= since and late_acks == [])
      |> when_fail(
        IO.puts(
          "runs #{inspect(runs)}, marked run-#{marked} (started #{started?}) since #{since}: " <>
            "missed #{inspect(missed)}, " <>
            "plan #{inspect(Map.take(plan, [:new_conversation, :unconfirmed_since, :refusal]))}, " <>
            "context #{inspect(context)}, late acks #{inspect(late_acks)}"
        )
      )
    end
  end

  # Upstream #23198: the thread has one runtime per provider, so a run on another
  # instance of a provider ends whatever the instance it leaves still runs, and every
  # agent the core runs over ACP (all but Pi and Muse) shares one runtime whatever its
  # driver. Conversations of other instances, sharing the run's runtime or not, each
  # did or did not leave background work running (a subagent, which always holds); the
  # run's plan is refused as busy exactly when one sharing its runtime does, whatever
  # the others run.
  property "a run never leaves background work of its provider's other instances behind",
    numtests: HalC2.Prop.numtests(300) do
    forall {driver, others} <- {oneof(@drivers), list({oneof(@drivers), boolean()})} do
      threads =
        others
        |> Enum.with_index(2)
        |> Enum.flat_map(fn {{driver, background?}, ordinal} ->
          pt = "pt-#{ordinal}"

          [
            {"provider-thread",
             %{"id" => pt, "driver" => driver, "providerInstanceId" => "#{driver}-#{ordinal}"}},
            {"run",
             %{
               "id" => "run-#{ordinal}",
               "ordinal" => ordinal,
               "providerThreadId" => pt,
               "status" => "completed",
               "startedAt" => "2026-10-01T10:00:00Z"
             }},
            background? &&
              {"turn-item",
               %{
                 "id" => "item-#{ordinal}",
                 "runId" => "run-#{ordinal}",
                 "providerThreadId" => pt,
                 "ordinal" => ordinal,
                 "type" => "subagent",
                 "status" => "running"
               }}
          ]
        end)
        |> Enum.filter(& &1)

      state =
        apply_all([{"provider-thread", %{"id" => "pt", "driver" => driver}} | threads])

      next = length(others) + 2

      ids = %{
        driver: driver,
        instance: driver,
        run: "run-#{next}",
        thread: "t",
        provider_thread: "pt"
      }

      plan = Handoff.plan(state, nil, ids, next, "2026-10-01T11:00:00Z", @next)
      busy? = Enum.any?(others, fn {other, bg?} -> bg? and runtime(other) == runtime(driver) end)

      (match?(%{"code" => "conversation_busy", "retryable" => true}, plan.refusal) == busy? and
         (busy? or plan.refusal == nil))
      |> when_fail(
        IO.puts("#{driver} after #{inspect(others)}: refusal #{inspect(plan.refusal)}")
      )
    end
  end

  property "a change is refused exactly when it is what would end work in the background",
    numtests: HalC2.Prop.numtests(1_000) do
    forall {left, from, to} <-
             {resize(5, list({agent(), oneof(["", "-2"]), launch(), work(), trusted()})),
              {agent(), launch()}, {agent(), launch()}} do
      left = Enum.uniq_by(left, fn {driver, suffix, _, _, _} -> driver <> suffix end)
      next = length(left) + 1

      state =
        left
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {{driver, suffix, launch, work, trusted}, ordinal} ->
          left_session(driver <> suffix, ordinal, launch, work, trusted)
        end)
        |> apply_all()

      # What starting `driver` with `launch` would end: its own process's work, and that
      # of the other instances its runtime stops. A process that did not start under the
      # project's trust, or never said, is to be replaced anyway: it holds nothing back.
      ends_own? = fn {driver, launch} ->
        Enum.any?(left, fn {other, suffix, running, work, trusted} ->
          work != nil and trusted == true and {other, suffix} == {driver, ""} and
            replaced?(driver, running, launch)
        end)
      end

      ends_left? = fn {driver, _launch} ->
        Enum.any?(left, fn {other, suffix, _running, work, _trusted} ->
          work != nil and {other, suffix} != {driver, ""} and runtime(other) == runtime(driver)
        end)
      end

      ends? = &(ends_own?.(&1) or ends_left?.(&1))

      # A change on the same instance ends nothing the next message would not end anyway,
      # except in that instance's own process.
      {from_driver, was} = from
      {to_driver, wanted} = to

      change_ends? =
        if from_driver == to_driver,
          do: replaced?(to_driver, was, wanted) and ends_own?.(to),
          else: ends?.(to)

      change = Handoff.settings_busy(state, "t", side(from), side(to))

      ids = %{
        driver: to_driver,
        instance: to_driver,
        run: "run-#{next}",
        thread: "t",
        provider_thread: Entities.provider_thread_id(to_driver, "t")
      }

      own = StreamState.get(state, "provider-thread")[ids.provider_thread]
      plan = Handoff.plan(state, own, ids, next, "2026-10-01T11:00:00Z", @next)
      sent = plan.refusal || Handoff.restart_busy(state, ids, elem(side(to), 1))

      (refused?(change, change_ends?) and refused?(sent, ends?.(to)))
      |> when_fail(
        IO.puts("""
        left #{inspect(left)}
        #{inspect(from)} -> #{inspect(to)}
        the change: #{inspect(change)}
        a message:  #{inspect(sent)}
        """)
      )
      |> collect(
        cond do
          not ends?.(to) -> :ends_nothing
          change_ends? -> :refused
          true -> :ended_before_the_change
        end
      )
    end
  end

  # A refusal is the one the user reads for all of these, and only where one is due.
  defp refused?(refusal, due?),
    do: refusal == if(due?, do: Handoff.left_busy_refusal())

  # Claude often: only a change of its own launch can end its work.
  defp agent, do: frequency([{1, "claudeAgent"}, {1, oneof(@drivers)}])

  # What a process started under. The thread is in no project, which is trusted.
  defp trusted, do: frequency([{4, true}, {1, false}, {1, nil}])

  # A folder, an access mode, and an effort or none.
  defp launch,
    do:
      {oneof(["/a", "/b"]), oneof(["full-access", "approval-required"]),
       oneof([nil, "low", "high"])}

  defp work,
    do:
      oneof([
        nil,
        :roster,
        {oneof(~w(subagent command_execution dynamic_tool)), oneof(~w(pending running waiting))}
      ])

  defp side({instance, launch}), do: {instance, launched(launch)}

  defp launched({cwd, mode, effort}) do
    options = if effort, do: [%{"id" => "effort", "value" => effort}], else: []
    # No model of the manifest, so it takes whatever effort it is given.
    LiveSession.launched(cwd, mode, %{"model" => "claude-nova-1", "options" => options})
  end

  # What a provider's process is replaced for that would lose its work. Another agent's
  # new process loads the conversation, and the change is let through.
  defp replaced?(driver, {cwd, _mode, effort}, {to_cwd, _to_mode, to_effort}) do
    driver == "claudeAgent" and (cwd != to_cwd or (effort != nil and to_effort == nil))
  end

  # An instance that ran a turn of the thread and left `work` running, or nothing.
  defp left_session(instance, ordinal, launch, work, trusted) do
    pt = Entities.provider_thread_id(instance, "t")
    roster = if work == :roster, do: [%{"taskId" => "task-1", "taskType" => "monitor"}], else: []

    [
      {"provider-session",
       %{
         "id" => Entities.provider_session_id(instance, "t"),
         "providerInstanceId" => instance,
         "launched" => launched(launch),
         "launchedTrusted" => trusted
       }},
      {"provider-thread",
       %{
         "id" => pt,
         "driver" => Orchestration.driver_for(instance),
         "providerInstanceId" => instance,
         "lastRunOrdinal" => ordinal,
         "pendingBackgroundTasks" => roster
       }},
      {"run",
       %{
         "id" => "run-#{ordinal}",
         "ordinal" => ordinal,
         "providerThreadId" => pt,
         "status" => "completed",
         "startedAt" => "2026-10-01T10:00:00Z"
       }}
      | case work do
          {type, status} ->
            [
              {"turn-item",
               %{
                 "id" => "item-#{ordinal}",
                 "runId" => "run-#{ordinal}",
                 "providerThreadId" => pt,
                 "ordinal" => ordinal,
                 "type" => type,
                 "status" => status
               }}
            ]

          _ ->
            []
        end
    ]
  end

  # The runtime a driver's runs take in a thread, as the core runs them.
  defp runtime(driver) when driver in ["cursor", "opencode", "grok", "antigravity", @registry],
    do: :acp

  defp runtime(driver), do: driver

  defp marked_run,
    do: {oneof(["pt", "po"]), oneof(["completed", "failed", "interrupted", "rolled_back"])}

  defp other_run, do: oneof(["completed", "failed", "interrupted", "rolled_back"])

  # Each run's request, and the answer of one that completed.
  defp marked_thread(runs, marked, since, background?, native?, started?) do
    entities =
      for {{owner, status}, ordinal} <- runs,
          entity <- [
            {"run",
             %{
               "id" => "run-#{ordinal}",
               "ordinal" => ordinal,
               "providerThreadId" => owner,
               "status" => status,
               "startedAt" => if(ordinal != marked or started?, do: "2026-10-01T10:00:00Z")
             }},
            message(ordinal, "user", "req-#{ordinal}.", 0),
            status == "completed" && message(ordinal, "assistant", "answer-#{ordinal}.", 1)
          ],
          entity,
          do: entity

    provider_thread =
      %{
        "id" => "pt",
        "lastRunOrdinal" => marked,
        "unconfirmedRunId" => "run-#{marked}",
        "unconfirmedSince" => since
      }
      |> then(
        &if(native?,
          do: Map.put(&1, "nativeThreadRef", %{"driver" => "claudeAgent", "nativeId" => "n"}),
          else: &1
        )
      )
      |> then(
        &if(background?,
          do:
            Map.put(&1, "pendingBackgroundTasks", [
              %{"taskId" => "task-1", "taskType" => "local_bash"}
            ]),
          else: &1
        )
      )

    apply_all([{"provider-thread", provider_thread} | entities])
  end

  defp message(ordinal, role, text, step),
    do:
      {"message",
       %{
         "id" => "#{role}-#{ordinal}",
         "runId" => "run-#{ordinal}",
         "role" => role,
         "text" => text,
         "createdAt" => "2026-10-01T10:#{String.pad_leading("#{ordinal}", 2, "0")}:0#{step}Z"
       }}

  defp requests(nil), do: []
  defp requests(transcript), do: Regex.scan(~r/req-\d+\./, transcript) |> List.flatten()

  defp apply_all(entities) do
    entities
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, entity}, seq}, state ->
      StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => entity}
      })
    end)
  end

  # A run of the old conversation: what it sent, the usage it reported there, if any,
  # and whether the report named the window.
  defp old_run, do: {integer(0, 50_000), oneof([nil, integer(0, 300_000)]), boolean()}

  # The windows the session gave its models: the next message's, another one's, or neither.
  defp windows do
    let {picked, other} <-
          {oneof([nil, integer(8_000, 1_000_000)]), oneof([nil, integer(8_000, 1_000_000)])} do
      for {model, window} <- [{"picked", picked}, {"other", other}], window, into: %{} do
        {model, window}
      end
    end
  end

  # A run of the new conversation's own provider thread with its model, its turns (what each
  # answered as a share of the reserve, whether it reported and whether its report
  # named the window) and whether their ids sort against the order they started in, one
  # of it that ended before its turn began (it sent nothing), one the provider never
  # started a turn for (it sent, and was answered nothing), or one of the other
  # provider thread.
  defp current_run do
    oneof([
      {:own, integer(0, 40_000), oneof(["picked", "other"]),
       non_empty(list({oneof([100, integer(0, 100)]), boolean(), boolean()})), boolean()},
      {:unsent, integer(0, 40_000), oneof(["failed", "interrupted"])},
      {:never_started, integer(0, 40_000)},
      {:other, integer(0, 40_000)}
    ])
  end

  defp message do
    let {length, images, files} <-
          {integer(0, 400), integer(0, 3), list(oneof([nil, integer(0, 40_000)]))} do
      %{
        text: String.duplicate("x", length),
        attachments:
          List.duplicate(%{type: "image"}, images) ++
            Enum.map(files, &%{type: "file", size_bytes: &1})
      }
    end
  end

  defp attachment_tokens(%{type: "image"}), do: 8_192
  defp attachment_tokens(%{size_bytes: nil}), do: 4_096
  defp attachment_tokens(%{size_bytes: size}), do: min(4_096, div(size + 3, 4))

  defp reserve(window), do: max(div(window, 4), min(16_000, div(window, 2)))

  # The thread's stream, its provider thread, how full the new conversation truly is,
  # whether the newest of its runs reported, and whether any report named the window
  # (none does when it is nil).
  defp thread(window, old, current, since_set?, answer_cap) do
    max_tokens = fn names? -> if names?, do: window end
    old_count = length(old)
    since = old_count + 1

    old_entities =
      old
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {{sent, used, names?}, ordinal} ->
        [run(ordinal, @own, sent)] ++
          if(used, do: [turn(ordinal, @own, used, max_tokens.(names?))], else: [])
      end)

    old_named? =
      Enum.any?(old, fn {_sent, used, names?} -> used != nil and max_tokens.(names?) != nil end)

    {current_entities, occupancy, newest, _ordinal, named?} =
      Enum.reduce(current, {[], 0, :unreported, since, old_named?}, fn
        {:unsent, sent, status}, {entities, occupancy, newest, ordinal, named?} ->
          {entities ++ [run(ordinal, @own, sent, status, nil)], occupancy, newest, ordinal + 1,
           named?}

        {:never_started, sent}, {entities, occupancy, _newest, ordinal, named?} ->
          # The prompt is in the conversation, with no answer after it and no report
          # to come: the newest report no longer says how full it is.
          {entities ++
             [never_started_run(ordinal, sent), turn(ordinal, @own, nil, nil)], occupancy + sent,
           :unreported, ordinal + 1, named?}

        {:other, sent}, {entities, occupancy, newest, ordinal, named?} ->
          # The other provider thread's report is of its own conversation and model.
          {entities ++ [run(ordinal, @other, sent), turn(ordinal, @other, 999_999, 1_000_000)],
           occupancy, newest, ordinal + 1, named?}

        {:own, sent, model, turns, reversed?}, {entities, occupancy, _newest, ordinal, named?} ->
          {reports, {occupancy, newest, named?}} =
            turns
            |> Enum.with_index(1)
            |> Enum.map_reduce({occupancy + sent, :unreported, named?}, fn
              {{percent, reported?, names?}, step}, {occupancy, _newest, named?} ->
                occupancy = occupancy + div(answer_cap.(model) * percent, 100)
                id = if reversed?, do: length(turns) + 1 - step, else: step
                used = if reported?, do: occupancy
                newest = if reported?, do: {:reported, occupancy}, else: :unreported

                {turn(ordinal, @own, used, max_tokens.(names?), step, id),
                 {occupancy, newest, named? or (reported? and max_tokens.(names?) != nil)}}
            end)

          {"run", run} = run(ordinal, @own, sent)
          run = {"run", Map.put(run, "modelSelection", %{"model" => model})}
          {entities ++ [run | reports], occupancy, newest, ordinal + 1, named?}
      end)

    # A provider thread whose first conversation is its only one may not say where it
    # began.
    provider_thread =
      %{"id" => @own, "providerInstanceId" => "codex"}
      |> then(
        &if(old_count > 0 or since_set?,
          do: Map.put(&1, "nativeSinceRunOrdinal", since),
          else: &1
        )
      )

    entities = [{"provider-thread", provider_thread} | old_entities ++ current_entities]

    state =
      entities
      |> Enum.with_index(1)
      |> Enum.reduce(StreamState.new(), fn {{kind, entity}, seq}, state ->
        StreamState.apply_event(state, %{
          seq: seq,
          kind: kind,
          entity: entity["id"],
          patch: %{"s" => entity}
        })
      end)

    {state, provider_thread, occupancy, newest, named?}
  end

  defp run(
         ordinal,
         provider_thread,
         sent,
         status \\ "completed",
         started \\ "2026-10-01T10:00:00Z"
       ) do
    {"run",
     %{
       "id" => "run-#{ordinal}",
       "ordinal" => ordinal,
       "providerThreadId" => provider_thread,
       "sentTokens" => sent,
       "status" => status,
       "startedAt" => started
     }}
  end

  # A run the provider took the prompt of and never started a turn for: it began in
  # the MC (`startedAt`, its provider turn), failed, and is recorded as such.
  defp never_started_run(ordinal, sent) do
    {"run", run} = run(ordinal, @own, sent, "failed")
    {"run", Map.put(run, "turnNeverStarted", true)}
  end

  # A provider turn, the `step`th of its run, that reported `used` tokens (nil when its
  # report was lost).
  defp turn(ordinal, provider_thread, used, max_tokens, step \\ 1, id \\ 1) do
    pad = &String.pad_leading("#{&1}", 3, "0")

    {"provider-turn",
     %{
       "id" => "pturn-#{ordinal}-#{pad.(id)}",
       "ordinal" => ordinal,
       "providerThreadId" => provider_thread,
       "startedAt" => "2026-10-01T10:00:00.#{pad.(step)}Z",
       "tokenUsage" => used && %{"usedTokens" => used, "maxTokens" => max_tokens}
     }}
  end
end

defmodule HalC2.Flows.Nodes.Template do
  @moduledoc """
  Text from a template: `{{name}}` takes the variable of that name, `{{a.b}}` a field
  of one. A name it does not know stays as written.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "text.template",
      "label" => "Template",
      "description" => "Writes text, filling in {{names}} from its variables.",
      "category" => "transform",
      "role" => "step",
      "inputs" => [input("variables", "Variables", "any", true)],
      "outputs" => [output("text", "Text", "text")],
      "config" => [setting("template", "Template", "longText")]
    })
  end

  @impl true
  def run(inputs, config, _ctx),
    do: {:ok, %{"text" => render(config["template"] || "", inputs["variables"])}}

  @impl true
  def recompute(inputs, config), do: run(inputs, config, %{})

  @doc "Fills `template` from `variables`."
  def render(template, variables) when is_binary(template) do
    vars =
      case variables do
        nil -> %{}
        %{} = map -> map
        other -> %{"value" => other}
      end

    Regex.replace(~r/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/, template, fn whole, name ->
      case lookup(vars, String.split(name, ".")) do
        {:ok, value} -> to_text(value)
        :error -> whole
      end
    end)
  end

  defp lookup(value, []), do: {:ok, value}

  defp lookup(%{} = map, [key | rest]) do
    case Map.fetch(map, key) do
      {:ok, value} -> lookup(value, rest)
      :error -> :error
    end
  end

  defp lookup(_value, _path), do: :error
end

defmodule HalC2.Flows.Nodes.AgentRun do
  @moduledoc """
  Starts a thread in a project with the prompt as its first message, waits up to an
  hour for that turn to end, and gives the agent's last words and the thread. A run
  that gives up on the turn, at the hour or cancelled, stops it (`stop_turn/2`). The
  thread is on the node (`ctx.thread`) from just before it starts, so stopping a turn
  that has not started yet stops nothing.

  With report fields set, the prompt asks the agent to end with its report, one JSON
  object with those fields, and the node hands it on as `report`. An answer whose
  report lacks one is sent back into the same thread, saying what is missing, and the
  node waits on that turn, three times at most before it fails.

  When `ctx.park` is given (`HalC2.Flows.Run`), the wait runs in the run's own process
  without holding any stack frames: the run watches the thread, parks with an empty
  stack, and wakes to advance the node (`ctx.pending`) once the turn ends or hits its
  one-hour cap.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.StreamState

  @cap :timer.hours(1)
  @recheck :timer.seconds(5)
  @ended ~w(completed failed cancelled interrupted)
  @tries 3

  @impl true
  def spec do
    spec(%{
      "type" => "agent.run",
      "label" => "Agent",
      "description" => "Starts a thread with the prompt and passes on the agent's answer.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [input("prompt", "Prompt", "text")],
      "outputs" => [
        output("text", "Answer", "text"),
        output("thread", "Thread", "thread"),
        output("report", "Report", "json")
      ],
      "config" => [
        setting("projectId", "Project", "text"),
        setting("report", "Report fields", "list", %{
          "description" => "The fields the agent's report must have. Empty asks for no report."
        })
      ]
    })
  end

  @impl true
  def validate(config) do
    case config["report"] do
      nil -> :ok
      fields when is_list(fields) -> if Enum.all?(fields, &is_binary/1), do: :ok, else: bad()
      _ -> bad()
    end
  end

  defp bad, do: {:error, "The report fields are a list of names."}

  # The thread's id; its turn's text and report hold what the prompt gave the agent.
  @impl true
  def own_outputs, do: ["thread"]

  @impl true
  def run(inputs, config, ctx) do
    case {ctx[:pending], ctx[:park]} do
      {%{} = state, _} ->
        drive(state, ctx)

      {nil, park} when is_function(park, 1) ->
        case begin(inputs, config, ctx) do
          {:wait, state} -> drive_wait(state, ctx)
          done -> done
        end

      _ ->
        case text(config, "projectId") do
          nil -> {:error, "Choose the project the agent works in."}
          project_id -> start(project_id, to_text(inputs["prompt"]), fields(config), ctx)
        end
    end
  end

  @doc false
  # Starts a parkable agent run: records the thread on the node, launches it (trapping
  # a cancel landing mid-launch so the turn is stopped right after it commits), watches
  # the thread in the caller's process, and advances once to see if the turn already
  # ended or must wait.
  def begin(inputs, config, ctx) do
    case text(config, "projectId") do
      nil ->
        {:error, "Choose the project the agent works in."}

      project_id ->
        prompt = to_text(inputs["prompt"])
        fields = fields(config)
        thread_id = HalC2.Environment.uuid4()
        message_id = prompt_id(ctx.run_id, ctx.node_id)
        deadline = now_ms() + cap()

        ctx.thread.(thread_id)

        launched =
          guard_cancel(thread_id, message_id, fn ->
            HalC2.Orchestration.launch_thread(%{
              "threadId" => thread_id,
              "projectId" => project_id,
              "title" => String.slice(prompt, 0, 60),
              "commandId" => "flow:#{ctx.run_id}:#{ctx.node_id}",
              "createdBy" => "user",
              "initialMessage" =>
                with_flow(
                  %{
                    "messageId" => message_id,
                    "text" => ask(prompt, fields),
                    "attachments" => []
                  },
                  ctx
                )
            })
          end)

        case launched do
          {:ok, _} ->
            HalC2.Streams.watch(thread_id, self())
            ctx.waiting.()

            advance(
              %{
                thread_id: thread_id,
                message_id: message_id,
                fields: fields,
                try: 1,
                deadline: deadline
              },
              ctx
            )

          {:error, message} when is_binary(message) ->
            ctx.thread.(nil)
            {:error, message}

          other ->
            ctx.thread.(nil)
            {:error, "The thread did not start: #{inspect(other)}"}
        end
    end
  end

  @doc false
  # Checks a waiting agent's turn: answers `{:ok, outputs}` or `{:error, message}` once
  # settled (unwatching the thread), dispatches a report retry if needed, or answers
  # `{:wait, state}` while the turn is still going within its deadline.
  def advance(state, ctx) do
    stream = HalC2.Streams.state(state.thread_id)

    case find_run(stream, state.message_id) do
      %{"status" => "completed"} = run ->
        finish_turn(state, answer(stream, run["id"]), ctx)

      %{"status" => status} when status in @ended ->
        unwatch(state.thread_id)
        {:error, "The agent's turn ended #{status}."}

      _ ->
        if now_ms() >= state.deadline do
          unwatch(state.thread_id)
          stop_turn(state.thread_id, {ctx.run_id, ctx.node_id})
          {:error, "The agent did not finish within an hour."}
        else
          {:wait, state}
        end
    end
  end

  @doc false
  # Whether a parked wait's turn ended or hit its deadline, so `HalC2.Flows.Run.parked/3`
  # wakes and walks on rather than hibernating again on every streaming token.
  def ready?(%{thread_id: thread_id, message_id: message_id, deadline: deadline}) do
    now_ms() >= deadline or
      match?(
        %{"status" => status} when status in @ended,
        find_run(HalC2.Streams.state(thread_id), message_id)
      )
  end

  @doc false
  def unwatch(thread_id) do
    HalC2.Streams.unsubscribe(thread_id, self())
    drain_stream(thread_id)
  end

  defp drain_stream(thread_id) do
    receive do
      {:hal_c2_stream, ^thread_id, _} -> drain_stream(thread_id)
    after
      0 -> :ok
    end
  end

  defp drive(state, ctx) do
    case advance(state, ctx) do
      {:wait, next} -> drive_wait(next, ctx)
      done -> done
    end
  end

  defp drive_wait(state, ctx) do
    case ctx.park.({:agent, state}) do
      :wait_here ->
        __MODULE__.wait_here(state)
        drive(state, ctx)
    end
  end

  @doc false
  def wait_here(state) do
    unless ready?(state) do
      delay = min(max(state.deadline - now_ms(), 0), @recheck)
      thread_id = state.thread_id

      receive do
        {:hal_c2_stream, ^thread_id, _} -> __MODULE__.wait_here(state)
      after
        delay -> __MODULE__.wait_here(state)
      end
    end
  end

  defp finish_turn(%{fields: []} = state, text, _ctx) do
    unwatch(state.thread_id)
    {:ok, %{"text" => text, "thread" => %{"threadId" => state.thread_id}, "report" => nil}}
  end

  defp finish_turn(state, text, ctx) do
    report = report(text)

    case lacks(report, state.fields) do
      [] ->
        unwatch(state.thread_id)
        {:ok, %{"text" => text, "thread" => %{"threadId" => state.thread_id}, "report" => report}}

      lacking when state.try > @tries ->
        unwatch(state.thread_id)
        {:error, "The agent's report still lacks #{quoted(lacking)}."}

      lacking ->
        if now_ms() >= state.deadline do
          unwatch(state.thread_id)
          stop_turn(state.thread_id, {ctx.run_id, ctx.node_id})
          {:error, "The agent did not finish within an hour."}
        else
          message_id = "flow-report:#{ctx.run_id}:#{ctx.node_id}:#{state.try}"

          sent =
            guard_cancel(state.thread_id, message_id, fn ->
              HalC2.Orchestration.dispatch(
                with_flow(
                  %{
                    "type" => "message.dispatch",
                    "commandId" => "flow:#{ctx.run_id}:#{ctx.node_id}:report:#{state.try}",
                    "threadId" => state.thread_id,
                    "messageId" => message_id,
                    "text" =>
                      "Your report lacks #{quoted(lacking)}. Answer again with the whole report as one JSON object with the fields #{quoted(state.fields)}.",
                    "attachments" => [],
                    "createdBy" => "user",
                    "dispatchMode" => %{"type" => "queue_after_active"}
                  },
                  ctx
                )
              )
            end)

          case sent do
            {:ok, _} ->
              advance(%{state | message_id: message_id, try: state.try + 1}, ctx)

            {:error, %{"message" => message}} ->
              unwatch(state.thread_id)
              {:error, message}

            {:error, message} when is_binary(message) ->
              unwatch(state.thread_id)
              {:error, message}

            other ->
              unwatch(state.thread_id)
              {:error, "The report did not go back to the agent: #{inspect(other)}"}
          end
        end
    end
  end

  # Traps exit signals only for the short call that launches a thread or dispatches a
  # report retry: if a cancel stops the run's process mid-call, the write finishes and
  # this process stops the turn itself before dying with the cancel's signal (bypassing
  # `Run.safely/1`'s catch).
  @doc false
  def guard_cancel(thread_id, message_id, fun) do
    was_trapping = Process.flag(:trap_exit, true)

    try do
      res = fun.()
      abort_if_cancelled(thread_id, message_id, match?({:ok, _}, res))
      res
    catch
      kind, reason ->
        # A turn may have committed before `fun.()` raised or exited, so stop it too
        # when a cancel arrived while exits were trapped.
        abort_if_cancelled(thread_id, message_id, true)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Process.flag(:trap_exit, was_trapping)
    end
  end

  defp abort_if_cancelled(thread_id, message_id, stop?) do
    receive do
      {:EXIT, _, reason} when reason != :normal ->
        try do
          if stop?, do: stop_turn(thread_id, message_id)
        after
          # `:kill` cannot be caught by `Run.safely/1` or `ForEach.safely_agent/1`, so
          # a `:shutdown` cancel stops the run immediately instead of walking on.
          Process.exit(self(), :kill)
        end
    after
      0 -> :ok
    end
  end

  defp find_run(state, message_id),
    do: Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == message_id))

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp cap, do: Application.get_env(:hal_c2, :flow_agent_cap_ms, @cap)

  defp fields(config) do
    for field <- List.wrap(config["report"]),
        is_binary(field),
        field = String.trim(field),
        field != "",
        uniq: true,
        do: field
  end

  defp start(project_id, prompt, fields, ctx) do
    thread_id = HalC2.Environment.uuid4()
    message_id = prompt_id(ctx.run_id, ctx.node_id)

    # Without `ctx.park` (direct calls in tests), the wait runs in its own process, so
    # the thread's stream messages never reach the caller's mailbox, and the watch ends
    # with it. The thread goes on the node before it starts, so a cancel landing as it
    # starts finds it, and stops its turn; it comes off again when it did not start.
    #
    # A cancel stops the run's process, and with it this one; a turn this one had
    # already sent for but the thread had not yet started would then go on, as the
    # cancel's own stop (`HalC2.Flows.Live`) found none to stop. So this process traps
    # the exit: it finishes what it sent, and stops its turn itself (`await/4`). One
    # process sends both, so the stop reaches the thread after the start.
    parent = self()

    task =
      Task.async(fn ->
        Process.flag(:trap_exit, true)
        HalC2.Streams.watch(thread_id, self())
        ctx.thread.(thread_id)

        # A run cancelled before its thread is made makes none.
        going_on(parent)

        launched =
          HalC2.Orchestration.launch_thread(%{
            "threadId" => thread_id,
            "projectId" => project_id,
            "title" => String.slice(prompt, 0, 60),
            "commandId" => "flow:#{ctx.run_id}:#{ctx.node_id}",
            "createdBy" => "user",
            "initialMessage" =>
              with_flow(
                %{
                  "messageId" => message_id,
                  "text" => ask(prompt, fields),
                  "attachments" => []
                },
                ctx
              )
          })

        case launched do
          {:ok, _} ->
            ctx.waiting.()

            thread_id
            |> __MODULE__.await(message_id, @recheck, parent)
            |> fits(thread_id, fields, ctx, 1, parent)

          {:error, message} when is_binary(message) ->
            ctx.thread.(nil)
            {:error, message}

          other ->
            ctx.thread.(nil)
            {:error, "The thread did not start: #{inspect(other)}"}
        end
      end)

    case Task.yield(task, cap()) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, text, report}} ->
        {:ok, %{"text" => text, "thread" => %{"threadId" => thread_id}, "report" => report}}

      {:ok, {:error, message}} ->
        {:error, message}

      nil ->
        stop_turn(thread_id, {ctx.run_id, ctx.node_id})
        {:error, "The agent did not finish within an hour."}
    end
  end

  defp ask(prompt, []), do: prompt

  defp ask(prompt, fields),
    do:
      prompt <>
        "\n\nWhen you are done, end your answer with your report: one JSON object with the fields #{quoted(fields)}."

  # The answer's report fits, or goes back to the agent in its thread saying what it
  # lacks, and the node waits on that turn in turn, `@tries` times at most.
  defp fits({:ok, text}, _thread_id, [], _ctx, _try, _parent), do: {:ok, text, nil}

  defp fits({:ok, text}, thread_id, fields, ctx, try, parent) do
    report = report(text)

    case lacks(report, fields) do
      [] ->
        {:ok, text, report}

      lacking when try > @tries ->
        {:error, "The agent's report still lacks #{quoted(lacking)}."}

      lacking ->
        # A turn that ended as its run was cancelled gets no report request after it.
        going_on(parent)
        message_id = "flow-report:#{ctx.run_id}:#{ctx.node_id}:#{try}"

        sent =
          HalC2.Orchestration.dispatch(
            with_flow(
              %{
                "type" => "message.dispatch",
                "commandId" => "flow:#{ctx.run_id}:#{ctx.node_id}:report:#{try}",
                "threadId" => thread_id,
                "messageId" => message_id,
                "text" =>
                  "Your report lacks #{quoted(lacking)}. Answer again with the whole report as one JSON object with the fields #{quoted(fields)}.",
                "attachments" => [],
                "createdBy" => "user",
                "dispatchMode" => %{"type" => "queue_after_active"}
              },
              ctx
            )
          )

        case sent do
          {:ok, _} ->
            thread_id
            |> __MODULE__.await(message_id, @recheck, parent)
            |> fits(thread_id, fields, ctx, try + 1, parent)

          {:error, %{"message" => message}} ->
            {:error, message}

          {:error, message} when is_binary(message) ->
            {:error, message}

          other ->
            {:error, "The report did not go back to the agent: #{inspect(other)}"}
        end
    end
  end

  defp fits(error, _thread_id, _fields, _ctx, _try, _parent), do: error

  defp quoted(fields), do: Enum.map_join(fields, ", ", &~s("#{&1}"))

  # Ends with `parent`, the run's process, if it was stopped already: the cancel's exit
  # waits in the mailbox until something reads it, and nothing else does between turns.
  defp going_on(parent) do
    receive do
      {:EXIT, ^parent, reason} -> stopped(reason)
    after
      0 -> :ok
    end
  end

  # Ends this process with `reason`, the stop of the run's process it waits for. By the
  # signal, not `exit/1`: a catch-all up its stack (`Run.safely/1`, a for each's item)
  # would take an exit for the node's failure and go on after its run stopped, and no
  # catch takes a signal. The process ends as `Process.exit/2` returns, so no `after` up
  # its stack runs either: what must be cleaned up is, first.
  defp stopped(reason) do
    Process.flag(:trap_exit, false)
    Process.exit(self(), reason)
  end

  @doc """
  The report in an agent's answer: the last JSON object in it, whether the answer is
  only that or ends with it (in a fenced block or not), or nil when it has none.
  """
  def report(text) when is_binary(text) do
    case :binary.matches(text, "}") do
      [] ->
        nil

      closes ->
        {close, 1} = List.last(closes)

        text
        |> :binary.matches("{")
        |> Enum.filter(fn {open, 1} -> open < close end)
        |> Enum.reverse()
        |> Enum.find_value(fn {open, 1} ->
          case JSON.decode(binary_part(text, open, close - open + 1)) do
            {:ok, %{} = report} -> report
            _ -> nil
          end
        end)
    end
  end

  def report(_text), do: nil

  @doc "The `fields` a report lacks: missing, null or blank."
  def lacks(report, fields) do
    Enum.filter(fields, fn field ->
      case (report || %{})[field] do
        nil -> true
        value when is_binary(value) -> String.trim(value) == ""
        _ -> false
      end
    end)
  end

  @doc """
  Stops the turns `target` started on `thread_id` — cancelling any queued one and
  interrupting any active one by its run id (letting any other queued turn go on) —
  leaving turns anyone else started alone. `target` is either a single `message_id`
  or `{run_id, node_id}` for every turn that node started in that flow run.
  """
  def stop_turn(thread_id, target) when is_binary(thread_id) do
    runs =
      thread_id
      |> HalC2.Streams.state()
      |> StreamState.list("run")
      |> Enum.filter(&(matching_run?(&1, target) and &1["status"] not in @ended))

    # Queued runs first, so interrupting an active flow turn cannot promote a queued one.
    {queued, active} = Enum.split_with(runs, &(&1["status"] == "queued"))
    Enum.each(queued, &stop_queued(thread_id, &1["id"]))
    Enum.each(active, &stop_active(thread_id, &1["id"]))
    :ok
  end

  defp stop_queued(thread_id, run_id) do
    HalC2.Orchestration.dispatch(%{
      "type" => "queued-run.cancel",
      "threadId" => thread_id,
      "runId" => run_id
    })

    # The cancel only takes a run that is still queued; one promoted between the
    # read above and the cancel is stopped as active now.
    case HalC2.Streams.get(thread_id, "run", run_id) do
      %{"status" => status} when status not in ["queued" | @ended] ->
        stop_active(thread_id, run_id)

      _ ->
        :ok
    end
  end

  defp stop_active(thread_id, run_id) do
    HalC2.Orchestration.dispatch(%{
      "type" => "run.interrupt",
      "threadId" => thread_id,
      "runId" => run_id,
      "holdQueue" => false
    })

    # A run still only starting (or preparing) after that, with nothing driving it,
    # is one whose dispatch committed after its sender was stopped: end it here.
    case HalC2.Streams.get(thread_id, "run", run_id) do
      %{"status" => status} when status in ~w(starting preparing) ->
        unless HalC2.Orchestration.TurnWatch.driven?(run_id),
          do: HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "interrupted", nil)

      _ ->
        :ok
    end
  end

  defp matching_run?(%{"userMessageId" => id}, message_id) when is_binary(message_id),
    do: id == message_id

  defp matching_run?(%{"userMessageId" => id}, {run_id, node_id})
       when is_binary(id) and is_binary(run_id) and is_binary(node_id) do
    id == prompt_id(run_id, node_id) or
      id == "flow-message:#{run_id}:#{node_id}" or
      report_for?(id, run_id, node_id)
  end

  defp matching_run?(_run, _target), do: false

  defp prompt_id(run_id, node_id), do: "flow-prompt:#{run_id}:#{node_id}"

  defp with_flow(message, %{flow_id: id}) when is_binary(id), do: Map.put(message, "flowId", id)
  defp with_flow(message, _ctx), do: message

  defp report_for?(id, run_id, node_id) do
    prefix = "flow-report:#{run_id}:#{node_id}:"
    size = byte_size(prefix)

    case id do
      <<^prefix::binary-size(^size), rest::binary>> ->
        match?({n, ""} when n > 0, Integer.parse(rest))

      _ ->
        false
    end
  end

  @doc false
  # Waits for the turn `message_id` started to end, as the thread's stream, which the
  # caller watches, says. Each wait is bounded, so the loop looks again at least every
  # `recheck` ms, and calls in again by name to do so: a turn can run for an hour, and
  # the waiting process moves to the module's newest code. The wait as a whole ends from
  # outside: `start/4` gives up at `@cap`, and a cancel stops `parent`, the run's
  # process, whose exit this one traps: it takes its turn out of the queue or stops it
  # by run id, and ends with it, past any catch around the wait (`stopped/1`). A nil
  # `parent` waits on the turn alone.
  def await(thread_id, message_id, recheck, parent) do
    state = HalC2.Streams.state(thread_id)

    case find_run(state, message_id) do
      %{"status" => "completed"} = run ->
        {:ok, answer(state, run["id"])}

      %{"status" => status} when status in @ended ->
        {:error, "The agent's turn ended #{status}."}

      _ ->
        receive do
          {:EXIT, ^parent, reason} ->
            stop_turn(thread_id, message_id)
            stopped(reason)

          {:hal_c2_stream, ^thread_id, _} ->
            __MODULE__.await(thread_id, message_id, recheck, parent)
        after
          recheck -> __MODULE__.await(thread_id, message_id, recheck, parent)
        end
    end
  end

  defp answer(state, run_id) do
    state
    |> StreamState.list("message")
    |> Enum.filter(&(&1["runId"] == run_id and &1["role"] == "assistant"))
    |> Enum.sort_by(&{&1["createdAt"], &1["id"]})
    |> List.last()
    |> case do
      nil -> ""
      message -> message["text"] || ""
    end
  end
end

defmodule HalC2.Flows.Nodes.AgentSend do
  @moduledoc """
  Sends a prompt and is done once it is sent: into the thread its config names
  (queued after whatever that thread is doing), or as the first message of a
  new thread in its project. It does not wait for the agent's turn — that is
  `HalC2.Flows.Nodes.AgentRun`. A scheduled task is a flow of this node behind
  a schedule trigger (`HalC2.ScheduledTasks`), and such a node's config also
  carries the task's launch settings (`modelSelection`, `workspaceStrategy`,
  `runtimeMode`, `interactionMode`, `createdBy`, `creationSource`), which the
  scheduled tasks form edits and the node inspector leaves alone, the thread whose
  agent made it (`createdByThreadId`, which may manage it from another project), and a
  `scheduledTask` marker, which is what makes the flow a scheduled task. The
  prompt is its `prompt` input when that is fed, else the one its event carries (a
  webhook delivery's, filled in from the request), else its config's.

  A scheduled task's `threadMode` says where its runs go (`thread_mode/1`):
  `new_thread` starts a thread each run; `continue` and `fresh_session` keep one
  thread, which the first run starts and binds (its `threadId` written into the
  node's config), and a `fresh_session` run starts a new conversation there.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Orchestration

  @impl true
  def spec do
    spec(%{
      "type" => "agent.send",
      "label" => "Send a prompt",
      "description" =>
        "Sends the prompt into a thread, or starts a thread with it, and passes the thread on.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [
        input("event", "Event", "event", true),
        input("prompt", "Prompt", "text", true)
      ],
      "outputs" => [output("thread", "Thread", "thread"), output("text", "Sent", "text")],
      "config" => [
        setting("projectId", "Project", "text"),
        setting("threadId", "Thread", "text", %{
          "description" => "Send into this thread. Empty starts a new thread each run."
        }),
        setting("title", "New thread title", "text"),
        setting("prompt", "Prompt", "longText")
      ]
    })
  end

  # A scheduled task's node holds the task's prompt and project, and the
  # scheduled tasks view sends them as the contract's non-empty prompt and
  # non-null project (`packages/contracts/src/scheduledTask.ts`); an edit
  # that clears either is refused here rather than saved. A flow that is no
  # task's keeps the looseness `run/3` allows (a prompt fed in, a thread
  # named instead of a project).
  @impl true
  def validate(%{"scheduledTask" => true} = config) do
    cond do
      blank?(config["prompt"]) ->
        {:error, "A scheduled task needs a prompt: write the prompt to send."}

      blank?(config["projectId"]) ->
        {:error, "A scheduled task needs a project: choose the project it runs in."}

      true ->
        :ok
    end
  end

  def validate(_config), do: :ok

  defp blank?(value), do: not (is_binary(value) and String.trim(value) != "")

  # The thread its settings name or it started, never one it was given.
  @impl true
  def own_outputs, do: ["thread"]

  @impl true
  def run(inputs, config, ctx) do
    prompt =
      case {inputs["prompt"], inputs["event"]} do
        {text, _} when is_binary(text) and text != "" -> text
        # A scheduled task's webhook delivery: its prompt filled in from the request.
        {_, %{"prompt" => text}} when is_binary(text) and text != "" -> text
        _ -> text(config, "prompt")
      end

    cond do
      prompt == nil -> {:error, "Write the prompt to send, or feed it in."}
      thread = thread(config) -> deliver(thread, prompt, config, ctx)
      project = text(config, "projectId") -> launch(project, prompt, config, ctx)
      true -> {:error, "Choose the thread to send into, or the project to start one in."}
    end
  end

  @thread_modes ~w(new_thread continue fresh_session)

  @doc """
  Where a scheduled task's runs go: its config's `threadMode`, or for a node saved
  before thread modes, `continue` into the thread it names and `new_thread` without one.
  """
  def thread_mode(config) do
    case config["threadMode"] do
      mode when mode in @thread_modes -> mode
      _ -> if text(config, "threadId"), do: "continue", else: "new_thread"
    end
  end

  @doc "Whether `mode` is one `thread_mode/1` can answer."
  def thread_mode?(mode), do: mode in @thread_modes

  @doc """
  The thread a run sends into: the config's `threadId`, unless a scheduled task's runs
  each start a thread of their own.
  """
  def thread(config) do
    if config["scheduledTask"] == true and thread_mode(config) == "new_thread",
      do: nil,
      else: text(config, "threadId")
  end

  # The thread is not named on the run here, unlike a launched one: a cancelled
  # run stops the turn on a thread it names, and this thread is the user's,
  # with turns of their own on it. A scheduled run stopped mid-send is cleaned
  # up by its timer instead, by exactly this message's id
  # (`HalC2.ScheduledTasks.cancel_flow_run/2`).
  # For bound scheduled tasks (`scheduledTask: true`), `modelSelection` is
  # omitted so deliveries into an existing thread (both `continue` and
  # `fresh_session`) follow the thread's current provider and model instead of
  # overriding it; `launch/4` still uses `config["modelSelection"]` when
  # starting a new thread, and non-scheduled `agent.send` flows still forward an
  # explicit `modelSelection` when configured.
  defp deliver(thread_id, prompt, config, ctx) do
    %{
      "type" => "message.dispatch",
      "commandId" => command_id(ctx),
      "threadId" => thread_id,
      "messageId" => message_id(ctx),
      "text" => prompt,
      "attachments" => [],
      "createdBy" => config["createdBy"] || "user",
      "creationSource" => config["creationSource"],
      "dispatchMode" => %{"type" => "queue_after_active"}
    }
    |> with_model_selection(config)
    |> with_task(config, ctx)
    |> with_flow(ctx)
    |> then(&if(fresh_session?(config), do: Map.put(&1, "freshSession", true), else: &1))
    |> Orchestration.dispatch()
    |> sent(thread_id, prompt)
  end

  defp with_model_selection(message, %{"scheduledTask" => true}), do: message

  defp with_model_selection(message, %{"modelSelection" => selection}) when not is_nil(selection),
    do: Map.put(message, "modelSelection", selection)

  defp with_model_selection(message, _config), do: message

  defp launch(project_id, prompt, config, ctx) do
    thread_id = HalC2.Environment.uuid4()
    ctx.thread.(thread_id)

    initial =
      %{"messageId" => message_id(ctx), "text" => prompt, "attachments" => []}
      |> with_task(config, ctx)
      |> with_flow(ctx)

    Orchestration.launch_thread(%{
      "commandId" => command_id(ctx),
      "threadId" => thread_id,
      "projectId" => project_id,
      "title" => text(config, "title") || String.slice(prompt, 0, 60),
      "modelSelection" => config["modelSelection"],
      "runtimeMode" => config["runtimeMode"],
      "interactionMode" => config["interactionMode"],
      "workspaceStrategy" => saved_strategy(config["workspaceStrategy"], project_id),
      "createdBy" => config["createdBy"] || "user",
      "creationSource" => config["creationSource"],
      "initialMessage" => initial
    })
    |> bind(thread_id, config, ctx)
    |> sent(thread_id, prompt)
  end

  # The node's base was saved with it and may be gone by the time it runs: the new
  # worktree then starts from what `HalC2.WorktreeSetup.usable_base/3` finds instead.
  # A base nobody chose is the project's default branch as this run starts.
  # A project outside Git has no worktrees to make, so its runs start in its folder.
  defp saved_strategy(%{"type" => "worktree"} = strategy, project_id) do
    if HalC2.ScheduledTasks.outside_git?(project_id) do
      %{"type" => "root"}
    else
      strategy |> default_base(project_id) |> Map.put("fallbackBase", true)
    end
  end

  defp saved_strategy(strategy, _project_id), do: strategy

  defp default_base(%{"baseRef" => base} = strategy, project_id) do
    with true <- base == HalC2.WorktreeSetup.default_base(),
         {:ok, root} <- HalC2.Space.Files.root(project_id) do
      Map.put(strategy, "baseRef", HalC2.WorktreeSetup.default_base(root))
    else
      _ -> strategy
    end
  end

  defp default_base(strategy, _project_id), do: strategy

  defp fresh_session?(config),
    do: config["scheduledTask"] == true and thread_mode(config) == "fresh_session"

  # A one-thread task's first run keeps the thread it started: its later runs go
  # there. Only the thread is written, so the rest of the node is as the user left it;
  # a save that chose `new_thread` meanwhile wins, as `thread/1` reads the mode.
  defp bind({:ok, _} = launched, thread_id, %{"scheduledTask" => true} = config, ctx) do
    if thread_mode(config) != "new_thread" and Map.has_key?(ctx, :flow_id) do
      HalC2.Flows.update_node(%{
        "flowId" => ctx.flow_id,
        "nodeId" => ctx.node_id,
        "config" => %{"threadId" => thread_id}
      })
    end

    launched
  end

  defp bind(launched, _thread_id, _config, _ctx), do: launched

  # A scheduled task's prompt carries its task's id (its flow's), as it always
  # has; the clients mark such a message as the task's.
  defp with_task(message, config, ctx) do
    if config["scheduledTask"] == true,
      do: Map.put(message, "scheduledTaskId", ctx.flow_id),
      else: message
  end

  defp with_flow(message, %{flow_id: id}) when is_binary(id), do: Map.put(message, "flowId", id)
  defp with_flow(message, _ctx), do: message

  defp sent({:ok, _}, thread_id, prompt),
    do: {:ok, %{"thread" => %{"threadId" => thread_id}, "text" => prompt}}

  # The thread of a task that is gone: the user reads this, not the command's own id.
  defp sent({:error, "unknown thread " <> _}, _thread_id, _prompt),
    do: {:error, "Thread not found."}

  defp sent({:error, %{"message" => message}}, _thread_id, _prompt), do: {:error, message}
  defp sent({:error, reason}, _thread_id, _prompt) when is_binary(reason), do: {:error, reason}
  defp sent(other, _thread_id, _prompt), do: {:error, inspect(other)}

  defp command_id(ctx), do: "flow:#{ctx.run_id}:#{ctx.node_id}"
  defp message_id(ctx), do: "flow-message:#{ctx.run_id}:#{ctx.node_id}"
end

defmodule HalC2.Flows.Nodes.ImageGenerate do
  @moduledoc "Makes an image from a prompt into a Space (`HalC2.Space.generate_image/3`)."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "image.generate",
      "label" => "Make an image",
      "description" => "Makes an image from the prompt and keeps it in a Space.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [input("prompt", "Prompt", "text")],
      "outputs" => [output("image", "Image", "image")],
      "config" => [setting("spaceId", "Space", "text")]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    with space_id when is_binary(space_id) <- text(config, "spaceId"),
         _ = ctx.waiting.(),
         {:ok, image} <- HalC2.Space.generate_image(space_id, to_text(inputs["prompt"])) do
      image = if is_map(image["image"]), do: image["image"], else: image
      {:ok, %{"image" => Map.put(image, "spaceId", space_id)}}
    else
      nil -> {:error, "Choose the Space the image goes in."}
      {:error, _code, message} -> {:error, message}
      {:error, message} -> {:error, to_text(message)}
    end
  end
end

defmodule HalC2.Flows.Nodes.StateRead do
  @moduledoc "Reads a value the flow kept (`HalC2.Flows.Nodes.StateWrite`)."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "state.read",
      "label" => "Read state",
      "description" => "Reads a value the flow kept from an earlier run.",
      "category" => "read",
      "role" => "step",
      "outputs" => [output("value", "Value", "any")],
      "config" => [setting("key", "Key", "text"), setting("default", "When unset", "text")]
    })
  end

  @impl true
  def run(_inputs, config, ctx) do
    case text(config, "key") do
      nil ->
        {:error, "Name the key to read."}

      key ->
        {:ok, %{"value" => Map.get(HalC2.Flows.State.read(ctx.flow_id), key, config["default"])}}
    end
  end
end

defmodule HalC2.Flows.Nodes.StateWrite do
  @moduledoc "Keeps a value for the flow's later runs, in the flow's own file."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "state.write",
      "label" => "Write state",
      "description" => "Keeps a value for the flow's later runs.",
      "category" => "effect",
      "role" => "sink",
      "inputs" => [input("value", "Value", "any")],
      "config" => [setting("key", "Key", "text", %{"default" => "last"})]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    with :ok <- HalC2.Flows.State.write(ctx.flow_id, text(config, "key", "last"), inputs["value"]),
         do: {:ok, %{}}
  end
end

defmodule HalC2.Flows.Nodes.Setting do
  @moduledoc """
  Reads one setting of the plugin that ships the flow, as the plugin uses it when the
  node runs (`HalC2.Plugins.setting/2`): a saved change counts from the next run, and
  the value never lands in the node's config. In a flow no plugin owns it fails.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "setting",
      "label" => "Setting",
      "description" => "Reads one of the settings of the plugin that ships the flow.",
      "category" => "read",
      "role" => "step",
      "outputs" => [output("value", "Value", "any")],
      "config" => [setting("key", "Key", "text")]
    })
  end

  @impl true
  def run(_inputs, config, ctx) do
    case {ctx[:owner], text(config, "key")} do
      {_, nil} ->
        {:error, "Name the setting to read."}

      {%{"type" => "plugin", "pluginId" => plugin}, key} ->
        with {:ok, value} <- HalC2.Plugins.setting(plugin, key), do: {:ok, %{"value" => value}}

      _ ->
        {:error,
         "A setting node reads its plugin's settings, so it only runs in a plugin's flow."}
    end
  end
end

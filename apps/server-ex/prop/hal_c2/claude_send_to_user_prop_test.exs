defmodule HalC2.ClaudeSendToUserPropTest do
  @moduledoc """
  A state machine over what a Claude thread shows of Claude's text
  (`HalC2.Claude.ThreadRuntime`), on the fake CLI in `test/support/fake_claude.py`.
  In its turns Claude writes text, thinks, runs commands and sends the user messages with
  HAL-C2's `send_to_user` (under either spelling of the server's name, its call
  succeeding or failing, its message Markdown of any length or blank); turns end; and
  the runtime restarts between turns, losing what it held.

  The promise (upstream #36384): every message Claude sends is shown whole, as Claude's
  own text, where Claude sent it among its other text and work; a blank one shows
  nothing, and none shows as a tool call. And (upstream #18364) what a Claude 5.1 or
  later model writes just before a tool call, which it sends as thinking, shows as its
  text in that place; thinking anywhere else, or an earlier model's, stays thinking.
  An answer Claude gives only in its result is shown after such text too, while a result
  that repeats it, or that follows an answer Claude wrote or sent, adds nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @tid "claude-send-to-user-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @session "fake-session-1"

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "Claude's sent messages show whole, in place, as its own text",
    numtests: HalC2.Prop.numtests(40),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("claude-send-to-user")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # shown: what the thread shows of Claude's turns, in order: `{:text, text}` for its
  # own text (written or sent), `{:thinking, text}` and `:command` for a command.
  # open: a turn is running. n, m: the next message of the user's, and of Claude's.
  # model: the model the running turn's messages name.
  # thought: the message whose last block is Claude's thinking, which its next block may
  # follow in the same message (as each block of one reply arrives in an event of its own).
  # answered: Claude wrote or sent an answer in the running turn. before_tools: what it said
  # in that turn as thinking before a tool call.
  def initial_state do
    turn = %{model: nil, thought: nil, answered: false, before_tools: []}
    Map.merge(turn, %{shown: [], open: false, n: 1, m: 1})
  end

  # Whether each writes the words before a tool call as thinking.
  @models %{
    "claude-opus-4-6" => false,
    "claude-opus-5" => false,
    "claude-sonnet-5-20260601" => false,
    "claude-opus-5-1" => true,
    "claude-fable-5-1" => true,
    "claude-opus-5-5-20261001" => true
  }

  @names ["mcp__hal-c2__send_to_user", "mcp__hal_c2__send_to_user"]

  defp markdown do
    oneof([
      exactly("# Draft\n\nHi Sam,\n\n- one\n- two"),
      exactly("```sh\nmise run mc\n```"),
      exactly(String.duplicate("A long paragraph of the draft. ", 300)),
      exactly("界の下書き"),
      utf8()
    ])
  end

  defp blank, do: oneof([exactly(""), exactly("  \n ")])

  def command(%{open: false, n: n}) do
    frequency([
      {4, {:call, __MODULE__, :open_turn, [n, oneof(Map.keys(@models))]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def command(%{m: m, model: model, thought: thought, before_tools: said} = state) do
    # Most blocks after a thought are of the same message, and calls: that is the case to
    # look at, and a case is short.
    new = "said-#{m}"
    message = if thought, do: frequency([{4, thought}, {1, new}]), else: new
    {think, call} = if thought, do: {1, 6}, else: {6, 3}
    results = [exactly(nil), exactly("The answer."), blank() | Enum.map(said, &exactly/1)]
    # What a result adds is to be seen most where Claude only spoke before its tools.
    ended = if said != [] and not state.answered, do: 5, else: 1

    frequency([
      {2, {:call, __MODULE__, :write, [exactly("Looking at it."), model, message]}},
      {think, {:call, __MODULE__, :think, [oneof([markdown(), blank()]), model, message]}},
      {call,
       {:call, __MODULE__, :send_message,
        [oneof([markdown(), blank()]), oneof(@names), boolean(), model, message]}},
      {call, {:call, __MODULE__, :run_command, [model, message]}},
      {ended, {:call, __MODULE__, :end_turn, [oneof(results)]}}
    ])
  end

  def precondition(%{open: open}, {:call, _, fun, _}) when fun in [:open_turn, :restart],
    do: not open

  def precondition(%{open: open}, {:call, _, :end_turn, _}), do: open

  # The model and message come last. Shrinking can take away the turn or the thought they
  # were written for.
  def precondition(state, {:call, _, _said, args}) do
    [model, message] = Enum.take(args, -2)
    state.open and model == state.model and message in [state.thought, "said-#{state.m}"]
  end

  def next_state(state, _result, {:call, _, :open_turn, [_n, model]}),
    do:
      Map.merge(state, %{
        open: true,
        n: state.n + 1,
        model: model,
        thought: nil,
        answered: false,
        before_tools: []
      })

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def next_state(state, _result, {:call, _, :end_turn, [result]}) do
    text = String.trim(result || "")
    told? = state.answered or text in Enum.map(state.before_tools, &String.trim/1)
    state = %{state | open: false, thought: nil}
    if text == "" or told?, do: state, else: %{state | shown: state.shown ++ [{:text, text}]}
  end

  def next_state(state, _result, {:call, _, :write, [text, _model, _message]}),
    do: answer(state, text)

  # A blank thought shows nothing, and is no answer.
  def next_state(state, _result, {:call, _, :think, [text, _model, message]}) do
    if String.trim(text) == "",
      do: next_message(state),
      else: %{show(state, {:thinking, text}) | thought: message}
  end

  def next_state(state, _result, {:call, _, :send_message, [text, _name, _ok, _model, message]}) do
    state = said(state, message)
    if String.trim(text) == "", do: next_message(state), else: answer(state, text)
  end

  def next_state(state, _result, {:call, _, :run_command, [_model, message]}),
    do: state |> said(message) |> show(:command)

  defp answer(state, text), do: show(%{state | answered: true}, {:text, text})

  defp show(state, entry), do: next_message(%{state | shown: state.shown ++ [entry]})

  defp next_message(state), do: %{state | m: state.m + 1, thought: nil}

  # A tool call of the message whose last block was a thought.
  defp said(%{thought: thought, model: model} = state, message)
       when thought != nil and thought == message do
    {before, [{:thinking, text}]} = Enum.split(state.shown, -1)

    if @models[model],
      do: %{
        state
        | shown: before ++ [{:text, text}],
          before_tools: [text | state.before_tools]
      },
      else: state
  end

  defp said(state, _message), do: state

  def postcondition(state, call, seen), do: seen == next_state(state, seen, call).shown

  # --- commands -------------------------------------------------------------------

  def open_turn(n, _model) do
    runs = run_count()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "wait for me #{n}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(fn ->
      run = current() |> StreamState.list("run") |> Enum.find(&(&1["status"] == "running"))
      pid = runtime_pid()

      run_count() == runs + 1 and run != nil and pid != nil and
        match?(%{turn: %{}}, :sys.get_state(pid))
    end)

    claude_says(%{"type" => "system", "subtype" => "init", "session_id" => @session})
    shown()
  end

  # Between turns the runtime goes, and what it held with it.
  def restart do
    with pid when pid != nil <- runtime_pid() do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @wait_ms -> raise "the runtime did not go"
      end
    end

    shown()
  end

  def end_turn(text) do
    result = %{"type" => "result", "subtype" => "success", "is_error" => false}
    claude_says(if text, do: Map.put(result, "result", text), else: result)
    await(fn -> Enum.all?(StreamState.list(current(), "run"), &(&1["status"] != "running")) end)
    shown()
  end

  def write(text, model, message) do
    reply(model, message, %{"type" => "text", "text" => text})
    settled()
  end

  def think(text, model, message) do
    reply(model, message, %{"type" => "thinking", "thinking" => text})
    settled()
  end

  def send_message(text, name, ok, model, message) do
    input = %{"message" => text}
    call(name, input, "Shown to the user. Don't repeat it.", not ok, model, message)
  end

  def run_command(model, message),
    do: call("Bash", %{"command" => "ls"}, "a.txt\n", false, model, message)

  # Claude calls a tool and reports its result; then what the thread shows.
  defp call(name, input, output, error, model, message) do
    id = "tool-#{unique()}"
    reply(model, message, %{"type" => "tool_use", "id" => id, "name" => name, "input" => input})

    claude_says(%{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" => output,
            "is_error" => error
          }
        ]
      }
    })

    settled()
  end

  # One block of Claude's message `id`, whole.
  defp reply(model, id, block) do
    message = %{"id" => id, "model" => model, "content" => [block]}
    claude_says(%{"type" => "assistant", "message" => message})
  end

  # --- what the thread shows ---------------------------------------------------------

  defp settled do
    _ = :sys.get_state(runtime_pid())
    shown()
  end

  # Claude's text, thinking and commands, in the thread's order. Each text item's message holds
  # the same text, and no sent message shows as a tool call.
  defp shown do
    state = current()
    items = state |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"])

    for item <- items,
        item["type"] in ["assistant_message", "reasoning", "command_execution", "dynamic_tool"],
        item["type"] != "reasoning" or String.trim(item["text"]) != "" do
      case item["type"] do
        "assistant_message" ->
          message = StreamState.fetch(state, "message", item["messageId"])
          if message["text"] == item["text"], do: {:text, item["text"]}, else: {:split, item}

        "reasoning" ->
          {:thinking, item["text"]}

        "command_execution" ->
          :command

        "dynamic_tool" ->
          {:tool, item}
      end
    end
  end

  defp unique, do: System.unique_integer([:positive])

  defp claude_says(message) do
    pid = runtime_pid()
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp run_count, do: length(StreamState.list(current(), "run"))

  defp runtime_pid do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Until `fun` gives a truthy value, rechecked on each change to the thread's stream.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if value = fun.() do
      value
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end

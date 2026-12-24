defmodule HalC2.ClaudeSessionBootPropTest do
  @moduledoc """
  A state machine over one `HalC2.Claude.Session` from its start until Claude has
  answered about the servers it was handed, on the fake CLI in
  `test/support/fake_claude.py`, which boots and answers when the test says: messages
  are sent, and the MC goes down and the next one adopts the process, at any point.

  The promise (upstream #30166): Claude's time to answer about its servers starts when it
  has booted, never before, whichever MC was up by then. So a run that gives it none
  goes on for as long as Claude boots, and ends as Claude has; a run that gives it plenty
  never ends. Every message reaches Claude once and in order, after it has answered.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Claude.Session
  alias HalC2.Orchestration.Recovery

  @moduletag timeout: :infinity
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000

  property "Claude's time to answer about its servers starts once it has booted",
    numtests: HalC2.Prop.numtests(25),
    max_size: 12 do
    forall time <- oneof([:none, :plenty]) do
      forall cmds <- commands(__MODULE__, %{initial_state() | time: time}) do
        trap_exit do
          start(time)
          {history, state, result} = run_commands(__MODULE__, cmds)
          stop_case()

          (result == :ok)
          |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
          |> aggregate(command_names(cmds))
        end
      end
    end
  end

  # time: what Claude is given to answer about its servers; sent: the messages, oldest
  # first; booted, answers: whether Claude has booted, and may answer about its servers.
  @impl true
  def initial_state, do: %{time: :plenty, sent: [], booted: false, answers: false}

  @impl true
  def command(%{time: :none, booted: true}), do: {:call, __MODULE__, :ended, []}

  def command(state) do
    oneof(
      [{:call, __MODULE__, :message, [length(state.sent) + 1]}] ++
        [{:call, __MODULE__, :boot, []}, {:call, __MODULE__, :restart, []}] ++
        if(state.time == :plenty, do: [{:call, __MODULE__, :answer, []}], else: [])
    )
  end

  # The MC keeps a session from its first message.
  @impl true
  def precondition(state, {:call, _, :ended, []}), do: not up?(state)

  def precondition(state, {:call, _, name, args}) do
    up?(state) and
      case {name, args} do
        {:message, [n]} -> n == length(state.sent) + 1
        {:boot, []} -> not state.booted
        {:answer, []} -> state.time == :plenty and not state.answers
        {:restart, []} -> state.sent != []
      end
  end

  @impl true
  def next_state(state, _result, {:call, _, :message, [n]}),
    do: %{state | sent: state.sent ++ ["message #{n}"]}

  def next_state(state, _result, {:call, _, :boot, []}), do: %{state | booted: true}
  def next_state(state, _result, {:call, _, :answer, []}), do: %{state | answers: true}
  def next_state(state, _result, {:call, _, name, []}) when name in [:restart, :ended], do: state

  @impl true
  def postcondition(state, call, seen) do
    after_it = next_state(state, seen, call)

    if up?(after_it),
      do: seen == {:up, if(answered?(after_it), do: after_it.sent, else: [])},
      else: seen == {:ended, {:shutdown, :mcp_servers_unanswered}}
  end

  defp up?(state), do: state.time == :plenty or not state.booted
  defp answered?(state), do: state.booted and state.answers

  # --- commands ---------------------------------------------------------------------

  def message(n) do
    Session.send_message(Process.get(:session), "message #{n}")
    await_checkpoint()
    seen()
  end

  def boot do
    File.write!(path("booted"), "")

    receive do
      {:claude, _session, {:initialized, _}} -> Process.put(:booted, true)
    after
      @wait_ms -> exit(:never_booted)
    end

    if Process.get(:time) == :none, do: ended(), else: seen()
  end

  # How the session ended, which stays so.
  def ended do
    reason =
      Process.get(:ended) ||
        receive do
          {:EXIT, _session, reason} -> reason
        after
          @wait_ms -> :never
        end

    Process.put(:ended, reason)
    {:ended, reason}
  end

  def answer do
    File.write!(path("answers"), "")
    Process.put(:answers, true)
    seen()
  end

  def restart do
    session = Process.get(:session)
    Recovery.leaving(true)
    GenServer.stop(session)
    Recovery.leaving(false)

    receive do
      {:EXIT, ^session, _} -> :ok
    end

    flush_checkpoints()
    saved = Process.get(:checkpoint)
    adopt = %{dir: saved.dir, offset: saved.offset, channel: saved.channel}
    Process.put(:session, start_session(adopt: adopt))
    seen()
  end

  # The session as it is: once Claude has booted and answered, what it has read by then.
  defp seen do
    if Process.get(:booted) && Process.get(:answers) do
      await_servers()
      # Claude answers in order, so it has read every message sent before this question.
      {:ok, _} = Session.control(Process.get(:session), "mcp_status")
    end

    _ = :sys.get_state(Process.get(:session))
    flush_checkpoints()
    {:up, prompts()}
  catch
    :exit, _ ->
      ended()
  end

  # The session saves itself as Claude answers about the servers.
  defp await_servers do
    unless match?(%{channel: %{mcp_wait: false}}, Process.get(:checkpoint)) do
      await_checkpoint()
      await_servers()
    end
  end

  defp await_checkpoint do
    receive do
      {:claude, _session, {:checkpoint, checkpoint}} -> Process.put(:checkpoint, checkpoint)
    after
      @wait_ms -> exit(:never_saved)
    end
  end

  defp flush_checkpoints do
    receive do
      {:claude, _session, {:checkpoint, checkpoint}} ->
        Process.put(:checkpoint, checkpoint)
        flush_checkpoints()
    after
      0 -> :ok
    end
  end

  defp prompts do
    case File.read(path("prompts.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  # --- the case ---------------------------------------------------------------------

  defp start(time) do
    Process.flag(:trap_exit, true)
    home = HalC2.Prop.scratch_home("claude-boot")
    for key <- [:booted, :answers, :checkpoint, :ended], do: Process.delete(key)
    for {key, value} <- [home: home, time: time], do: Process.put(key, value)

    Application.put_env(:hal_c2, :durable_programs, true)
    ms = if time == :none, do: 0, else: 600_000
    Application.put_env(:hal_c2, :claude_mcp_deadline_ms, ms)

    Process.put(
      :session,
      start_session(
        mcp: %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer secret"},
        durable: "claude-boot",
        env: [
          {"FAKE_CLAUDE_BOOT_HOLD", path("booted")},
          {"FAKE_CLAUDE_MCP_HOLD", path("answers")},
          {"FAKE_CLAUDE_PROMPT_LOG", path("prompts.log")}
        ]
      )
    )
  end

  defp start_session(opts) do
    {:ok, session} =
      Session.start_link(
        [
          handler: self(),
          cd: Process.get(:home),
          command: ["python3", "-u", @fake_claude],
          persist_session: false
        ] ++ opts
      )

    session
  end

  defp stop_case do
    session = Process.get(:session)
    if Process.alive?(session), do: GenServer.stop(session)
  catch
    :exit, _ -> :ok
  after
    HalC2.Prop.restore_env()
    Application.put_env(:hal_c2, :durable_programs, false)
    Application.delete_env(:hal_c2, :claude_mcp_deadline_ms)
  end

  defp path(name), do: Path.join(Process.get(:home), name)
end

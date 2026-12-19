defmodule HalC2.ClaudeCompactionPropTest do
  @moduledoc """
  A state machine over the compactions of one Claude turn (`HalC2.Claude.ThreadRuntime`,
  #2908). The turn runs on the fake CLI in `test/support/fake_claude.py`, which starts
  compacting at once ("compact, then wait") and stays open; the test then plays Claude's
  stream-json into the runtime: Claude starts compacting (status compacting, again or
  after an earlier one ended), compacts (compact_boundary) or gives a compaction up
  (status with compact_result failed). The user ends the turn by steering it or by
  stopping it, and the fake gives up the compaction it started, reporting it failed
  ("API Error: Request was aborted."), as Claude does.

  The promise: the timeline holds one compaction marker per compaction Claude started,
  and at most one running; a boundary lands on the marker of the compaction it ends,
  or on one of its own when none was running; a compaction given up reads failed,
  unless the user's steer or stop cut it short, when it reads stopped; and a report
  for a compaction that already ended changes nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Claude.ThreadRuntime

  @moduletag timeout: :infinity

  @tid "claude-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 10_000

  @titles %{
    "running" => "Compacting context",
    "completed" => "Context compacted",
    "failed" => "Context compaction failed",
    "cancelled" => "Context compaction stopped"
  }

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a Claude compaction ends on its own marker, stopped when the user cut it short",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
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
    home = HalC2.Prop.scratch_home("claude-compaction")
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
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "compact, then wait",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    # The fake's compaction is under way once its marker is.
    await(fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "compaction"))
    end)
  end

  # Until `done?` holds for the thread's state.
  defp await(done?, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    unless done?.(current()) do
      receive do
        {:hal_c2_stream, @tid, _} -> await(done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "the thread never got there"
      end
    end
  end

  defp flush do
    receive do
      {:hal_c2_stream, @tid, _} -> flush()
    after
      0 -> :ok
    end
  end

  # --- model ----------------------------------------------------------------------

  # markers: each compaction marker's status, oldest first; running: whether the last
  # marker is a compaction still running; ended: whether the turn has ended.
  def initial_state, do: %{markers: ["running"], running: true, ended: false}

  def command(%{ended: true}), do: {:call, __MODULE__, :check, []}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :starts, []}},
      {3, {:call, __MODULE__, :compacts, []}},
      {2, {:call, __MODULE__, :gives_up, []}},
      {2, {:call, __MODULE__, :check, []}},
      {1, {:call, __MODULE__, :steer, []}},
      {1, {:call, __MODULE__, :stop, []}}
    ])
  end

  def precondition(%{ended: ended}, {:call, _, name, _}), do: name == :check or not ended

  def next_state(state, _result, {:call, _, name, _}), do: step(state, name)

  defp step(%{running: true} = state, :starts), do: state

  defp step(state, :starts),
    do: %{state | markers: state.markers ++ ["running"], running: true}

  defp step(%{running: true} = state, :compacts),
    do: %{state | markers: set_last(state.markers, "completed"), running: false}

  defp step(state, :compacts), do: %{state | markers: state.markers ++ ["completed"]}

  defp step(%{running: true} = state, :gives_up),
    do: %{state | markers: set_last(state.markers, "failed"), running: false}

  defp step(%{running: true} = state, name) when name in [:steer, :stop],
    do: %{state | markers: set_last(state.markers, "cancelled"), running: false, ended: true}

  defp step(state, name) when name in [:steer, :stop], do: %{state | ended: true}
  defp step(state, _name), do: state

  defp set_last(markers, status), do: List.replace_at(markers, -1, status)

  def postcondition(state, {:call, _, name, _}, seen) when name in [:steer, :stop, :check] do
    %{markers: markers} = step(state, name)
    seen == Enum.map(markers, &{&1, @titles[&1]})
  end

  def postcondition(_state, _call, result), do: result == :ok

  # --- commands -------------------------------------------------------------------

  def starts,
    do:
      says(%{"type" => "system", "subtype" => "status", "status" => "compacting", "uuid" => id()})

  def compacts do
    says(%{
      "type" => "system",
      "subtype" => "compact_boundary",
      "uuid" => id(),
      "compact_metadata" => %{"trigger" => "auto", "pre_tokens" => 150_000, "post_tokens" => 5000}
    })
  end

  def gives_up do
    says(%{
      "type" => "system",
      "subtype" => "status",
      "status" => nil,
      "compact_result" => "failed",
      "compact_error" => "Prompt is too long"
    })
  end

  # The user's steer goes in at once, and the turn ends with Claude's answer to it.
  def steer do
    :ok = ThreadRuntime.steer(@tid, run_id(), %{text: "Look at this instead", attachments: []})
    await_end()
  end

  def stop do
    :ok = ThreadRuntime.interrupt(@tid, run_id())
    await_end()
  end

  # Each compaction marker's status and title, oldest first.
  def check do
    sync()

    for %{"type" => "compaction"} = item <-
          Enum.sort_by(StreamState.list(current(), "turn-item"), & &1["ordinal"]),
        do: {item["status"], item["title"]}
  end

  defp await_end do
    await(fn state ->
      Enum.all?(StreamState.list(state, "run"), &(&1["status"] not in ~w(running waiting)))
    end)

    check()
  end

  # --- Claude's messages ------------------------------------------------------------

  defp says(message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
    flush()
  end

  # Every message sent so far is handled once the runtime answers.
  defp sync do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> :sys.get_state(pid)
      [] -> :ok
    end
  end

  defp run_id do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    :sys.get_state(pid).turn.ids.run
  end

  defp id, do: "c-#{System.unique_integer([:positive])}"

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end

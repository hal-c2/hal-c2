defmodule HalC2.ClaudeCompactionTest do
  # A compaction Claude reports while it runs (#2908), played into an open turn.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Compacting"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      # The fake leaves a turn that says "wait" open: the test plays Claude's side.
      |> World.launch_on(@thread, "claudeAgent", "wait for it")

    World.await_running(context, @thread)
    {:ok, context: context}
  end

  # Regression (the compaction property): a compaction Claude gave up on its own, with
  # no steer or stop to cut it short, crashed the runtime instead of reading failed.
  test "a compaction Claude gives up on its own reads failed, with its error",
       %{context: context} do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "status",
      "status" => "compacting",
      "uuid" => "compacting-1"
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "status",
      "status" => nil,
      "compact_result" => "failed",
      "compact_error" => "Prompt is too long"
    })

    World.await_state(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["status"] == "failed"))
    end)

    assert [
             %{
               "type" => "compaction",
               "status" => "failed",
               "title" => "Context compaction failed",
               "summary" => "Prompt is too long"
             }
           ] =
             World.entities(context, @thread, "turn-item")
             |> Enum.filter(&(&1["type"] == "compaction"))

    assert [%{"status" => "running"}] = World.runs(context, @thread)
  end

  # Regression (#2966): a steer that waits for the next tool boundary, as another agent's
  # or the MC's does, cut the compaction once Claude took it in, but the compaction
  # Claude then gave up still read failed.
  test "a compaction a steer at the next tool boundary cut short reads stopped",
       %{context: context} do
    title = "Compacting, then steered"

    context =
      World.launch_on(context, title, "claudeAgent", "compact, then wait")

    World.await_state(context, title, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "compaction"))
    end)

    [%{"id" => run}] = World.runs(context, title)
    thread = World.thread_id(context, title)
    steer = %{text: "Check the build first", attachments: [], priority: :next}
    assert :ok = HalC2.Claude.ThreadRuntime.steer(thread, run, steer)

    # Claude takes it in at the next tool boundary, and the turn goes on.
    World.open_gate(context, "tool-boundary")

    World.await_state(context, title, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["text"] == "folded: Check the build first")
      )
    end)

    claude_says(context, title, %{
      "type" => "system",
      "subtype" => "status",
      "status" => nil,
      "compact_result" => "failed",
      "compact_error" => "API Error: Request was aborted."
    })

    World.await_state(context, title, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "compaction" and &1["status"] != "running")
      )
    end)

    assert [%{"status" => "cancelled", "title" => "Context compaction stopped"} = compaction] =
             World.entities(context, title, "turn-item")
             |> Enum.filter(&(&1["type"] == "compaction"))

    refute Map.has_key?(compaction, "summary")
    assert [%{"status" => "running"}] = World.runs(context, title)
  end

  # Regression (the compaction property): a turn stopped after a usage limit refused it
  # ends failed, and lost the steer Claude had not taken in without a word.
  test "a stop after a usage limit still says which steer Claude may not have received",
       %{context: context} do
    title = "Limited, then stopped"
    context = World.launch_on(context, title, "claudeAgent", "compact, then wait")

    World.await_state(context, title, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "compaction"))
    end)

    claude_says(context, title, rejected(System.system_time(:second) + 3600))
    [%{"id" => run}] = World.runs(context, title)
    thread = World.thread_id(context, title)
    steer = %{text: "Check the build first", attachments: [], priority: :next}
    assert :ok = HalC2.Claude.ThreadRuntime.steer(thread, run, steer)
    assert :ok = HalC2.Claude.ThreadRuntime.interrupt(thread, run)

    state = World.await_runs(context, title, ["failed"])

    assert [%{"title" => "Claude may not have received your steer", "message" => message}] =
             Enum.filter(
               StreamState.list(state, "turn-item"),
               &(&1["type"] == "system_notice" and &1["title"] =~ "may not have received")
             )

    assert message =~ ~s("Check the build first")
  end

  # Upstream #19583: Claude ends the user's "/compact" as a success whatever came of the
  # compaction, so only the failure it reported before says that a limit stopped it.
  describe "a \"/compact\" whose compaction failed" do
    test "ends failed on the usage limit that stopped it", %{context: context} do
      resets = System.system_time(:second) + 3600
      claude_says(context, rejected(resets))
      claude_says(context, gave_up("You've hit your session limit"))
      claude_says(context, compact_result(%{"terminal_reason" => "completed"}))

      state = World.await_runs(context, @thread, ["failed"])
      reset_at = (resets * 1000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      assert [
               %{
                 "class" => "usage_limit",
                 "code" => "compaction_failed",
                 "message" => "You've hit your session limit",
                 "resetAt" => ^reset_at
               }
             ] = for(%{"failure" => failure} <- StreamState.list(state, "turn-item"), do: failure)
    end

    test "ends completed when no limit stopped it", %{context: context} do
      claude_says(context, gave_up("Not enough messages to compact."))
      claude_says(context, compact_result())
      World.await_runs(context, @thread, ["completed"])
    end

    test "ends completed when a later compaction got through", %{context: context} do
      claude_says(context, rejected(System.system_time(:second) + 3600))
      claude_says(context, gave_up("You've hit your session limit"))
      claude_says(context, compacting())
      claude_says(context, %{"type" => "system", "subtype" => "compact_boundary"})
      claude_says(context, compact_result())
      World.await_runs(context, @thread, ["completed"])
    end

    # Claude's own compaction in a turn: the turn went on and answered.
    test "leaves a turn that was no \"/compact\" alone", %{context: context} do
      claude_says(context, rejected(System.system_time(:second) + 3600))
      claude_says(context, compacting())
      claude_says(context, gave_up("You've hit your session limit"))
      claude_says(context, Map.delete(compact_result(), "local_command"))
      World.await_runs(context, @thread, ["completed"])
    end
  end

  defp compacting,
    do: %{"type" => "system", "subtype" => "status", "status" => "compacting", "uuid" => "c-1"}

  defp gave_up(error) do
    %{
      "type" => "system",
      "subtype" => "status",
      "status" => nil,
      "compact_result" => "failed",
      "compact_error" => error
    }
  end

  defp rejected(resets) do
    %{
      "type" => "rate_limit_event",
      "rate_limit_info" => %{
        "status" => "rejected",
        "rateLimitType" => "five_hour",
        "resetsAt" => resets
      }
    }
  end

  defp compact_result(fields \\ %{}) do
    Map.merge(
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "num_turns" => 0,
        "result" => "",
        "local_command" => "compact"
      },
      fields
    )
  end

  defp claude_says(context, title \\ @thread, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end
end

defmodule HalC2.ClaudeReportsTest do
  # What of Claude Code's own remarks reaches the thread: a Stop hook's, the note that
  # opens a subagent's result, and the version an endpoint made up.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Reports"

  setup %{tmp_dir: dir} = tags do
    World.put_os_env("FAKE_CLAUDE_VERSION", tags[:runs] || "2.1.303")

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_os_env("ANTHROPIC_BASE_URL", nil)
    # The fake leaves a turn that says "wait" open: the test plays Claude's side.
    context = World.launch_on(context, @thread, "claudeAgent", "wait for it")
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    {:ok, context: context}
  end

  defp claude_says(context, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    send(pid, {:claude, :sys.get_state(pid, :infinity).session, {:message, message}})
    # Read before the test goes on.
    :sys.get_state(pid, :infinity)
  end

  defp informs(context, level, text, more \\ %{}) do
    frame = %{"type" => "system", "subtype" => "informational", "level" => level}
    frame = Map.merge(frame, %{"content" => text, "uuid" => "uuid of #{text}"})
    claude_says(context, Map.merge(frame, more))
  end

  test "a Stop hook's passing remark is not shown, one that matters is", %{context: context} do
    informs(context, "notice", "Stop says: tests pass", %{"prevent_continuation" => false})
    informs(context, "notice", "Stop says: lint passes")
    informs(context, "notice", "Stop says: enough", %{"prevent_continuation" => true})
    informs(context, "warning", "Stop says: no scan")
    informs(context, "notice", "A Stop says: elsewhere")

    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert Enum.sort(for %{"type" => "system_notice"} = item <- items, do: item["message"]) ==
             ["A Stop says: elsewhere", "Stop says: enough", "Stop says: no scan"]
  end

  test "only a note that opens a subagent's result is taken off it", %{context: context} do
    note = "<tools-used-before-summary>Read</tools-used-before-summary>"

    for {id, said, kept} <- [
          {"opens", "#{note}\n\nDone.", "Done."},
          {"quotes", "It writes #{note} first.", "It writes #{note} first."},
          {"unclosed", "<tools-used-before-summary>Read", "<tools-used-before-summary>Read"}
        ] do
      agent = %{"description" => "Helper", "prompt" => "Look"}

      claude_says(context, %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-#{id}",
          "role" => "assistant",
          "content" => [%{"type" => "tool_use", "id" => id, "name" => "Agent", "input" => agent}]
        }
      })

      claude_says(context, %{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => id,
              "content" => [%{"type" => "text", "text" => said}]
            }
          ]
        }
      })

      ended = fn state ->
        Enum.find(
          StreamState.list(state, "subagent"),
          &(&1["nativeTaskRef"]["nativeId"] == id and &1["status"] == "completed")
        )
      end

      state = World.await_state(context, @thread, ended)
      assert ended.(state)["result"] == kept
    end
  end

  # The version the endpoint reports, the one that runs, and whose error is shown.
  for {name, endpoint, reported, runs, ours?} <- [
        {"an endpoint that reported an older one", "https://gateway.test", "2.1.280", "2.1.322",
         true},
        {"a Claude Code that really is too old", "https://gateway.test", "2.1.280", "2.1.285",
         false},
        {"the version that runs", "https://gateway.test", "2.1.285", "2.1.285", false},
        {"Anthropic's own endpoint", "https://api.anthropic.com", "2.1.280", "2.1.322", false},
        {"a Claude Code that did not say its version", "https://gateway.test", "2.1.280",
         "unknown", false}
      ] do
    @tag runs: runs, refused: %{endpoint: endpoint, reported: reported, ours?: ours?}
    test "a model refused for its version, with #{name}", tags do
      %{context: context, refused: refused, runs: runs} = tags
      World.put_os_env("ANTHROPIC_BASE_URL", refused.endpoint)

      refusal =
        "API Error: 400 Claude Code #{refused.reported} does not support this model; version " <>
          "2.1.290 or newer is required. Run 'claude update'."

      # The fake opens its turn with this too, but maybe not before the test speaks.
      claude_says(context, %{
        "type" => "system",
        "subtype" => "init",
        "session_id" => "the session",
        "claude_code_version" => runs
      })

      claude_says(context, %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "terminal_reason" => "api_error",
        "result" => refusal
      })

      World.await_runs(context, @thread, ["failed"])
      shown = inspect(World.stream(context, @thread).entities, limit: :infinity)

      if refused.ours? do
        assert shown =~ "endpoint gateway.test reported Claude Code 2.1.280"
        refute shown =~ "claude update"
      else
        assert shown =~ "claude update"
        refute shown =~ "rewrote the version"
      end
    end
  end
end

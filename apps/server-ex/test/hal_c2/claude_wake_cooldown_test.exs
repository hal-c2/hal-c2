defmodule HalC2.ClaudeWakeCooldownTest do
  # A gateway's cooldown ("(reset after 4m 6s)") in a wake's result counts from when the
  # result reached the MC. Regression (#1849): the wake's buffered result was dated from
  # its replay, so a wake whose run waited behind the user's turn reset that much later.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"
  @arrived DateTime.to_unix(~U[2026-09-24 13:00:00Z])

  setup %{tmp_dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, @arrived)
    previous = Application.fetch_env(:hal_c2, :claude_clock)
    Application.put_env(:hal_c2, :claude_clock, fn -> :atomics.get(clock, 1) end)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :claude_clock, value)
        :error -> Application.delete_env(:hal_c2, :claude_clock)
      end
    end)

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    {:ok, context: context, clock: clock}
  end

  test "a wrapped 503's cooldown counts from the wake result's arrival", ctx do
    body = %{
      "type" => "error",
      "error" => %{"type" => "rate_limit_error", "message" => "(reset after 4m 6s)"}
    }

    assert reset_after_replay(ctx, 503, "API Error: 503 " <> Jason.encode!(body)) ==
             "2026-09-24T13:04:06.000Z"
  end

  test "a direct 429's cooldown counts from the wake result's arrival", ctx do
    assert reset_after_replay(ctx, 429, "API Error: 429 (reset after 4m 6s)") ==
             "2026-09-24T13:04:06.000Z"
  end

  # Claude ends a wake with the gateway error at 13:00 while the user's turn holds the
  # thread; the wake's run replays it once that turn ends, ten minutes later.
  defp reset_after_replay(%{context: context, clock: clock}, status, text) do
    pid = runtime(context)
    :ok = :sys.suspend(pid)

    says(pid, %{
      "type" => "assistant",
      "message" => %{"id" => "m-wake", "content" => [%{"type" => "text", "text" => text}]}
    })

    says(pid, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => status,
      "terminal_reason" => "completed",
      "result" => text
    })

    # The user's run goes on the stream ahead of the wake's before the runtime reads the
    # wake; the fake holds its turn ("wait") open.
    send_task = Task.async(fn -> World.post_message(context, @thread, "wait for me") end)
    World.await_value(context, @thread, fn _ -> length(World.runs(context, @thread)) == 2 end)
    :ok = :sys.resume(pid)
    Task.await(send_task)
    assert %{wake: %{open: false, buffer: [_ | _]}} = :sys.get_state(pid)

    World.await_provider_log(context, "claude", fn _ ->
      Enum.count(World.provider_log(context, "claude"), &(&1["in"]["type"] == "user")) == 2
    end)

    :atomics.add(clock, 1, 600)
    says(pid, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "failed"])

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &(&1["lastErrorClass"] == "usage_limit" and is_binary(&1["usageLimitResetAt"]))
      )

    row["usageLimitResetAt"]
  end

  defp says(pid, message),
    do: send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end

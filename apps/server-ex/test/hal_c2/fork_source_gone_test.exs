defmodule HalC2.ForkSourceGoneTest do
  # A fork copies its source's session on its first message. One whose source the provider
  # no longer has failed that message and every one after it; it starts a session of its
  # own, handed the conversation. A copy that failed for another reason is made once more
  # (upstream #27729).
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))
    World.put_env("FAKE_ACP_INPUT_LOG", Path.join(context.mc.home, "acp-inputs.jsonl"))
    %{context: context}
  end

  describe "Codex" do
    setup %{context: context} do
      refusal = Path.join(context.mc.home, "cannot-fork")
      World.put_env("FAKE_CODEX_REFUSE_FORK", refusal)
      %{context: forked(context, "codex"), refusal: refusal}
    end

    test "is asked again after an error of its own", %{context: context, refusal: refusal} do
      for code <- [-32_001, -32_603] do
        context = World.fork(context, @thread, 1, "Fork #{code}")
        asked = length(World.codex_requests(context, "thread/fork"))
        File.write!(refusal, JSON.encode!([%{"code" => code, "message" => "overloaded"}]))
        World.post_message(context, "Fork #{code}", "go on")
        World.await_latest_run(context, "Fork #{code}", "completed")

        assert length(World.codex_requests(context, "thread/fork")) == asked + 2
        assert strategy(context, "Fork #{code}") == "native_fork"
      end

      assert [_hello] = World.codex_requests(context, "thread/start")
    end

    test "that goes on failing fails the message, and the next one forks", %{
      context: context,
      refusal: refusal
    } do
      busy = %{"code" => -32_603, "message" => "overloaded"}
      File.write!(refusal, JSON.encode!([busy, busy]))
      World.post_message(context, "Branch", "go on")
      World.await_latest_run(context, "Branch", "failed")
      assert [_, _] = World.codex_requests(context, "thread/fork")
      assert [_hello] = World.codex_requests(context, "thread/start")
    end

    test "that has no such turn fails the message, on no new session", %{
      context: context,
      refusal: refusal
    } do
      File.write!(refusal, "turn native-turn-1 not found")
      World.post_message(context, "Branch", "go on")
      World.await_latest_run(context, "Branch", "failed")
      assert [_] = World.codex_requests(context, "thread/fork")
      assert [_hello] = World.codex_requests(context, "thread/start")
    end
  end

  describe "Claude" do
    setup %{context: context} do
      fails = Path.join(context.mc.home, "claude-fails-once")
      World.put_env("FAKE_CLAUDE_RESUME_FAILS_FILE", fails)
      %{context: forked(context, "claudeAgent"), fails: fails}
    end

    test "that ends as it copies a session is started again", %{context: context, fails: fails} do
      File.write!(fails, "API Error: 529 Overloaded")
      World.post_message(context, "Branch", "where are we")
      World.await_latest_run(context, "Branch", "completed")
      refute File.exists?(fails)
      assert List.last(World.replies(context, "Branch")) =~ "fork True history False"
      assert strategy(context, "Branch") == "native_fork"
    end

    test "that goes on ending fails the message", %{context: context} do
      World.put_env("FAKE_CLAUDE_RESUME_FAILS", "API Error: 529 Overloaded")
      World.post_message(context, "Branch", "where are we")
      World.await_latest_run(context, "Branch", "failed")
      assert World.latest_run(context, "Branch")["failure"] =~ "529 Overloaded"
    end
  end

  test "OpenCode without the session starts one that is handed the thread", %{context: context} do
    context = forked(context, "opencode")
    [session] = for %{"nativeThreadRef" => %{"nativeId" => id}} <- sessions(context), do: id
    store = System.fetch_env!("FAKE_ACP_SESSIONS")
    for kind <- ["json", "dir"], do: File.rm!(Path.join(store, "#{session}.#{kind}"))

    World.post_message(context, "Branch", "go on")
    World.await_latest_run(context, "Branch", "completed")
    assert handed?(List.last(World.provider_prompts(context, "opencode")))
    assert strategy(context, "Branch") == "portable_context"

    World.post_message(context, "Branch", "and on")
    World.await_latest_run(context, "Branch", "completed")
    refute handed?(List.last(World.provider_prompts(context, "opencode")))
  end

  test "Pi without the session's file starts one that is handed the thread", %{context: context} do
    context = HalC2.Test.FakeAcp.install_pi(context, %{}, enabled: true)
    context = forked(context, "pi")
    [file] = for %{"nativeThreadRef" => %{"nativeId" => file}} <- sessions(context), do: file
    assert String.starts_with?(file, context.mc.home)
    File.rm!(file)

    World.post_message(context, "Branch", "go on")
    World.await_latest_run(context, "Branch", "completed")
    assert strategy(context, "Branch") == "portable_context"
    [prompt] = pi_prompts(context, "go on")
    assert handed?(prompt)

    World.post_message(context, "Branch", "and on")
    World.await_latest_run(context, "Branch", "completed")
    assert List.last(World.replies(context, "Branch")) =~ "Reply to and on after ["
    assert ["and on"] = pi_prompts(context, "and on")
  end

  # `@thread`, which said hello to `provider`, and its fork "Branch".
  defp forked(context, provider) do
    context = World.launch_on(context, @thread, provider, "hello")
    World.await_runs(context, @thread, ["completed"])
    context = World.fork(context, @thread, 1, "Branch")
    assert {:ok, _} = context.reply
    context
  end

  defp sessions(context),
    do: context |> World.stream(@thread) |> StreamState.list("provider-thread")

  defp handed?(prompt), do: prompt =~ "<conversation_history>" and prompt =~ "User: hello"

  defp pi_prompts(context, ending) do
    for line <- File.stream!(Path.join(context.fakes["pi"].dir, "log.jsonl")),
        %{"recv" => %{"type" => "prompt", "message" => text}} <- [JSON.decode!(line)],
        String.ends_with?(text, ending),
        do: text
  end

  defp strategy(context, thread) do
    [transfer] = context |> World.stream(thread) |> StreamState.list("context-transfer")
    assert transfer["status"] == "consumed"
    transfer["resolution"]["strategy"]
  end
end

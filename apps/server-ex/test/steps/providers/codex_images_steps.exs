defmodule HalC2.Steps.Providers.CodexImages do
  @moduledoc """
  Steps for the images Codex generates or a tool returns, and for partial
  answers, in `features/providers/codex.feature`. Codex runs on `fake_codex.py`,
  whose image and partial-answer turns are in `fake_codex_images.py`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Codex.GeneratedImages
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Codex work"
  @png_magic <<137, 80, 78, 71>>

  # Codex runs with a home of the scenario's own, where it saves its images
  # and, with `sessions`, keeps its rollouts.
  defp codex_home(context, opts \\ []) do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "codex-images-home")
    if opts[:sessions], do: World.put_os_env("FAKE_SESSIONS", "1")
    World.merge_settings(%{"providers" => %{"codex" => %{"homePath" => home}}})
    Map.put(context, :codex_home, home)
  end

  defp saved_image(context, name) do
    [path] = Path.wildcard(Path.join([context.codex_home, "generated_images", "*", name]))
    path
  end

  # --- generated images --------------------------------------------------------------------

  step "Codex generates an image with its image tool during a turn", context do
    context |> codex_home() |> World.launch_on(@thread, "codex", "draw a fox")
  end

  # A scenario that set `:turn_thread` waits on its own thread, whose queued run a steer
  # cancelled unless it names how its runs end (`:turn_runs`); the generated-images
  # scenarios wait on Codex's one run.
  step "the turn finishes", context do
    case context[:turn_thread] do
      nil ->
        World.await_runs(context, @thread, ["completed"])
        World.await_idle(context, @thread)

      title ->
        World.await_runs(context, title, context[:turn_runs] || ["completed", "cancelled"])
        World.await_idle(context, title)
    end

    context
  end

  step "the image is shown under Codex's final reply", context do
    shown = saved_image(context, "image-*-1.png")
    second = saved_image(context, "image-*-2.png")

    assert World.replies(context, @thread) == [
             "Here is the fox.\n\n![fox](#{shown})\n\n" <> GeneratedImages.embed(second)
           ]

    Map.put(context, :shown_image, shown)
  end

  step "an image the reply already shows is not shown twice", context do
    [reply] = World.replies(context, @thread)
    # Codex reported the shown image saved twice; the one that failed is not shown.
    assert length(String.split(reply, context.shown_image)) == 2
    refute reply =~ "-3.png"
    context
  end

  step "Codex emits an image generation item carrying a fileId without an inline data payload",
       context do
    context |> codex_home() |> World.launch_on(@thread, "codex", "draw to a file")
  end

  step "the MC processes the completed item", context do
    World.await_runs(context, @thread, ["completed"])
    World.await_idle(context, @thread)
    context
  end

  step "the generated image is kept and shown in the thread instead of being dropped", context do
    path = saved_image(context, "image-*-stored.png")
    assert @png_magic <> _ = File.read!(path)

    assert World.replies(context, @thread) == [
             "Here is the stored fox.\n\n" <> GeneratedImages.embed(path)
           ]

    context
  end

  step "Codex is still generating an image when it sends its final reply", context do
    context = codex_home(context)
    gate = Mc.tmp_dir(context.mc, "codex-image-gate")
    World.put_os_env("FAKE_CODEX_GATE", gate)
    context = World.launch_on(context, @thread, "codex", "draw slowly")
    World.await_runs(context, @thread, ["completed"])
    assert World.replies(context, @thread) == ["The fox is on its way."]
    Map.put(context, :image_gate, gate)
  end

  step "the image is saved", context do
    File.write!(Path.join(context.image_gate, "image"), "")

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "![]("))
    end)

    context
  end

  step "the image is shown under that reply", context do
    path = saved_image(context, "image-*-late.png")
    embed = GeneratedImages.embed(path)
    assert World.replies(context, @thread) == ["The fox is on its way.\n\n" <> embed]

    # The turn item the reply belongs to says the same, and the run stays as it ended.
    assert [%{"text" => "The fox is on its way.\n\n" <> ^embed}] =
             for(
               item <- StreamState.list(World.stream(context, @thread), "turn-item"),
               item["type"] == "assistant_message",
               do: item
             )

    assert [%{"status" => "completed"}] = World.runs(context, @thread)
    context
  end

  # The image tool's calls a thread shows, in the order Codex made them.
  defp drawings(context, title) do
    for item <- context |> World.stream(title) |> StreamState.list("turn-item"),
        item["type"] == "dynamic_tool" and item["toolName"] == "image_generation",
        do: item
  end

  # "draw a fox" saves two images and fails a third; "draw slowly" ends its turn with one
  # still generating, whose gate this scenario never opens.
  step "Codex generates an image", context do
    context = codex_home(context)
    World.put_os_env("FAKE_CODEX_GATE", Mc.tmp_dir(context.mc, "codex-image-gate"))

    for {title, text} <- [
          {@thread, "draw a fox"},
          {"Slow", "draw slowly"},
          {"Wordless", "draw without a word"}
        ],
        reduce: context do
      context ->
        context = World.launch_on(context, title, "codex", text)
        World.await_runs(context, title, ["completed"])
        context
    end
  end

  step "the thread shows a tool call with the image's prompt", context do
    for {title, count} <- [{@thread, 3}, {"Slow", 1}, {"Wordless", 1}] do
      calls = drawings(context, title)
      assert length(calls) == count
      assert Enum.all?(calls, &(&1["input"] == %{"prompt" => "a fox"}))
    end

    context
  end

  step "it ends showing the image, the failure or the cancellation", context do
    first = saved_image(context, "image-*-1.png")
    second = saved_image(context, "image-*-2.png")

    assert [
             {"completed", [%{"type" => "image", "path" => first}]},
             {"completed", [%{"type" => "image", "path" => second}]},
             {"failed", %{"error" => "content policy"}}
           ] == Enum.map(drawings(context, @thread), &{&1["status"], &1["output"]})

    assert [%{"status" => "cancelled"} = cancelled] = drawings(context, "Slow")
    refute Map.has_key?(cancelled, "output")
    assert cancelled["completedAt"]
    context
  end

  step "an image-only reply does not replace the tool call", context do
    path = saved_image(context, "image-*-alone.png")
    assert World.replies(context, "Wordless") == [GeneratedImages.embed(path)]

    assert [%{"status" => "completed", "output" => [%{"path" => ^path}]}] =
             drawings(context, "Wordless")

    context
  end

  # --- a fork of a long thread -----------------------------------------------------------

  # Codex's transport limit is made small, and the session's rollout larger than it: an
  # answer that lists the turns, as Codex's does unless told otherwise, does not fit.
  step "a Codex thread whose history is larger than Codex's transport limit", context do
    World.put_app_env(:codex_max_message_bytes, 100_000)

    context =
      context
      |> codex_home(sessions: true)
      |> World.run_turns(@thread, "codex", ["hello", "repeat after me"])

    [rollout] = Path.wildcard(Path.join(context.codex_home, "sessions/*/*/*/rollout-*.jsonl"))

    said = %{
      "type" => "response_item",
      "payload" => %{
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => String.duplicate("long ", 2_000)}]
      }
    }

    File.write!(rollout, List.duplicate(JSON.encode!(said) <> "\n", 20), [:append])
    assert File.stat!(rollout).size > 200_000
    context
  end

  step "the user forks from its last turn", context do
    World.fork(context, @thread, 2, "fork")
  end

  step "a new thread continues from a fork of Codex's thread", context do
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    World.await_value(context, "fork", fn state ->
      match?(
        [_, _, %{"status" => status}] when status not in ["queued", "running", "starting"],
        state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    assert %{"status" => "completed"} =
             context |> World.runs("fork") |> Enum.max_by(& &1["ordinal"])

    fork =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "thread/fork"))

    # Codex itself cut the fork, and the new thread went on in it with what was said before.
    source = get_in(fork, ["in", "params", "threadId"])
    {_, %{native_thread_id: forked}} = World.codex_runtime(context, "fork")
    assert is_binary(forked) and forked != source
    assert List.last(World.replies(context, "fork")) =~ "earlier [hello | repeat after me"
    context
  end

  # An image Codex saved on the MC's own disk, at a path written as Windows writes it.
  # A regex keeps the path as written: `{string}` would read a UNC path's `\\` as one.
  step ~r/^Codex saved a generated image at "(?<path>[^"]+)"$/, %{args: [path]} = context do
    save_generated_image(context, path)
  end

  # The runtime is told it runs in a review's sandbox once its turn started, as
  # its sandbox connection says (`sandboxed`); the fake app-server is not in one.
  step ~r/^a sandboxed review's Codex saves a generated image at "(?<path>[^"]+)"$/,
       %{args: [path]} = context do
    save_generated_image(context, path, sandboxed: true)
  end

  step "the reply shows no image", context do
    assert World.replies(context, @thread) == ["Here it is."]

    refute Enum.any?(
             StreamState.list(World.stream(context, @thread), "turn-item"),
             &(is_binary(&1["text"]) and &1["text"] =~ context.saved_path)
           )

    context
  end

  # Codex saves a generated image at `path` and then answers "Here it is.".
  defp save_generated_image(context, path, opts \\ []) do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {pid, runtime} = World.codex_runtime(context, @thread)
    if opts[:sandboxed], do: :sys.replace_state(pid, &Map.put(&1, :sandboxed, true))
    ctx = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    image = %{"type" => "imageGeneration", "id" => "image-windows", "status" => "inProgress"}
    reply = %{"type" => "agentMessage", "id" => "msg-windows", "phase" => "final_answer"}

    for {method, item} <- [
          {"item/started", image},
          {"item/completed", Map.merge(image, %{"status" => "completed", "savedPath" => path})},
          {"item/started", Map.put(reply, "text", "")},
          {"item/completed", Map.put(reply, "text", "Here it is.")}
        ],
        do: World.codex_notify(context, @thread, method, Map.put(ctx, "item", item))

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => ctx["turnId"], "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :saved_path, path)
  end

  step "the user reads the reply on the desktop, the phone or the terminal", context do
    [reply] = World.replies(context, @thread)
    Map.put(context, :reply_text, reply)
  end

  # Every client reads the embed's destination as the same file on the MC: a
  # drive path with forward slashes, a UNC path as a `file:` URL, never backslashes,
  # which a client's markdown would read as escapes.
  step "the image loads", context do
    assert ["Here it is.", "![](" <> rest] = String.split(context.reply_text, "\n\n")
    destination = String.trim_trailing(rest, ")")
    refute destination =~ "\\"
    # Read as a drive or UNC path, so no backslash went in percent-encoded.
    refute destination =~ "%5C"
    assert GeneratedImages.host_path(destination) == context.saved_path
    context
  end

  # --- images a tool returns -----------------------------------------------------------------

  step "a Codex tool call returns an image as embedded image data", context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "codex", "use a tool with an image")
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step "the user expands the tool call", context do
    tools =
      for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
          item["type"] == "dynamic_tool",
          do: item

    assert [_, _] = tools
    Map.put(context, :tools, tools)
  end

  # Each tool's image is one of the thread's attachments, which a client loads
  # as it loads an image pasted into a message.
  step "the image is shown", context do
    for tool <- context.tools do
      assert [%{"type" => "image", "id" => id, "mimeType" => "image/png"}] =
               HalC2.Web.Wire.entity("turn-item", tool)["attachments"]

      resource = %{
        "_tag" => "attachment",
        "threadId" => World.thread_id(context, @thread),
        "attachmentId" => id
      }

      assert {:ok, %{"relativeUrl" => "/api/assets/" <> url}} =
               HalC2.Attachments.create_url(%{"resource" => resource})

      token = url |> String.split("/") |> hd()
      assert {:ok, 200, _headers, {:stream, pid, ref}} = HalC2.Attachments.serve(token)
      send(pid, {ref, :start, self()})
      assert @png_magic <> _ = read_stream(pid, ref, "")
    end

    context
  end

  step "no image data text is shown", context do
    for tool <- context.tools do
      text = JSON.encode!(tool)
      refute text =~ "base64"
      refute text =~ "iVBORw0KGgo"
      assert Enum.any?(tool["output"], &(&1["type"] in ["inputText", "text"]))
    end

    context
  end

  defp read_stream(pid, ref, acc) do
    receive do
      {^ref, :chunk, bytes} ->
        send(pid, {ref, :ack})
        read_stream(pid, ref, acc <> bytes)

      {^ref, :done} ->
        acc
    after
      5_000 -> flunk("the image never arrived")
    end
  end

  # --- partial answers ------------------------------------------------------------------------

  step "Codex sends a partial answer and then a final answer with the same text in one turn",
       context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "codex", "answer in parts")
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  defp answer_messages(context, title) do
    for message <- StreamState.list(World.stream(context, title), "message"),
        message["role"] == "assistant",
        do: {message["id"], message["text"]}
  end

  step "the thread keeps the partial answer", context do
    assert [{"message:codex:msg-partial-answer-" <> _, "The answer is 42."} | _] =
             answer_messages(context, @thread)

    context
  end

  step "the final answer is shown once", context do
    assert [_partial, {"message:codex:msg-final-answer-" <> _, "The answer is 42."}] =
             answer_messages(context, @thread)

    context
  end

  step "a Codex thread's history holds a partial answer", context do
    context
    |> codex_home(sessions: true)
    |> World.run_turns(@thread, "codex", ["answer in parts", "repeat after me"])
  end

  step "the user resumes the thread", context do
    # The app-server that held the thread is gone; the next message resumes it
    # from Codex's history.
    {_, runtime} = World.codex_runtime(context, @thread)
    ref = Process.monitor(runtime.conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    assert {_, %{conn: nil}} = World.codex_runtime(context, @thread)

    context
    |> World.post_message(@thread, "where are we")
    |> Map.put(:history_action, :resume)
  end

  # The MC reads a Codex thread's history from its rollout, as it does to
  # import a Codex session: the transcript as its scan lists it (c8926ee4c9),
  # and the root it ran in, the thread's project folder.
  step "the user reads the thread", context do
    [rollout] = Path.wildcard(Path.join(context.codex_home, "sessions/*/*/*/rollout-*.jsonl"))
    info = File.stat!(rollout, time: :posix)

    transcript = %{
      source: "codex",
      path: rollout,
      size: info.size,
      mtime: info.mtime * 1000,
      identity: {info.size, info.mtime, info.inode, info.major_device}
    }

    read = HalC2.AgentSessions.parse(transcript, World.project(context).root)
    Map.merge(context, %{history_action: :read, history: read})
  end

  step "it succeeds with the whole history", context do
    case Map.get(context, :history_action, :fork) do
      :fork -> forked(context)
      :resume -> resumed(context)
      :read -> read(context)
    end
  end

  defp forked(context) do
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    World.await_value(context, "fork", fn state ->
      match?(
        [_, _, %{"status" => "completed"}],
        state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    whole_history(context, "fork")
  end

  defp resumed(context) do
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    whole_history(context, @thread)
  end

  # The thread shows the partial and the final answer, and Codex went on from a
  # history holding both turns.
  defp whole_history(context, title) do
    [partial, final, repeated, where] = World.replies(context, title)
    assert partial == "The answer is 42." and final == "The answer is 42."
    assert repeated =~ "repeat after me"
    assert where =~ "earlier [answer in parts | repeat after me]"
    context
  end

  defp read(context) do
    assert %{messages: messages} = context.history

    assert [
             {"user", "answer in parts"},
             {"assistant", "The answer is 42."},
             {"assistant", "The answer is 42."},
             {"user", "repeat after me"}
           ] = Enum.map(messages, &{to_string(&1.role), &1.text})

    context
  end
end

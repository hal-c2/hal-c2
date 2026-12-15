defmodule HalC2.Steps.Orchestration.RunsCompact do
  @moduledoc """
  Steps for the compact scenarios of `features/mc/orchestration/runs.feature`: a bare
  `/compact` on a fork, on a provider without compaction, and the messages that only
  look like one. Real turns on the fake provider CLIs; what each was sent is read back
  with `World.provider_prompts/2` and `World.codex_requests/2`.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World
  alias HalC2.Steps.Plugins.Fixtures

  @claude %{"instanceId" => "claudeAgent", "model" => "haiku"}

  # --- a fork's first compact -----------------------------------------------------

  # A native fork stays on the source's provider (Codex), which forks its own thread;
  # a portable one moves to Claude, which is handed a transcript of the history.
  step "{string} is a {word} fork of {string} with no turns of its own",
       %{args: [fork, kind, source]} = context do
    context = World.providers(context)
    assert %{"status" => "completed"} = World.finish_turn(context, source, "Write notes.txt")
    context = World.fork_thread(context, source, fork)
    context = if kind == "portable", do: on_claude(context, fork), else: context
    no_turns_of_its_own(context, fork, source)
    Map.merge(context, %{fork_kind: kind, thread: fork, current: fork})
  end

  # The fork inherits a run of which nothing is left to hand over (upstream's handoff
  # left all of it out for size): its messages and the commands it ran are gone.
  step "{string} is a portable fork of {string} whose handoff carries no messages",
       %{args: [fork, source]} = context do
    context = World.providers(context)
    assert %{"status" => "completed"} = World.finish_turn(context, source, "Hi")
    context = context |> World.fork_thread(source, fork) |> on_claude(fork)
    no_turns_of_its_own(context, fork, source)

    gone =
      for {kind, entity} <-
            Enum.map(World.entities(context, fork, "message"), &{"message", &1}) ++
              Enum.map(World.entities(context, fork, "turn-item"), &{"turn-item", &1}),
          kind == "message" or entity["type"] == "command_execution",
          do: {kind, entity["id"], HalC2.Patch.delete()}

    {:ok, _} = HalC2.Streams.commit(World.thread_id(context, fork), :thread, gone)
    assert HalC2.Orchestration.Handoff.transcript(World.state(context, fork), 2) in [nil, ""]
    Map.merge(context, %{fork_kind: "portable", thread: fork, current: fork})
  end

  step "the provider is asked to compact the history {string} inherited",
       %{args: [fork]} = context do
    run = settled(context, fork)
    assert run["status"] == "completed", "the compact failed: #{inspect(errors(context, fork))}"

    case context.fork_kind do
      "native" ->
        # Codex forks the source's own thread, then compacts that fork.
        assert [_fork] = World.codex_requests(context, "thread/fork")
        assert List.last(World.provider_prompts(context, "codex")) == "/compact"

      "portable" ->
        [prompt] = World.provider_prompts(context, "claudeAgent")
        text = prompt_text(prompt)
        assert text =~ "Write notes.txt", "the transcript is not before the command: #{text}"
        assert String.ends_with?(String.trim(text), "/compact")
    end

    context
  end

  # --- a provider without compaction ---------------------------------------------

  step "{string} runs on a provider that offers no context compaction",
       %{args: [thread]} = context do
    no_compaction(context, thread)
  end

  step "a thread on a provider with no compaction of its own", context do
    no_compaction(context, "t1")
  end

  step "the turn fails saying the provider cannot compact a conversation", context do
    World.await_latest_run(context, World.current(context), "failed")

    assert [
             {"Cannot compact this conversation",
              "This provider does not support context compaction."}
           ] =
             errors(context, World.current(context))

    context
  end

  step "it does not suggest retrying", context do
    [error] = error_items(context, World.current(context))
    assert error["failure"]["retryable"] == false
    refute error["failure"]["message"] =~ ~r/retry|try again/i
    context
  end

  # --- what counts as a bare compact ------------------------------------------------

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>

  step "the user sends {string} with {string} attached to {string}",
       %{args: [text, name, thread]} = context do
    context = World.providers(context)

    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "name" => name,
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(@png)
      })

    :ok = HalC2.Attachments.store(token, @png)

    image = %{
      "type" => "image",
      "id" => id,
      "name" => name,
      "mimeType" => "image/png",
      "sizeBytes" => byte_size(@png)
    }

    context
    |> World.command(World.message_command(context, thread, text, %{"attachments" => [image]}))
    |> Map.merge(%{run_title: thread, thread: thread})
  end

  step "the provider is asked to compact, not to answer", context do
    assert %{"status" => "completed"} = settled(context, context.thread)
    assert List.last(World.provider_prompts(context, "codex")) == "/compact"
    context
  end

  step "the provider receives it as an ordinary message", context do
    assert %{"status" => "completed"} = settled(context, context.thread)
    input = List.last(World.provider_inputs(context))
    assert Enum.any?(input, &(&1["type"] in ~w(image localImage))), inspect(input)
    assert Enum.any?(input, &(&1["type"] == "text" and &1["text"] =~ "/compact")), inspect(input)
    context
  end

  # A fork holds copies of the source's runs; none of its own has run yet.
  defp no_turns_of_its_own(context, fork, source) do
    assert length(World.runs(context, fork)) == length(World.runs(context, source))
    assert Enum.all?(World.runs(context, fork), &(&1["status"] == "completed"))
  end

  # The fork's own first run, once it has ended.
  defp settled(context, thread) do
    ordinal = length(World.runs(context, thread))

    World.await_state(context, thread, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["ordinal"] == ordinal and &1["status"] in ~w(completed failed interrupted))
      )
    end)

    Enum.find(World.runs(context, thread), &(&1["ordinal"] == ordinal))
  end

  defp errors(context, thread),
    do: for(item <- error_items(context, thread), do: {item["title"], item["failure"]["message"]})

  defp error_items(context, thread),
    do: for(%{"type" => "error"} = item <- World.entities(context, thread, "turn-item"), do: item)

  # `thread` on a provider plugin that declares everything but `compact`.
  defp no_compaction(context, thread) do
    capabilities = HalC2.Plugins.ProviderAdapter.capabilities() -- [:compact]

    context
    |> World.providers()
    |> Fixtures.install("nocompact", Fixtures.provider("nocompact", capabilities: capabilities))
    |> Fixtures.enable("nocompact")
    |> World.patch_thread(thread, %{
      "modelSelection" => %{"instanceId" => "nocompact", "model" => "nocompact-1"},
      "providerInstanceId" => "nocompact"
    })
    |> Map.merge(%{thread: thread, current: thread})
  end

  defp on_claude(context, thread) do
    World.patch_thread(context, thread, %{
      "modelSelection" => @claude,
      "providerInstanceId" => "claudeAgent"
    })
  end

  defp prompt_text(%{"text" => text}), do: text
  defp prompt_text(text) when is_binary(text), do: text
  defp prompt_text(other), do: inspect(other)
end

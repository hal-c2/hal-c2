defmodule HalC2.Steps.Providers.OpencodeStart do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: OpenCode turns that do not start. The
  scripted fake (`test/support/fake_acp_scripted.py`) dies before it answers `initialize`
  with what OpenCode 1 prints when another OpenCode holds its database
  (`HalC2.Acp.OpenCode.locked?/1`), as many times as the step says.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"
  @locked "Error: Unexpected error\n\ndatabase is locked\n"
  @misconfigured "Error: Configuration is invalid at /work/opencode.json\n"

  # --- a locked database ---------------------------------------------------------------

  step "another OpenCode is holding the shared database", context do
    FakeAcp.install(context, "opencode", %{"version" => "1.19.6"}, enabled: true)
  end

  step "an OpenCode session starts and its database is locked", context do
    context = context |> dying(@locked, 2) |> FakeAcp.thread(@thread)
    context = FakeAcp.send_message(context, "hello OpenCode")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the start is tried again up to three times, a quarter of a second apart", context do
    # Let go of after two tries: the third opens, and the message is sent once.
    assert [_, _, _] = FakeAcp.starts(context)
    assert [_] = FakeAcp.received(context, "session/prompt")

    # Never let go of: three more tries, and the turn says why.
    before = length(FakeAcp.log(context))
    context = context |> dying(@locked, nil) |> FakeAcp.thread("Held")
    context = FakeAcp.send_message(context, "hello again")
    assert failure(context) =~ "database is locked"
    log = context |> FakeAcp.log() |> Enum.drop(before)
    starts = for %{"start" => %{"at" => at}} <- log, do: at
    assert length(starts) == 4

    deaths = for %{"died" => at} <- log, do: at

    for {died, started} <- Enum.zip(deaths, tl(starts)),
        do: assert(started - died >= 0.25, "tried again after only #{started - died} s")

    context
  end

  step "a start that fails on its configuration is not retried", context do
    before = length(FakeAcp.starts(context))
    context = context |> dying(@misconfigured, nil) |> FakeAcp.thread("Misconfigured")
    context = FakeAcp.send_message(context, "hello")
    assert failure(context) =~ "Configuration is invalid at /work/opencode.json"
    assert length(FakeAcp.starts(context)) == before + 1
    context
  end

  # --- turns that are refused ------------------------------------------------------------

  # It waited for a running turn, and its one file is gone when its own comes.
  step "a turn is sent with no text and no usable attachment", context do
    turn = %{"match" => "a long task", "steps" => [%{"waitFile" => "done"}, %{"text" => "Done."}]}
    id = "pending-#{HalC2.Environment.uuid4()}"
    File.mkdir_p!(HalC2.Attachments.dir())
    File.write!(Path.join(HalC2.Attachments.dir(), id <> ".txt"), "notes")

    file = %{
      "type" => "file",
      "id" => id,
      "name" => "notes.txt",
      "mimeType" => "text/plain",
      "sizeBytes" => 5
    }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("a long task")

    World.await_running(context, @thread)
    queued = %{"dispatchMode" => %{"type" => "queue_after_active"}, "attachments" => [file]}
    context = FakeAcp.send_message(context, "", nil, queued)

    [saved] =
      for %{"attachments" => [saved]} <-
            StreamState.list(World.state(context, @thread), "message"),
          do: saved

    File.rm!(HalC2.Attachments.path(saved))
    File.write!(Path.join(FakeAcp.fake(context).dir, "done"), "")
    Map.merge(context, %{refused_with: &turn_refused/2, prompted: 1})
  end

  step ~r/^a turn asks for the model "(?<model>[^"]+)"$/, %{args: [model]} = context do
    selection = %{"modelSelection" => %{"instanceId" => "opencode", "model" => model}}

    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread(@thread, "full-access", selection)
    |> FakeAcp.send_message("hello OpenCode", nil, selection)
    |> Map.put(:refused_with, &turn_refused/2)
  end

  step "a steer is sent with no text and no attachment", context do
    turn = %{"match" => "a long task", "steps" => [%{"waitCancel" => true}]}

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("a long task")

    World.await_running(context, @thread)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => World.thread_id(context, @thread),
        "messageId" => "steer-empty",
        "text" => "",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "steer"
      })

    Map.merge(context, %{reply: reply, refused_with: &steer_refused/2})
  end

  # The turn fails with the reason, and OpenCode is told nothing of it.
  defp turn_refused(context, message) do
    assert failure(context) == message
    assert length(FakeAcp.received(context, "session/prompt")) == Map.get(context, :prompted, 0)
    context
  end

  # The sender hears why; the running turn goes on without the message.
  defp steer_refused(context, message) do
    assert World.failure(context) =~ "(#{message})"
    state = World.state(context, @thread)
    refute StreamState.get(state, "message")["steer-empty"]
    assert [%{"status" => "running"}] = StreamState.list(state, "run")
    assert [_] = FakeAcp.received(context, "session/prompt")
    context
  end

  # Why the thread's one turn failed, once it has.
  defp failure(context) do
    state = FakeAcp.await_run(context, "failed")
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    error
  end

  # OpenCode dies saying `said`, the next `times` times it is started; nil is every time.
  defp dying(context, said, times) do
    File.rm(Path.join(FakeAcp.fake(context).dir, "deaths"))

    FakeAcp.configure(
      context,
      &Map.merge(&1, %{"die" => ["initialize"], "dieStderr" => said, "dieTimes" => times})
    )
  end
end

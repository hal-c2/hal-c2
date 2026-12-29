defmodule HalC2.Steps.Mobile.OfflineAndLifecycle do
  @moduledoc """
  The MC's side of `features/mobile/offline-and-lifecycle.feature`. The phone is a socket of
  its own, `context.clients["phone"]`, that names its thread and first message itself and
  keeps the launch (`context.launch_input`) until the MC answers it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.{Mc, WsClient}
  alias HalC2.Test.Mc.World

  step "the user has opened the thread {string} before", %{args: [title]} = context do
    World.create_thread(context, title)
  end

  step "the MC accepted a new thread's first message but the phone lost the reply", context do
    context = World.providers(context)
    n = System.unique_integer([:positive])

    input = %{
      "commandId" => "cmd-phone-#{n}",
      "threadId" => "th-phone-#{n}",
      "projectId" => World.project(context, nil).id,
      "title" => "From the phone",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "workspaceStrategy" => %{"type" => "root"},
      "initialMessage" => %{
        "messageId" => "msg-phone-#{n}",
        "text" => "Hello",
        "attachments" => []
      }
    }

    phone =
      Mc.rpc(
        World.client(context, "phone"),
        context.mc.environment,
        n,
        "orchestration.launchThread",
        input
      )

    context = put_in(context.threads["phone"], input["threadId"])
    World.await_runs(context, "phone", ["completed"])
    # Gone with the reply unread.
    {:ok, _} = Mint.HTTP.close(phone.conn)
    Map.put(context, :launch_input, input)
  end

  # It finds the thread in the list, and sends what it still holds unanswered again.
  step "the phone reconnects and finds the thread", context do
    context = World.put_client(context, "phone", Mc.connect(context.mc))
    World.await_row(context.launch_input["threadId"], &(&1["title"] == "From the phone"))

    {reply, context} =
      World.call(context, "orchestration.launchThread", context.launch_input, "phone")

    Map.put(context, :reply, reply)
  end

  # The MC's half: the retry is answered with the thread it made, so the phone has nothing
  # left to put back in the composer.
  step "the sent message appears once and the composer stays empty", context do
    %{"threadId" => id, "initialMessage" => %{"messageId" => message_id}} = context.launch_input
    assert {:ok, %{"threadId" => ^id, "resumed" => true}} = context.reply

    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => id}
    phone = Mc.sub(World.client(context, "phone"), 7, shape)
    {_live, _frames, phone} = WsClient.recv_until(phone, &(&1["t"] == "live" and &1["id"] == 7))

    state = World.state(context, "phone")

    messages =
      for %{"role" => "user"} = message <- StreamState.list(state, "message"), do: message

    assert [%{"id" => ^message_id, "text" => "Hello"}] = messages
    assert [_] = StreamState.list(state, "run")
    assert World.provider_prompts(context, "codex") == ["Hello"]

    World.put_client(context, "phone", phone)
  end
end

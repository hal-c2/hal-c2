defmodule HalC2.Steps.Orchestration.SecretReferences do
  @moduledoc """
  Steps for the secret card answered with a secret provider reference in
  `features/mc/orchestration/mcp-server.feature`: the user picks the secret out of
  1Password instead of copying it into the card, and the MC reads it once
  (`HalC2.SecretResolver.read_once/1`) into the card's private file.

  1Password is `test/support/fake_op.sh` as `op`, so no scenario reaches a real vault;
  `context.op` holds its directory. `context.asking` is the agent's waiting call,
  `context.reference` what the user answered with, `context.value` what the vault holds
  for it, and `context.reply` what the MC answered the client that sent it.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.{SecretFiles, SecretResolver, StreamState}
  alias HalC2.Test.{FakeOp, KeptValues, Mc, Wait}
  alias HalC2.Test.Mc.World

  @thread "caller"
  @label "Forge token"
  @reference "op://vault/forge/token"
  @value "tok_never-in-chat"

  step "an agent asks for a secret", context do
    Mc.ensure(SecretFiles)
    context = World.capture_log(context)

    asking =
      Task.async(fn ->
        World.mcp_tool(context, @thread, "request_secret", %{
          "label" => @label,
          "reason" => "push the branch"
        })
      end)

    Map.merge(context, %{asking: asking, value: @value, reference: nil})
  end

  step ~r/^the user answers the card with a reference that "(?<label>[^"]+)" cannot read$/,
       %{args: [label]} = context do
    context = context |> provider(label) |> locked()
    answer(context)
  end

  step ~r/^the card says the secret could not be read from "(?<label>[^"]+)", to unlock it and try again or enter the value$/,
       %{args: [label]} = context do
    # `orchestration.dispatchCommand` answers a refusal with the message itself.
    assert {:error, message, _detail} = context.reply
    assert message =~ ~s(could not be read from "#{label}")
    assert message =~ "Unlock it in Settings and try again, or enter the value."
    refute message =~ context.value
    context
  end

  step ~r/^the device answers the card with a reference held in "(?<label>[^"]+)"$/,
       %{args: [label]} = context do
    context = context |> provider(label) |> answer("device")
    Map.put(context, :refusal, context.reply)
  end

  step ~r/^nothing was read from "(?<label>[^"]+)"$/, %{args: [label]} = context do
    assert context.reference["provider"] == provider_id(label)
    assert FakeOp.calls(context.op) == []
    context
  end

  step "the card stays open", context do
    assert card(context)["status"] == "pending"
    # Nothing was saved and the agent is still waiting for an answer.
    # The directory is made by the first save, so none at all is none saved.
    assert File.ls(SecretFiles.root()) in [{:ok, []}, {:error, :enoent}]
    refute Task.yield(context.asking, 0)
    context
  end

  step ~r/^the user unlocks "(?<label>[^"]+)" and answers with the same reference$/,
       %{args: [label]} = context do
    assert context.reference["provider"] == provider_id(label)
    FakeOp.unlock(context.op)
    answer(context)
  end

  step "the card is answered", context do
    assert {:ok, _} = context.reply
    assert card(context)["status"] == "resolved"

    assert {:ok, %{"status" => "saved", "path" => path}} = Task.await(context.asking, Wait.ms())
    refute path =~ context.value

    # Read once into the card's own private file: the resolver holds nothing, and the
    # value is nowhere else in the MC's home nor in its log.
    assert File.read!(path) == context.value
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert SecretResolver.status(context.reference) == :unknown

    assert KeptValues.places(context.mc.home, context.value, [SecretFiles.root(), context.op]) ==
             []

    refute World.logged(context) =~ context.value

    # One read per answer: the retry read the reference again, with no Settings refresh.
    assert length(Enum.filter(FakeOp.calls(context.op), &(&1 =~ @reference))) == 2
    context
  end

  # --- shared ---------------------------------------------------------------------

  # The provider the user keeps the secret in, holding `context.value` for its reference.
  defp provider(context, label) do
    op = FakeOp.install(Mc.tmp_dir(context.mc, "op"))
    Mc.ensure(HalC2.Settings)
    Mc.ensure(SecretResolver)
    FakeOp.hold(op, @reference, context.value)

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{
          provider_id(label) => %{
            "kind" => "one_password",
            "label" => label,
            "config" => %{"account" => "team.1password.com"}
          }
        }
      })

    Map.merge(context, %{
      op: op,
      reference: %{"provider" => provider_id(label), "reference" => @reference}
    })
  end

  defp locked(context) do
    FakeOp.lock(context.op)
    context
  end

  defp provider_id(label), do: label |> String.downcase() |> String.replace(~r/[^a-z0-9_-]/, "-")

  # As a client answers any question, with the reference in place of the value.
  defp answer(context, client \\ "default") do
    command = %{
      "type" => "runtime-request.respond",
      "threadId" => World.thread_id(context, @thread),
      "requestId" => card(context)["id"],
      "answers" => %{"secret" => context.reference}
    }

    {reply, context} = World.dispatch(context, command, client)

    Map.put(context, :reply, reply)
  end

  defp card(context) do
    secret = &(&1["secret"]["label"] == @label)

    context
    |> World.await_state(@thread, fn state ->
      state |> StreamState.list("runtime-request") |> Enum.any?(secret)
    end)
    |> StreamState.list("runtime-request")
    |> Enum.find(secret)
  end
end

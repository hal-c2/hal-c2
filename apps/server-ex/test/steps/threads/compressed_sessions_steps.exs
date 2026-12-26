defmodule HalC2.Steps.Threads.CompressedSessions do
  @moduledoc """
  Steps for a move of a thread whose Codex session is compressed
  (`features/threads/moving-between-machines.feature`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Machines
  alias HalC2.Test.Mc.World

  step "Codex on {string} has compressed the session of {string}",
       %{args: [machine, title]} = context do
    [%{"nativeThreadRef" => %{"nativeId" => id}}] =
      World.entities(context, title, "provider-thread")

    sessions = Path.join(Machines.user_home(context, machine), ".codex/sessions")
    [plain] = Path.wildcard(Path.join(sessions, "*/*/*/rollout-*-#{id}.jsonl"))
    packed = plain <> ".zst"
    File.write!(packed, :zstd.compress(File.read!(plain)))
    File.rm!(plain)
    Map.put(context, :compressed_session, packed)
  end

  step "the compressed session of {string} is cut short", %{args: [_title]} = context do
    whole = File.read!(context.compressed_session)
    File.write!(context.compressed_session, binary_part(whole, 0, byte_size(whole) - 1))
    context
  end

  step "the user is told Codex's session on {string} could not be read",
       %{args: [machine]} = context do
    note =
      "Codex's session could not be read on #{machine}: its compressed file is damaged."

    assert note in context.told
    assert {:ok, %{"sessionCarried" => false}} = context.move
    context
  end
end

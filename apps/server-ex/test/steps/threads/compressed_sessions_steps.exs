defmodule HalC2.Steps.Threads.CompressedSessions do
  @moduledoc """
  Steps for a move of a thread whose Codex session is compressed or split over files
  (`features/threads/moving-between-machines.feature`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Machines
  alias HalC2.Test.Mc.World

  step "Codex on {string} has compressed the session of {string}",
       %{args: [machine, title]} = context do
    plain = rollout(context, machine, title)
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

  # Codex names such a file `rollout-<time>-<session>_<rollout>.jsonl`.
  step "Codex on {string} has rewound the session of {string} into a second file",
       %{args: [machine, title]} = context do
    plain = rollout(context, machine, title)
    File.cp!(plain, Path.rootname(plain) <> "_rewound.jsonl")
    context
  end

  step "the user is told Codex's session on {string} could not be read",
       %{args: [machine]} = context do
    stayed_behind(
      context,
      "Codex's session could not be read on #{machine}: its compressed file is damaged."
    )
  end

  step "the user is told Codex's session was rewound on {string}",
       %{args: [machine]} = context do
    stayed_behind(
      context,
      "Codex's session was rewound on #{machine}, which split it over several files."
    )
  end

  defp stayed_behind(context, note) do
    assert note in context.told
    assert {:ok, %{"sessionCarried" => false}} = context.move
    context
  end

  # The one file Codex keeps the thread's session in.
  defp rollout(context, machine, title) do
    [%{"nativeThreadRef" => %{"nativeId" => id}}] =
      World.entities(context, title, "provider-thread")

    sessions = Path.join(Machines.user_home(context, machine), ".codex/sessions")
    [plain] = Path.wildcard(Path.join(sessions, "*/*/*/rollout-*-#{id}.jsonl"))
    plain
  end
end

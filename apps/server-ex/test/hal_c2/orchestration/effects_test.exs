defmodule HalC2.Orchestration.EffectsTest do
  # Found by the Effects property (a provider that hangs, then a restart): a thread's
  # waiting effects recorded in the same millisecond ran again out of order after a
  # restart, the sweep sorting them by `createdAt` alone.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Effects

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Effects)
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :note, [self()]})
    on_exit(fn -> Application.delete_env(:hal_c2, :effects_hook) end)
    :ok
  end

  @doc false
  def note(test, :execute, %{"type" => "provider-turn.start"} = record) do
    send(test, {:hung, record["id"]})
    # A provider that never answers; the restart ends it first.
    receive do
      :never -> :ok
    after
      60_000 -> :ok
    end
  end

  def note(test, :execute, record), do: send(test, {:executed, record["id"]})

  test "work a thread recorded in one millisecond runs again in its order after a restart" do
    {:ok, hung} = Effects.enqueue("t1", "provider-turn.start", %{"runId" => "run-x"})
    assert_receive {:hung, ^hung}

    ids =
      for _ <- 1..6 do
        {:ok, id} = Effects.enqueue("t1", "terminal.cleanup", %{})
        id
      end

    # All six in the same millisecond, as a burst of work can be.
    at = HalC2.Orchestration.Entities.now()

    for record <- Effects.effects("t1"), record["id"] in ids do
      HalC2.Store.put_meta(
        "effect:t1:#{record["id"]}",
        JSON.encode!(%{record | "createdAt" => at})
      )
    end

    :ok = stop_supervised(Effects)
    start_supervised!(Effects)
    :ok = Effects.drain("t1")

    assert ran() == ids
  end

  # Found by the Effects property (what an effect notes): cancelling the running effect
  # started the one waiting behind it, only to stop it as it began.
  test "work waiting behind cancelled work is cancelled without starting" do
    {:ok, hung} = Effects.enqueue("t1", "provider-turn.start", %{"runId" => "run-x"})
    assert_receive {:hung, ^hung}
    for _ <- 1..6, do: {:ok, _} = Effects.enqueue("t1", "terminal.cleanup", %{})

    :ok = Effects.cancel_thread("t1")

    assert [%{"id" => ^hung, "attempts" => 1} | waiting] = Effects.effects("t1")

    assert Enum.map(waiting, &{&1["status"], &1["attempts"]}) ==
             List.duplicate({"cancelled", 0}, 6)

    assert ran() == []
  end

  # Found by the Effects property (what an effect notes): work tied to its provider
  # process that gave up part way ran again at boot, on a provider that is gone.
  test "a turn start that gave up part way is cancelled at boot, not run again" do
    {:ok, hung} = Effects.enqueue("t1", "provider-turn.start", %{"runId" => "run-x"})
    assert_receive {:hung, ^hung}
    :ok = Effects.note(hung, %{"step" => 1})
    :ok = stop_supervised(Effects)

    [record] = Effects.effects("t1")
    gave_up = %{record | "status" => "failed", "attempts" => 5}
    HalC2.Store.put_meta("effect:t1:#{hung}", JSON.encode!(gave_up))

    start_supervised!(Effects)

    assert Effects.unfinished("t1") == []
    assert [%{"id" => ^hung, "status" => "cancelled", "attempts" => 5}] = Effects.effects("t1")
    refute_received {:hung, ^hung}
  end

  defp ran(acc \\ []) do
    receive do
      {:executed, id} -> ran([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

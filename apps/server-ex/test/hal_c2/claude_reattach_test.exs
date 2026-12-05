defmodule HalC2.ClaudeReattachTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.ThreadRuntime

  @moduletag :tmp_dir

  # A session that did not answer on reattaching was killed, but what it sent first,
  # such as the checkpoint its own question wrote, can still be in the mailbox.
  test "a checkpoint from a session that is not the runtime's saves nothing", %{tmp_dir: dir} do
    {:ok, state} = ThreadRuntime.init("t-stale")
    current = spawn(fn -> :ok end)
    stale = spawn(fn -> :ok end)
    state = %{state | session: current}
    checkpoint = %{dir: dir, offset: 10, channel: nil, wrote: true}

    assert {:noreply, ^state} =
             ThreadRuntime.handle_info({:claude, stale, {:checkpoint, checkpoint}}, state)

    refute File.exists?(Path.join(dir, "snapshot"))

    # The runtime's own session's checkpoint is saved.
    assert {:noreply, _} =
             ThreadRuntime.handle_info({:claude, current, {:checkpoint, checkpoint}}, state)

    assert %{offset: 10} = :erlang.binary_to_term(File.read!(Path.join(dir, "snapshot")))
  end

  # An earlier MC sorted asks into the ones Full access approves by a list of the
  # reasons that are not the mode's, so a kind a newer Claude Code added could be among
  # them (#1536). Adopting its program, or upgrading, leaves those asks to the user; an
  # ask this MC sorted keeps its place.
  test "an ask an earlier MC took for its mode waits on the user after a reattach" do
    {:ok, state} = ThreadRuntime.init("t-asks")
    request = {:permission, "control-1", "Bash", nil}

    asked = %{
      state
      | requests: %{"request-1" => request},
        mode_asks: MapSet.new(["request-1"])
    }

    {:ok, earlier} = ThreadRuntime.code_change(nil, %{asked | v: 13}, nil)
    assert earlier.mode_asks == MapSet.new()
    assert earlier.requests == %{"request-1" => request}

    {:ok, current} = ThreadRuntime.code_change(nil, asked, nil)
    assert current.mode_asks == MapSet.new(["request-1"])
  end
end

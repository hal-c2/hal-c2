defmodule HalC2.Checkpoint.RestoresTest do
  # Regressions `prop/hal_c2/checkpoint_restores_prop_test.exs` found.
  use ExUnit.Case, async: false

  alias HalC2.Checkpoint.Restores

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "w/d"))
    File.ln_s!("w", Path.join(root, "wl"))
    File.ln_s!("wl/d", Path.join(root, "wd"))
    File.ln_s!("wd", Path.join(root, "wd2"))
    %{root: Restores.real(root)}
  end

  # The target of a link was taken as real, so a link through a linked parent named a
  # folder no restore holds, and a turn reached that way did not wait.
  test "a link whose target passes through another link resolves to the real folder",
       %{root: root} do
    assert Restores.real(Path.join(root, "wd")) == Path.join(root, "w/d")
    assert Restores.real(Path.join(root, "wd2/x")) == Path.join(root, "w/d/x")
  end

  test "a cycle of links resolves without looping", %{root: root} do
    File.ln_s!("loop-b", Path.join(root, "loop-a"))
    File.ln_s!("loop-a", Path.join(root, "loop-b"))
    assert is_binary(Restores.real(Path.join(root, "loop-a")))
  end

  test "a turn reached through a linked parent waits for the restore", %{root: root} do
    start_supervised!(Restores)
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :restore_wait],
        fn _event, _measurements, %{path: path}, _ -> send(test, {:restore_wait, path}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    holder =
      spawn(fn ->
        Restores.hold(Path.join(root, "w/d"), fn ->
          send(test, :held)

          receive do
            :go -> :ok
          end
        end)
      end)

    assert_receive :held

    spawn(fn ->
      :ok = Restores.await(Path.join(root, "wd"))
      send(test, :awaited)
    end)

    assert_receive {:restore_wait, path}
    assert path == Path.join(root, "w/d")
    refute_received :awaited
    send(holder, :go)
    assert_receive :awaited
  end
end

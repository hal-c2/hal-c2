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

  # `..` was taken out of a link's target before the links before it were followed:
  # "alias" -> "wl/../d" with "wl" -> "w/a" is w/d on disk, not the folder "d".
  test "a `..` after a link steps out of where the link led", %{root: root} do
    File.mkdir_p!(Path.join(root, "w/a"))
    File.ln_s!("w/a", Path.join(root, "wa"))
    File.ln_s!("wa/../d", Path.join(root, "alias"))
    assert Restores.real(Path.join(root, "alias")) == Path.join(root, "w/d")
    assert Restores.real(Path.join(root, "wa/../d/x")) == Path.join(root, "w/d/x")
  end

  # Each component followed the links before it again with a fresh budget, so links
  # naming links twice over took exponential work.
  test "links naming links twice over cost one budget", %{root: root} do
    File.ln_s!(".", Path.join(root, "s0"))

    for i <- 1..30,
        do: File.ln_s!("s#{i - 1}/s#{i - 1}", Path.join(root, "s#{i}"))

    # 2^30 lookups before; the case's own timeout is what failed it.
    assert is_binary(Restores.real(Path.join(root, "s30")))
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

  # The registry going away between finding it and registering the hold crashed the
  # rollback. Running the restore unheld would change files under a turn that does not
  # wait, so the restore fails saying why.
  test "a registry that goes away as the hold starts fails the restore", %{root: root} do
    test = self()

    pid =
      spawn(fn ->
        Process.register(self(), Restores)
        send(test, :registered)

        receive do
          {:"$gen_call", _from, _request} -> exit(:restarting)
        end
      end)

    assert_receive :registered
    ref = Process.monitor(pid)
    assert {:error, reason} = Restores.hold(Path.join(root, "w"), fn -> send(test, :ran) end)
    assert reason =~ "restarting"
    refute_received :ran
    assert_receive {:DOWN, ^ref, :process, ^pid, :restarting}
  end
end

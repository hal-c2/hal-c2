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

  describe "claiming a checkout" do
    setup do
      start_supervised!(Restores)
      :ok
    end

    # A rewind looked for running turns before it held the checkout, or not at all, so one
    # let go in between was at work in files being replaced (#3168).
    test "tells of the turns let go in it, around it or inside it", %{root: root} do
      :ok = Restores.await(Path.join(root, "w"), {"around", "r1"})
      :ok = Restores.await(Path.join(root, "wd2"), {"linked", "r2"})
      :ok = Restores.await(Path.join(root, "w/other"), {"beside", "r3"})

      assert Restores.claim(Path.join(root, "w/d"), & &1.turns) |> Enum.sort() == [
               %{thread: "around", run: "r1", path: Path.join(root, "w")},
               %{thread: "linked", run: "r2", path: Path.join(root, "w/d")}
             ]
    end

    test "tells of the restores already in it", %{root: root} do
      Restores.hold(Path.join(root, "w"), fn ->
        assert %{holds: [held]} = Restores.claim(Path.join(root, "w/d"), & &1)
        assert held == Path.join(root, "w")
      end)

      assert %{holds: []} = Restores.claim(Path.join(root, "w/d"), & &1)
    end

    test "keeps only a thread's latest turn", %{root: root} do
      :ok = Restores.await(Path.join(root, "w"), {"t", "r1"})
      :ok = Restores.await(Path.join(root, "w/d"), {"t", "r2"})
      assert [%{run: "r2"}] = Restores.claim(Path.join(root, "w"), & &1.turns)
    end

    # The property found it: a turn stopped as it waited was written down when the restore
    # ended, over the thread's next one, at work elsewhere, which no rewind then saw.
    test "a stopped turn that waited is not taken for the thread's latest", %{root: root} do
      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:hal_c2, :checkpoint, :restore_wait],
          fn _event, _measurements, _meta, _ -> send(test, :waits) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      Restores.hold(Path.join(root, "w/d"), fn ->
        spawn(fn -> Restores.await(Path.join(root, "w/d"), {"t", "stopped"}) end)
        assert_receive :waits
        :ok = Restores.await(Path.join(root, "w/other"), {"t", "next"})
      end)

      assert [%{run: "next"}] = Restores.claim(Path.join(root, "w"), & &1.turns)
    end
  end

  # An upgrade in place keeps the holds and the turns waiting on them. The turns under way
  # are read at the next claim, by which their streams are no longer suspended.
  test "the state of a version that wrote no turns down is carried over", %{root: root} do
    ref = make_ref()
    from = {self(), make_ref()}
    old = %{holds: %{ref => root}, waiters: [{from, root}]}
    new = %{holds: %{ref => root}, waiters: [{from, root, nil}], turns: %{}, unread: true}
    assert Restores.code_change("1", old, []) == {:ok, new}
    assert Restores.code_change("1", new, []) == {:ok, new}
  end

  test "the state of a version that did not tell unread turns is carried over", %{root: root} do
    waiters = [{{self(), make_ref()}, root, {"t", "r2"}}]
    old = %{holds: %{}, waiters: waiters, turns: %{"u" => {"r1", root}}}
    assert Restores.code_change("2", old, []) == {:ok, Map.put(old, :unread, false)}

    assert Restores.code_change("2", %{old | turns: nil}, []) ==
             {:ok, %{holds: %{}, waiters: waiters, turns: %{}, unread: true}}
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

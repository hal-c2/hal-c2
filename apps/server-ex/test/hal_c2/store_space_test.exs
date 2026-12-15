defmodule HalC2.StoreSpaceTest do
  # The service is named and reads the `:store_space` application env.
  use ExUnit.Case, async: false

  alias HalC2.StoreSpace

  @moduletag :tmp_dir
  @gib 1024 * 1024 * 1024

  defp context(changes \\ %{}) do
    Map.merge(
      %{home: nil, release_root: nil, managed: true, path: "/s/hal-c2.sqlite", failure: nil},
      changes
    )
  end

  defp space(free, vacuum \\ :none), do: %{size: 4 * @gib, free: free, vacuum: vacuum}

  defp doubles(changes) do
    previous = Application.get_env(:hal_c2, :store_space)
    Application.put_env(:hal_c2, :store_space, changes)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :store_space, previous),
        else: Application.delete_env(:hal_c2, :store_space)
    end)
  end

  defp start(dir) do
    path = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({StoreSpace, path: path})
    path
  end

  describe "status_of/2" do
    test "suggests reclaiming from 1 GiB on a store that keeps its free pages" do
      refute StoreSpace.status_of(space(@gib - 1), context())["suggestReclaim"]
      assert StoreSpace.status_of(space(@gib), context())["suggestReclaim"]
      refute StoreSpace.status_of(space(3 * @gib, :incremental), context())["suggestReclaim"]
    end

    test "a dev store has no status" do
      assert StoreSpace.status_of(space(3 * @gib), context(%{home: :dev})) == nil
    end

    test "only a service can reclaim from settings" do
      assert StoreSpace.status_of(space(0), context())["canReclaim"]
      refute StoreSpace.status_of(space(0), context(%{managed: false}))["canReclaim"]
      refute StoreSpace.status_of(space(0, :incremental), context())["canReclaim"]
    end

    test "a dismissal hides it until another GiB piles up" do
      dismissed = context(%{dismissed: 2 * @gib})
      refute StoreSpace.status_of(space(3 * @gib - 1), dismissed)["suggestReclaim"]
      assert StoreSpace.status_of(space(3 * @gib), dismissed)["suggestReclaim"]
    end

    test "a failure is reported" do
      assert StoreSpace.status_of(space(0), context(%{failure: "why"}))["reclaimFailure"] == "why"
      refute Map.has_key?(StoreSpace.status_of(space(0), context()), "reclaimFailure")
    end
  end

  describe "doctor_command/1" do
    test "targets the store of a test layout, the home of the others" do
      assert StoreSpace.doctor_command(context(%{home: "/a b"})) ==
               "mix hal_c2.doctor --fix --store /s/hal-c2.sqlite"

      assert StoreSpace.doctor_command(context(%{home: {:root, "/r x"}})) ==
               "mix hal_c2.doctor --fix --base-dir '/r x'"

      assert StoreSpace.doctor_command(context(%{release_root: "/opt/hal"})) ==
               "/opt/hal/bin/hal-c2-service doctor --fix"
    end
  end

  test "watchers hear a change and nothing else", %{tmp_dir: dir} do
    doubles(space: fn _ -> space(2 * @gib) end, home: nil, managed: true)
    start(dir)
    assert {:ok, %{"reclaimableBytes" => free}} = StoreSpace.subscribe(self())
    assert free == 2 * @gib

    # Read again unchanged: nothing is sent.
    StoreSpace.status()
    refute_received {:hal_c2_store_space, _, _}

    doubles(space: fn _ -> space(3 * @gib) end, home: nil, managed: true)
    StoreSpace.status()
    assert_received {:hal_c2_store_space, _, %{"reclaimableBytes" => free}}
    assert free == 3 * @gib
  end

  test "a dismissal is forgotten once the space went back", %{tmp_dir: dir} do
    doubles(space: fn _ -> space(2 * @gib) end, home: nil, managed: true)
    path = start(dir)
    refute StoreSpace.dismiss()["suggestReclaim"]
    assert File.exists?(StoreSpace.files(path).dismissed)

    doubles(space: fn _ -> space(0) end, home: nil, managed: true)
    StoreSpace.status()
    refute File.exists?(StoreSpace.files(path).dismissed)
  end

  describe "reclaim/0" do
    test "says why it will not", %{tmp_dir: dir} do
      doubles(space: fn _ -> space(2 * @gib) end, home: :dev, managed: true)
      start(dir)
      assert {:error, "This MC runs from a checkout" <> _} = StoreSpace.reclaim()

      doubles(space: fn _ -> space(2 * @gib, :incremental) end, home: nil, managed: true)
      assert {:error, "This store already gives space back" <> _} = StoreSpace.reclaim()

      doubles(space: fn _ -> space(2 * @gib) end, home: nil, managed: false)

      assert {:error, "Nothing would start this MC again. Stop it, then run: mix" <> _} =
               StoreSpace.reclaim()
    end

    test "checks the disk, leaves its request and restarts", %{tmp_dir: dir} do
      test = self()

      base = [
        space: fn _ -> space(2 * @gib) end,
        home: nil,
        managed: true,
        restart: fn -> send(test, :restart) end
      ]

      doubles(base ++ [free_disk: fn _ -> @gib end])
      path = start(dir)
      assert {:error, "Reclaiming needs " <> _} = StoreSpace.reclaim()
      refute File.exists?(StoreSpace.files(path).request)

      doubles(base ++ [free_disk: fn _ -> 100 * @gib end])
      assert {:ok, %{}} = StoreSpace.reclaim()
      assert File.exists?(StoreSpace.files(path).request)
      assert_receive :restart, 5_000
    end
  end

  describe "run_requested/2" do
    test "does nothing unasked", %{tmp_dir: dir} do
      assert StoreSpace.run_requested(Path.join(dir, "hal-c2.sqlite")) == :none
    end

    test "a store left open is a failure kept for the status", %{tmp_dir: dir} do
      path = Path.join(dir, "hal-c2.sqlite")
      {:ok, store} = HalC2.Store.start_link(path: path, name: nil)
      File.write!(StoreSpace.files(path).request, "0")

      try do
        assert StoreSpace.run_requested(path, retries: 0) == :ok
      after
        GenServer.stop(store)
      end

      refute File.exists?(StoreSpace.files(path).request)
      assert File.read!(StoreSpace.files(path).failure) =~ "Another program kept the store open"
    end
  end
end

defmodule HalC2.Steps.Settings.StoreSpace do
  @moduledoc """
  Steps for the reclaim notice in `features/settings/storage.feature`: what the MC
  publishes about its store's space (`HalC2.StoreSpace`, the `storeSpace` shape) and
  the reclaim Settings asks for. What the MC reads from its machine comes from the
  `:store_space` doubles (see `HalC2.StoreSpace`); the restart is a message here.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @gib 1024 * 1024 * 1024
  @id 71

  # --- the store -----------------------------------------------------------------

  step "the machine's store cannot give space back while running", context do
    doubles(context, space: %{size: 4 * @gib, free: 0, vacuum: :none})
  end

  step ~r/^it has (?<gib>[\d.]+) GiB it could reclaim$/, %{args: [gib]} = context do
    doubles(context, space: %{context.doubles[:space] | free: bytes(gib)})
  end

  step "the machine's store has less than 1 GiB it could reclaim", context do
    doubles(context, space: %{size: 4 * @gib, free: @gib - 4096, vacuum: :none})
  end

  step "the machine's store already gives space back while running", context do
    doubles(context, space: %{size: 4 * @gib, free: 3 * @gib, vacuum: :incremental})
  end

  step "the MC runs from a dev checkout with its own dev store", context do
    doubles(context, space: %{size: 4 * @gib, free: 3 * @gib, vacuum: :none}, home: :dev)
  end

  step "the user dismissed the notice", context do
    context =
      context
      |> doubles(space: %{size: 4 * @gib, free: 3 * @gib, vacuum: :none})
      |> ensure()

    {%{"status" => status}, context} = World.call!(context, "server.dismissStoreReclaim")
    assert status["suggestReclaim"] == false
    context
  end

  # --- the settings page -----------------------------------------------------------

  step "the user opens storage settings", context do
    open_settings(context)
  end

  defp open_settings(context) do
    context = ensure(context)
    shape = %{"type" => "storeSpace", "mc" => Atom.to_string(node())}
    client = Mc.sub(World.client(context), @id, shape)
    {frame, client} = Mc.await(client, &(&1["t"] == "storeSpace" and &1["id"] == @id))

    context
    |> World.put_client(client)
    |> Map.put(:store_space, frame["status"])
  end

  step ~r/^a notice offers to reclaim (?<gib>[\d.]+ GiB)$/, %{args: [gib]} = context do
    assert %{"suggestReclaim" => true, "reclaimableBytes" => bytes} = context.store_space
    assert HalC2.StoreSpace.gib(bytes) == gib
    context
  end

  step "the user can copy the doctor command that targets that machine's data", context do
    command = context.store_space["doctorCommand"]
    assert command == "mix hal_c2.doctor --fix --store " <> HalC2.Store.path()
    context
  end

  step "the user can dismiss the notice", context do
    # From another socket: a call skips the frames that arrive before its reply.
    {_, context} = World.call!(context, "server.dismissStoreReclaim", %{}, "actions")

    {frame, client} =
      Mc.await(World.client(context), &(&1["t"] == "storeSpace" and &1["id"] == @id))

    assert frame["status"]["suggestReclaim"] == false
    # The store still holds the space: dismissing hid only the suggestion.
    assert frame["status"]["reclaimableBytes"] == context.store_space["reclaimableBytes"]
    World.put_client(context, client)
  end

  step "no reclaim notice is shown", context do
    case context.store_space do
      nil -> :ok
      status -> assert status["suggestReclaim"] == false
    end

    context
  end

  # --- reclaiming from settings ----------------------------------------------------

  # The scenario's own store, made as an MC before incremental vacuum made it, with
  # 2.7 GiB counted as free on top of its real pages.
  step "the machine's MC runs as a service and its store could reclaim 2.7 GiB", context do
    path = HalC2.Store.path()
    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA auto_vacuum = NONE")
    :ok = Exqlite.Sqlite3.execute(db, "VACUUM")
    :ok = Exqlite.Sqlite3.close(db)
    assert HalC2.Store.space(path).vacuum == :none

    test = self()
    free = bytes("2.7")

    space = fn path ->
      case HalC2.Store.space(path) do
        %{vacuum: :incremental} = space -> space
        space -> %{space | size: space.size + free, free: free}
      end
    end

    context
    |> doubles(
      space: space,
      managed: true,
      free_disk: fn _ -> 0 end,
      restart: fn -> send(test, :restart) end
    )
    |> ensure()
  end

  step "the user chooses to reclaim the space and confirms", context do
    {reply, context} = World.call(context, "server.reclaimStoreSpace")
    Map.put(context, :reclaim_reply, reply)
  end

  step "the MC checks there is enough free disk, stops, repairs its store and starts again",
       context do
    # A full disk refuses, saying how much it needs; the MC keeps running.
    assert {:error, reason, _} = context.reclaim_reply

    assert reason =~
             ~r/^Reclaiming needs \d+\.\d GiB of free disk space on this machine\. 0\.0 GiB is free\.$/

    refute File.exists?(HalC2.StoreSpace.files(HalC2.Store.path()).request)

    context = doubles(context, free_disk: fn _ -> 100 * @gib end)
    {{:ok, _}, context} = World.call(context, "server.reclaimStoreSpace")
    assert_receive :restart, 5_000

    # The service stops the MC (`HalC2.Application.stop/1`) and starts it again.
    path = HalC2.Store.path()
    ExUnit.Callbacks.stop_supervised!(HalC2.Store)
    assert HalC2.StoreSpace.run_requested(path) == :ok
    ExUnit.Callbacks.start_supervised!({HalC2.Store, path: path})

    assert HalC2.Store.space(path).vacuum == :incremental
    status = HalC2.StoreSpace.status()
    assert %{"givesSpaceBack" => true, "suggestReclaim" => false} = status
    refute Map.has_key?(status, "reclaimFailure")
    # Run once: the next stop repairs nothing.
    assert HalC2.StoreSpace.run_requested(path) == :none
    context
  end

  step "a repair that fails says why in storage settings", context do
    path = HalC2.Store.path()
    File.write!(HalC2.StoreSpace.files(path).request, "0")

    # The store stays open: another program holding it is what this repair meets.
    assert HalC2.StoreSpace.run_requested(path, retries: 0) == :ok

    context = open_settings(context)
    assert context.store_space["reclaimFailure"] =~ "Another program kept the store open"

    # The next request starts clean.
    File.rm!(HalC2.StoreSpace.files(path).failure)
    refute Map.has_key?(HalC2.StoreSpace.status(), "reclaimFailure")
    context
  end

  # --- publishing ----------------------------------------------------------------

  step "a client follows the store's size", context do
    context = doubles(context, space: %{size: 4 * @gib, free: 2 * @gib, vacuum: :none})
    open_settings(context)
  end

  step "the log is compacted and nothing it reports changed", context do
    ExUnit.Callbacks.start_supervised!(
      {HalC2.Store.Compactor, after: 0, every: nil, notify: self()}
    )

    assert_receive {:compacted, _}, 5_000
    # The compactor has sent its refresh; the status read after it is the same one.
    :sys.get_state(HalC2.Store.Compactor)
    assert HalC2.StoreSpace.status() == context.store_space
    ExUnit.Callbacks.stop_supervised!(HalC2.Store.Compactor)
    context
  end

  step "the client is sent nothing", context do
    # A change made after the compaction is the next frame the client gets: nothing
    # was sent in between.
    doubles(context, space: %{size: 4 * @gib, free: 3 * @gib, vacuum: :none})
    HalC2.StoreSpace.refresh()

    {frame, client} =
      Mc.await(World.client(context), &(&1["t"] == "storeSpace" and &1["id"] == @id))

    assert frame["status"]["reclaimableBytes"] == 3 * @gib
    World.put_client(context, client)
  end

  # --- helpers ---------------------------------------------------------------------

  # Merges `changes` into the `:store_space` doubles; a map `:space` is a constant.
  defp doubles(context, changes) do
    doubles = Map.merge(Map.get(context, :doubles, %{}), Map.new(changes))
    if not Map.has_key?(context, :doubles), do: World.put_app_env(:store_space, [])

    env =
      Enum.map(doubles, fn
        {:space, %{} = space} -> {:space, fn _ -> space end}
        pair -> pair
      end)

    Application.put_env(:hal_c2, :store_space, Keyword.put_new(env, :managed, false))
    Map.put(context, :doubles, doubles)
  end

  defp ensure(context) do
    Mc.ensure(HalC2.StoreSpace)
    context
  end

  defp bytes(gib), do: round(String.to_float(gib) * @gib)
end

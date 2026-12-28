defmodule HalC2.Steps.Settings.Drives do
  @moduledoc """
  Steps for the free space of drives in `features/settings/storage.feature`
  (`HalC2.Drives`). `df` is a stand-in (`HalC2.Test.FakeDf`), and the MC looks at the
  drives when a step says one changed.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Orchestration.Wake
  alias HalC2.Test.{FakeDf, Mc, WsClient}
  alias HalC2.Test.Mc.World

  @thread "build"
  @drive "/mnt/build"
  @gb 1_000_000_000
  @total 100 * @gb
  @limit 50 * @gb
  # The client's subscription.
  @config 87

  step "its agent lists the drives", context do
    drives(%{"/" => {10 * @gb, 20 * @gb}, context.outside => {80 * @gb, @total}})
    assert {:ok, listed} = World.mcp_tool(context, @thread, "hal_c2_drive_list")
    Map.put(context, :listed, listed)
  end

  step "the drive holding the registered directory is listed with its size and free space",
       context do
    assert %{"drives" => drives, "unread" => []} = context.listed
    assert [drive] = Enum.filter(drives, &(&1["mount"] == context.outside))
    assert %{"totalBytes" => @total, "freeBytes" => 80_000_000_000, "limitBytes" => nil} = drive
    context
  end

  step ~s(a thread "build" whose agent asked to be woken below 50 GB free on a drive with 80 GB free),
       context do
    drives(%{"/" => {80 * @gb, @total}, @drive => {80 * @gb, @total}})

    context =
      context
      |> World.create_project("api")
      |> World.create_thread(@thread)
      |> World.add_run(@thread, "running")

    assert {:ok, %{"mount" => @drive, "limitBytes" => @limit, "belowLimit" => false}} =
             watch(context, @limit)

    Map.put(context, :heard, [])
  end

  step(~s(a thread "other" that did not ask), context, do: World.create_thread(context, "other"))

  step "its agent stops watching the drive", context do
    assert {:ok, %{"mount" => @drive, "limitBytes" => nil}} = watch(context, nil)
    context
  end

  step("the drive falls to 40 GB free", context, do: reads(context, [40]))
  step("the drive falls to 40 GB free, and then to 30 GB", context, do: reads(context, [40, 30]))

  step "the drive recovers to 90 GB free and falls to 20 GB", context do
    reads(context, [90, 20])
  end

  step "a client that was told of no low drive", context do
    client = Mc.sub(World.client(context), @config, %{"type" => "config", "mc" => "#{node()}"})
    {frame, client} = Mc.await_config(client, @config)
    assert frame["config"]["lowDrives"] == []
    World.put_client(context, client)
  end

  step("the drive goes on to 30 GB free", context, do: reads(context, [30]))
  step("the drive recovers to 90 GB free", context, do: reads(context, [90]))

  step "the client is told the drive is low, with its 40 GB free and the limit", context do
    {[drive], context} = told(context, &(&1 != []))
    assert %{"mount" => @drive, "freeBytes" => 40_000_000_000, "totalBytes" => @total} = drive
    assert %{"limitBytes" => @limit, "readAt" => _} = drive
    context
  end

  step "the client is told nothing", context do
    # What the look had the settings send is on the socket before the ping it answers.
    :sys.get_state(HalC2.Settings)
    client = WsClient.send_json(World.client(context), %{"t" => "ping"})
    {_, skipped, client} = WsClient.recv_until(client, &(&1["t"] == "pong"))
    assert Enum.filter(skipped, &(&1["t"] == "config")) == []
    World.put_client(context, client)
  end

  step "the client is told that no drive is low", context do
    {[], context} = told(context, &(&1 == []))
    context
  end

  step ~s("build" was woken once, told of the drive, its 40 GB free and the limit), context do
    assert [wake] = wakes(context, @thread)
    assert wake["text"] =~ "The drive at #{@drive} has 40 GB free of 100 GB"
    assert wake["text"] =~ "below the limit of 50 GB"
    assert wake["createdBy"] == "system"
    %{context | heard: [wake["id"]]}
  end

  step ~s("build" was woken a second time), context do
    assert [wake] = Enum.reject(wakes(context, @thread), &(&1["id"] in context.heard))
    assert wake["text"] =~ "The drive at #{@drive} has 20 GB free"
    context
  end

  step ~r/^"(?<thread>build|other)" was not woken$/, %{args: [thread]} = context do
    assert wakes(context, thread) == []
    context
  end

  # The low drives of the next config the client is sent for which `as` holds.
  defp told(context, as) do
    config? = &(&1["t"] == "config" and &1["id"] == @config and as.(&1["config"]["lowDrives"]))
    {frame, client} = Mc.await(World.client(context), config?)
    {frame["config"]["lowDrives"], World.put_client(context, client)}
  end

  defp drives(drives) do
    for {key, value} <- FakeDf.start(drives), do: World.put_app_env(key, value)
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Drives)
  end

  defp watch(context, limit) do
    args = %{"path" => @drive <> "/target", "limitBytes" => limit}
    World.mcp_tool(context, @thread, "hal_c2_drive_watch", args)
  end

  # The drive has each of `free` GB in turn, and the MC looks at it each time.
  defp reads(context, free) do
    for free <- free do
      FakeDf.put(@drive, {free * @gb, @total})
      :ok = HalC2.Drives.check()
      :ok = Wake.drain()
    end

    context
  end

  # Whatever the thread was sent: no person writes to it in these scenarios.
  defp wakes(context, thread), do: World.entities(context, thread, "message")
end

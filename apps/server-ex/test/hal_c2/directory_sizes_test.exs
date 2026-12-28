defmodule HalC2.DirectorySizesTest do
  @moduledoc """
  `HalC2.DirectorySizes` over directories each test makes under the system's temporary
  folder. What measures one stands in for `HalC2.ThreadDirectories.measure/2`: it says it
  began and waits for the test to tell it what to answer.
  """
  use ExUnit.Case, async: false

  alias HalC2.{DirectorySizes, ThreadDirectories}
  alias HalC2.Test.Env

  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    Env.put_app(:home, home)
    Env.put_app(:thread_directories_mounts, [])
    Env.put_app(:directory_measure, {__MODULE__, :measure, [self()]})
    clock = :counters.new(1, [])
    Env.put_app(:directory_clock, {:counters, :get, [clock, 1]})

    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.WorkspaceLease)
    start_supervised!(DirectorySizes)

    {:ok, tmp} = HalC2.Paths.real(System.tmp_dir!())
    outside = Path.join(tmp, "hal-c2-sizes-#{System.unique_integer([:positive])}")
    File.mkdir!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    merged = %{"host" => "github.com", "repository" => "acme/api", "number" => 1}
    merged = Map.merge(merged, %{"source" => "manual", "snapshot" => %{"state" => "merged"}})
    thread("t", %{"pullRequests" => [merged]})
    rule(true)
    %{outside: outside, clock: clock}
  end

  @doc false
  def measure(test, {:registered, %{path: path}}, _deadline), do: measured(test, path)
  def measure(test, {_kind, _id, path}, _deadline), do: measured(test, path)

  defp measured(test, path) do
    send(test, {:measuring, self(), path})

    receive do
      {:answer, :crash} -> exit(:crashed)
      {:answer, answer} -> answer
    end
  end

  test "nobody waits for a size, and one not known yet is not called nothing", context do
    dir = registered(context.outside, "target")

    assert {:ok, %{"directories" => [entry], "measuring" => true} = answer} = read()
    assert entry == %{"path" => dir, "kind" => "registered", "threadId" => "t"}
    refute Map.has_key?(answer, "totalBytes")

    answer(dir, {7_000, nil})
    assert {:ok, %{"directories" => [entry], "measuring" => false} = answer} = read()
    assert %{"sizeBytes" => 7_000, "willGo" => true, "measuredAt" => at} = entry
    refute Map.has_key?(entry, "keptBecause")
    assert {:ok, _, 0} = DateTime.from_iso8601(at)
    assert answer["totalBytes"] == 7_000
  end

  test "a directory is measured once for all who ask, one directory at a time", context do
    a = registered(context.outside, "a")
    b = registered(context.outside, "b")
    for _ <- 1..3, do: assert({:ok, %{"measuring" => true}} = read())

    assert_receive {:measuring, _, ^a}
    refute_received {:measuring, _, _}
    answer(a, {1_000, nil}, received: false)
    assert {:ok, %{"measuring" => true} = answer} = read()
    assert [%{"sizeBytes" => 1_000}, unmeasured] = answer["directories"]
    refute Map.has_key?(unmeasured, "sizeBytes")
    refute Map.has_key?(answer, "totalBytes")
    answer(b, {2_000, nil})
    assert {:ok, %{"measuring" => false, "totalBytes" => 3_000}} = read()
    refute_received {:measuring, _, _}
  end

  test "it is measured again after five minutes, or ten times what it took", context do
    dir = registered(context.outside, "target")
    read()
    assert_receive {:measuring, _, ^dir}
    pass(context, 60_000)
    answer(dir, {1_000, nil}, received: false)

    pass(context, 599_999)
    assert {:ok, %{"measuring" => false}} = read()
    pass(context, 1)
    # What was found before stands until the new size is there.
    assert {:ok, %{"measuring" => true, "totalBytes" => 1_000}} = read()
    answer(dir, {2_000, nil})
    assert {:ok, %{"measuring" => false, "totalBytes" => 2_000}} = read()

    pass(context, 299_999)
    assert {:ok, %{"measuring" => false}} = read()
    pass(context, 1)
    assert {:ok, %{"measuring" => true}} = read()
  end

  test "one that could not be measured has no size and stays, and the next is measured",
       context do
    a = registered(context.outside, "a")
    b = registered(context.outside, "b")
    read()

    ExUnit.CaptureLog.capture_log(fn -> answer(a, :crash) end)
    answer(b, {nil, "it is too big to look through in time"})

    assert {:ok, %{"measuring" => false, "directories" => entries} = answer} = read()
    refute Map.has_key?(answer, "totalBytes")

    for {entry, why} <- Enum.zip(entries, ["could not be looked through", "too big"]) do
      assert %{"willGo" => false, "keptBecause" => said, "measuredAt" => _} = entry
      assert said =~ why
      refute Map.has_key?(entry, "sizeBytes")
    end
  end

  test "a drive that hangs does not keep the others from being measured", context do
    a = registered(context.outside, "a")
    b = registered(context.outside, "b")
    read()
    assert_receive {:measuring, _, ^a}
    %{looking: %{ref: ref}} = :sys.get_state(DirectorySizes)
    send(DirectorySizes, {:give_up, ref})
    answer(b, {2_000, nil})
    # Its own time is over: the one after it is not given up for it.
    send(DirectorySizes, {:give_up, ref})

    assert {:ok, %{"measuring" => false, "directories" => [hung, _]}} = read()
    assert %{"willGo" => false, "keptBecause" => "its drive does not answer"} = hung
  end

  test "whether it goes is judged as each client asks, not when it was measured", context do
    dir = registered(context.outside, "target")
    rule(false)
    assert {:ok, %{"directories" => [%{"willGo" => false, "keptBecause" => off}]}} = read()
    assert off =~ "the rule is off"
    answer(dir, {1, nil})
    rule(true)
    assert {:ok, %{"directories" => [%{"willGo" => true}]}} = read()

    File.rename!(dir, dir <> "-moved")
    File.mkdir!(dir)
    assert {:ok, %{"directories" => [%{"willGo" => false} = entry]}} = read()
    assert entry["keptBecause"] == "another directory took its place"
  end

  test "a thread's own directories are listed with what it registered, and no other's",
       context do
    worktree = Path.join(context.outside, "tree")
    File.mkdir!(worktree)
    thread("t", %{"worktreePath" => worktree})
    thread("u", %{"worktreePath" => worktree})
    dir = registered(context.outside, "target")

    assert {:ok, %{"directories" => [own, theirs]}} = read(%{"threadId" => "t"})
    assert own == %{"path" => worktree, "kind" => "worktree", "threadId" => "t"}
    assert theirs["path"] == dir
    answer(worktree, {2_000, nil})
    answer(dir, {5_000, nil})
    assert {:ok, %{"totalBytes" => 7_000}} = read(%{"threadId" => "t"})

    # Two threads in one worktree share its size.
    assert {:ok, answer} = read(%{"threadId" => "u"})
    assert %{"totalBytes" => 2_000, "measuring" => false} = answer
    assert [%{"threadId" => "u"} = own] = answer["directories"]
    # It is a thread's own, which goes by other rules.
    refute Map.has_key?(own, "willGo")
  end

  test "a thread that is not here is an error" do
    assert {:error, "there is no thread gone on this MC"} = read(%{"threadId" => "gone"})
    thread("t", %{"deletedAt" => "2026-12-01T10:00:00.000Z"})
    assert {:error, _} = read(%{"threadId" => "t"})
  end

  defp read(input \\ %{}), do: DirectorySizes.read(input)

  # Lets the look at `path` find `answer`, and returns once the server has it.
  defp answer(path, answer, opts \\ []) do
    pid =
      if opts[:received] == false do
        :sys.get_state(DirectorySizes).looking.pid
      else
        assert_receive {:measuring, pid, ^path}
        pid
      end

    ref = Process.monitor(pid)
    send(pid, {:answer, answer})
    assert_receive {:DOWN, ^ref, _, _, _}
    :sys.get_state(DirectorySizes)
  end

  defp pass(context, ms), do: :counters.add(context.clock, 1, ms)

  defp registered(outside, name) do
    dir = Path.join(outside, name)
    File.mkdir!(dir)
    {:ok, ^dir} = ThreadDirectories.register("t", dir)
    dir
  end

  defp rule(on) do
    {settings, version} = HalC2.Settings.get()
    storage = Map.put(settings["storageCleanup"] || %{}, "threadDirectoriesOnMerge", on)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "storageCleanup", storage), version)
  end

  # The flushed row is the receipt that the sidebar has it.
  defp thread(id, fields) do
    set = [{"thread", id, %{"s" => Map.put(fields, "id", id)}}]
    {:ok, _} = HalC2.Streams.commit(id, :thread, set)
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end
end

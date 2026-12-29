defmodule HalC2.McpThreadReadElsewhereTest do
  @moduledoc """
  `hal_c2_thread_read` of a thread on another machine of the cluster, for what the other
  machine may do: answer, be offline, slow or too old, or not have the thread. The other
  machines are bare VMs with a `HalC2.Mcp.Tools.run/3` that answers what a test says; that
  a real MC reads it is a scenario of `features/mc/orchestration/mcp-thread-tools.feature`.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Shell, Store, Streams}
  alias HalC2.Mcp.Tools
  alias HalC2.Test.Wait

  @moduletag :tmp_dir
  @missing "The thread was not found."
  @caller %{
    row: %{"id" => "caller", "projectId" => "p1"},
    thread_id: "caller",
    instance: "codex"
  }

  # What another MC answers, and to whom it says it was asked.
  @stub ~S"""
  defmodule HalC2.Mcp.Tools do
    def run(tool, args, caller) do
      {test, reply} = Application.get_env(:stub, :reply)
      send(test, {:asked, node(), tool, args, caller})

      case reply do
        :hang -> Process.sleep(:infinity)
        reply -> reply
      end
    end
  end

  defmodule HalC2.Shell do
    def row(_mc, _id), do: Application.get_env(:stub, :row)
  end
  """

  # A machine this MC heard from before, and is not connected to.
  @away :"hal_c2@away.hal-c2"

  setup_all do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_elsewhere#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
      on_exit(fn -> :net_kernel.stop() end)
    end

    [beast, work, old] =
      [@stub, @stub, nil]
      |> Task.async_stream(&vm/1, timeout: 60_000)
      |> Enum.map(fn {:ok, {peer, node}} ->
        on_exit(fn -> :peer.stop(peer) end)
        node
      end)

    %{beast: beast, work: work, old: old}
  end

  setup %{tmp_dir: tmp_dir} do
    start_supervised!({Store, path: Path.join(tmp_dir, "store.sqlite")})
    start_supervised!(Streams)
    start_supervised!(Shell)
    :ok
  end

  test "the machine that has the thread reads it, and the answer says which it is", %{
    beast: beast,
    work: work
  } do
    machine(beast, "beast", ["t"])
    machine(work, "work", [])
    replies(beast, {:ok, answer(["hello"])})
    replies(work, :hang)

    assert {:ok, read} = read(%{"threadId" => "t", "limit" => 5})
    assert [%{"text" => "hello"}] = read["items"]

    assert read["thread"] == %{
             "threadId" => "t",
             "machine" => "beast",
             "environmentId" => "env-beast"
           }

    # It is told nothing of the caller, and to ask nobody else.
    assert_received {:asked, ^beast, "hal_c2_thread_read", %{"threadId" => "t", "limit" => 5},
                     %{row: %{"id" => nil, "projectId" => nil}, for_machine: true}}

    refute_received {:asked, ^work, _, _, _}
  end

  test "a machine that is offline is named, and the thread is not said to be missing" do
    machine(@away, "laptop", ["t"])

    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "t"})
    assert message == "The thread is on another machine: laptop can't be reached."
  end

  test "a machine that does not answer in time is named", %{beast: beast} do
    machine(beast, "beast", ["t"])
    replies(beast, :hang)
    limit(100)

    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "t"})
    assert message =~ "beast can't be reached"
  end

  test "a machine too old to know the call is named", %{old: old} do
    machine(old, "old box", ["t"])

    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "t"})
    assert message =~ "old box runs a HAL-C2 too old to be asked"
  end

  test "a thread no row names is found by asking, and missing only once all said so", %{
    beast: beast,
    work: work
  } do
    machine(beast, "beast", [])
    machine(work, "work", [])
    replies(beast, {:error, "thread_not_found", @missing})
    replies(work, {:ok, answer(["fresh"])})

    assert {:ok, %{"thread" => %{"machine" => "work"}}} = read(%{"threadId" => "t"})

    replies(work, {:error, "thread_not_found", @missing})
    assert {:error, "thread_not_found", @missing} = read(%{"threadId" => "t"})

    machine(@away, "laptop", [])
    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "t"})
    assert message =~ "Not every machine of the cluster could be asked: laptop can't be reached"
  end

  test "a machine whose row is out of date is not the last one asked", %{beast: beast, work: work} do
    machine(beast, "beast", ["t"])
    machine(work, "work", [])
    replies(beast, {:error, "thread_not_found", "Thread t is no longer available."})
    replies(work, {:ok, answer(["here"])})

    assert {:ok, %{"thread" => %{"machine" => "work"}}} = read(%{"threadId" => "t"})
  end

  test "a member not heard from since this MC started counts as one that can't be asked" do
    start_supervised!({HalC2.McpThreadReadElsewhereTest.Members, ["attic"]})

    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "t"})
    assert message =~ "attic can't be reached"
  end

  test "a caller kept to its project gets nothing from other machines", %{beast: beast} do
    machine(beast, "beast", ["t"])
    replies(beast, {:ok, answer(["secret"])})
    sandboxed = put_in(@caller, [:row, "plugin"], %{"id" => "review", "sandboxed" => true})
    outside = %{@caller | thread_id: nil, row: %{"id" => nil, "projectId" => "p1"}}

    for caller <- [sandboxed, outside] do
      assert {:error, "thread_not_found", @missing} = read(%{"threadId" => "t"}, caller)
    end

    refute_received {:asked, _, _, _, _}
  end

  test "asked by another machine, this one asks no other", %{beast: beast} do
    machine(beast, "beast", ["t"])
    replies(beast, {:ok, answer(["hello"])})

    caller = %{row: %{"id" => nil, "projectId" => nil}, for_machine: true}
    assert {:error, "thread_not_found", @missing} = read(%{"threadId" => "t"}, caller)
    refute_received {:asked, _, _, _, _}
  end

  test "a thread that moved away is read where it went, or that machine is named", %{
    beast: beast
  } do
    machine(beast, "beast", [])
    replies(beast, {:ok, answer(["moved"])})
    moved("t", Atom.to_string(beast), "beast")
    moved("gone", "hal_c2@gone.hal-c2", "attic")

    assert {:ok, %{"thread" => %{"machine" => "beast"}}} = read(%{"threadId" => "t"})

    assert {:error, "thread_unreachable", message} = read(%{"threadId" => "gone"})
    assert message =~ "attic can't be reached"
  end

  test "an agent outside HAL-C2 gets a link to the thread on its machine", %{beast: beast} do
    machine(beast, "beast", ["t"])
    replies(beast, {:ok, answer(["hello"])})
    caller = %{thread_id: nil, project_id: nil, access: "full-access", instance: nil}

    assert {:ok, read} = Tools.call("hal_c2_thread_read", %{"threadId" => "t"}, caller)
    assert read["thread"]["threadUrl"] == "hal-c2://thread/env-beast/t"
  end

  # The machine it went to is asked whether it still has it (`holds?/1`, which was asked
  # before, is gone).
  test "a moved thread is found where it went, or said to be gone from there", %{beast: beast} do
    machine(beast, "beast", [])
    moved("t", Atom.to_string(beast), "beast")
    has = &:erpc.call(beast, Application, :put_env, [:stub, :row, &1])

    has.({"thread", %{"id" => "t", "deletedAt" => nil}})
    assert {:ok, %{"machine" => "beast"} = where} = HalC2.ThreadMove.locate("t")
    refute is_map_key(where, "online")

    has.(nil)
    assert HalC2.ThreadMove.locate("t") == {:error, "t is not on beast any more."}

    has.({"thread", %{"id" => "t", "deletedAt" => "2026-12-02T10:00:00.000Z"}})
    assert HalC2.ThreadMove.locate("t") == {:error, "t was deleted on beast."}
  end

  describe "an answer over the limit of a read" do
    setup %{beast: beast} do
      machine(beast, "beast", ["t"])
      :ok
    end

    test "loses its oldest items, and says there are earlier ones", %{beast: beast} do
      replies(beast, {:ok, answer(for n <- 0..3, do: String.duplicate("#{n}", 9_000))})

      assert {:ok, read} = read(%{"threadId" => "t"})
      assert Enum.map(read["items"], & &1["position"]) == [1, 2, 3]
      assert %{"earliestPosition" => 1, "hasEarlier" => true, "nextPosition" => 3} = read
      assert byte_size(JSON.encode!(read)) <= 30_000
    end

    test "loses its newest items when paged forwards", %{beast: beast} do
      replies(beast, {:ok, answer(for n <- 0..3, do: String.duplicate("#{n}", 9_000))})

      assert {:ok, read} = read(%{"threadId" => "t", "afterPosition" => -1})
      assert Enum.map(read["items"], & &1["position"]) == [0, 1, 2]
      assert %{"nextPosition" => 2, "hasMore" => true, "earliestPosition" => 0} = read
    end

    test "has its only item cut between characters", %{beast: beast} do
      replies(beast, {:ok, answer([String.duplicate("é", 20_000)])})

      assert {:ok, %{"items" => [item]} = read} = read(%{"threadId" => "t"})
      assert item["truncated"]
      assert item["text"] =~ ~r/^é+$/u
      assert byte_size(JSON.encode!(read)) in 29_900..30_000
    end
  end

  defmodule Members do
    @moduledoc false
    use GenServer

    def start_link(labels), do: GenServer.start_link(__MODULE__, labels, name: HalC2.Cluster)
    def init(labels), do: {:ok, labels}

    def handle_call(:status, _from, labels) do
      members = for l <- labels, do: %{"id" => "env-#{l}", "label" => l, "off" => false}
      {:reply, %{"clustered" => true, "members" => members}, labels}
    end
  end

  defp read(args, caller \\ @caller), do: Tools.run("hal_c2_thread_read", args, caller)

  defp answer(texts) do
    items =
      for {text, n} <- Enum.with_index(texts),
          do: %{"position" => n, "itemId" => "i#{n}", "text" => text, "truncated" => false}

    %{
      "thread" => %{"threadId" => "t"},
      "items" => items,
      "nextPosition" => length(items) - 1,
      "hasMore" => false,
      "earliestPosition" => 0,
      "hasEarlier" => false
    }
  end

  # The machine as this MC has heard of it, with a sidebar row of each of `threads`.
  defp machine(node, label, threads) do
    rows =
      for id <- threads,
          do: {id, {"thread", %{"id" => id, "title" => id, "deletedAt" => nil}}, 1}

    send(Shell, {:nodeup, node})
    descriptor = %{"environmentId" => "env-#{label}", "label" => label}
    GenServer.cast(Shell, {:peer_environment, node, descriptor})
    GenServer.cast(Shell, {:peer_rows, node, {"epoch", 1}, 0, rows, true})
    _ = :sys.get_state(Shell)
  end

  defp moved(id, mc, label) do
    at = "2026-12-01T10:00:00.000Z"
    to = %{"mc" => mc, "projectId" => "p9", "label" => label, "at" => at}
    thread = %{"id" => id, "projectId" => "p1", "title" => id, "movedTo" => to}
    thread = Map.merge(thread, %{"createdAt" => at, "updatedAt" => at})
    {:ok, _} = Streams.commit(id, :thread, [{"thread", id, %{"s" => thread}}])
    Streams.flush_shell(id)
    _ = :sys.get_state(Shell)
  end

  defp replies(node, reply),
    do: :ok = :erpc.call(node, Application, :put_env, [:stub, :reply, {self(), reply}])

  defp limit(ms) do
    Application.put_env(:hal_c2, :thread_read_elsewhere_ms, ms)
    on_exit(fn -> Application.delete_env(:hal_c2, :thread_read_elsewhere_ms) end)
  end

  defp vm(stub) do
    {:ok, peer, node} =
      :peer.start(%{
        name: :"hal_c2_elsewhere_peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        wait_boot: Wait.ms(),
        args: [~c"-pa", ~c"#{:code.lib_dir(:elixir)}/ebin"]
      })

    true = Node.connect(node)
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:compiler])
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    if stub, do: [_, _] = :peer.call(peer, Code, :compile_string, [stub], 30_000)
    {peer, node}
  end
end

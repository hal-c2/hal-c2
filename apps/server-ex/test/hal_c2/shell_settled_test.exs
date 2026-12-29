defmodule HalC2.ShellSettledTest do
  # Uses the MC-wide named Store and Shell processes.
  use ExUnit.Case, async: false

  alias HalC2.{Shell, Store}
  alias HalC2.Shell.Settled

  @moduletag :tmp_dir

  @now 1_800_000_000_000

  defmodule QuietWire do
    @moduledoc false
    def connected, do: []
    def cast(_peer, _message), do: :ok
  end

  defp iso(ms), do: HalC2.Projection.JS.iso(ms)

  # A settled thread of `project` that settled `age` minutes before `@now`.
  defp settled(id, project, age, fields \\ %{}) do
    row =
      Map.merge(
        %{
          "id" => id,
          "projectId" => project,
          "settledOverride" => "settled",
          "settledAt" => iso(@now - age * 60_000)
        },
        fields
      )

    {id, {"thread", row}}
  end

  defp ids(rows), do: rows |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  describe "trim/3" do
    test "keeps each project's newest settled threads and counts the rest" do
      rows =
        for(n <- 1..5, do: settled("a#{n}", "shop", n)) ++
          for(n <- 1..3, do: settled("b#{n}", "docs", n)) ++
          [
            {"shop", {"project", %{"id" => "shop"}}},
            {"live", {"thread", %{"projectId" => "shop"}}}
          ]

      {kept, left_out} = Settled.trim(rows, 2, @now)

      assert ids(kept) == ~w(a1 a2 b1 b2 live shop)
      assert left_out == %{"shop" => 3, "docs" => 1}
    end

    test "keeps older settled threads that are pinned or still snoozed" do
      rows = [
        settled("new", "shop", 1),
        settled("pinned", "shop", 2, %{"pinnedAt" => iso(@now)}),
        settled("snoozed", "shop", 3, %{"snoozedUntil" => iso(@now + 60_000)}),
        settled("woke", "shop", 4, %{"snoozedUntil" => iso(@now - 60_000)})
      ]

      {kept, left_out} = Settled.trim(rows, 1, @now)
      assert ids(kept) == ~w(new pinned snoozed)
      assert left_out == %{"shop" => 1}
    end

    test "leaves rows outside the shelf alone, and a project under the limit whole" do
      rows = [
        settled("one", "shop", 1),
        settled("archived", "shop", 2, %{"archivedAt" => iso(@now)}),
        settled("deleted", "shop", 3, %{"deletedAt" => iso(@now)}),
        settled("agent", "shop", 4, %{"lineage" => %{"relationshipToParent" => "subagent"}}),
        settled("moved", "shop", 4, %{"movedTo" => %{"mc" => "hal_c2@other"}}),
        settled("loose", nil, 5)
      ]

      assert Settled.trim(rows, 1, @now) == {rows, %{}}
    end

    test "threads plugins started are a shelf of their own" do
      plugin = %{"plugin" => %{"id" => "code-review"}}

      rows =
        for(n <- 1..3, do: settled("review#{n}", "shop", n, plugin)) ++
          for(n <- 4..6, do: settled("mine#{n}", "shop", n))

      {kept, left_out} = Settled.trim(rows, 1, @now)
      assert ids(kept) == ~w(mine4 review1)
      assert left_out == %{"shop" => 2, {:plugin, "shop"} => 2}
      assert Settled.by_starter(left_out) == {%{"shop" => 2}, %{"shop" => 2}}
    end

    test "settledAt ties go by id, and undated threads count as the oldest" do
      rows = [
        settled("b", "shop", 1),
        settled("a", "shop", 1),
        settled("undated", "shop", 0, %{"settledAt" => nil})
      ]

      assert {[{"b", _}], %{"shop" => 2}} = Settled.trim(rows, 1, @now)
    end
  end

  describe "page/4" do
    test "gives the newest past where the client stands on each shelf, and counts the rest" do
      rows =
        for(n <- 1..5, do: settled("a#{n}", "shop", n)) ++
          for(n <- 1..5, do: settled("b#{n}", "docs", n * 2)) ++
          [
            settled("pinned", "shop", 3, %{"pinnedAt" => iso(@now)}),
            settled("other", "elsewhere", 1),
            settled("review", "shop", 1, %{"plugin" => %{"id" => "code-review"}})
          ]

      shelves = %{"shop" => {iso(@now - 2 * 60_000), "a2"}, "docs" => nil}

      assert {page, %{"shop" => 1, "docs" => 3}} = Settled.page(rows, shelves, 4, @now)
      assert Enum.map(page, &elem(&1, 0)) == ~w(b1 a3 b2 a4)

      assert {[{"review", _}], %{}} = Settled.page(rows, %{{:plugin, "shop"} => nil}, 4, @now)
    end
  end

  describe "the shell" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :shell_transport, QuietWire)
      on_exit(fn -> Application.delete_env(:hal_c2, :shell_transport) end)
      start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(Shell)

      now = System.os_time(:millisecond)

      # Stored as a stream server stores its row, so a restarted shell reads them back.
      for n <- 1..4 do
        {id, kind_row} = settled("th-#{n}", "shop", n, %{"settledAt" => iso(now - n * 60_000)})
        {:ok, _} = Store.append([{:thread, id, [{"thread", id, %{"s" => %{"id" => id}}}]}])
        :ok = Store.put_shell(id, 1, kind_row)
        Shell.put_row(id, kind_row)
      end

      :ok = Shell.sync()
      :ok
    end

    defp sent(%{rows: rows}), do: rows |> Enum.map(&elem(&1, 1)) |> Enum.sort()

    test "a client that asks for a limit is sent the newest settled threads and the count" do
      reply = Shell.subscribe(self(), %{}, settled_limit: 2)
      assert sent(reply) == ~w(th-1 th-2)
      assert [%{reset: true, settled_left_out: %{"shop" => 2}}] = reply.mcs
    end

    test "a client that does not ask is sent every row, and told nothing more" do
      reply = Shell.subscribe(self(), %{})
      assert sent(reply) == ~w(th-1 th-2 th-3 th-4)
      assert [mc] = reply.mcs
      refute Map.has_key?(mc, :settled_left_out)
    end

    test "a client resuming with a limit is sent what changed, a left-out row included" do
      %{mcs: [%{epoch: epoch, rev: rev}]} = Shell.subscribe(spawn(fn -> :ok end), %{})
      {id, {kind, row}} = settled("th-4", "shop", 4)
      Shell.put_row(id, {kind, Map.put(row, "title", "renamed")})
      :ok = Shell.sync()

      reply = Shell.subscribe(self(), %{Atom.to_string(node()) => {epoch, rev}}, settled_limit: 1)
      assert sent(reply) == ["th-4"]
      assert [%{reset: false} = mc] = reply.mcs
      refute Map.has_key?(mc, :settled_left_out)

      # Once subscribed, a change to a row it was never sent reaches it too.
      {id, {kind, row}} = settled("th-3", "shop", 3)
      Shell.put_row(id, {kind, Map.put(row, "title", "renamed")})
      assert_receive {:hal_c2_shell, {:rows, _, [{"th-3", _}], %{reset: false} = version}}
      refute Map.has_key?(version, :settled_left_out)
    end

    test "what a limit left out is read by page, search and id, with families" do
      Shell.put_row("child", {"thread", Map.put(subagent("completed"), "title", "A child")})
      at = iso(System.os_time(:millisecond) - 3 * 60_000)
      old = %{"title" => "Old Billing fix", "settledAt" => at}
      live = %{"title" => "billing", "settledOverride" => nil}

      for {id, kind_row} <- [settled("th-3", "shop", 3, old), settled("live", "shop", 3, live)],
          do: Shell.put_row(id, kind_row)

      :ok = Shell.sync()
      ids = fn {rows, left_out} -> {Enum.map(rows, &elem(&1, 1)), left_out} end

      assert ids.(Shell.settled({:page, %{"shop" => nil}, 2})) ==
               {~w(th-1 th-2), %{"shop" => 2}}

      assert ids.(Shell.settled({:search, "  BILLING "})) == {["th-3"], %{}}

      # Either brings the other, once.
      for asked <- [~w(th-1 gone), ~w(child), ~w(th-1 child)],
          do: assert(ids.(Shell.settled({:threads, asked})) == {~w(th-1 child), %{}})
    end

    # Upstream #29000: a thread's relatives are read with it, and a deleted one says so.
    test "a thread read by id brings its forks, deleted ones marked; a search does not" do
      fork = fn id, parent, fields ->
        lineage = %{"parentThreadId" => parent, "relationshipToParent" => "fork"}
        {id, kind_row} = settled(id, "shop", 9, Map.put(fields, "lineage", lineage))
        Shell.put_row(id, kind_row)
      end

      fork.("fork", "th-1", %{"title" => "Webhooks"})
      fork.("gone", "th-1", %{"deletedAt" => iso(@now)})
      fork.("fork-of-fork", "fork", %{})
      {_, parent} = settled("th-1", "shop", 1, %{"title" => "Pricing"})
      Shell.put_row("th-1", parent)
      Shell.put_row("child", {"thread", subagent("completed")})
      :ok = Shell.sync()
      ids = fn rows -> rows |> Enum.map(&elem(&1, 1)) |> Enum.sort() end

      {rows, _} = Shell.settled({:threads, ["th-1"]})
      assert ids.(rows) == ~w(child fork gone th-1)
      assert %{"gone" => %{"deletedAt" => deleted}} = Map.new(rows, &{elem(&1, 1), elem(&1, 3)})
      assert deleted == iso(@now)
      assert ids.(Shell.family("th-1")) == ids.(rows)

      # A fork's own read brings what it was made from, not its siblings.
      assert ids.(Shell.family("fork")) == ~w(fork fork-of-fork th-1)

      {found, _} = Shell.settled({:search, "pricing"})
      assert ids.(found) == ~w(child th-1)
    end

    test "hal-c2.settledThreads answers with rows and both counts" do
      plugin = %{
        "plugin" => %{"id" => "code-review"},
        "settledAt" => iso(@now - 86_400_000 * 900)
      }

      review = settled("review", "shop", 9, plugin)
      Shell.put_row("review", elem(review, 1))
      :ok = Shell.sync()
      mc = Atom.to_string(node())

      assert {:ok,
              %{
                "rows" => [[^mc, "th-1", "thread", %{"id" => "th-1"} = first]],
                "settledLeftOut" => %{"shop" => 3},
                "settledPluginLeftOut" => %{"shop" => 1}
              }} =
               HalC2.Rpc.handle("hal-c2.settledThreads", %{
                 "shelves" => [["shop", false, nil, nil], ["shop", true, nil, nil]],
                 "limit" => 1
               })

      assert {:ok, %{"rows" => [[_, "th-2", _, _]], "settledLeftOut" => %{"shop" => 2}}} =
               HalC2.Rpc.handle("hal-c2.settledThreads", %{
                 "shelves" => [["shop", false, first["settledAt"], "th-1"]],
                 "limit" => 1
               })
    end

    defp subagent(status) do
      row = %{
        "id" => "child",
        "projectId" => "shop",
        "status" => status,
        "activeRunId" => nil,
        "activityRunStatus" => nil,
        "pendingRuntimeRequest" => nil,
        "pendingBackgroundTasks" => [],
        "lineage" => %{
          "parentThreadId" => "th-1",
          "relationshipToParent" => "subagent",
          "rootThreadId" => "th-1"
        }
      }

      if status == "running",
        do: Map.merge(row, %{"activeRunId" => "run-1", "activityRunStatus" => "running"}),
        else: row
    end

    test "omit idle subagents filters a cold snapshot but not a resume delta" do
      Shell.put_row("child", {"thread", subagent("running")})
      :ok = Shell.sync()

      # The client holds the subagent running as of this version.
      %{mcs: [%{epoch: epoch, rev: rev}]} = Shell.subscribe(spawn(fn -> :ok end), %{})

      # It finishes while the client is away: the delta must still carry its new
      # row, or the client keeps showing it running.
      Shell.put_row("child", {"thread", subagent("completed")})
      :ok = Shell.sync()

      reply =
        Shell.subscribe(self(), %{Atom.to_string(node()) => {epoch, rev}},
          omit_idle_subagents: true
        )

      assert [%{reset: false}] = reply.mcs
      assert "child" in sent(reply)

      cold = Shell.subscribe(spawn(fn -> :ok end), %{}, omit_idle_subagents: true)
      assert [%{reset: true}] = cold.mcs
      refute "child" in sent(cold)
    end

    test "the rows a limited client is sent whole after a restart are trimmed again" do
      %{mcs: [%{epoch: before}]} = Shell.subscribe(self(), %{}, settled_limit: 3)

      :ok = Supervisor.terminate_child(HalC2.Shell.Supervisor, Shell)
      {:ok, _} = Supervisor.restart_child(HalC2.Shell.Supervisor, Shell)

      assert_receive {:hal_c2_shell, {:rows, _, rows, %{reset: true, epoch: epoch} = version}}
      assert epoch != before
      assert ids(rows) == ~w(th-1 th-2 th-3)
      assert version.settled_left_out == %{"shop" => 1}
    end
  end
end

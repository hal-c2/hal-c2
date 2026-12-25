defmodule HalC2.StoreGuardTest do
  # The commands that open a home's store, run beside an MC of another release: another OS
  # process holding the home's lock and a connection on the store, as an MC does.
  use ExUnit.Case, async: false

  alias HalC2.{Auth, HomeLock, Store, StoreGuard}
  alias HalC2.Test.{Mc, ForeignMc}

  @moduletag :tmp_dir

  @sqlite3 System.find_executable("sqlite3")

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)

    root = Path.join(dir, "shop")
    File.mkdir_p!(root)
    store = Path.join(dir, "hal-c2.sqlite")
    seed(store, root)
    %{store: store, root: root}
  end

  @commands [
    {"pair", HalC2.Pair, []},
    {"auth session list", Mix.Tasks.HalC2.Auth, ["session", "list"]},
    {"auth session issue", Mix.Tasks.HalC2.Auth, ["session", "issue", "ci"]},
    {"auth session revoke", Mix.Tasks.HalC2.Auth, ["session", "revoke", "session-1"]},
    {"auth pairing list", Mix.Tasks.HalC2.Auth, ["pairing", "list"]},
    {"auth pairing revoke", Mix.Tasks.HalC2.Auth, ["pairing", "revoke", "pairing-1"]},
    {"thread.export", Mix.Tasks.HalC2.Thread.Export, ["Cart", :file]},
    {"thread.import", Mix.Tasks.HalC2.Thread.Import, [:file]},
    {"import", Mix.Tasks.HalC2.Import, [:file]}
  ]

  describe "beside an MC whose store is in an older format" do
    @describetag skip: is_nil(@sqlite3) && "no sqlite3 on this machine"

    for {name, command, args} <- @commands do
      test "#{name} refuses, names the home and what to do, and changes nothing",
           %{store: store, tmp_dir: dir} do
        ForeignMc.older(store)
        mc = ForeignMc.start(dir, store)
        before = ForeignMc.files(store)

        assert {:error, message} =
                 run(unquote(command), args(unquote(args), Path.join(dir, "cart.thread")))

        assert message =~ dir
        assert message =~ "MC"
        assert message =~ ~r/stop/i
        assert message =~ "Nothing was changed"
        assert ForeignMc.files(store) == before
        assert Process.whereis(Store) == nil
        ForeignMc.stop(mc)
      end
    end
  end

  describe "beside an MC whose store is in this format" do
    @describetag skip: is_nil(@sqlite3) && "no sqlite3 on this machine"

    test "an export reads the thread and writes nothing", %{store: store, tmp_dir: dir} do
      mc = ForeignMc.start(dir, store)
      before = ForeignMc.files(store)
      file = Path.join(dir, "cart.thread")

      assert [line] = run(Mix.Tasks.HalC2.Thread.Export, ["Cart", file])
      assert line =~ "Exported Cart"
      assert File.exists?(file)
      assert ForeignMc.files(store) == before
      assert Process.whereis(Store) == nil
      ForeignMc.stop(mc)
    end

    test "pairing and the access commands work as before", %{store: store, tmp_dir: dir} do
      mc = ForeignMc.start(dir, store)
      events = events(store)

      assert {:ok, [link | _]} = run(HalC2.Pair, [])
      assert link =~ "/pair#token="
      assert [_, _token] = run(Mix.Tasks.HalC2.Auth, ["session", "issue", "ci"])
      assert [_] = run(Mix.Tasks.HalC2.Auth, ["session", "list"])
      assert [listed] = run(Mix.Tasks.HalC2.Auth, ["pairing", "list"])
      [id | _] = String.split(listed, "\t")
      assert [revoked] = run(Mix.Tasks.HalC2.Auth, ["pairing", "revoke", id])
      assert revoked =~ "was revoked"
      assert events(store) == events
      ForeignMc.stop(mc)
    end

    # The MC keeps its streams in memory: it would neither show what another process
    # appended nor number its own events past it.
    for {name, command} <- [
          {"thread.import", Mix.Tasks.HalC2.Thread.Import},
          {"import", Mix.Tasks.HalC2.Import}
        ] do
      test "#{name} refuses, as it writes threads", %{store: store, tmp_dir: dir} do
        mc = ForeignMc.start(dir, store)
        before = ForeignMc.files(store)

        assert {:error, message} = run(unquote(command), [Path.join(dir, "cart.thread")])
        assert message =~ dir
        assert message =~ "Stop"
        assert ForeignMc.files(store) == before
        ForeignMc.stop(mc)
      end
    end
  end

  # An MC takes the home's lock before it makes the store of a new home.
  test "beside an MC that has not made its store yet, a command makes none",
       %{tmp_dir: dir} do
    home = Path.join(dir, "starting")
    File.mkdir_p!(home)
    Application.put_env(:hal_c2, :home, home)

    HomeLock.with_lock(HomeLock.path(home), fn ->
      export = ["Cart", Path.join(dir, "cart.thread")]

      for {command, args} <- [{HalC2.Pair, []}, {Mix.Tasks.HalC2.Thread.Export, export}] do
        assert {:error, message} = run(command, args)
        assert message =~ home
        assert message =~ "once it has started"
        refute message =~ "another HAL-C2 version"
      end
    end)

    refute File.exists?(Path.join(home, "hal-c2.sqlite"))
  end

  describe "with no MC running" do
    test "a command brings an older store to this format and does its work",
         %{store: store, tmp_dir: dir} do
      ForeignMc.older(store)
      assert StoreGuard.pending?(store, &Auth.ensure_schema/1)
      assert StoreGuard.pending?(store, &Store.ensure_schema/1)

      assert {:ok, [_link | _]} = run(HalC2.Pair, [])
      refute StoreGuard.pending?(store, &Auth.ensure_schema/1)

      assert [_] = run(Mix.Tasks.HalC2.Thread.Export, ["Cart", Path.join(dir, "cart.thread")])
      refute StoreGuard.pending?(store, &Store.ensure_schema/1)
      assert HomeLock.with_lock(HomeLock.path(dir), fn -> :free end) == :free
    end

    test "a home with no store yet gets one", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, Path.join(dir, "new"))
      assert {:ok, [_link | _]} = run(HalC2.Pair, [])
      assert [_] = run(Mix.Tasks.HalC2.Auth, ["pairing", "list"])
    end

    test "an exported thread is imported into another home", %{tmp_dir: dir, root: root} do
      file = Path.join(dir, "cart.thread")
      assert [_] = run(Mix.Tasks.HalC2.Thread.Export, ["Cart", file])

      other = Path.join(dir, "other")
      Application.put_env(:hal_c2, :home, other)
      store = Path.join(other, "hal-c2.sqlite")
      seed(store, root, threads: [])

      assert ["Imported Cart into shop." | _] =
               run(Mix.Tasks.HalC2.Thread.Import, [file, "--project", "shop"])

      assert Process.whereis(Store) == nil
      assert Enum.any?(Store.list_streams(store), &(&1.kind == "thread"))
      assert HomeLock.with_lock(HomeLock.path(other), fn -> :free end) == :free
    end
  end

  test "what a store of this format lacks is nothing, and of an older one something",
       %{store: store, tmp_dir: dir} do
    refute StoreGuard.pending?(store, &Store.ensure_schema/1)
    refute StoreGuard.pending?(store, &Auth.ensure_schema/1)
    assert StoreGuard.pending?(Path.join(dir, "missing.sqlite"), &Auth.ensure_schema/1)
    refute File.exists?(Path.join(dir, "missing.sqlite"))

    # A newer release's additions are nothing this one has to make.
    ForeignMc.sql(store, [
      "ALTER TABLE messages ADD COLUMN later TEXT",
      "CREATE TABLE later (id TEXT)"
    ])

    refute StoreGuard.pending?(store, &Store.ensure_schema/1)

    ForeignMc.sql(store, ["DROP INDEX cold_run"])
    assert StoreGuard.pending?(store, &Store.ensure_schema/1)
  end

  defp run(HalC2.Pair, args), do: HalC2.Pair.command(args)
  defp run(task, args), do: Mc.run_task(task, args)

  defp args(args, file), do: Enum.map(args, &if(&1 == :file, do: file, else: &1))

  defp seed(path, root, opts \\ []) do
    name = :"store_guard_#{System.unique_integer([:positive])}"
    {:ok, pid} = Store.start_link(path: path, name: name)

    project = %{"id" => "shop", "title" => "shop", "workspaceRoot" => root}
    batches = [{:project, "shop", [{"project", "shop", %{"s" => project}}]}]

    threads =
      for title <- Keyword.get(opts, :threads, ["Cart"]) do
        thread = %{"id" => "th-cart", "title" => title, "projectId" => "shop"}
        {:thread, "th-cart", [{"thread", "th-cart", %{"s" => thread}}]}
      end

    batches = batches ++ threads
    {:ok, _} = Store.append(name, batches)
    for {_kind, id, _changes} <- batches, do: HalC2.Projection.rebuild(name, id)
    GenServer.stop(pid)
    Auth.pairing_links(path)
  end

  defp events(store),
    do: Store.list_streams(store) |> Enum.map(&{&1.id, &1.seq})
end

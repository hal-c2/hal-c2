defmodule HalC2.StoreGuardPropTest do
  @moduledoc """
  `HalC2.StoreGuard` against a model of one home's store: MCs of the release before this
  one, of this one and of the next start on it and stop, an older copy of it is put back,
  and commands of this release and of the next run against it, whatever the order.

  The store has two parts that gain what a release adds, sign-in's and the threads', each
  at the release that brought it furthest. A command never changes the format or the
  threads of a store an MC holds: what would need to is refused, and leaves the store and
  its `-wal` byte for byte as they were. Anything else does its work, beside an MC too,
  and one that had to change something kept MCs off the home meanwhile. An MC is another
  OS process (`sqlite3`) holding the home's lock and a connection to its store.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias Exqlite.Sqlite3
  alias HalC2.{Auth, HomeLock, Store, StoreGuard}
  alias HalC2.Test.{ForeignMc, Mc}

  @moduletag timeout: :infinity

  # The releases: before this one, this one, the next.
  @before 0
  @this 1
  @next 2

  property "a store an MC holds keeps its format and its threads, whichever command runs",
    numtests: HalC2.Prop.numtests(60),
    max_size: 25 do
    template = template()

    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            Process.put(:template, template)
            Process.put(:mc, nil)
            Process.put(:home, HalC2.Prop.scratch_home("store-guard"))
            put_back()
            {history, state, result} = run_commands(__MODULE__, cmds)
            mc_stops()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # A store of the release before, with a project and a thread, copied for each case.
  defp template do
    path = Path.join(HalC2.Prop.scratch_home("store-guard-template"), "hal-c2.sqlite")
    {:ok, store} = Store.start_link(path: path, name: :store_guard_template)

    project = %{"id" => "shop", "title" => "shop", "workspaceRoot" => Path.dirname(path)}
    thread = %{"id" => "cart", "title" => "Cart", "projectId" => "shop"}

    {:ok, _} =
      Store.append(:store_guard_template, [
        {:project, "shop", [{"project", "shop", %{"s" => project}}]},
        {:thread, "cart", [{"thread", "cart", %{"s" => thread}}]}
      ])

    watch_store(store)
    GenServer.stop(store)
    store_closed()
    Auth.pairing_links(path)
    ForeignMc.older(path)
    template = File.read!(path)
    HalC2.Prop.stop_services()
    template
  end

  # --- model ------------------------------------------------------------------

  # mc: the release of the running MC, or nil. Each part of the store: the release that
  # brought it furthest. threads: how many events commands added.
  def initial_state, do: %{mc: nil, auth: @before, threads: @before, events: 2}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :mc_starts, [oneof([@before, @this, @next])]}},
      {3, {:call, __MODULE__, :mc_stops, []}},
      {2, {:call, __MODULE__, :put_back, []}},
      {2, {:call, __MODULE__, :pair, []}},
      {2, {:call, __MODULE__, :sessions, []}},
      {2, {:call, __MODULE__, :issue, []}},
      {4, {:call, __MODULE__, :rows, [oneof([@this, @next])]}},
      {4, {:call, __MODULE__, :reading, []}},
      {4, {:call, __MODULE__, :writing, []}}
    ])
  end

  def precondition(state, {:call, _, cmd, _}) when cmd in [:mc_starts, :put_back],
    do: state.mc == nil

  def precondition(state, {:call, _, :mc_stops, []}), do: state.mc != nil
  def precondition(_state, _call), do: true

  # An MC brings the store it opens to its own release's format.
  def next_state(state, _result, {:call, _, :mc_starts, [release]}) do
    %{
      state
      | mc: release,
        auth: max(state.auth, release),
        threads: max(state.threads, min(release, @this))
    }
  end

  def next_state(state, _result, {:call, _, :mc_stops, []}), do: %{state | mc: nil}
  def next_state(_state, _result, {:call, _, :put_back, []}), do: initial_state()

  def next_state(state, _result, {:call, _, cmd, args}) do
    {part, release} = needs(cmd, args)

    cond do
      refused?(state, cmd, args) -> state
      cmd == :writing -> %{state | threads: release, events: state.events + 1}
      true -> Map.update!(state, part, &max(&1, release))
    end
  end

  # The part of the store a command uses, and the release whose format it needs there.
  defp needs(cmd, _args) when cmd in [:pair, :sessions, :issue], do: {:auth, @this}
  defp needs(:rows, [release]), do: {:auth, release}
  defp needs(cmd, _args) when cmd in [:reading, :writing], do: {:threads, @this}

  defp refused?(%{mc: nil}, _cmd, _args), do: false
  defp refused?(_state, :writing, _args), do: true

  defp refused?(state, cmd, args) do
    {part, release} = needs(cmd, args)
    state[part] < release
  end

  def postcondition(_state, {:call, _, cmd, _}, result)
      when cmd in [:mc_starts, :mc_stops, :put_back],
      do: result == :ok

  def postcondition(state, {:call, _, cmd, args} = call, {answer, unchanged?, found}) do
    after_it = next_state(state, nil, call)
    {part, release} = needs(cmd, args)

    # A command alone on the home keeps an MC from starting; one with nothing to change
    # does not.
    meanwhile =
      if state.mc != nil or state[part] < release or cmd == :writing, do: :kept_off, else: :free

    found == Map.take(after_it, [:auth, :threads, :events]) and
      if(refused?(state, cmd, args),
        do: answer == :refused and unchanged?,
        else: answer == :done or answer == {:done, meanwhile}
      )
  end

  # --- commands ---------------------------------------------------------------

  def mc_starts(release) do
    {:ok, db} = Sqlite3.open(store())
    if release >= @this, do: Store.ensure_schema(db)
    if release >= @this, do: make(release).(db)
    :ok = Sqlite3.close(db)
    Process.put(:mc, ForeignMc.start(Process.get(:home), store()))
    :ok
  end

  def mc_stops do
    if mc = Process.put(:mc, nil), do: ForeignMc.stop(mc)
    :ok
  end

  # The older copy a user puts back, as from a backup.
  def put_back do
    for suffix <- ["", "-wal", "-shm"], do: File.rm(store() <> suffix)
    File.write!(store(), Process.get(:template))
    :ok
  end

  def pair, do: observed(fn -> answer(HalC2.Pair.command([])) end)
  def sessions, do: task(["session", "list"])
  def issue, do: task(["session", "issue", "ci"])

  # A command of `release` that adds a row, as `HalC2.Pair` does.
  def rows(release) do
    observed(fn ->
      StoreGuard.rows(store(), make(release), fn ->
        meanwhile = meanwhile()
        {:ok, db} = Sqlite3.open(store())
        make(release).(db)
        :ok = Sqlite3.close(db)
        {:done, meanwhile}
      end)
      |> answer()
    end)
  end

  def reading do
    observed(fn ->
      StoreGuard.reading(store(), fn ->
        watch_store()
        2 = length(Store.list_streams(store()))
        {:done, meanwhile()}
      end)
      |> answer()
    end)
  end

  def writing do
    observed(fn ->
      StoreGuard.writing(store(), fn ->
        watch_store()
        title = %{"s" => %{"title" => "again"}}
        {:ok, _} = Store.append([{:thread, "cart", [{"thread", "cart", title}]}])
        {:done, meanwhile()}
      end)
      |> answer()
    end)
  end

  defp task(args), do: observed(fn -> answer(Mc.run_task(Mix.Tasks.HalC2.Auth, args)) end)

  defp answer({:refused, _}), do: :refused
  defp answer({:done, _} = done), do: done
  defp answer({:ok, _}), do: :done
  defp answer(lines) when is_list(lines), do: :done

  defp answer({:error, message}),
    do: if(message =~ "Nothing was changed", do: :refused, else: {:error, message})

  # What a command answered, whether it left the store's files as they were, and the store
  # it left.
  defp observed(fun) do
    before = files()
    answer = fun.()
    store_closed()
    {answer, files() == before, found()}
  end

  # A store's checkpointer closes its own connection a moment after the store stopped, and
  # locks the file while it does.
  defp watch_store(store \\ Store) do
    %{checkpointer: checkpointer} = :sys.get_state(store)
    if checkpointer, do: Process.put(:closing, Process.monitor(checkpointer))
  end

  defp store_closed do
    if ref = Process.delete(:closing) do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        10_000 -> raise "the store's checkpointer did not close it"
      end
    end
  end

  defp files, do: Map.new([store(), store() <> "-wal"], &{&1, File.read(&1)})

  # Whether an MC could take the home at this moment.
  defp meanwhile, do: if(free?(), do: :free, else: :kept_off)
  defp free?, do: HomeLock.with_lock(HomeLock.path(Process.get(:home)), fn -> true end) == true

  # What the next release adds to sign-in, beside this one's.
  defp make(@next) do
    fn db ->
      Auth.ensure_schema(db)
      :ok = Sqlite3.execute(db, "CREATE TABLE IF NOT EXISTS auth_later (id TEXT)")
    end
  end

  defp make(@this), do: &Auth.ensure_schema/1

  # Read apart from the guard, by what each release added.
  defp found do
    {:ok, db} = Sqlite3.open(store(), mode: :readonly)
    has = fn sql -> count(db, sql) > 0 end

    auth =
      cond do
        has.("SELECT count(*) FROM sqlite_schema WHERE name = 'auth_later'") ->
          @next

        has.("SELECT count(*) FROM pragma_table_info('auth_pairing') WHERE name = 'kind'") ->
          @this

        true ->
          @before
      end

    threads =
      if has.("SELECT count(*) FROM pragma_table_info('messages') WHERE name = 'folded'"),
        do: @this,
        else: @before

    events = count(db, "SELECT count(*) FROM events")
    :ok = Sqlite3.close(db)
    %{auth: auth, threads: threads, events: events}
  end

  defp count(db, sql) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, [[n]]} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    n
  end

  defp store, do: Path.join(Process.get(:home), "hal-c2.sqlite")
end

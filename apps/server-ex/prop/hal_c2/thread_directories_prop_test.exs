defmodule HalC2.ThreadDirectoriesPropTest do
  @moduledoc """
  `HalC2.ThreadDirectories` against a model of three places on disk, one inside another,
  that two threads register and take back. Between sweeps a directory is made, moved away,
  or moved away with another directory or a link to it in its place, and gets a git checkout
  nobody can inspect; the threads' pull requests open and close, they and a subagent start
  and end runs, one is deleted, the user turns the rule on and off, and the store restarts.
  In some sweeps one such change comes right after a directory was looked through, before
  it is deleted.

  A sweep deletes exactly the directories the model says nothing keeps, which are the ones
  the list named just before unless something changed meanwhile. Whatever was moved away,
  and so is no longer the directory that was registered, never loses its file.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ThreadDirectories, as: Directories

  @moduletag timeout: :infinity
  @moduletag :capture_log

  @slots ["a", "a/in", "b"]
  @threads ["t", "u"]
  @event [:hal_c2, :thread_directories, :judged]

  property "a sweep deletes the registered directories nothing keeps, and nothing else",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The MC's home is inside the checkout, where nothing may be registered: the
  # directories are in the system's temporary folder, in one of the case's own.
  defp start_case do
    home = HalC2.Prop.scratch_home("thread-directories")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      HalC2.WorkspaceLease
    ])

    {:ok, tmp} = HalC2.Paths.real(System.tmp_dir!())
    name = "hal-c2-directories-prop-#{System.pid()}-#{System.unique_integer([:positive])}"
    outside = Path.join(tmp, name)
    File.mkdir!(outside)
    Process.put(:outside, outside)
    Process.put(:moved, 0)

    # Little is missing for a directory to go, so a case gets to each reason alone.
    make("a")
    make("b")

    for id <- @threads do
      commit(id, "thread", id, %{"id" => id})
      links(id, :over)
    end

    rule(true)
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "t"}
    commit("sub", "thread", "sub", %{"id" => "sub", "lineage" => lineage})
  end

  defp end_case do
    HalC2.Prop.stop_services()
    File.rm_rf!(Process.get(:outside))
  end

  # --- model ------------------------------------------------------------------

  # disk: what is at each place, `{:dir | :link, generation}`, nil for nothing. broken:
  # the places with the checkout in them. registered: place => {thread, generation}.
  # links: each thread's pull requests. working: threads with a run. deleted: threads.
  def initial_state,
    do: %{
      disk: %{"a" => {:dir, 1}, "a/in" => nil, "b" => {:dir, 2}},
      made: 2,
      broken: [],
      registered: %{},
      links: %{"t" => :over, "u" => :over},
      working: [],
      deleted: [],
      on: true
    }

  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :make, [oneof(@slots)]}},
      {12, {:call, __MODULE__, :register, [oneof(["t", "t", "t", "u"]), oneof(@slots)]}},
      {1, {:call, __MODULE__, :unregister, [oneof(@threads), oneof(@slots)]}},
      {2, {:call, __MODULE__, :swap, [oneof(@slots), oneof([:dir, :link, :gone])]}},
      {1, {:call, __MODULE__, :break, [oneof(@slots)]}},
      {2, {:call, __MODULE__, :links, [oneof(["t", "t", "u"]), pull_requests()]}},
      {3, {:call, __MODULE__, :work, [oneof(["t", "u", "sub", "sub"]), oneof([true, false])]}},
      {1, {:call, __MODULE__, :delete, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :rule, [oneof([true, true, false])]}},
      {1, {:call, __MODULE__, :restart_store, []}},
      {5, {:call, __MODULE__, :sweep, [oneof([nil, late(), late()])]}}
    ])
  end

  defp pull_requests, do: oneof([:none, :open, :over, :over, :over])

  defp late do
    oneof([
      {:links, ["t", :open]},
      {:work, [oneof(["t", "sub"]), true]},
      {:rule, [false]},
      {:swap, [oneof(["a", "b"]), oneof([:dir, :link, :gone])]},
      {:unregister, ["t", "b"]},
      {:unregister, ["t", "b"]}
    ])
  end

  def precondition(state, {:call, _, :make, [slot]}),
    do: state.disk[slot] == nil and (slot != "a/in" or match?({:dir, _}, state.disk["a"]))

  def precondition(state, {:call, _, :swap, [slot, how]}), do: swaps?(state, slot, how)

  def precondition(state, {:call, _, :break, [slot]}),
    do: here?(state, slot) and slot not in state.broken

  # Through a link, a place is somewhere else: what is registered then is not modelled.
  def precondition(state, {:call, _, :register, [_, slot]}),
    do: not match?({:link, _}, state.disk["a"]) and not match?({:link, _}, state.disk[slot])

  def precondition(state, {:call, _, :links, [thread, _]}), do: thread not in state.deleted
  def precondition(state, {:call, _, :delete, [thread]}), do: thread not in state.deleted
  def precondition(_state, _call), do: true

  # Something is there to move away, not through a link, and a link does not follow a link.
  defp swaps?(state, slot, how) do
    there = state.disk[slot]

    there != nil and (slot != "a/in" or match?({:dir, _}, state.disk["a"])) and
      not (how == :link and match?({:link, _}, there))
  end

  # A directory at its own place, reached through no link.
  defp here?(state, "a/in"),
    do: match?({:dir, _}, state.disk["a"]) and match?({:dir, _}, state.disk["a/in"])

  defp here?(state, slot), do: match?({:dir, _}, state.disk[slot])

  def next_state(state, _result, {:call, _, :sweep, [late]}), do: swept(state, late)
  def next_state(state, _result, {:call, _, call, args}), do: changed(state, call, args)

  defp changed(state, :make, [slot]), do: put(state, slot, :dir)

  defp changed(state, :register, [thread, slot]) do
    if may_register?(state, thread, slot) do
      {:dir, made} = state.disk[slot]
      put_in(state.registered[slot], {thread, made})
    else
      state
    end
  end

  defp changed(state, :unregister, [thread, slot]) do
    if match?({^thread, _}, state.registered[slot]),
      do: %{state | registered: Map.delete(state.registered, slot)},
      else: state
  end

  # What was in "a" is still found through the link.
  defp changed(state, :swap, ["a", :link]),
    do: put_in(put(state, "a", :link).disk["a/in"], state.disk["a/in"])

  defp changed(state, :swap, [slot, :link]), do: put(state, slot, :link)
  defp changed(state, :swap, [slot, :gone]), do: clear(state, slot)
  defp changed(state, :swap, [slot, :dir]), do: put(state, slot, :dir)
  defp changed(state, :break, [slot]), do: %{state | broken: [slot | state.broken]}
  defp changed(state, :links, [thread, links]), do: put_in(state.links[thread], links)
  defp changed(state, :delete, [thread]), do: %{state | deleted: [thread | state.deleted]}
  defp changed(state, :rule, [on]), do: %{state | on: on}
  defp changed(state, :restart_store, []), do: state

  defp changed(state, :work, [thread, true]),
    do: %{state | working: Enum.uniq([thread | state.working])}

  defp changed(state, :work, [thread, false]),
    do: %{state | working: List.delete(state.working, thread)}

  defp put(state, slot, kind) do
    state = clear(state, slot)
    made = state.made + 1
    %{state | made: made, disk: Map.put(state.disk, slot, {kind, made})}
  end

  # What is in a place goes with it.
  defp clear(state, slot) do
    inside = Enum.filter(@slots, &(&1 == slot or String.starts_with?(&1, slot <> "/")))
    disk = Map.merge(state.disk, Map.new(inside, &{&1, nil}))
    %{state | disk: disk, broken: state.broken -- inside}
  end

  defp may_register?(state, thread, slot),
    do: here?(state, slot) and not taken?(state, thread, slot)

  defp taken?(state, thread, slot) do
    Enum.any?(state.registered, fn {other, {owner, _}} ->
      owner != thread and owner not in state.deleted and overlap?(slot, other)
    end)
  end

  defp overlap?(one, other),
    do:
      one == other or String.starts_with?(one, other <> "/") or
        String.starts_with?(other, one <> "/")

  # Whether nothing keeps the directory registered at `slot` but the rule.
  defp standing?(state, slot) do
    {thread, made} = state.registered[slot]
    family = if thread == "t", do: ["t", "sub"], else: [thread]

    here?(state, slot) and state.disk[slot] == {:dir, made} and
      not taken?(state, thread, slot) and state.links[thread] == :over and
      not Enum.any?(family, &(&1 in state.working))
  end

  # A checkout in it or around it, as its folders share a path with it.
  defp goes?(state, slot),
    do: state.on and standing?(state, slot) and not Enum.any?(state.broken, &overlap?(slot, &1))

  defp will_go(state), do: for(slot <- registered(state), goes?(state, slot), do: slot)
  defp registered(state), do: state.registered |> Map.keys() |> Enum.sort()

  defp swept(state, late) do
    {state, _late} =
      Enum.reduce(registered(state), {state, late}, fn slot, {state, late} ->
        cond do
          not Map.has_key?(state.registered, slot) -> {state, late}
          state.disk[slot] == nil -> {forget(state, slot), late}
          not goes?(state, slot) -> {state, late}
          true -> state |> late(late, slot) |> last_look(slot)
        end
      end)

    state
  end

  defp last_look({state, late}, slot) do
    if state.on and Map.has_key?(state.registered, slot) and standing?(state, slot),
      do: {state |> clear(slot) |> forget(slot), late},
      else: {state, late}
  end

  defp forget(state, slot), do: %{state | registered: Map.delete(state.registered, slot)}

  # The change comes at the first directory looked through that it can come at.
  defp late(state, nil, _slot), do: {state, nil}

  defp late(state, {call, args} = late, slot) do
    if comes?(state, late, slot), do: {changed(state, call, args), nil}, else: {state, late}
  end

  # The place's own lease holds back whoever takes its registration back.
  defp comes?(_state, {:unregister, [_, slot]}, slot), do: false
  defp comes?(state, {:swap, [slot, how]}, _at), do: swaps?(state, slot, how)
  defp comes?(_state, _late, _slot), do: true

  def postcondition(state, {:call, _, :register, [thread, slot]}, result),
    do: match?({:ok, _}, result) == may_register?(state, thread, slot)

  def postcondition(state, {:call, _, :unregister, [thread, slot]}, result),
    do: match?({:ok, _}, result) == match?({^thread, _}, state.registered[slot])

  def postcondition(state, {:call, _, :sweep, [late]}, {listed, seen, intact}) do
    after_it = swept(state, late)
    listed == will_go(state) and seen == view(after_it) and intact
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp view(state) do
    disk = Map.new(state.disk, fn {slot, there} -> {slot, there && elem(there, 0)} end)
    {disk, Map.new(state.registered, fn {slot, {thread, _}} -> {slot, thread} end)}
  end

  # --- commands ---------------------------------------------------------------

  defp at(slot), do: Path.join(Process.get(:outside), slot)

  def make(slot) do
    File.mkdir!(at(slot))
    File.write!(Path.join(at(slot), "file"), slot)
  end

  def register(thread, slot), do: Directories.register(thread, at(slot))
  def unregister(thread, slot), do: Directories.unregister(thread, at(slot))

  # Moves what is at `slot` away; its file has to be there at the end of every sweep.
  def swap(slot, how) do
    n = Process.get(:moved) + 1
    Process.put(:moved, n)
    File.rename!(at(slot), at("moved-#{n}"))

    case how do
      :dir -> make(slot)
      :link -> File.ln_s!(at("moved-#{n}"), at(slot))
      :gone -> :ok
    end
  end

  def break(slot), do: File.write!(Path.join(at(slot), ".git"), "gitdir: /nowhere/at/all\n")

  def links(thread, which) do
    states = %{none: [], open: ["merged", "open"], over: ["merged", "closed"]}[which]

    links =
      for {state, n} <- Enum.with_index(states, 1) do
        %{
          "host" => "github.com",
          "repository" => "acme/api",
          "number" => n,
          "source" => "manual",
          "snapshot" => %{"state" => state}
        }
      end

    commit(thread, "thread", thread, %{"pullRequests" => links})
  end

  def work(thread, on?) do
    status = if on?, do: "running", else: "completed"
    commit(thread, "run", "r-#{thread}", %{"id" => "r-#{thread}", "status" => status})
  end

  def delete(thread),
    do: commit(thread, "thread", thread, %{"deletedAt" => "2026-01-01T00:00:00.000Z"})

  def rule(on?) do
    {settings, version} = HalC2.Settings.get()
    storage = Map.put(settings["storageCleanup"] || %{}, "threadDirectoriesOnMerge", on?)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "storageCleanup", storage), version)
    :ok
  end

  def restart_store, do: HalC2.Prop.restart_service(HalC2.Store)

  # `{the places the list said will go, what is there and registered after, whether what
  # was moved away still has its file}`.
  def sweep(late) do
    deadline = System.monotonic_time(:millisecond) + 60_000

    listed =
      for record <- Directories.all(),
          {_, nil} <- [Directories.judge(record, deadline)],
          do: slot(record)

    Process.put(:late, late)

    :ok =
      :telemetry.attach(__MODULE__, @event, fn _, _, record, _ -> comes(slot(record)) end, nil)

    try do
      Directories.sweep()
    after
      :telemetry.detach(__MODULE__)
    end

    disk = Map.new(@slots, &{&1, kind(at(&1))})
    registered = Map.new(Directories.all(), &{slot(&1), &1.thread_id})

    moved = for n <- 1..Process.get(:moved)//1, do: at("moved-#{n}")
    intact = Enum.all?(moved, &(kind(&1) == :link or File.exists?(Path.join(&1, "file"))))
    {listed, {disk, registered}, intact}
  end

  # In the sweep, the change `comes?/3` says comes now.
  defp comes(slot) do
    case Process.get(:late) do
      nil ->
        :ok

      {:unregister, [_, ^slot]} ->
        :ok

      {:swap, [place, how]} = late ->
        there = kind(at(place))
        if there != nil and {there, how} != {:link, :link}, do: come(late)

      late ->
        come(late)
    end
  end

  defp come({call, args}) do
    Process.delete(:late)
    apply(__MODULE__, call, args)
  end

  defp slot(record), do: Path.relative_to(record.path, Process.get(:outside))

  defp kind(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> :dir
      {:ok, %{type: :symlink}} -> :link
      {:error, _} -> nil
    end
  end

  # The flushed row is the receipt that the sidebar has it.
  defp commit(id, kind, entity, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{kind, entity, %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell(id)
    GenServer.call(HalC2.Shell, :sync)
  end
end

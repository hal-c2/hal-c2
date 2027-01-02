defmodule HalC2.ThreadMove do
  @moduledoc """
  Moves a thread to another member of the cluster. The thread keeps its id; the
  machine it left keeps only a forwarding record (`movedTo` on its thread entity), so
  links and forks that name it still find it (`locate/1`).

  `move/3` runs on the thread's MC. It refuses a thread that is running, waiting for
  an answer, already moving, waiting for a task it delegated (`told/2`), or a subagent
  whose caller is on this machine (`untracked/2`), asks the destination whether it can
  take it (`fit/1`: the agent, the project, the space), and returns what does not come along for the
  user to confirm. The thread is then marked `moving` and read-only, sent as a
  `HalC2.ThreadArchive`, and the destination stages it before importing it
  (`accept/3`). The files it carries (the agent's session, the git bundles, the
  attachments) go from disk to disk a chunk at a time (`read/3`), so neither machine
  holds a large thread in memory. Only once the destination has it does the source let
  go.

  A move that breaks off must not leave the thread on both machines, and the call the
  source waits on can end (a lost connection, a timeout) while the destination works
  on. So the destination asks before it imports (`taking/2`), and the source answers
  yes only while the thread is still in that move. A move that breaks off before that
  clears `moving` and leaves the thread where it was: the destination is refused when
  it asks. One that breaks off after it stays `moving` until the destination says
  whether that move arrived (`arrived?/2`). Not whether it holds the thread: it may
  have moved it on, or be moving it back here.

  This process settles those, and moves a restart cut off: at boot, when a destination
  comes back, and again while a destination is still taking a thread, a thread marked
  `moving` becomes a forwarding record if its move arrived, and is released if it did
  not. At boot it also discards copies this MC was receiving when it stopped.
  The settling asks other machines, so it runs in a task, one at a time; what is asked
  meanwhile runs right after, together.

  Results are `{:ok, %{"status" => ...}}`: `"moved"`, `"confirm"` (call again with
  `confirmed: true`) or `"choose_project"` (call again with `project:`), or
  `{:error, %{"code", "message"}}`.
  """

  use GenServer

  require Logger

  alias HalC2.{Orchestration, Patch, Shell, StreamState, Streams, ThreadArchive}
  alias HalC2.Orchestration.SideChat

  @offers __MODULE__.Offers
  @active ~w(preparing starting running waiting)
  @names %{"codex" => "Codex", "claudeAgent" => "Claude", "pi" => "Pi"}
  # Free space a move leaves on the destination, beyond the thread itself.
  @reserve 256 * 1024 * 1024
  @timeout 600_000
  # How much of a carried file crosses the cluster connection at a time.
  @chunk 512 * 1024
  # Bytes a second: the slowest connection a move is still waited on over.
  @slowest 128 * 1024
  # How long until a destination still taking a thread is asked again whether it has it.
  @again 2_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # --- source --------------------------------------------------------------------

  @doc """
  Moves the thread `ref` (id or title) to the machine `to` (its environment id, or its
  label when no other machine has the same one). `opts`: `project:` the destination project (id or title), `confirmed:` true
  once the user accepted what does not come along.
  """
  def move(ref, to, opts \\ []) do
    with {:ok, id} <- thread_id(ref),
         thread = thread(id),
         :ok <- movable(state(id), thread),
         :ok <- untracked(thread, reports_to(thread)),
         :ok <- told_here(id, thread),
         {:ok, dest} <- destination(to, thread),
         :ok <- online(dest, thread),
         # What a rewind left to record stays on this machine.
         :ok <- HalC2.Orchestration.Rollback.finish_left(id),
         :ok <- save_terminals(id),
         have = has(dest, thread, opts[:project]),
         {:ok, archive} <- build(id, have: have) do
      try do
        with {:ok, %{"project" => _} = fit} <-
               ask(dest, :fit, [request(archive, opts[:project])], thread),
             notes = fit["notes"] ++ source_notes(id, thread, archive, dest),
             :ok <- confirmed(notes, opts[:confirmed] == true),
             {:ok, archive, moving} <- begin(id, dest, archive, have) do
          try do
            transfer(id, dest, archive, moving, fit, notes)
          after
            GenServer.cast(__MODULE__, {:done, id, moving["id"]})
          end
        end
      after
        ThreadArchive.discard(archive)
      end
    end
  end

  @doc """
  Moves the thread `ref` once its running turn ends, as `move/3` with `confirmed:
  true`: an agent moving its own thread cannot stop its turn to do it. The
  destination, and whether the thread waits for a task it delegated, are checked now
  and again when the move runs; a move that is then refused, or that does not finish, is
  logged, and the thread says why it is still here (`not_moved/2`). Returns `{:ok, %{"status" => "scheduled", ...}}`.
  """
  def after_turn(ref, to, opts \\ []) do
    with {:ok, id} <- thread_id(ref),
         thread = thread(id),
         :ok <- movable(state(id), thread, true),
         :ok <- untracked(thread, reports_to(thread)),
         :ok <- told_here(id, thread),
         {:ok, dest} <- destination(to, thread),
         :ok <- online(dest, thread) do
      opts = Keyword.put(opts, :label, dest.label)
      :ok = GenServer.call(__MODULE__, {:after_turn, id, to, opts})

      {:ok,
       %{
         "status" => "scheduled",
         "threadId" => id,
         "machine" => dest.label,
         "environmentId" => dest.environment,
         "message" => "#{thread["title"]} moves to #{dest.label} when this turn ends."
       }}
    end
  end

  @doc """
  The machines the thread `ref` could move to: `%{"machine", "environmentId",
  "online", "projects"}`, each project as `%{"id", "title", "workspaceRoot",
  "sameRepository"}` (only for a machine that is online).
  """
  def destinations(ref) do
    with {:ok, id} <- thread_id(ref),
         {:ok, meta} <- describe(thread(id)) do
      online = Node.list()

      {:ok,
       for {mc, descriptor} <- Enum.sort_by(Shell.environments(), &elem(&1, 1)["label"]),
           mc != node() do
         up = mc in online

         %{
           "machine" => descriptor["label"],
           "environmentId" => descriptor["environmentId"],
           "online" => up,
           "projects" => if(up, do: remote(mc, :projects, [meta]) |> ok_or([]), else: [])
         }
       end}
    end
  end

  @doc """
  Where a thread lives now, following forwarding records: `{:ok, %{"mc",
  "environmentId", "machine"}}`, or `{:error, message}` when it was deleted or is
  not known.
  """
  def locate(id) do
    rows = for {{mc, _id}, {"thread", row}} <- Shell.query(kind: "thread", id: id), do: {mc, row}
    # Late in a move both ends list it: the one it is going to holds it by then.
    live = Enum.filter(rows, fn {_mc, row} -> row["movedTo"] == nil end)

    case Enum.find(live, List.first(live), fn {_mc, row} -> row["moving"] == nil end) do
      {_mc, %{"deletedAt" => deleted, "title" => title}} when deleted != nil ->
        {:error, "#{title} was deleted."}

      {mc, _row} ->
        {:ok, where(mc)}

      nil ->
        follow(id, rows)
    end
  end

  # Only forwarding records are known here: ask where the last one points.
  defp follow(id, [_ | _] = rows) do
    {_, row} = Enum.max_by(rows, fn {_, row} -> row["movedTo"]["at"] || "" end)
    mc = String.to_atom(row["movedTo"]["mc"])

    case row_on(mc, id) do
      {:ok, {"thread", %{"deletedAt" => deleted}}} when deleted != nil ->
        {:error, "#{row["title"]} was deleted on #{row["movedTo"]["label"]}."}

      {:ok, {"thread", held}}
      when not is_map_key(held, "movedTo") or :erlang.map_get("movedTo", held) == nil ->
        {:ok, where(mc)}

      {:ok, _} ->
        {:error, "#{row["title"]} is not on #{row["movedTo"]["label"]} any more."}

      :unreachable ->
        {:ok, where(mc) |> Map.put("online", false)}
    end
  end

  defp follow(id, []), do: {:error, "There is no thread #{id} in the cluster."}

  defp row_on(mc, id) do
    {:ok, :erpc.call(mc, Shell, :row, [mc, id], 30_000)}
  catch
    _, _ -> :unreachable
  end

  defp where(mc) do
    descriptor = Enum.find_value(Shell.environments(), %{}, fn {n, d} -> if n == mc, do: d end)

    %{
      "mc" => Atom.to_string(mc),
      "environmentId" => descriptor["environmentId"],
      "machine" => descriptor["label"]
    }
  end

  defp thread_id(ref) do
    case ThreadArchive.find_thread(ref) do
      {:ok, id} -> {:ok, id}
      {:error, message} -> error(:invalid_request, message)
    end
  end

  # A machine is named by what only it has (its environment id or MC name), or by its
  # label, which the user gave it and another machine may share.
  defp destination(to, thread) do
    environments = Shell.environments()

    named =
      case Enum.filter(environments, fn {mc, d} ->
             to in [d["environmentId"], Atom.to_string(mc)]
           end) do
        [] -> Enum.filter(environments, fn {_, d} -> d["label"] == to end)
        named -> named
      end

    case named do
      [] ->
        error(:invalid_request, "There is no machine #{to} in the cluster.")

      [{mc, descriptor}] when mc == node() ->
        error(:invalid_request, "#{thread["title"]} is already on #{descriptor["label"]}.")

      [{mc, descriptor}] ->
        {:ok, %{mc: mc, label: descriptor["label"], environment: descriptor["environmentId"]}}

      several ->
        ids = Enum.map_join(several, ", ", fn {_, d} -> d["environmentId"] end)

        error(
          :invalid_request,
          "Several machines are called #{to}. Name the one meant by its environment id: #{ids}."
        )
    end
  end

  # A plugin that declared its threads stay (`ThreadArchive.stays/1`) refuses for good,
  # whatever the thread is doing.
  defp movable(state, thread, after_turn \\ false) do
    case ThreadArchive.stays(thread) do
      :ok -> movable_now(state, thread, after_turn)
      {:error, message} -> error(:thread_not_movable, message)
    end
  end

  # `after_turn`: the thread's own agent asked, so its running turn is expected.
  defp movable_now(state, thread, after_turn) do
    title = thread["title"]
    runs = StreamState.list(state, "run")
    requests = StreamState.list(state, "runtime-request")

    cond do
      moved = thread["movedTo"] ->
        error(:thread_not_movable, "#{title} has already moved to #{moved["label"]}.")

      moving = thread["moving"] ->
        error(:thread_not_movable, "#{title} is already moving to #{moving["label"]}.")

      thread["deletedAt"] ->
        error(:thread_not_movable, "#{title} was deleted.")

      # What the plugin keeps of its thread (and the tools it gives the thread's agent)
      # stays on this machine; once the plugin stops, the thread is an ordinary one.
      (owner = thread["plugin"]["id"]) && HalC2.Plugins.running?(owner) ->
        error(
          :thread_not_movable,
          "#{title} was started by #{owner} and stays on this machine while #{owner} runs."
        )

      # A side chat works in its parent's checkout and is listed only there: neither can
      # go without the other, and a move takes one thread.
      SideChat.side_chat?(thread) ->
        error(
          :thread_not_movable,
          "#{title} is a side chat and stays with its thread. Bring its answer back before moving that thread."
        )

      SideChat.of(thread["id"]) != [] ->
        error(
          :thread_not_movable,
          "#{title} has side chats, which would stay on this machine. Bring back what you need from them and delete them before moving it."
        )

      after_turn ->
        :ok

      Enum.any?(requests, &(&1["status"] == "pending")) ->
        error(
          :thread_not_movable,
          "#{title} is waiting for an answer. Answer or stop #{title} before moving it."
        )

      Enum.any?(runs, &(&1["status"] in @active)) ->
        error(
          :thread_not_movable,
          "#{title} is running. Stop it or wait for it to finish before moving it."
        )

      true ->
        :ok
    end
  end

  # A subagent's end is told in its caller's stream by the machine both are on, whether it
  # still works, waits for its usage limit to reset, or is given a follow-up later
  # (hal-c2#3160): on another machine its caller would hear of none of it. Nor does its
  # caller keep it for good: once that thread moved, the subagent can follow it.
  defp untracked(_thread, nil), do: :ok

  defp untracked(thread, caller) do
    error(
      :thread_not_movable,
      "#{thread["title"]} is a subagent of #{caller["title"]}, which hears its results only while both are on the same machine. Move #{caller["title"]} first, then #{thread["title"]} to the same machine."
    )
  end

  defp reports_to(thread), do: Orchestration.Delegation.reports_to(thread)

  # `told/2`, once the tasks nothing else ends have ended: those of a Stop that is still
  # cancelling them ("stop it and move it" is one step to the user), and those whose
  # child is gone.
  defp told_here(id, thread) do
    :ok = Orchestration.Delegation.end_lost(id)
    told(state(id), thread)
  end

  # A task the thread delegated ends in this machine's stream of the thread, so its
  # result reaches the thread only here (hal-c2#3758): the thread stays until every one
  # has ended and it was told of each, in a run or in a message its queue takes along.
  # A task that waits for its usage limit, or to be continued again, has not ended.
  defp told(state, thread) do
    title = thread["title"]

    case Orchestration.Delegation.owed_tasks(state) do
      {[], []} ->
        :ok

      {[], untold} ->
        {results, have} =
          if match?([_], untold), do: {"result", "has"}, else: {"results", "have"}

        error(
          :thread_not_movable,
          "#{title} has not heard the #{results} of #{tasks(untold)} it delegated yet. Move #{title} once the #{results} #{have} arrived."
        )

      {open, _} ->
        them = if match?([_], open), do: "it", else: "them"

        error(
          :thread_not_movable,
          "#{title} waits for #{tasks(open)} it delegated. Stop #{them} or wait for #{them} before moving #{title}."
        )
    end
  end

  defp tasks([task]), do: "the task #{task_title(task)}"
  defp tasks([one, other]), do: "the tasks #{task_title(one)} and #{task_title(other)}"
  defp tasks([one | more]), do: "the task #{task_title(one)} and #{length(more)} more"

  defp task_title(task), do: ~s("#{task["title"] || "Delegated task"}")

  defp online(dest, thread) do
    if dest.mc in Node.list(),
      do: :ok,
      else: error(:mc_unavailable, "#{dest.label} is offline. #{thread["title"]} was not moved.")
  end

  defp build(id, opts) do
    case ThreadArchive.build(id, opts) do
      {:ok, archive} -> {:ok, archive}
      {:error, message} -> error(:thread_not_movable, message)
    end
  end

  defp describe(thread) do
    case ThreadArchive.describe(thread) do
      {:ok, meta} -> {:ok, meta}
      {:error, message} -> error(:thread_not_movable, message)
    end
  end

  # The commits the destination's checkout for the thread has, which a move leaves out.
  defp has(dest, thread, project) do
    with {:ok, meta} <- ThreadArchive.describe(thread),
         have when is_list(have) <-
           remote(dest.mc, :have, [%{"thread" => meta, "project" => project}]) do
      have
    else
      _ -> []
    end
  end

  defp meta(archive), do: archive["thread"]

  # What the destination needs to decide whether it can take the thread.
  defp request(archive, project) do
    %{
      "thread" => meta(archive),
      "instanceId" => meta(archive)["instanceId"],
      "size" =>
        :erlang.external_size(archive) +
          Enum.sum(for file <- ThreadArchive.files(archive), do: file["size"] || 0),
      "checkpoints" => archive["checkpoints"] != nil,
      "project" => project
    }
  end

  # What the source knows does not come along.
  defp source_notes(id, thread, archive, dest) do
    title = thread["title"]
    state = state(id)

    terminals =
      for terminal <- running_terminals(id),
          do:
            "The terminal #{terminal} of #{title} is running on #{ThreadArchive.label()}; it will be closed. Its scrollback goes with #{title}."

    changes =
      with nil <- thread["worktreePath"],
           root when is_binary(root) <- archive["thread"]["projectRoot"],
           scope = HalC2.Workspace.git_scope(root).all,
           {:ok, status} <- HalC2.Git.ok(root, ~w(status --porcelain -z --no-renames --) ++ scope),
           [_ | _] <- HalC2.Vcs.Submodules.changes(root, status) do
        [
          "The uncommitted changes in #{archive["thread"]["projectTitle"] || "the project"} stay on #{ThreadArchive.label()}; the checkout on #{dest.label} is left as it was."
        ]
      else
        _ -> []
      end

    # Why the agent's own session stays behind, then what the thread gets instead.
    refused = List.wrap(archive["sessionNote"])

    handoff =
      if archive["session"] == nil and StreamState.list(state, "provider-thread") != [],
        do: [
          "#{provider_name(archive["thread"]["instanceId"])} on #{dest.label} will get a summary of the conversation instead of continuing its own session."
        ],
        else: []

    changes ++ terminals ++ refused ++ handoff
  end

  defp confirmed([], _), do: :ok
  defp confirmed(_notes, true), do: :ok

  defp confirmed(notes, false),
    do:
      {:ok,
       %{
         "status" => "confirm",
         "message" => "Moving leaves some things behind. Confirm to move.",
         "notes" => notes
       }}

  # Marks the thread moving, unless something changed it since it was checked; the
  # archive is rebuilt when the thread changed since it was built. `moving["id"]` names
  # this move: a destination still working on an earlier one is told apart by it.
  #
  # No result of a delegated task is lost in between. A task's start, its end and whether
  # the thread was told are commits to the thread's own stream (`Delegation.owed_tasks/1`),
  # and so is the mark, so each comes before the mark or after it. One that came before is
  # in the state the mark is decided on: a task that goes on, or a result not told, refuses
  # the move, and an end that was told changed the thread, so the archive is rebuilt with
  # it. After the mark there is no task left to end, and none starts: `Delegation` records
  # none for a thread that is moving.
  defp begin(id, dest, archive, have) do
    at = Orchestration.Entities.now()
    move = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    # The process moving the thread may die anywhere from here (its client went away);
    # this process then settles the move at once rather than leave the thread read-only
    # until the destination comes back. Watched before the thread is marked, so a settle
    # that finds the move finds its mover too (`mover?/1`).
    watch(id, move)
    hook(:marking, id)
    # Read first: the thread's stream does not wait on its caller's. A caller has its task
    # from before the subagent's thread is there, so none starts to wait for it meanwhile.
    caller = reports_to(thread(id))

    marked =
      Streams.transact(id, :thread, fn state ->
        thread = StreamState.get(state, "thread")[id]

        with :ok <- movable(state, thread),
             :ok <- untracked(thread, caller),
             :ok <- told(state, thread) do
          moving = %{
            "id" => move,
            "label" => dest.label,
            "environmentId" => dest.environment,
            "mc" => Atom.to_string(dest.mc),
            "at" => at
          }

          {[Orchestration.upsert(state, "thread", id, &Map.put(&1, "moving", moving))],
           {:ok, state.seq == archive["seq"], moving}}
        else
          error -> {[], error}
        end
      end)

    case marked do
      {:ok, unchanged?, moving} ->
        Streams.flush_shell(id)

        with {:ok, archive} <-
               if(unchanged?,
                 do: {:ok, archive},
                 else: with_release(id, move, fn -> build(id, have: have) end)
               ),
             do: {:ok, archive, moving}

      error ->
        GenServer.cast(__MODULE__, {:done, id, move})
        error
    end
  end

  defp watch(id, move) do
    GenServer.call(__MODULE__, {:watch, self(), id, move})
  catch
    # Restarting: the moves it finds marked it settles as cut off.
    :exit, _ -> :ok
  end

  # Whether the process moving the thread in the move `move` lives: the move is not cut
  # off, and settles once it ends (`{:done, ...}`, or its mover dying).
  defp mover?(move) do
    GenServer.call(__MODULE__, {:mover?, move})
  catch
    :exit, _ -> false
  end

  # How long the destination gets to take a thread: the time its files take over a slow
  # connection on top of what any move gets, so a large thread that is still arriving
  # is not cut off. A destination that goes offline ends the wait at once.
  defp patience(archive, data) do
    files = for file <- ThreadArchive.files(archive), do: file["size"] || 0
    @timeout + div((byte_size(data) + Enum.sum(files)) * 1000, @slowest)
  end

  # `archive` may be one `begin/4` built again, so its files are discarded here too.
  defp transfer(id, dest, archive, moving, fit, notes) do
    data = ThreadArchive.encode(archive)
    title = archive["thread"]["title"]
    hook(:sending, id)
    offer(archive, moving["id"])

    result =
      try do
        :erpc.call(
          dest.mc,
          __MODULE__,
          :accept,
          [data, node(), [project: fit["project"], move: moving["id"]]],
          patience(archive, data)
        )
      catch
        kind, reason -> {:broken, {kind, reason}}
      after
        unoffer(archive, moving["id"])
        ThreadArchive.discard(archive)
      end

    case result do
      {:ok, imported} ->
        hook(:accepted, id)
        let_go(id, moving["id"], dest, imported)
        carried = imported[:session] == true

        {:ok,
         %{
           "status" => "moved",
           "threadId" => id,
           "machine" => dest.label,
           "environmentId" => dest.environment,
           "projectId" => imported[:project],
           "sessionCarried" => carried,
           "message" => moved_message(title, dest.label, carried, archive),
           "notes" => Enum.uniq(notes ++ (imported[:notes] || []))
         }}

      {:error, message} ->
        release_own(id, moving["id"])
        error(:thread_not_movable, message)

      {:broken, reason} ->
        Logger.warning("move of #{id} to #{dest.mc} broke off: #{inspect(reason)}")

        # The call ending does not stop the destination: it is refused from here on if
        # it had not asked to take the thread yet, and has the last word if it had.
        release(id, moving)

        if thread(id)["moving"] do
          error(
            :mc_unavailable,
            cut_off(title, dest.label)
          )
        else
          error(
            :mc_unavailable,
            unfinished(title, dest.label)
          )
        end
    end
  end

  defp cut_off(title, label),
    do:
      "The move of #{title} to #{label} was cut off while #{label} was taking it. #{title} stays read-only until #{label} says whether it has it."

  defp unfinished(title, label),
    do:
      "The move of #{title} to #{label} did not finish. #{title} is still on #{ThreadArchive.label()} and can be moved again."

  defp moved_message(title, label, true, _archive),
    do: "#{title} moved to #{label}. The agent continues its own session there."

  defp moved_message(title, label, false, archive) do
    if "provider-thread" in ThreadArchive.kinds(archive),
      do: "#{title} moved to #{label}. The agent there will get a summary of the conversation.",
      else: "#{title} moved to #{label}."
  end

  # The move `move` arrived: this MC keeps only the forwarding record. Its provider
  # processes stop, and its terminals close (their scrollback travelled). Only while
  # the thread is still in that move here: the mover and a settle may both get here,
  # and by the second the thread may have moved back. One lets go at a time, from the
  # check to the forwarding record, or the other's check could pass before the thread
  # moved back and stop the session of the thread that came back. Returns false when
  # another was letting go: that one finishes it.
  defp let_go(id, move, dest, imported) do
    :global.trans(letting_go_lock(id), fn -> let_go!(id, move, dest, imported) end, [node()], 0) !=
      :aborted
  end

  defp let_go!(id, move, dest, imported) do
    if thread(id)["moving"]["id"] == move do
      hook(:letting_go, id)
      Orchestration.release_session(id)
    end

    at = Orchestration.Entities.now()

    moved = %{
      "label" => dest.label,
      "environmentId" => dest.environment,
      "mc" => Atom.to_string(dest.mc),
      "projectId" => imported[:project],
      "at" => at
    }

    drop_cold(id, move)

    forwarded =
      Streams.transact(id, :thread, fn state ->
        if StreamState.get(state, "thread")[id]["moving"]["id"] == move,
          do: forward(state, id, moved),
          else: {[], false}
      end)

    if forwarded, do: HalC2.WorktreeSetup.superseded(id)

    if forwarded and Process.whereis(HalC2.Terminal.Registry),
      do: HalC2.Terminal.close(%{"threadId" => id, "deleteHistory" => true})

    # Its devices stay on this machine, for other threads to use.
    if forwarded, do: HalC2.Streams.Tasks.start(fn -> HalC2.Devices.release_thread(id) end)

    Streams.flush_shell(id)
    # A page that asked this thread to work cannot follow it there.
    if forwarded, do: HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(id) end)
  end

  defp letting_go_lock(id), do: {{__MODULE__, :letting_go, id}, self()}

  # The older runs' entities are deleted before the forwarding record, a page per
  # commit, so no one commit brings the whole cold part of a long thread back to
  # memory. Only while the thread is still in the move: a let-go cut short leaves the
  # rest to the next (`settle/1`), and one that came back here meanwhile keeps all.
  defp drop_cold(id, move, cursor \\ nil) do
    next =
      Streams.transact(id, :thread, fn state ->
        with true <- StreamState.get(state, "thread")[id]["moving"]["id"] == move,
             {[_ | _] = keys, next} <- StreamState.cold_keys(state, cursor) do
          {for({kind, eid} <- keys, do: {kind, eid, Patch.delete()}), next}
        else
          _ -> {[], :done}
        end
      end)

    if next != :done, do: drop_cold(id, move, next)
  end

  defp forward(state, id, moved) do
    at = moved["at"]

    others =
      for {kind, eid, _} <- StreamState.rows(state),
          {kind, eid} != {"thread", id},
          do: {kind, eid, Patch.delete()}

    # The agent sessions the thread ran here stay in the providers' homes; they are
    # the thread's, so an import of this machine's history skips them.
    sessions =
      for pt <- StreamState.list(state, "provider-thread"),
          %{"driver" => driver, "nativeId" => native} <- [pt["nativeThreadRef"]],
          is_binary(native),
          do: "#{driver}:#{native}"

    moved = if sessions == [], do: moved, else: Map.put(moved, "sessions", sessions)

    forward =
      Orchestration.upsert(state, "thread", id, fn thread ->
        thread
        |> Map.drop(["moving", "arrived"])
        |> HalC2.RunUse.dropped()
        |> Map.merge(%{"movedTo" => moved, "worktreePath" => nil, "updatedAt" => at})
      end)

    {Enum.reject([forward | others], &is_nil/1), true}
  end

  # Clears `moving` if it is still the move `move`: a mover that comes back after a
  # later move began must not call that one off.
  defp release_own(id, move) do
    release(id, &match?(%{"id" => ^move}, &1))
    :ok
  end

  # Clears `moving`, and says whether it did. Given the move as it was last seen
  # (`moving`), only if it still is that: not once the destination was told to take it.
  defp release(id, seen) when is_map(seen), do: release(id, &(&1 == seen))

  defp release(id, seen?) do
    released =
      Streams.transact(id, :thread, fn state ->
        case StreamState.get(state, "thread")[id] do
          %{"moving" => moving} ->
            if seen?.(moving),
              do: {[Orchestration.upsert(state, "thread", id, &Map.delete(&1, "moving"))], true},
              else: {[], false}

          _ ->
            {[], false}
        end
      end)

    Streams.flush_shell(id)
    # What it ended while it was moving, it did not report on: a page was waiting to see.
    if released, do: HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(id) end)

    if released, do: tell_results(id)
    released
  end

  # A moving thread takes no result of a task it delegated and starts nothing its queue
  # holds (a result told as its turn ended is there): it does once it is not moving any
  # more, here or where it arrived.
  defp tell_results(id) do
    if Application.get_env(:hal_c2, :auto_actions, true),
      do:
        HalC2.Streams.Tasks.start(fn ->
          Orchestration.Delegation.flush_pending(id)
          Orchestration.start_next(id)
        end)
  end

  @doc """
  The destination of the move `move` of the thread `id` asks to take it, having staged
  its files: `:ok` while the thread is still in that move here, which then waits for
  the destination's word (`arrived?/2`); `:gone` once the move was called off.
  """
  def taking(id, move) do
    Streams.transact(id, :thread, fn state ->
      case StreamState.get(state, "thread")[id] do
        %{"moving" => %{"id" => ^move}} ->
          {[Orchestration.upsert(state, "thread", id, &put_in(&1, ["moving", "taking"], true))],
           :ok}

        _ ->
          {[], :gone}
      end
    end)
  end

  defp with_release(id, move, fun) do
    case fun.() do
      {:ok, _} = ok ->
        ok

      error ->
        release_own(id, move)
        error
    end
  end

  # Running terminals' scrollback travels as it is now.
  defp save_terminals(id) do
    if Process.whereis(HalC2.Terminal.Registry), do: HalC2.Terminal.save(id)
    :ok
  end

  defp running_terminals(id) do
    if Process.whereis(HalC2.Terminal.Registry),
      do: HalC2.Terminal.running(id),
      else: []
  end

  # --- destination ---------------------------------------------------------------

  @doc """
  Whether this MC can take a thread (`request/2` on the source): its agent is
  here, a project is chosen and its folder exists, and there is room. Returns
  `{:ok, %{"project", "notes"}}`, a `"choose_project"` result, or an error.
  """
  def fit(%{"thread" => meta} = request) do
    # The agents are the plugin host's, whose table a restart leaves empty until
    # its scan re-registers them: wait behind that scan (`HalC2.Plugins.installed/0`
    # queues behind it), or an agent that is here reads as missing.
    _ = HalC2.Plugins.installed()
    here = ThreadArchive.label()
    title = meta["title"]

    with :ok <- has_agent(request["instanceId"], here, title),
         {:ok, project} <- pick_project(request, here, title),
         :ok <- folder(project, here, title),
         :ok <- room(request["size"], here, title) do
      same = ThreadArchive.same_repository([project], %{"thread" => meta}) != []

      notes =
        if request["checkpoints"] and not same,
          do: [ThreadArchive.checkpoints_note(meta, project, :different)],
          else: []

      {:ok, %{"project" => project["id"], "notes" => notes}}
    else
      {:choose, result} -> result
      error -> error
    end
  end

  @doc """
  The commits at the branches of the checkout a thread would move into here. A move
  carries the thread's commits without what these reach, which this MC has.
  """
  def have(%{"thread" => meta} = request) do
    refs =
      ~w[for-each-ref --sort=-committerdate --count=1000 --format=%(objectname)] ++
        ~w[refs/heads refs/remotes]

    with {:ok, project} <- pick_project(request, ThreadArchive.label(), meta["title"]),
         [_] <- ThreadArchive.same_repository([project], %{"thread" => meta}),
         {:ok, out} <- HalC2.Git.ok(project["workspaceRoot"], refs) do
      out |> String.split("\n", trim: true) |> Enum.uniq()
    else
      _ -> []
    end
  end

  @doc "This MC's projects, and which are checkouts of the thread's repository."
  def projects(meta) do
    same = MapSet.new(ThreadArchive.same_repository(%{"thread" => meta}), & &1["id"])

    {:ok,
     for project <- ThreadArchive.local_projects(),
         File.dir?(project["workspaceRoot"] || "") do
       %{
         "id" => project["id"],
         "title" => project["title"],
         "workspaceRoot" => project["workspaceRoot"],
         "sameRepository" => MapSet.member?(same, project["id"])
       }
     end}
  end

  @doc """
  Receives a thread (its archive's JSON) from the member `from` in the move
  `opts[:move]`: stages the files it carries under this MC's data, asks `from` whether
  the move still stands (`taking/2`), then imports it into `opts[:project]`. `from` may
  have stopped waiting by then, so its answer is what decides.
  """
  def accept(data, from, opts) do
    # The move id names the staging directory and is deleted afterwards: only
    # the generated shape (url-safe base64, no separators) may reach the disk.
    if is_binary(opts[:move]) and Regex.match?(~r/^[A-Za-z0-9_-]+$/, opts[:move]) do
      accept_staged(data, from, opts)
    else
      {:error, "the move name is not one this MC could have been given"}
    end
  end

  defp accept_staged(data, from, opts) do
    {:ok, %{"thread" => %{"id" => id, "title" => title}} = archive} = JSON.decode(data)
    # A move's own directory: an earlier move of the thread may still be staging.
    staged = Path.join(incoming(), opts[:move])
    File.mkdir_p!(staged)

    try do
      archive = ThreadArchive.map_files(archive, &pull(&1, from, staged))
      hook(:staged, id)

      # Held from asking until the thread is here or not, so `arrived?/2` never
      # answers in between.
      :global.trans(taking_lock(id), fn -> take(archive, from, opts, id, title) end, [node()])
    after
      # Only ever a directory under `incoming/`, whatever named it.
      if HalC2.Workspace.within?(incoming(), staged), do: File.rm_rf(staged)
    end
  end

  defp take(archive, from, opts, id, title) do
    case remote(from, :taking, [id, opts[:move]]) do
      :ok ->
        hook(:taking, id)

        imported =
          ThreadArchive.import_archive(archive,
            project: opts[:project],
            from: Atom.to_string(from),
            move: opts[:move]
          )

        with {:ok, _} <- imported, do: arrived(id)
        imported

      _ ->
        {:error, "The move of #{title} was called off. #{title} was not moved."}
    end
  end

  # An MC from before `told/2` lets a thread leave while its tasks go on.
  defp arrived(id) do
    HalC2.Streams.Tasks.start(fn ->
      Orchestration.Delegation.end_lost(id, true)
      tell_results(id)
    end)
  end

  defp taking_lock(id), do: {{__MODULE__, id}, self()}

  # Copies a carried file from where it is on `from` into `dir`.
  defp pull(%{"path" => path, "size" => size} = file, from, dir) do
    staged = Path.join(dir, Integer.to_string(System.unique_integer([:positive])))

    File.open!(staged, [:write, :raw, :binary], fn out ->
      for offset <- Range.new(0, size - 1, @chunk) do
        length = min(@chunk, size - offset)
        {:ok, bytes} = :erpc.call(from, __MODULE__, :read, [path, offset, length], 60_000)
        :ok = :file.write(out, bytes)
      end
    end)

    file |> Map.delete("temporary") |> Map.put("path", staged)
  end

  defp pull(file, _from, _dir), do: file

  # What a destination may ask `read/3` for while `move` is in flight is exactly
  # what its archive carries from disk: a cluster member must not turn a move
  # into a read of any file on this machine (#1039). The mover registers them, so
  # they end with it however it ends, and outlive a restart of this process.
  defp offer(archive, move) do
    for %{"path" => path} <- ThreadArchive.files(archive),
        do: {:ok, _} = Registry.register(@offers, path, move)

    :ok
  end

  defp unoffer(archive, move) do
    for %{"path" => path} <- ThreadArchive.files(archive),
        do: Registry.unregister_match(@offers, path, move)

    :ok
  end

  # A mover that died is offering nothing, though the registry may not have dropped
  # its entries yet.
  defp offered?(path),
    do: Enum.any?(Registry.lookup(@offers, path), fn {mover, _} -> Process.alive?(mover) end)

  @doc """
  A chunk of a file a thread leaving this MC carries; its destination asks for it.
  Only a file a move in flight offered (`offer/2`) may be read; anything else is
  refused.
  """
  def read(path, offset, bytes) do
    if offered?(path) do
      File.open!(path, [:read, :raw, :binary], &:file.pread(&1, offset, bytes))
    else
      raise ArgumentError, "no move in flight carries #{inspect(path)}"
    end
  end

  @doc """
  Whether the move `move` brought the thread `id` here, for the MC it left: true even
  once the thread moved on or was deleted, `:arriving` while a move is bringing it here.
  """
  def arrived?(id, move) do
    hook(:arrived, id)

    case :global.trans(taking_lock(id), fn -> imported?(id, move) end, [node()], 0) do
      :aborted -> :arriving
      imported -> imported
    end
  end

  defp imported?(id, move), do: move in Map.values(ThreadArchive.local_thread(id)["moves"] || %{})

  @doc "Whether this MC can run the agent `instance`: `:ok`, `:missing` or `:signed_out`."
  def agent(instance) do
    entry = Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == instance))

    cond do
      entry == nil or entry["installed"] == false or entry["availability"] == "unavailable" ->
        :missing

      get_in(entry, ["auth", "status"]) == "unauthenticated" ->
        :signed_out

      true ->
        :ok
    end
  end

  defp has_agent(instance, here, title) do
    case agent(instance) do
      :missing ->
        error(
          :thread_not_movable,
          "#{here} does not have #{provider_name(instance)}. #{title} was not moved."
        )

      :signed_out ->
        error(
          :thread_not_movable,
          "#{provider_name(instance)} is not signed in on #{here}. Sign in there, then move #{title} again."
        )

      :ok ->
        :ok
    end
  end

  defp pick_project(%{"project" => name}, here, title) when is_binary(name) do
    projects = ThreadArchive.local_projects()

    case Enum.find(projects, &(&1["id"] == name)) || Enum.find(projects, &(&1["title"] == name)) do
      nil ->
        error(:invalid_request, "There is no project #{name} on #{here}. #{title} was not moved.")

      project ->
        {:ok, project}
    end
  end

  defp pick_project(%{"thread" => meta}, here, title) do
    projects = ThreadArchive.local_projects()

    case ThreadArchive.same_repository(projects, %{"thread" => meta}) do
      [project] ->
        {:ok, project}

      [] ->
        choose(
          "No project on #{here} is a checkout of the repository of #{title}. Pick a project on #{here} or add one there, then move #{title} again.",
          projects
        )

      several ->
        choose(
          "Several projects on #{here} are checkouts of the repository of #{title} (#{Enum.map_join(several, ", ", & &1["title"])}). Choose which one to move #{title} into.",
          several
        )
    end
  end

  # The user is to choose a project: that is the answer to the move.
  defp choose(message, projects),
    do:
      {:choose,
       {:ok,
        %{
          "status" => "choose_project",
          "message" => message,
          "projects" => for(p <- projects, do: Map.take(p, ~w(id title workspaceRoot)))
        }}}

  defp folder(project, here, title) do
    if File.dir?(project["workspaceRoot"] || ""),
      do: :ok,
      else:
        error(
          :thread_not_movable,
          "The project folder on #{here} no longer exists. #{title} was not moved."
        )
  end

  defp room(size, here, title) do
    reserve = Application.get_env(:hal_c2, :thread_move_reserve, @reserve)

    needed = 2 * (size || 0) + reserve

    case free_bytes(HalC2.Paths.data_dir()) do
      free when is_integer(free) and free < needed ->
        error(
          :thread_not_movable,
          "#{here} does not have enough free space for #{title}. #{title} was not moved."
        )

      _ ->
        :ok
    end
  end

  defp free_bytes(dir) do
    File.mkdir_p(dir)

    with {out, 0} <- HalC2.Executable.cmd("df", ["-Pk", dir], stderr_to_stdout: true),
         [_, line | _] <- String.split(out, "\n", trim: true),
         [_, _, _, avail | _] <- String.split(line),
         {kb, ""} <- Integer.parse(avail) do
      kb * 1024
    else
      _ -> nil
    end
  end

  defp incoming, do: Path.join(HalC2.Paths.data_dir(), "incoming-moves")

  # --- settling cut-off moves ------------------------------------------------------

  @impl true
  def init(_opts) do
    # A settle that crashes must not take this process down with it: restarted, it
    # would settle at once and crash again on whatever broke the last one.
    Process.flag(:trap_exit, true)
    :ok = :net_kernel.monitor_nodes(true)

    # Once an MC: a restart of this process alone must not take the files from under
    # the moves still staging or sending.
    unless :persistent_term.get({__MODULE__, :booted, incoming()}, false) do
      File.rm_rf(incoming())
      ThreadArchive.clear_scratch()
      HalC2.PersistentTerm.put({__MODULE__, :booted, incoming()}, true)
    end

    send(self(), {:settle, :all})

    # The moves after a turn that run (`running`, by the monitor of their process), and
    # those that ended while their thread was still `moving` (`unsaid`, by thread): it is
    # settled whether they arrived, and then they are told (`say/2`).
    {:ok,
     %{
       after_turn: %{},
       running: %{},
       unsaid: %{},
       again: MapSet.new(),
       movers: %{},
       task: nil,
       asked: [],
       queue: nil
     }}
  end

  # The state of a version that did not watch the moves after a turn.
  @impl true
  def code_change(_old, state, _extra), do: {:ok, Map.merge(%{running: %{}, unsaid: %{}}, state)}

  @doc """
  The member `environment_id` was removed from the cluster (`HalC2.Cluster.remove/1`).
  A move to it that was cut off is called off: it will not come back to say whether
  it took the thread, so the thread stays here and can be used again.
  """
  def removed(environment_id), do: GenServer.cast(__MODULE__, {:removed, environment_id})

  @impl true
  def handle_call({:after_turn, id, to, opts}, _from, state) do
    :ok = Streams.watch(id, self())
    send(self(), {:turn_check, id})
    {:reply, :ok, put_in(state, [:after_turn, id], {to, opts})}
  end

  def handle_call({:watch, pid, id, move}, _from, state),
    do: {:reply, :ok, put_in(state, [:movers, Process.monitor(pid)], {id, move})}

  def handle_call({:mover?, move}, _from, state),
    do: {:reply, Enum.any?(state.movers, &match?({_, {_, ^move}}, &1)), state}

  @impl true
  def handle_cast({:removed, environment}, state),
    do: {:noreply, settle_later(state, {:removed, environment})}

  # The transfer of the move ended, however it did: it settles if it was cut off.
  def handle_cast({:done, id, move}, state) do
    movers =
      Map.reject(state.movers, fn {ref, {_id, watched}} ->
        watched == move and Process.demonitor(ref, [:flush])
      end)

    settle_cut_off(id, move, %{state | movers: movers})
  end

  @impl true
  def handle_info({:settle, which}, state), do: {:noreply, settle_later(state, which)}

  def handle_info({:nodeup, mc}, state), do: handle_info({:settle, mc}, state)

  def handle_info({ref, again}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, settled(state, again)}
  end

  # A settle that crashed: what it was asked to settle is asked again later.
  def handle_info({:DOWN, ref, :process, _, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.warning("settling thread moves failed: #{inspect(reason)}")
    {:noreply, settled(state, state.asked)}
  end

  # The process moving a thread died.
  def handle_info({:DOWN, ref, :process, _, _}, %{movers: movers} = state)
      when is_map_key(movers, ref) do
    {{id, move}, movers} = Map.pop(movers, ref)
    settle_cut_off(id, move, %{state | movers: movers})
  end

  # A move after a turn ended: it moved the thread, was refused, or died of anything.
  def handle_info({:DOWN, ref, :process, _, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    {{id, label}, running} = Map.pop(running, ref)
    state = %{state | running: running}
    title = thread(id)["title"]

    case reason do
      {:shutdown, {:move, {:ok, _}}} ->
        {:noreply, state}

      {:shutdown, {:move, {:error, %{"message" => message}}}} ->
        Logger.warning("thread #{id} did not move to #{label} after its turn: #{message}")
        # What is said of a thread still moving is over by the time the thread is told.
        over? = thread(id)["moving"] || message == cut_off(title, label)
        message = if over?, do: unfinished(title, label), else: message
        {:noreply, say(put_in(state.unsaid[id], message), id)}

      reason ->
        Logger.error(
          "the move of thread #{id} to #{label} after its turn crashed: " <>
            Exception.format_exit(reason)
        )

        {:noreply, say(put_in(state.unsaid[id], unfinished(title, label)), id)}
    end
  end

  # A thread waiting for its turn to end, or for its move to settle: every commit may be
  # the one that does it.
  def handle_info({:hal_c2_stream, id, _}, state),
    do: handle_info({:turn_check, id}, say(state, id))

  def handle_info({:turn_check, id}, %{after_turn: waiting} = state)
      when is_map_key(waiting, id) do
    if Enum.any?(StreamState.list(state(id), "run"), &(&1["status"] in @active)) do
      {:noreply, state}
    else
      {{to, opts}, waiting} = Map.pop(waiting, id)
      state = unwatch(%{state | after_turn: waiting}, id)

      # Watched, so that a move that dies is told like one that is refused.
      {_pid, ref} =
        spawn_monitor(fn ->
          exit({:shutdown, {:move, move(id, to, Keyword.put(opts, :confirmed, true))}})
        end)

      running = Map.put(state.running, ref, {id, opts[:label] || to})
      {:noreply, %{state | running: running}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Tells the thread `id` what became of its move after the turn, if it has not been told
  # (`unsaid`) and it is known: while the thread is `moving` it may still have arrived.
  defp say(%{unsaid: unsaid} = state, id) when is_map_key(unsaid, id) do
    if thread(id)["moving"] do
      Streams.watch(id, self())
      state
    else
      {message, unsaid} = Map.pop(unsaid, id)
      Task.start(fn -> not_moved(id, message) end)
      unwatch(%{state | unsaid: unsaid}, id)
    end
  end

  defp say(state, _id), do: state

  # The thread's commits are watched for either of the two only.
  defp unwatch(state, id) do
    unless is_map_key(state.after_turn, id) or is_map_key(state.unsaid, id),
      do: Streams.unsubscribe(id, self())

    state
  end

  # The agent was told that its thread moves when the turn ends (`after_turn/3`), and the
  # turn is over: the thread says why it did not, on that turn. Nothing to say if it moved.
  defp not_moved(id, message) do
    Streams.transact(id, :thread, fn state ->
      thread = StreamState.get(state, "thread")[id] || %{}
      run = state |> StreamState.list("run") |> HalC2.Projection.Shell.latest_run()

      if (run == nil or thread["moving"]) || thread["movedTo"] do
        {[], :ok}
      else
        ids = %{
          thread: id,
          run: run["id"],
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        notice =
          Orchestration.Entities.turn_item(
            ids,
            "turn-item:not-moved:#{run["id"]}",
            "system_notice",
            Orchestration.next_ordinal(state),
            "completed",
            Orchestration.Entities.now(),
            %{"title" => "Thread not moved", "message" => message, "level" => "error"}
          )

        {[Orchestration.create("turn-item", notice["id"], notice)], :ok}
      end
    end)
  end

  # A move whose transfer ended or whose mover died settles, unless it was over.
  defp settle_cut_off(id, move, state) do
    case thread(id) do
      %{"moving" => %{"id" => ^move}} -> {:noreply, settle_later(state, id)}
      _ -> {:noreply, state}
    end
  end

  # Two settles of a thread would race on `let_go` and `release`, so one runs at a time,
  # in a task so that this process keeps answering while it waits on other machines.
  # What is asked meanwhile waits and runs together: `:all`, or the machines and threads.
  defp settle_later(state, which) do
    queue =
      case {state.queue, which} do
        {:all, _} -> :all
        {_, :all} -> :all
        {nil, which} -> MapSet.new([which])
        {queue, which} -> MapSet.put(queue, which)
      end

    settle_next(%{state | queue: queue})
  end

  defp settle_next(%{task: nil, queue: queue} = state) when queue != nil do
    asked = if queue == :all, do: [:all], else: MapSet.to_list(queue)
    task = Task.async(fn -> asked |> Enum.flat_map(&settle/1) |> Enum.uniq() end)

    # The timers of what is asked have fired, or are not needed now.
    again = MapSet.difference(state.again, MapSet.new(asked))
    %{state | task: task, asked: asked, queue: nil, again: again}
  end

  defp settle_next(state), do: state

  # A settle ended: `again` are the threads to settle again, or what a crash was asked.
  defp settled(state, again) do
    again = MapSet.new(again)

    # One timer a thread, however many times it is found unsettled meanwhile.
    for which <- MapSet.difference(again, state.again),
        do: Process.send_after(self(), {:settle, which}, @again)

    settle_next(%{state | task: nil, asked: [], again: MapSet.union(state.again, again)})
  end

  @doc """
  Settles moves that were cut off: to `mc`, of the thread `id`, to a machine removed
  from the cluster (`{:removed, environment_id}`), or all (`:all`); a member that comes
  back also settles the moves to removed machines. A thread marked `moving` becomes a
  forwarding record if its move arrived, and is released if the destination is
  reachable and says it did not, unless the process moving it lives: that move is not
  cut off, and the destination may still be staging it. A destination removed from the cluster (as
  `{:removed, environment_id}` says, or `HalC2.Cluster.removed?/1`) cannot say, so the
  other members are asked: the move arrived if one holds it, and is released once all
  say it did not. Returns the threads to settle again: those a destination is still
  taking or did not answer for, and those whose mover was letting go.
  """
  def settle(which \\ :all) do
    for {"thread", %{"id" => id, "moving" => %{"mc" => name}}} <- local_rows(),
        mc = String.to_atom(name),
        # As the move is now: the destination may be told to take it while it is asked.
        moving = thread(id)["moving"],
        is_map(moving),
        settles?(which, mc, id, moving["environmentId"]),
        again?(id, mc, moving, match?({:removed, _}, which)),
        do: id
  end

  # A member coming back may be one a move to a removed machine waits to hear from.
  defp settles?(which, mc, id, environment),
    do:
      which in [:all, mc, id, {:removed, environment}] or
        (is_atom(which) and removed?(environment))

  defp again?(id, mc, moving, told_removed) do
    case remote(mc, :arrived?, [id, moving["id"]]) do
      true ->
        dest = %{mc: mc, label: moving["label"], environment: moving["environmentId"]}
        not let_go(id, moving["id"], dest, %{project: nil})

      :arriving ->
        true

      # A destination that is offline settles when it comes back, unless it was
      # removed from the cluster.
      {:error, _} ->
        cond do
          mc in Node.list() -> true
          told_removed or removed?(moving["environmentId"]) -> forsake(id, mc, moving)
          true -> false
        end

      # Not arrived, and not taking it yet. A move whose mover lives is not cut off, and
      # the destination may be staging it still: a settle asked by an earlier move's
      # timer, a destination coming back or an operator must not call it off.
      _ ->
        not mover?(moving["id"]) and not release(id, moving)
    end
  end

  defp removed?(nil), do: false
  defp removed?(environment), do: HalC2.Cluster.removed?(environment)

  # The destination `mc` was removed from the cluster and will not say whether the move
  # arrived, but the thread may have gone on from it. A member that holds the move's
  # record says it arrived (`arrived?/2` stays true once it moved the thread on), and
  # the move is let go, its forwarding record naming that member. It is called off only
  # once every other member says it did not; one taking the thread is asked again, and
  # one not reached, switched off, or not known (this MC has no member table) when it
  # is back. Says whether to settle again.
  defp forsake(id, mc, moving) do
    answers =
      case members() do
        nil ->
          [{nil, :unknown}]

        members ->
          for {other, dest, on} <- members,
              other != mc,
              do: {dest, if(on, do: remote(other, :arrived?, [id, moving["id"]]), else: :off)}
      end

    cond do
      dest = Enum.find_value(answers, fn {dest, answer} -> answer == true and dest end) ->
        not let_go(id, moving["id"], dest, %{project: nil})

      Enum.any?(answers, &match?({_, :arriving}, &1)) ->
        true

      Enum.all?(answers, &match?({_, false}, &1)) ->
        call_off(id, moving["id"])

      true ->
        false
    end
  end

  # The other members as this MC's member table has them, `{mc, dest, on}`: one switched
  # off (`HalC2.Cluster.switch/2`) is kept, and may come back holding the thread. nil
  # when the table cannot be read: this MC's cluster is off.
  defp members do
    case Process.whereis(HalC2.Cluster) && HalC2.Cluster.status() do
      %{"clustered" => true, "members" => members} ->
        seen = Map.new(Shell.environments(), fn {mc, d} -> {d["environmentId"], {mc, d}} end)

        for %{"id" => environment} = member <- members do
          {mc, descriptor} = seen[environment] || {HalC2.Cluster.mc_name(environment), member}
          dest = %{mc: mc, label: descriptor["label"], environment: environment}
          {mc, dest, not member["off"]}
        end

      _ ->
        nil
    end
  end

  # The move `move` to a machine removed from the cluster ends here: the thread stays.
  # Not while a mover is letting go of it, which finishes first; says whether to settle
  # again.
  defp call_off(id, move) do
    :global.trans(
      letting_go_lock(id),
      fn -> release_own(id, move) end,
      [node()],
      0
    ) == :aborted
  end

  defp local_rows,
    do: for({_id, kind, row} <- HalC2.Store.list_shell(HalC2.Store.path()), do: {kind, row})

  # --- helpers ---------------------------------------------------------------------

  defp thread(id), do: StreamState.get(state(id), "thread")[id]
  defp state(id), do: HalC2.Streams.state(id)

  # `fit/1` waits behind the destination's plugin scan, which the host answers for
  # within a minute (`HalC2.Plugins.installed/0`): give the ask room past that.
  defp ask(dest, fun, args, thread) do
    case remote(dest.mc, fun, args, 70_000) do
      {:error, %{}} = error ->
        error

      {:error, _} ->
        error(:mc_unavailable, "#{dest.label} is offline. #{thread["title"]} was not moved.")

      other ->
        other
    end
  end

  defp remote(mc, fun, args, timeout \\ 30_000) do
    :erpc.call(mc, __MODULE__, fun, args, timeout)
  catch
    _, reason -> {:error, reason}
  end

  defp ok_or({:ok, value}, _default), do: value
  defp ok_or(_, default), do: default

  @doc "A provider instance's name, as the user knows it."
  def provider_name(instance) do
    @names[instance] ||
      if(HalC2.Acp.agent?(instance), do: HalC2.Acp.label(instance)) ||
      Enum.find_value(HalC2.Environment.providers(), instance, fn entry ->
        if entry["instanceId"] == instance, do: entry["displayName"] || @names[entry["driver"]]
      end)
  end

  defp error(code, message),
    do: {:error, %{"code" => Atom.to_string(code), "message" => message}}

  # Tests pause or break a move at a stage: `{module, function, args}`, called with the
  # stage and the thread id.
  defp hook(stage, id) do
    case Application.get_env(:hal_c2, :thread_move_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, id])
      nil -> :ok
    end
  end
end

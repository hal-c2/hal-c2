defmodule HalC2.ProjectClones do
  @moduledoc """
  Clones that back freshly added projects (`projectClone.*`). Starting one adds
  the project right away, then clones into its empty folder while clients follow
  git's own progress (`ProjectCloneSnapshot`). Progress is kept in memory only: a
  finished clone is dropped after a short while, a failed one stays until it is
  retried, and a restart forgets them (the project keeps its folder, and a clone into
  that folder while it is empty is the project's again, if it has no threads by then).

  Stopping a clone (cancel, or deleting its project) kills git and waits for it to
  exit before anything is removed, so a clone git finished in the meantime is kept
  as done. What is removed is only what that clone wrote: its `.git` and the files
  of the commit it checked out (`remove_checkout/1`), never the user's own files.

  git is gone before the helpers it started are. Those in its process group are killed
  with it; while one that left the group is at work in the clone's folder (its working
  directory or an open file is there, `Subprocess.Orphans.left_behind/3`), or git itself
  never went, nothing is removed and a retry is refused. So is another clone into that
  folder, before its project is added or changed, also once the first one's project is
  deleted or the MC restarted: git and all it starts carry the folder in their
  environment (`still_writing/1`). A daemon git started that
  works elsewhere (ssh's `ControlPersist` connection, git's credential cache) holds up
  none of it.
  A helper that writes by absolute path and holds nothing open in between is not seen,
  nor is a process nobody can read (gpg-agent), and where nobody can look (macOS) the
  files are removed whatever helpers git left.

  A clone whose git has said nothing for 20 seconds is `stalled` until it speaks again. One
  whose SSH key the host refused is tried once more over HTTPS, in the same worker
  (`HalC2.SourceControl.HttpsInstead`); a retry starts over, from the first address.

  Watchers (client sockets) get `{:hal_c2_project_clones, mc, snapshots}` on changes.
  """

  use GenServer

  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.SourceControl.HttpsInstead
  alias HalC2.Subprocess

  # How long git may say nothing before its clone counts as stalled.
  @stall_after 20_000
  @forget_done_after 30_000
  # The contract's PROJECT_CLONE_DETAIL_MAX_LENGTH and PROJECT_CLONE_ERROR_MAX_LENGTH.
  @detail_max 200
  @error_max 1000
  # git's last words that make a failure's message, and those that tell what failed: ssh's
  # warning of a changed host key is longer than the message.
  @error_lines 10
  @kept_lines 40
  @longest_line 65_536
  # git never prompts: without a terminal a prompt would wait forever. An empty
  # GIT_ASKPASS also keeps git off SSH_ASKPASS and core.askPass.
  @git_env [
    {"GIT_TERMINAL_PROMPT", "0"},
    # An askpass that fails: an empty one would let git fall back to a configured
    # `core.askPass` or `SSH_ASKPASS`, which could open a prompt nobody answers.
    {"GIT_ASKPASS", "false"},
    {"SSH_ASKPASS_REQUIRE", "never"},
    {"GCM_INTERACTIVE", "never"},
    {"GIT_PROGRESS_DELAY", "0"},
    # git's progress and errors are read in English, while the user's own locale still
    # reaches the hooks, filters and credential helpers it runs (`HalC2.Git`).
    {"LANGUAGE", "C"}
  ]
  # Names the folder a clone's git was started for, to all it starts.
  @folder_var "HAL_C2_CLONE_FOLDER"
  # How long a killed git may take to report before its worker is killed too.
  @stop_timeout 15_000
  # How long removing a stopped clone's files may take before it is given up, with
  # nothing more removed (a stuck filesystem).
  @remove_timeout 45_000
  # How long what git started may take to end after it before it counts as left at work.
  @helper_wait 500
  # How long a cancel, delete or retry waits for its clone to settle: the stop,
  # then the removal of its files.
  @settle_timeout @stop_timeout + @remove_timeout + 15_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`projectClone.start`: adds the project, then clones into it in the background."
  def start(input) do
    with {:ok, dest} <- destination(input["destinationPath"]),
         {:ok, url, repository} <- HalC2.SourceControl.remote(input) do
      clone = %{
        project_id: input["projectId"],
        url: address(url, dest),
        dest: dest,
        repository: repository,
        https: HttpsInstead.address(input, url, repository)
      }

      # Looked up here, as it takes too long for the server to wait on.
      call = {:start, clone, input["title"], still_writing(dest)}
      GenServer.call(__MODULE__, call, 30_000)
    end
  end

  @doc """
  Why a thread cannot start in project `id` yet, or `:ok`: its clone is still
  running, or failed or was cancelled and has to be retried first. Read from a
  table the server keeps, so it never waits on a clone being stopped.
  """
  def thread_block(id) do
    case phase(id) do
      "running" ->
        {:error, "The repository is still being cloned."}

      phase when phase in ["failed", "cancelled"] ->
        {:error, "The repository was not cloned. Retry the clone first."}

      _ ->
        :ok
    end
  end

  defp phase(id) do
    case :ets.whereis(__MODULE__) != :undefined and :ets.lookup(__MODULE__, id) do
      [{^id, phase}] -> phase
      _ -> nil
    end
  rescue
    # The server stopped between the two looks.
    ArgumentError -> nil
  end

  @doc "Stops the clone of project `id` and removes its partial checkout, unless something is still at work in it; a finished one keeps its files."
  def discard(id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:discard, id}, @settle_timeout),
      else: :ok
  end

  @doc """
  A clone address as clients see it: a URL without the credentials, query or fragment
  pasted into it (`UserFacingErrors.safe_url/1`); a path or `host:path` as given.
  git is given the address as pasted, as it needs the token to fetch.
  """
  def redact(url) when is_binary(url) do
    if url =~ ~r{^[a-zA-Z][a-zA-Z0-9+.-]*://}, do: UserFacingErrors.safe_url(url), else: url
  end

  def redact(url), do: url

  @doc false
  # `text` cut to `max` characters, ending in an ellipsis when it was cut.
  def clamp(nil, _max), do: nil
  def clamp(text, max) when byte_size(text) <= max, do: text

  def clamp(text, max) do
    if String.length(text) <= max, do: text, else: String.slice(text, 0, max - 1) <> "…"
  end

  defp destination(path) when is_binary(path) do
    if String.trim(path) == "",
      do: {:error, "Choose a destination path before cloning."},
      else: {:ok, path |> HalC2.Projects.typed_folder() |> Path.expand()}
  end

  defp destination(_), do: {:error, "Choose a destination path before cloning."}

  @doc false
  # What git is given to clone: a relative local path made absolute against the
  # folder git runs in. git records a local path as `cwd + "/" + path`, dots and
  # slashes as typed; given an absolute one it records exactly that, so the origin
  # of a `.git` can be checked against it. URLs and `host:path` pass as pasted.
  def address(url, dest) do
    if local?(url) and Path.type(url) == :relative,
      do: Path.expand(url, Path.dirname(dest)),
      else: url
  end

  # Not a URL nor `[user@]host:path`, as git tells them apart.
  defp local?(url) do
    case :binary.match(url, ":") do
      :nomatch ->
        true

      {colon, _} ->
        case :binary.match(url, "/") do
          {slash, _} -> slash < colon and not String.contains?(url, "://")
          :nomatch -> false
        end
    end
  end

  defp empty_folder(dir, message) do
    case File.ls(dir) do
      {:ok, [_ | _]} -> {:error, message}
      _ -> :ok
    end
  end

  def retry(%{"projectId" => id}), do: GenServer.call(__MODULE__, {:retry, id}, @settle_timeout)

  def cancel(%{"projectId" => id}),
    do: GenServer.call(__MODULE__, {:cancel, id}, @settle_timeout)

  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  # --- server ------------------------------------------------------------------

  # `clones` are the snapshots clients see; `runs` what this MC needs to run, stop
  # and clean up each one: the clone as it was asked for, the address git was given last,
  # the folder, its worker and git while it runs, the timer that finds it stalled, the
  # removal of its files while that runs, and the cancels, deletes and retries (`waiters`)
  # answered once those are over.
  #
  # Nothing slow happens in the server: git is stopped by its worker and files are
  # removed by a process of their own, both reporting back, so clients and
  # `thread_block/1` (which reads the phases table) never wait behind a stop.
  @impl true
  def init(nil) do
    # A clone's worker is linked; its exit must not take this down.
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, %{clones: %{}, runs: %{}, watchers: %{}, sequence: 0}}
  end

  # A clone does not outlive the MC: its git is killed and its files left, as of a
  # clone the MC forgot.
  @impl true
  def terminate(_reason, state) do
    for {_id, %{worker: pid, git: git}} <- state.runs, is_pid(pid) and git != nil, do: kill(git)
    :ok
  end

  @impl true
  def handle_call({:start, clone, title, writing}, _from, state) do
    # Checked and claimed in one step, so two gits never race into one folder.
    with :ok <- unclaimed(state, clone),
         :ok <- empty_folder(clone.dest, "Destination path already exists and is not empty."),
         :ok <- writing do
      # Running before the project exists, so no thread.create slips in between.
      :ets.insert(__MODULE__, {clone.project_id, "running"})

      case HalC2.Projects.mutate_for_client(%{
             "type" => "project.create",
             "projectId" => clone.project_id,
             "title" => title,
             "workspaceRoot" => clone.dest,
             "createWorkspaceRootIfMissing" => true
           }) do
        {:ok, _} ->
          started(state, clone)

        {:error, %{"_tag" => "WorkspaceInUse", "projectId" => owner}} = in_use ->
          case take_over(state, %{clone | project_id: owner}) do
            :ok -> started(state, %{clone | project_id: owner})
            :in_use -> {:reply, in_use, phases(state)}
            # Deleted or moved since it was found.
            error -> {:reply, error, phases(state)}
          end

        error ->
          {:reply, error, phases(state)}
      end
    else
      error -> {:reply, error, state}
    end
  end

  # A finished checkout (also one git finished meanwhile) is the user's; what a
  # stopped or failed git left behind goes, then the clone.
  def handle_call({:discard, id}, from, state) do
    cond do
      state.clones[id] == nil -> {:reply, :ok, state}
      busy?(state, id) -> {:noreply, wait(state, id, {:discard, from})}
      state.clones[id]["phase"] == "done" -> {:reply, :ok, state |> forget(id) |> changed()}
      true -> {:noreply, state |> wait(id, {:discard, from}) |> remove(id)}
    end
  end

  # What a failed git left goes first; any other file is not the clone's and is
  # never deleted, so it stops the retry.
  def handle_call({:retry, id}, from, state) do
    case state.clones[id] do
      %{"phase" => phase} when phase in ["failed", "cancelled"] ->
        state = wait(state, id, {:retry, from})
        if busy?(state, id), do: {:noreply, state}, else: {:noreply, remove(state, id)}

      _ ->
        {:reply, {:ok, %{"applied" => false}}, state}
    end
  end

  def handle_call({:cancel, id}, from, state) do
    if running?(state, id),
      do: {:noreply, wait(state, id, {:cancel, from})},
      else: {:reply, {:ok, %{"applied" => false}}, state}
  end

  # Its worker asks to try `url` instead; not once somebody waits for it to stop.
  def handle_call({:instead, id, url}, {pid, _}, state) do
    if worker?(state, id, pid) and state.runs[id].waiters == [] do
      state = update(state, id, %{"remoteUrl" => redact(url)} |> Map.merge(connecting()))
      state = state |> put_in([:runs, id, :url], url) |> put_in([:runs, id, :git], nil)
      {:reply, true, state |> heard(id) |> changed()}
    else
      {:reply, false, state}
    end
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    {:reply, {:ok, snapshots(state)}, %{state | watchers: watchers}}
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, %{state | watchers: watchers}}
  end

  @impl true
  def handle_info({:clone_git, pid, id, git, group}, state) do
    if worker?(state, id, pid),
      do: {:noreply, put_in(state.runs[id].git, {git, group})},
      else: {:noreply, state}
  end

  def handle_info({:clone_progress, id, fields}, state) do
    cond do
      not running?(state, id) or state.runs[id].waiters != [] ->
        {:noreply, state}

      # git spoke, though not of its progress.
      fields == %{} and not state.clones[id]["stalled"] ->
        {:noreply, heard(state, id)}

      true ->
        {:noreply, state |> update(id, fields) |> heard(id) |> changed()}
    end
  end

  # Another timer has taken its place if git has spoken since.
  def handle_info({:timeout, timer, {:stalled, id}}, state) do
    if running?(state, id) and state.runs[id].stall == timer and state.runs[id].waiters == [],
      do: {:noreply, state |> update(id, %{"stalled" => true}) |> changed()},
      else: {:noreply, state}
  end

  def handle_info({:clone_finished, pid, id, result}, state) do
    if worker?(state, id, pid),
      do: {:noreply, state |> ended(id, result) |> changed()},
      else: {:noreply, state}
  end

  # A killed git that has not been reported yet is still going (stuck in a filesystem
  # call, say) and may still write, so its worker goes and nothing is removed.
  def handle_info({:stop_timeout, id, pid}, state) do
    if worker?(state, id, pid), do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  # A removal that hangs is killed; its `:EXIT` settles the clone.
  def handle_info({:remove_timeout, id, pid}, state) do
    if state.runs[id][:removing] == pid, do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info({:removed, id, pid, result}, state) do
    left = with {:left, left} <- result, do: left, else: (_ -> nil)

    if state.runs[id][:removing] == pid,
      do:
        {:noreply, state |> put_in([:runs, id, :removing], nil) |> settle(id, left) |> changed()},
      else: {:noreply, state}
  end

  def handle_info({:forget, id}, state) do
    case state.clones[id] do
      %{"phase" => "done"} ->
        if busy?(state, id),
          do: {:noreply, state},
          else: {:noreply, state |> forget(id) |> changed()}

      _ ->
        {:noreply, state}
    end
  end

  # A worker that died without reporting (its git crashed it, or a stop timed out),
  # or a removal that crashed.
  def handle_info({:EXIT, pid, reason}, state) do
    worker = Enum.find(state.runs, fn {id, _} -> worker?(state, id, pid) end)
    removal = Enum.find(state.runs, fn {_, run} -> run.removing == pid end)

    cond do
      worker ->
        {id, run} = worker

        result =
          if run.waiters != [],
            do: :stuck,
            else: {:error, "git clone stopped: #{inspect(reason)}"}

        {:noreply, state |> ended(id, result) |> changed()}

      removal && reason != :normal ->
        {id, _} = removal
        {:noreply, state |> put_in([:runs, id, :removing], nil) |> settle(id) |> changed()}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do: {:noreply, %{state | watchers: Map.delete(state.watchers, pid)}}

  def handle_info(_other, state), do: {:noreply, state}

  # A server updated in place by a release upgrade from before clones could be stalled kept
  # neither that, nor the clone as it was asked for. Its workers go on in the code they were
  # started with. Whether the user asked for SSH is not known, so a retry stays on SSH.
  @impl true
  def code_change(_old, state, _extra) do
    clones =
      Map.new(state.clones, fn {id, shown} -> {id, Map.put_new(shown, "stalled", false)} end)

    runs =
      Map.new(state.runs, fn {id, run} ->
        repository = clones[id]["repository"]

        asked = %{
          project_id: id,
          url: run.url,
          dest: run.dest,
          repository: repository,
          https: nil
        }

        run = Map.put_new(run, :clone, asked)
        {id, Map.put_new_lazy(run, :stall, fn -> if run.worker, do: stall_timer(id) end)}
      end)

    {:ok, %{state | clones: clones, runs: runs}}
  end

  # --- clones ------------------------------------------------------------------

  # Gives `clone` to the project its empty folder belongs to, which is one whose clone
  # never finished (and that the MC forgot in a restart). `:in_use` when it is more than
  # that: it has threads, or a clone of its own into the folder it had before.
  defp take_over(state, %{project_id: owner} = clone) do
    if unclaimed(state, clone) == :ok do
      # Running before its threads are counted, so none is added in between.
      :ets.insert(__MODULE__, {owner, "running"})
      HalC2.Projects.take_for_clone(owner, clone.dest)
    else
      :in_use
    end
  end

  defp unclaimed(state, clone) do
    claimed =
      Enum.any?(state.clones, fn {id, snapshot} ->
        snapshot["phase"] != "done" and
          (id == clone.project_id or snapshot["destinationPath"] == clone.dest)
      end)

    if claimed,
      do: {:error, "A clone into this destination is already in progress."},
      else: :ok
  end

  defp running?(state, id), do: is_pid(state.runs[id][:worker])
  defp worker?(state, id, pid), do: running?(state, id) and state.runs[id].worker == pid
  # git still runs or the clone's files are being removed.
  defp busy?(state, id), do: running?(state, id) or is_pid(state.runs[id][:removing])

  defp started(state, clone) do
    reply = %{
      "projectId" => clone.project_id,
      "cwd" => clone.dest,
      "remoteUrl" => redact(clone.url),
      "repository" => clone.repository
    }

    {:reply, {:ok, reply}, state |> run(clone) |> changed()}
  end

  defp run(state, clone) do
    server = self()
    id = clone.project_id
    pid = spawn_link(fn -> worker(server, id, clone) end)

    snapshot =
      Map.merge(connecting(), %{
        "projectId" => id,
        "remoteUrl" => redact(clone.url),
        "destinationPath" => clone.dest,
        "repository" => clone.repository,
        "phase" => "running",
        "error" => nil,
        "startedAt" => now(),
        "endedAt" => nil,
        "sequence" => 0
      })

    run = %{
      clone: clone,
      url: clone.url,
      dest: clone.dest,
      real: canonical(clone.dest),
      worker: pid,
      git: nil,
      stall: nil,
      removing: nil,
      waiters: []
    }

    heard(
      %{state | clones: Map.put(state.clones, id, snapshot), runs: Map.put(state.runs, id, run)},
      id
    )
  end

  defp connecting,
    do: %{"stage" => "connecting", "percent" => nil, "detail" => nil, "stalled" => false}

  # git spoke, or is being started: it has until the timer to speak again.
  defp heard(state, id) do
    state = calm(state, id)
    put_in(state.runs[id].stall, stall_timer(id))
  end

  defp stall_timer(id) do
    wait = Application.get_env(:hal_c2, :clone_stall_after, @stall_after)
    :erlang.start_timer(wait, self(), {:stalled, id})
  end

  # Not stalled, nor to be found so.
  defp calm(state, id) do
    if timer = state.runs[id].stall, do: :erlang.cancel_timer(timer)
    state = put_in(state.runs[id].stall, nil)
    if state.clones[id]["stalled"], do: update(state, id, %{"stalled" => false}), else: state
  end

  # `waiter` is answered once the clone settles. The first one to find git running
  # has its worker kill it (also a git not started yet), with a deadline for the
  # report.
  defp wait(state, id, waiter) do
    run = state.runs[id]

    if running?(state, id) and run.waiters == [] do
      send(run.worker, :clone_stop)
      Process.send_after(self(), {:stop_timeout, id, run.worker}, @stop_timeout)
    end

    put_in(state.runs[id].waiters, run.waiters ++ [waiter])
  end

  # git has been reported. Nobody waiting: how it ended is the clone's outcome. A
  # stop that git finished before is kept as done; one it was killed by has its
  # files removed, also when it never reported if it is known to be gone by now.
  defp ended(state, id, result) do
    state = state |> put_in([:runs, id, :worker], nil) |> calm(id)

    case {state.runs[id].waiters, result} do
      {[], result} -> finished(state, id, result)
      {_, :ok} -> state |> finished(id, :ok) |> settle(id)
      {_, :stuck} -> if git(state.runs[id]), do: remove(state, id), else: settle(state, id)
      {_, {:error, _}} -> remove(state, id)
    end
  end

  defp git(%{git: {_git, %{id: pid, leader: started}}}), do: {pid, started}
  defp git(_run), do: nil

  # Removes what the clone wrote in a process of its own, reported as `:removed`, unless
  # something is still at work there (`{:left, pid}`).
  defp remove(state, id) do
    server = self()
    run = state.runs[id]

    pid =
      spawn_link(fn ->
        left = left(run)
        result = if left, do: {:left, left}, else: remove_checkout(run)
        send(server, {:removed, id, self(), result})
      end)

    Process.send_after(self(), {:remove_timeout, id, pid}, @remove_timeout)
    put_in(state.runs[id].removing, pid)
  end

  # The pid of the clone's git, wherever it works, or of something it left at work in the
  # folder.
  defp left(run) do
    with {pid, started} <- git(run),
         false <- Subprocess.Orphans.gone?(pid),
         ^started <- Subprocess.Orphans.started(pid) do
      pid
    else
      _ -> left_in(run.real || run.dest)
    end
  end

  # The pid of what any clone into the folder `dir` left at work in it, this MC's or one
  # from before it restarted.
  defp left_in(dir),
    do: Subprocess.Orphans.left_behind({@folder_var, dir}, dir, @helper_wait)

  @doc "The environment entry a git that clones into the folder `dest` is started with, for `still_writing/1`."
  def folder_env(dest), do: {@folder_var, canonical(dest) || dest}

  @doc """
  `:ok`, or why nothing may be cloned into the folder `dest` yet: something an earlier
  clone into it started is still at work there. The folder can be empty all the same, as
  git empties that of a clone whose fetch failed. Takes up to half a second.
  """
  def still_writing(dest) do
    {_, dir} = folder_env(dest)

    case left_in(dir) do
      nil -> :ok
      left -> still_writing_error(left)
    end
  end

  defp still_writing_error(left) do
    {:error,
     "Something the last clone started may still be writing to this folder (process #{left}). " <>
       "Retry once it has ended."}
  end

  # Answers those waiting on clone `id`, in the order they came. A clone whose
  # project is being deleted is not retried. `left`: the pid still at work in its folder.
  defp settle(state, id, left \\ nil) do
    waiters = state.runs[id].waiters
    state = put_in(state.runs[id].waiters, [])
    deleting = Enum.any?(waiters, &match?({:discard, _}, &1))

    Enum.reduce(waiters, state, fn
      {:retry, from}, state when deleting ->
        GenServer.reply(from, {:ok, %{"applied" => false}})
        state

      waiter, state ->
        answer(state, id, waiter, left)
    end)
  end

  defp answer(state, id, {:cancel, from}, _left) do
    case state.clones[id] do
      %{"phase" => "running"} ->
        GenServer.reply(from, {:ok, %{"applied" => true}})
        update(state, id, %{"phase" => "cancelled", "endedAt" => now()})

      _ ->
        GenServer.reply(from, {:ok, %{"applied" => false}})
        state
    end
  end

  defp answer(state, id, {:discard, from}, _left) do
    GenServer.reply(from, :ok)
    forget(state, id)
  end

  defp answer(state, id, {:retry, from}, left) do
    case state.clones[id] do
      %{"phase" => phase} = snapshot when phase in ["failed", "cancelled"] ->
        dest = snapshot["destinationPath"]

        case retryable(dest, left) do
          :ok ->
            GenServer.reply(from, {:ok, %{"applied" => true}})
            run(state, state.runs[id].clone)

          error ->
            GenServer.reply(from, error)
            state
        end

      _ ->
        GenServer.reply(from, {:ok, %{"applied" => false}})
        state
    end
  end

  defp retryable(dest, nil),
    do: empty_folder(dest, "Destination path contains files that are not from the clone.")

  defp retryable(_dest, left), do: still_writing_error(left)

  defp forget(state, id),
    do: %{state | clones: Map.delete(state.clones, id), runs: Map.delete(state.runs, id)}

  @doc false
  # Kills git and what it started. As a port's child git leads a process group of
  # its own (erl_child_setup starts it under setsid), which the helpers it runs (a
  # transport, ssh, a filter) share and which outlives git while one of them runs:
  # killing git alone would leave them running, and writing, after it is reported.
  # `group` is the one git led as it started (`HalC2.Subprocess.program_group/2`), signalled
  # only while it is still git's; a git still running in no group of its own is killed alone.
  def kill({git, group}) do
    if Subprocess.signal_group(Subprocess.confirm_group(group), :sigkill) != :ok do
      with {:ok, _} <- Exile.Process.os_pid(git), do: Exile.Process.kill(git, :sigkill)
    end
  catch
    :exit, _ -> :ok
  end

  defp finished(state, id, result) do
    state = %{state | runs: put_in(state.runs, [id, :worker], nil)}

    fields =
      case result do
        :ok ->
          Process.send_after(self(), {:forget, id}, @forget_done_after)
          # The folder was empty when the project was made: now it has its remote.
          HalC2.Streams.Tasks.start(fn -> HalC2.Projects.identify_repository(id) end)
          # A draft opened during the clone watches the folder: without this it shows
          # what git had there half way, until the next timed fetch.
          HalC2.Vcs.Watch.refresh(state.clones[id]["destinationPath"])
          %{"phase" => "done", "stage" => "checkout", "percent" => 100, "endedAt" => now()}

        {:error, message} ->
          # git repeats the address in its words ("fatal: unable to access
          # 'https://u:p@host/x?token=…'"): never its credentials, query or fragment.
          error = message |> UserFacingErrors.sanitize_failure() |> clamp(@error_max)
          %{"phase" => "failed", "error" => error, "endedAt" => now()}
      end

    update(state, id, fields)
  end

  # `git clone --progress`, reporting each stage it prints on stderr, then how it ended.
  # How it ended is git's exit, not the end of its output: a helper git started (ssh,
  # a credential helper, a transport) can hold stderr open after git is gone.
  # `start/1` looked for something still writing before the folder was this clone's, so it
  # is looked for again: from here on nothing else starts to write there.
  defp worker(server, id, clone) do
    result =
      with {:refused_key, said} <- attempt(server, id, clone),
           do: attempt_over_https(server, id, clone, said)

    send(server, {:clone_finished, self(), id, result})
  end

  defp attempt(server, id, clone) do
    with :ok <- still_writing(clone.dest),
         :ok <- make_folder(clone.dest),
         do: clone(server, id, clone)
  end

  defp attempt_over_https(server, id, clone, said) do
    if clone.https && GenServer.call(server, {:instead, id, clone.https}, :infinity) do
      with {failed, again} when failed in [:error, :refused_key] <-
             attempt(server, id, %{clone | url: clone.https}),
           do: {:error, HttpsInstead.both_failed(said, again)}
    else
      {:error, said}
    end
  end

  # The folder of a project that was there before its clone can be gone. git removes one
  # it made itself when it fails, and does not start without the folder above it. `dir` is
  # the project's workspace root, which passed `project.create`'s checks.
  defp make_folder(dir) do
    with {:error, reason} <- HalC2.Paths.mkdir_missing(dir),
         do: {:error, "#{dir} could not be made: #{:file.format_error(reason)}"}
  end

  defp clone(server, id, %{url: url, dest: dest}) do
    command = HalC2.Git.env_prefix() ++ ["git", "clone", "--progress", "--", url, dest]
    # `mark` tells git's own processes from others (`HalC2.Subprocess.signal_group/2`).
    {mark, entry} = Subprocess.Orphans.new_mark()

    case Exile.Process.start_link(command,
           cd: Path.dirname(dest),
           env: Subprocess.Env.overlay(@git_env ++ [entry, folder_env(dest)]),
           stderr: :consume
         ) do
      {:ok, git} ->
        group =
          case Exile.Process.os_pid(git) do
            {:ok, os_pid} -> Subprocess.program_group(os_pid, mark)
            _ -> nil
          end

        send(server, {:clone_git, self(), id, git, group})
        Exile.Process.close_stdin(git)
        follow(server, id, {git, group}, reader(git), {[], ""}, nil)

      {:error, reason} ->
        {:error, "git could not be started: #{inspect(reason)}"}
    end
  end

  # A process that owns git's output and passes it on, so the worker can wait on
  # the output and on git's exit at once.
  defp reader(git) do
    worker = self()

    reader =
      spawn_link(fn ->
        receive do: (:read -> read_output(worker, git))
      end)

    for pipe <- [:stdout, :stderr], do: Exile.Process.change_pipe_owner(git, pipe, reader)
    send(reader, :read)
    reader
  end

  defp read_output(worker, git) do
    case Exile.Process.read_any(git) do
      {:ok, {pipe, data}} ->
        send(worker, {:clone_output, self(), pipe, data})
        read_output(worker, git)

      _eof ->
        send(worker, {:clone_eof, self()})
    end
  catch
    # git's Exile process stopped under it.
    :exit, _ -> send(worker, {:clone_eof, self()})
  end

  # Once git has exited, what it wrote last is already in the pipe; anything later
  # is from a helper it left behind, which is not waited for.
  @after_exit 500

  defp follow(server, id, {git, _group} = run, reader, said, status) do
    exit_ref = git.exit_ref

    receive do
      {:clone_output, ^reader, :stderr, data} ->
        follow(server, id, run, reader, said(server, id, data, said), status)

      {:clone_output, ^reader, :stdout, _data} ->
        follow(server, id, run, reader, said, status)

      {:clone_eof, ^reader} ->
        outcome(status || receive(do: ({^exit_ref, status} -> status)), said)

      {^exit_ref, status} ->
        follow(server, id, run, reader, said, status)

      # SIGKILL: git's own cleanup on SIGTERM would empty a folder that had files.
      :clone_stop ->
        kill(run)
        follow(server, id, run, reader, said, status)
    after
      if(status, do: @after_exit, else: :infinity) -> outcome(status, said)
    end
  end

  defp outcome({:ok, 0}, _said), do: :ok

  defp outcome(_status, {said, rest}) do
    said = kept(rest, said)
    words = said |> Enum.take(@error_lines) |> Enum.reverse() |> Enum.join("\n")
    failed = if HttpsInstead.refused_key?(said), do: :refused_key, else: :error
    {failed, words |> String.trim() |> fallback()}
  end

  # git's progress lines go to the server; the rest are kept as its last words. A line can
  # come in pieces: `rest` is the one still without its end.
  defp said(server, id, data, {said, rest}) do
    [rest | lines] = (rest <> data) |> String.split(~r/[\r\n]+/) |> Enum.reverse()
    # An endless line is not collected.
    {lines, rest} =
      if byte_size(rest) > @longest_line, do: {[rest | lines], ""}, else: {lines, rest}

    if lines == [], do: send(server, {:clone_progress, id, %{}})
    lines = Enum.reverse(lines)
    for line <- lines, do: send(server, {:clone_progress, id, progress(line) || %{}})
    {Enum.reduce(lines, said, &kept/2), rest}
  end

  defp kept(line, said) do
    if line == "" or progress(line) != nil or String.starts_with?(line, "Cloning into"),
      do: said,
      else: Enum.take([line | said], @kept_lines)
  end

  defp fallback(""), do: "git clone failed."
  defp fallback(message), do: message

  @doc false
  # The clone's own files in `run.dest`, removed after its git is gone: the `.git`
  # it made and the files of the commit it was checking out. Any other file is the
  # user's and stays, so the folder ends empty only when the user added nothing.
  # Nothing is removed unless the folder is still the one the clone was started in
  # (same canonical path, not `/`, the home folder or above it, holding no other
  # project) and its `.git` names the clone's address as its origin.
  # sobelow_skip ["Traversal.FileModule"]
  def remove_checkout(run) do
    with %{dest: dest, real: real, url: url} <- run,
         true <- removable?(dest, real),
         git_dir = Path.join(real, ".git"),
         true <- clone_git_dir?(git_dir, url) do
      paths = checkout_paths(git_dir)

      for path <- paths,
          file = Path.join(real, path),
          inside_real_dirs?(real, path),
          match?({:ok, %{type: type}} when type in [:regular, :symlink], File.lstat(file)),
          do: File.rm(file)

      # Then the folders they were in, deepest first, when nothing else is in them.
      paths
      |> Enum.flat_map(&parents/1)
      |> Enum.uniq()
      |> Enum.sort_by(&(-length(Path.split(&1))))
      |> Enum.each(&File.rmdir(Path.join(real, &1)))

      File.rm_rf(git_dir)
      :ok
    else
      _ -> :refused
    end
  end

  defp removable?(dest, real) do
    # `$HOME` as the MC sees it now and as it started.
    homes = for home <- [System.get_env("HOME"), System.user_home()], is_binary(home), do: home

    Path.type(dest) == :absolute and Path.expand(dest) == dest and real != nil and
      canonical(dest) == real and real != "/" and
      not Enum.any?(homes, &within?(canonical(&1), real)) and
      not Enum.any?(
        HalC2.Projects.stored_roots() ++ HalC2.Projects.roots(),
        &(&1 != dest and within?(canonical(&1), real))
      )
  end

  # Whether `path` is `dir` or inside it.
  defp within?(path, dir) when is_binary(path),
    do: path == dir or String.starts_with?(path, dir <> "/")

  defp within?(_path, _dir), do: false

  # A real folder (not a link) whose config has the clone's address as its origin.
  defp clone_git_dir?(git_dir, url) do
    with {:ok, %{type: :directory}} <- File.lstat(git_dir),
         {out, 0} <-
           git_cmd([
             "config",
             "--file",
             Path.join(git_dir, "config"),
             "--get",
             "remote.origin.url"
           ]) do
      String.trim_trailing(out, "\n") == url
    else
      _ -> false
    end
  end

  # Through `env`, which drops the repository-location variables the MC inherited.
  defp git_cmd(args) do
    HalC2.Executable.cmd("env", HalC2.Git.env_prefix_args() ++ ["git" | args],
      env: @git_env,
      stderr_to_stdout: true
    )
  end

  # The paths of the commit git checks out, which exists once the fetch is done.
  # Before that git has written nothing outside `.git`.
  defp checkout_paths(git_dir) do
    case git_cmd(["--git-dir=" <> git_dir, "ls-tree", "-r", "-z", "--name-only", "HEAD"]) do
      {out, 0} ->
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.filter(&(Path.safe_relative(&1) == {:ok, &1} and ".git" not in Path.split(&1)))

      _ ->
        []
    end
  end

  defp parents(path) do
    case Path.dirname(path) do
      "." -> []
      dir -> [dir | parents(dir)]
    end
  end

  # Every folder on the way to `path` under `root` is a real folder, not a link
  # git or the user put there.
  defp inside_real_dirs?(root, path) do
    path
    |> parents()
    |> Enum.all?(&match?({:ok, %{type: :directory}}, File.lstat(Path.join(root, &1))))
  end

  @doc false
  # `path` with every link in it resolved; a missing tail is kept as written.
  defdelegate canonical(path), to: HalC2.Paths

  @stages [
    {~r/^(?:remote: )?(?:Enumerating|Counting|Compressing) objects:\s+(\d+)%\s*(.*)$/,
     "counting"},
    {~r/^Receiving objects:\s+(\d+)%\s*(.*)$/, "receiving"},
    {~r/^Resolving deltas:\s+(\d+)%\s*(.*)$/, "resolving"},
    {~r/^Updating files:\s+(\d+)%\s*(.*)$/, "checkout"}
  ]

  @doc false
  # A git progress line as snapshot fields, or nil.
  def progress(line) do
    Enum.find_value(@stages, fn {pattern, stage} ->
      case Regex.run(pattern, String.trim(line)) do
        [_, percent, rest] ->
          detail =
            rest |> String.replace(~r/^\(\d+\/\d+\),?\s*/, "") |> String.replace(", done.", "")

          %{
            "stage" => stage,
            "percent" => min(String.to_integer(percent), 100),
            "detail" => if(detail == "", do: nil, else: clamp(detail, @detail_max))
          }

        _ ->
          nil
      end
    end)
  end

  defp update(state, id, fields) do
    case state.clones[id] do
      nil ->
        state

      snapshot ->
        sequence = state.sequence + 1
        snapshot = snapshot |> Map.merge(fields) |> Map.put("sequence", sequence)
        %{state | clones: Map.put(state.clones, id, snapshot), sequence: sequence}
    end
  end

  # Every change is published here: to the watchers, and to the phases table.
  defp changed(state) do
    state = phases(state)
    HalC2.Watchers.notify(state.watchers, {:hal_c2_project_clones, node(), snapshots(state)})
    state
  end

  # The phases table (`thread_block/1`) as of `state`.
  defp phases(state) do
    phases = Map.new(state.clones, fn {id, snapshot} -> {id, snapshot["phase"]} end)
    :ets.insert(__MODULE__, Map.to_list(phases))

    for [id] <- :ets.match(__MODULE__, {:"$1", :_}),
        not Map.has_key?(phases, id),
        do: :ets.delete(__MODULE__, id)

    state
  end

  defp snapshots(state), do: state.clones |> Map.values() |> Enum.sort_by(& &1["startedAt"])

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end

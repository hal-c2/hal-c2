defmodule HalC2.Terminal do
  @moduledoc """
  A thread's terminal: one shell in a PTY (via erlexec), its scrollback, and the
  clients attached to it. Serves the `terminal.*` RPCs of
  `packages/contracts/src/terminal.ts` on the MC that owns the thread.

  Each terminal is a process registered by `{thread_id, terminal_id}`; it outlives
  its shell, so an exited terminal can still be attached and read. Output is sent
  to attached clients in batches of `@output_ms`, and the scrollback is written to
  `<home>/terminals/` after `@persist_ms` of quiet so it survives a restart.
  `HalC2.Terminal.Hub` lists every terminal for the metadata stream and polls which
  command each shell is running.

  Attached processes receive `{:hal_c2_terminal, {thread_id, terminal_id}, event}`, with
  events shaped as `TerminalAttachStreamEvent`. An attach also tells the
  attaching pid the events the attach itself produced (its flush, a shell it
  started) as `{:hal_c2_terminal_attach, {thread_id, terminal_id}, event}`,
  since its snapshot already holds them: a socket fans those out to the
  subscriptions it already held, and other direct subscribers may ignore the
  shape (it says nothing its snapshot does not).

  A close ends the process but not who follows it: the attached pids wait in the hub,
  and the next process under that key is handed them when it reports to the hub, and
  sends each a snapshot, so a client stays attached through a close and reopen. A pid that stops following calls
  `detach/3`, closed or not.
  """

  use GenServer, restart: :temporary

  require Logger

  alias HalC2.LocalServers.Stop
  alias HalC2.Subprocess.Scopes
  alias HalC2.Terminal.{Answers, History, Hub}

  @registry HalC2.Terminal.Registry
  @supervisor HalC2.Terminal.Supervisor
  @default_cols 120
  @default_rows 30
  @output_ms 8
  @persist_ms 500
  @term_ms 1_000
  @stop_ms 5_000
  @quiet_ms 2_000
  @call_timeout 15_000
  # The most waiting output taken at once (`take_output/2`), so requests get a turn.
  @taken_bytes 256 * 1024
  # What a shell started is waited for before and after the shell itself
  # (`HalC2.LocalServers.Stop`).
  @stop_all_ms 30_000
  @default_terminal_id "term-1"
  @fallback_shells ~w(/bin/zsh /bin/bash /bin/sh)
  @excluded_env ~w(PORT ELECTRON_RENDERER_PORT ELECTRON_RUN_AS_NODE BINDIR ROOTDIR EMU PROGNAME
                   TMUX TMUX_PANE STY WINDOW ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID)
  @excluded_env_prefixes ~w(HAL_C2_ VITE_ RELEASE_)
  @appimage_env ~w(APPIMAGE APPDIR ARGV0 OWD)
  @appimage_search_paths ~w(PATH LD_LIBRARY_PATH XDG_DATA_DIRS GSETTINGS_SCHEMA_DIR)
  # Older MCs named a history after its ids up to what most filesystems allow; an
  # encrypted home (eCryptfs) allows 143 bytes.
  @max_file_name 255
  @max_history_name 143
  @hashed_prefix "terminal-hashed_"
  # A terminal opened again from its saved scrollback starts with at most what a
  # client replays; a running one keeps up to `History`'s `max_bytes`.
  @replay_bytes 512 * 1024

  # --- API ------------------------------------------------------------------------

  @doc "`terminal.open`: starts the shell unless it is already running; returns its snapshot."
  def open(%{"threadId" => _, "terminalId" => _, "cwd" => cwd} = input) do
    with {:ok, input} <- provider_env(input),
         do: starting(input, cwd, fn -> start_session(input, {:open, input}) end)
  end

  @doc """
  `terminal.attach`: sends `subscriber` the terminal's events from now on and
  returns its snapshot. A terminal that does not exist yet is opened when the
  input has a `cwd`, its shell running the input's `command` if it has one, after
  the shell's startup and with no output missed. Events the attach itself produces
  arrive as `{:hal_c2_terminal_attach, key, event}` (see the moduledoc).

  With `resume` (a client attaching again after it reconnected), a terminal the user
  closed meanwhile is neither opened nor restarted: the reply is `{:closed, event}`,
  and `subscriber` follows the terminal should it open again.
  """
  def attach(%{"resume" => true} = input, subscriber) do
    %{"threadId" => thread_id, "terminalId" => terminal_id} = input
    running = input |> Map.delete("resume") |> Map.delete("restartIfNotRunning")

    if lookup(thread_id, terminal_id) == nil and
         Hub.follow_closed(thread_id, terminal_id, subscriber),
       do: {:closed, %{"type" => "closed", "threadId" => thread_id, "terminalId" => terminal_id}},
       else: attach(running, subscriber, input)
  end

  def attach(input, subscriber), do: attach(input, subscriber, input)

  @doc """
  `attach/2` that opens a new terminal of the MC's own, unless it is there already, its
  folder is gone or `wanted?` says no: `:unwanted`. The terminal's process asks `wanted?`
  as the last thing before it starts the shell, holding the folder's lease; the thread's
  worktree is not made again for it. The third element names the shell (`close_launch/3`).
  """
  @spec attach_if(map, pid, (-> boolean)) :: {:ok, map, launch} | :unwanted
  def attach_if(%{"threadId" => _, "terminalId" => _, "cwd" => cwd} = input, subscriber, wanted?) do
    HalC2.WorkspaceLease.with_lease(leased_folder(input, cwd), fn ->
      if check_cwd(cwd) == :ok,
        do: start_session(input, {:attach_if, input, subscriber, wanted?}),
        else: :unwanted
    end)
  end

  # `asked` is the input as the client sent it, to attach with again.
  defp attach(%{"threadId" => thread_id, "terminalId" => terminal_id} = input, subscriber, asked) do
    case {lookup(thread_id, terminal_id), input["cwd"]} do
      {nil, nil} ->
        {:error, lookup_error(thread_id, terminal_id)}

      {nil, cwd} ->
        with {:ok, input} <- provider_env(input),
             do:
               starting(input, cwd, fn -> start_session(input, {:attach, input, subscriber}) end)

      {pid, cwd} ->
        # Closed meanwhile (`close_idle/2`, another client): attached as if it had been,
        # once the lease of a start is given back.
        with :closed <- attach_to(pid, input, cwd, subscriber),
             do: attach(asked, subscriber)
    end
  end

  defp attach_to(pid, input, cwd, subscriber) do
    case running_attach_env(input) do
      # A shell that exited may start again here, in a worktree removed since.
      {:ok, input} ->
        attach = fn -> ask(pid, {:attach, input, subscriber}) end

        case is_binary(cwd) and ask(pid, {:starts?, input}) do
          true -> starting(input, cwd, attach)
          false -> attach.()
          :closed -> :closed
        end

      # Only starting a shell needs the provider: a running one can still be attached.
      {:error, _} = refused ->
        ask(pid, {:attach_running, input, subscriber, refused})
    end
  end

  @doc "Stops sending a terminal's events to `subscriber`."
  def detach(thread_id, terminal_id, subscriber) do
    if pid = lookup(thread_id, terminal_id), do: GenServer.cast(pid, {:detach, subscriber})
    # The hub may still hold it for a process that has not reported yet, or be handed
    # it by one closing now. Told after the terminal, the hub hears this after any
    # `Hub.closed` the detach arrived too late for (`retire/2`).
    Hub.forget(thread_id, terminal_id, subscriber)
    :ok
  end

  @doc """
  `terminal.write`: what `client` (a socket, in the input's `:client`) types, or answers a
  program that asks its terminal something. Several clients show one terminal and each may
  answer; the program gets one answer (`HalC2.Terminal.Answers`). A writer that names no
  client is written as given.
  """
  def write(%{"data" => data} = input),
    do: with_session(input, &call(&1, {:write, data, input[:client]}))

  @doc """
  `terminal.resize`: the size `owner`'s view of the terminal has room for. A terminal
  `owner` is attached to is as large as its smallest attached client (each one's
  latest size, from this or its attach); without an attached owner the size is set
  as given.
  """
  def resize(%{"cols" => cols, "rows" => rows} = input, owner \\ nil),
    do: with_session(input, &call(&1, {:resize, cols, rows, owner}))

  def clear(input), do: with_session(input, &call(&1, :clear))

  @doc "`terminal.restart`: a fresh shell with the given launch context and empty scrollback."
  def restart(%{"cwd" => cwd} = input) do
    with {:ok, input} <- provider_env(input),
         do: starting(input, cwd, fn -> start_session(input, {:restart, input}) end)
  end

  # A start that finds a terminal which closes before it answers is for the next one.
  defp start_session(input, message) do
    with :closed <- ask(ensure(input), message), do: start_session(input, message)
  end

  # A shell starts holding its worktree's (else its folder's) lease, its folder checked
  # inside it: storage cleanup removing that worktree waits for the start, or the start
  # for the removal, and then makes the thread's worktree again as a turn does.
  defp starting(%{"threadId" => thread_id} = input, cwd, start) do
    HalC2.WorkspaceLease.with_lease(leased_folder(input, cwd), fn ->
      with :ok <- ready_cwd(thread_id, cwd), do: start.()
    end)
  end

  # The thread's whole worktree for a terminal anywhere in it: the leases of two of its
  # subfolders don't overlap, and both terminals would make the worktree again.
  defp leased_folder(%{"threadId" => thread_id} = input, cwd) do
    with {"thread", %{"worktreePath" => path}} when is_binary(path) <-
           HalC2.Shell.row(node(), thread_id),
         true <- HalC2.Workspace.within?(Path.expand(path), Path.expand(cwd)) do
      path
    else
      _ -> input["worktreePath"] || cwd
    end
  end

  defp ready_cwd(thread_id, cwd) do
    with {:error, %{"_tag" => "TerminalCwdNotFoundError"} = missing} <- check_cwd(cwd) do
      case HalC2.Orchestration.recreate_worktree(thread_id, cwd) do
        :ok ->
          check_cwd(cwd)

        {:error, %{"message" => reason}} ->
          {:error, %{missing | "message" => reason} |> Map.put("reason", reason)}
      end
    end
  end

  @doc """
  Closes the thread's terminals whose shell waits at an idle prompt, as `close/1` does,
  so their output is kept and the next open starts a new shell. For a thread that was
  settled: `wanted?` says whether it is, asked now and again as each closes.

  Returns at once; each terminal decides for itself. One stays open unless its shell is
  known to be idle (`HalC2.Terminal.Hub.idle?/2`), and one whose shell started, or was
  given a line, within the last two seconds may be running a command the process list
  does not show yet. A line, an open or an attach that arrives while a terminal decides
  keeps it open. After that a line finds the terminal closed and never runs, and an open
  starts a new shell.
  """
  @spec close_idle(String.t(), (-> boolean)) :: :ok
  def close_idle(thread_id, wanted?) do
    pids = for {_id, pid} <- sessions(thread_id), do: pid
    if pids != [] and wanted?.(), do: Enum.each(pids, &send(&1, {:close_idle, wanted?}))
    :ok
  end

  @doc """
  The thread's terminals opened for an action that stops when its thread settles
  (`stopOnSettle` in the open that started the shell), each with that shell's launch.
  """
  @spec stopping_on_settle(String.t()) :: [{String.t(), launch}]
  def stopping_on_settle(thread_id) do
    for {id, pid} <- sessions(thread_id),
        {:ok, launch} <- [ask(pid, :stopping_on_settle)],
        do: {id, launch}
  end

  @typedoc "Names one shell of a terminal: each one started in it since has another."
  @opaque launch :: reference

  @doc """
  `close/1` for a terminal while its shell is the one `launch` names; one started in it
  since stays. With `:all` what that shell started ends too, a process that left it
  included. The terminal's own process does all of it, so no other shell starts meanwhile.
  """
  @spec close_launch(map, launch, :shell | :all) :: :ok
  def close_launch(%{"threadId" => thread_id, "terminalId" => id}, launch, what \\ :shell) do
    if pid = lookup(thread_id, id), do: ask(pid, {:close_launch, launch, what}, @stop_all_ms)
    :ok
  end

  defp sessions(thread_id) do
    if Process.whereis(@registry),
      do:
        Registry.select(@registry, [
          {{{thread_id, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}
        ]),
      else: []
  end

  @doc "`terminal.close`: one terminal, or every terminal of the thread without a `terminalId`."
  def close(%{"threadId" => thread_id} = input) do
    delete = input["deleteHistory"] == true

    # Without the terminal services nothing runs, but saved output can still go.
    pids =
      cond do
        Process.whereis(@registry) == nil ->
          []

        input["terminalId"] == nil ->
          Registry.select(@registry, [{{{thread_id, :_}, :"$1", :_}, [], [:"$1"]}])

        true ->
          List.wrap(lookup(thread_id, input["terminalId"]))
      end

    Enum.each(pids, &close_and_wait(&1, delete))

    # A terminal that was not running is closed too: a client resuming its attach to
    # it is not to open it again.
    if pids == [] and is_binary(input["terminalId"]),
      do: Hub.closed(thread_id, input["terminalId"], [])

    # Scrollback of terminals that are not running is on disk only. Every file is
    # tried; the first that could not be removed is the answer.
    if delete do
      input["terminalId"]
      |> case do
        nil -> Enum.uniq(saved_ids(thread_id) ++ [@default_terminal_id])
        terminal_id -> [terminal_id]
      end
      |> Enum.map(&delete_history(thread_id, &1))
      |> Enum.find({:ok, nil}, &match?({:error, _}, &1))
    else
      {:ok, nil}
    end
  end

  # Returns once the terminal is gone and unregistered, so a `terminal.open` that
  # follows starts a new one instead of finding the closing one.
  defp close_and_wait(pid, delete) do
    ref = Process.monitor(pid)
    call(pid, {:close, delete})

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      call_timeout() -> Process.demonitor(ref, [:flush])
    end
  end

  @doc "Writes the scrollback of a thread's running terminals to disk now."
  def save(thread_id) do
    for terminal_id <- running(thread_id),
        pid = lookup(thread_id, terminal_id),
        do: call(pid, :save)

    :ok
  end

  @doc "The ids of a thread's terminals that are running."
  def running(thread_id),
    do: Registry.select(@registry, [{{{thread_id, :"$1"}, :_, :_}, [], [:"$1"]}])

  @doc """
  `terminal.list`: the thread's terminals, running or with saved scrollback, in
  tab order (`default`, then `term-N` by number, then others by name).
  """
  def list(%{"threadId" => thread_id}) do
    running = running(thread_id)

    ids =
      (running ++ saved_ids(thread_id))
      |> Enum.uniq()
      |> Enum.sort_by(fn id ->
        case Regex.run(~r/^term-(\d+)$/, id) do
          [_, n] -> {1, String.to_integer(n), id}
          nil -> {if(id == "default", do: 0, else: 2), 0, id}
        end
      end)

    {:ok, %{"terminalIds" => ids}}
  end

  def start_link({thread_id, terminal_id}),
    do:
      GenServer.start_link(__MODULE__, {thread_id, terminal_id},
        name: via(thread_id, terminal_id)
      )

  defp with_session(%{"threadId" => thread_id, "terminalId" => terminal_id}, fun) do
    case lookup(thread_id, terminal_id) do
      nil -> {:error, lookup_error(thread_id, terminal_id)}
      pid -> fun.(pid)
    end
  end

  defp ensure(%{"threadId" => thread_id, "terminalId" => terminal_id}) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {thread_id, terminal_id}}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp lookup(thread_id, terminal_id) do
    # Never a dead one the registry still lists, which an attach would find again.
    GenServer.whereis(via(thread_id, terminal_id))
  end

  defp via(thread_id, terminal_id), do: {:via, Registry, {@registry, {thread_id, terminal_id}}}

  @doc "How long a call to a terminal waits for its reply, in milliseconds."
  def call_timeout, do: Application.get_env(:hal_c2, :terminal_call_ms, @call_timeout)

  # A terminal that just closed is not an error to a caller that raced it.
  defp call(pid, message) do
    GenServer.call(pid, message, call_timeout())
  catch
    :exit, {:noproc, _} ->
      {:error, %{"_tag" => "TerminalSessionLookupError", "message" => "terminal closed"}}

    :exit, {:normal, _} ->
      {:ok, nil}
  end

  # For a caller that goes on with the next terminal: `:closed` when this one was gone
  # already, or closed before it answered.
  defp ask(pid, message, timeout \\ call_timeout()) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> :closed
  end

  # A `providerInstanceId` runs the shell as that provider does: the instance's
  # variables over the client's env, and its home as CODEX_HOME or
  # CLAUDE_CONFIG_DIR. The snapshot never carries env, so secrets stay here. Settings
  # that could not be read refuse every instance: they cannot say what it sets.
  defp provider_env(%{"providerInstanceId" => id} = input) when is_binary(id) do
    if HalC2.Settings.unreadable?(),
      do: {:error, settings_unreadable_error(id)},
      else: provider_env(input, id)
  end

  defp provider_env(input), do: {:ok, input}

  defp provider_env(input, id) do
    settings = HalC2.Settings.settings()
    instance = get_in(settings, ["providerInstances", id])
    driver = (instance || %{})["driver"] || id

    if instance == nil and driver not in ~w(codex claudeAgent) and not HalC2.Acp.agent?(id) do
      {:error,
       %{
         "_tag" => "TerminalProviderInstanceNotFoundError",
         "providerInstanceId" => id,
         "message" => "Provider instance is not available: #{id}"
       }}
    else
      config =
        if instance,
          do: instance["config"] || %{},
          else: get_in(settings, ["providers", id]) || %{}

      env =
        (input["env"] || %{})
        |> Map.merge(HalC2.Settings.instance_env(id))
        |> Map.new(fn
          {key, value} when key in ~w(CODEX_HOME CLAUDE_CONFIG_DIR) ->
            {key, Path.expand(value)}

          {"GROK_HOME", dir} ->
            {"GROK_HOME", HalC2.Paths.expand_home(dir, HalC2.Paths.user_home())}

          pair ->
            pair
        end)
        |> put_home(driver, String.trim(config["homePath"] || ""))

      {:ok, input |> Map.delete("providerInstanceId") |> Map.put("env", env)}
    end
  end

  # A live shell needs nothing more from settings, so unreadable ones do not keep a
  # client from it. Without a `cwd` the attach starts nothing, even if the shell ended.
  defp running_attach_env(%{"providerInstanceId" => id} = input) when is_binary(id) do
    if HalC2.Settings.unreadable?(),
      do: {:ok, Map.drop(input, ["cwd", "providerInstanceId"])},
      else: provider_env(input)
  end

  defp running_attach_env(input), do: {:ok, input}

  defp settings_unreadable_error(id) do
    %{
      "_tag" => "TerminalProviderEnvironmentError",
      "providerInstanceId" => id,
      "cause" => "settings.json cannot be read",
      "reason" => "settings.json cannot be read",
      "message" =>
        "Could not prepare the terminal environment for provider instance: #{id}: " <>
          "settings.json cannot be read"
    }
  end

  defp put_home(env, _driver, ""), do: env
  defp put_home(env, "codex", home), do: Map.put(env, "CODEX_HOME", Path.expand(home))

  defp put_home(env, "claudeAgent", home),
    do: Map.put(env, "CLAUDE_CONFIG_DIR", Path.expand(home))

  defp put_home(env, _driver, _home), do: env

  defp check_cwd(cwd) do
    case File.stat(cwd) do
      {:ok, %{type: :directory}} ->
        :ok

      {:ok, _} ->
        {:error,
         %{
           "_tag" => "TerminalCwdNotDirectoryError",
           "cwd" => cwd,
           "message" => "Terminal cwd is not a directory: #{cwd}"
         }}

      {:error, :enoent} ->
        {:error,
         %{
           "_tag" => "TerminalCwdNotFoundError",
           "cwd" => cwd,
           "message" => "Terminal cwd does not exist: #{cwd}",
           "advice" => "Restore the folder #{cwd}, then open the terminal again."
         }}

      {:error, reason} ->
        {:error,
         %{
           "_tag" => "TerminalCwdStatError",
           "cwd" => cwd,
           "message" => "Failed to access terminal cwd: #{cwd} (#{reason})"
         }}
    end
  end

  defp lookup_error(thread_id, terminal_id),
    do: %{
      "_tag" => "TerminalSessionLookupError",
      "threadId" => thread_id,
      "terminalId" => terminal_id,
      "message" => "Unknown terminal thread: #{thread_id}, terminal: #{terminal_id}"
    }

  defp not_running_error(state),
    do: %{
      "_tag" => "TerminalNotRunningError",
      "threadId" => state.thread_id,
      "terminalId" => state.terminal_id,
      "message" =>
        "Terminal is not running for thread: #{state.thread_id}, terminal: #{state.terminal_id}"
    }

  # --- session --------------------------------------------------------------------

  @impl true
  def init({thread_id, terminal_id}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       thread_id: thread_id,
       terminal_id: terminal_id,
       cwd: nil,
       worktree_path: nil,
       env: nil,
       cols: @default_cols,
       rows: @default_rows,
       status: "starting",
       os_pid: nil,
       exit_code: nil,
       exit_signal: nil,
       history: History.reopen(read_history(thread_id, terminal_id), @replay_bytes),
       carry: "",
       output: [],
       output_timer: nil,
       persist_timer: nil,
       subprocess: false,
       child_label: nil,
       seq: 0,
       updated_at: now(),
       subscribers: %{},
       # Each attached client's last reported size; a shared terminal is as large
       # as the smallest (`fit/2`).
       sizes: %{},
       # Which client answers the program's questions (`HalC2.Terminal.Answers`).
       answers: %{},
       # The pid of an attach in flight, told what the attach itself produces
       # as `:hal_c2_terminal_attach` (see `handle_call({:attach, …})`).
       attach_capture: nil,
       error: nil,
       # For `close_idle/2`: the running shell's program, when it last got something to
       # run (`given_work/1`), and a mark that changes whenever someone uses the terminal.
       shell: nil,
       worked_at: nil,
       used: nil,
       # Changes with every shell started here (`close_launch/3`), and whether this one was
       # started for an action that stops when the thread settles.
       launch: nil,
       stop_on_settle: false
     }}
  end

  @impl true
  def handle_call({:open, input}, _from, state) do
    state = state |> keep_on_settle(input) |> open_session(input) |> used()
    {:reply, {:ok, snapshot(state)}, state}
  end

  def handle_call({:attach_if, input, subscriber, wanted?}, from, %{cwd: nil} = state) do
    if wanted?.() do
      {:reply, {:ok, snapshot}, state} = handle_call({:attach, input, subscriber}, from, state)
      {:reply, {:ok, snapshot, state.launch}, state}
    else
      {:stop, :normal, :unwanted, state}
    end
  end

  def handle_call({:attach_if, _input, _subscriber, _wanted?}, _from, state),
    do: {:reply, :unwanted, state}

  def handle_call({:starts?, input}, _from, state),
    do: {:reply, attach_starts?(state, input), used(state)}

  def handle_call({:attach, input, subscriber}, _from, state) do
    # The snapshot holds the pending batch and whatever this attach starts, so a
    # subscriber attaching again is left out of the events they produce; others get them.
    # Those events are also told to the attaching pid as `:hal_c2_terminal_attach`:
    # a socket attaching for a new subscription fans them out to the subscriptions
    # it already holds to this terminal (its per-subscription floors keep the new
    # one from being told twice), which a plain re-send would break for a direct
    # subscriber reading snapshot-plus-events. Other direct subscribers ignore
    # the shape.
    {ref, others} = Map.pop(state.subscribers, subscriber)

    # `Map.put/3`, not a strict update: a terminal whose suspend timed out
    # in a hot reload never ran `code_change/3` and has no field yet.
    state =
      %{state | subscribers: others}
      |> Map.put(:attach_capture, subscriber)
      |> flush_output()
      |> keep_on_settle(input)

    open? = attach_starts?(state, input)
    state = put_size(state, subscriber, input["cols"], input["rows"])

    # The size changes when a client says how much room it has, or one that did leaves.
    state =
      cond do
        open? ->
          open_session(state, input)

        is_map_key(input, "cols") or is_map_key(input, "rows") ->
          resize_shared(state, fit(state, input))

        true ->
          state
      end

    state = state |> Map.put(:attach_capture, nil) |> used()
    subscribers = Map.put(state.subscribers, subscriber, ref || Process.monitor(subscriber))

    # A shell that failed to start while attaching is explained to the attaching
    # client too; its snapshot alone only says "error".
    if open? and state.status == "error",
      do: send(subscriber, {:hal_c2_terminal, {state.thread_id, state.terminal_id}, state.error})

    limit = history_limit(input)
    {:reply, {:ok, snapshot(state, limit)}, %{state | subscribers: subscribers}}
  end

  def handle_call({:attach_running, _input, _subscriber, refused}, _from, %{os_pid: nil} = state),
    do: {:reply, refused, state}

  def handle_call({:attach_running, input, subscriber, _refused}, from, state),
    do: handle_call({:attach, Map.delete(input, "cwd"), subscriber}, from, state)

  def handle_call({:write, data}, from, state),
    do: handle_call({:write, data, nil}, from, state)

  def handle_call({:write, _data, _client}, _from, %{os_pid: nil} = state),
    do: {:reply, {:error, not_running_error(state)}, state}

  def handle_call({:write, data, client}, _from, state) do
    now = System.monotonic_time(:millisecond)
    {answers, data} = state |> Map.get(:answers, %{}) |> Answers.take(data, client, now)
    state = Map.put(state, :answers, answers)
    if data != "", do: :ok = :exec.send(state.os_pid, data)
    # Enter, or readline's Ctrl-O: the rest only edits the line, or is a client's
    # answer to the shell.
    {:reply, {:ok, nil}, if(data =~ ~r/[\r\n\x0F]/, do: given_work(state), else: state)}
  end

  def handle_call({:resize, cols, rows}, from, state),
    do: handle_call({:resize, cols, rows, nil}, from, state)

  def handle_call({:resize, cols, rows, owner}, _from, state) do
    state =
      if is_map_key(state.subscribers, owner),
        do: state |> put_size(owner, cols, rows) |> refit(),
        else: resize_shared(state, {cols, rows})

    {:reply, {:ok, nil}, state}
  end

  def handle_call(:clear, _from, state) do
    # Output printed before the clear must reach the clients before "cleared".
    state = flush_output(state)
    state = %{state | history: History.clear(state.history)} |> schedule_persist()
    {:reply, {:ok, nil}, emit(state, %{"type" => "cleared"})}
  end

  def handle_call({:restart, input}, _from, state) do
    # Stopped before the clear, so the old shell's last output is not in the new scrollback.
    state =
      state
      |> stop_shell()
      |> launch_context(input)
      |> Map.put(:history, History.new())
      |> start_shell("restarted")

    {:reply, {:ok, snapshot(state)}, state}
  end

  def handle_call(:save, _from, state) do
    if state.persist_timer, do: Process.cancel_timer(state.persist_timer)
    persist(state)
    {:reply, :ok, %{state | persist_timer: nil}}
  end

  def handle_call(:stopping_on_settle, _from, %{stop_on_settle: true} = state),
    do: {:reply, {:ok, state.launch}, state}

  def handle_call(:stopping_on_settle, _from, state), do: {:reply, :no, state}

  def handle_call({:close_launch, launch, :shell}, _from, %{launch: launch} = state),
    do: {:stop, :normal, :ok, state |> stop_shell() |> retire(false)}

  def handle_call({:close_launch, launch, :all}, _from, %{launch: launch} = state) do
    Stop.started_in(state.thread_id, state.terminal_id)
    state = stop_shell(state)
    # What its shell started again meanwhile.
    Stop.left_by(state.thread_id, state.terminal_id)
    {:stop, :normal, :ok, retire(state, false)}
  end

  def handle_call({:close_launch, _launch, _what}, _from, state), do: {:reply, :ok, state}

  def handle_call({:close, delete_history}, _from, state) do
    {:stop, :normal, {:ok, nil}, state |> stop_shell() |> retire(delete_history)}
  end

  @impl true
  def handle_cast({:detach, subscriber}, state) do
    case Map.pop(state.subscribers, subscriber) do
      {nil, _} ->
        {:noreply, state}

      {ref, subscribers} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{state | subscribers: subscribers} |> gone(subscriber)}
    end
  end

  @impl true
  def handle_info({:stdout, os_pid, data}, %{os_pid: os_pid} = state),
    do: {:noreply, take_output(state, data)}

  def handle_info({:DOWN, os_pid, :process, _pid, reason}, %{os_pid: os_pid} = state) do
    {code, signal} =
      case reason do
        :normal ->
          {0, nil}

        {:exit_status, status} ->
          case :exec.status(status) do
            {:status, code} -> {code, nil}
            {:signal, signal, _core} -> {nil, signal_number(signal)}
          end

        _ ->
          {nil, nil}
      end

    state =
      %{
        flush_output(state)
        | status: "exited",
          os_pid: nil,
          exit_code: code,
          exit_signal: signal,
          subprocess: false,
          child_label: nil
      }
      |> emit(%{"type" => "exited", "exitCode" => code, "exitSignal" => signal})

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case state.subscribers do
      %{^pid => ^ref} ->
        {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)} |> gone(pid)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:output, state), do: {:noreply, flush_output(state)}

  # From `HalC2.Terminal.Hub`: too many terminals have ended. Started again since, this
  # one stays.
  def handle_info(:evict, %{os_pid: nil} = state), do: {:stop, :normal, retire(state, false)}

  # Who followed this terminal when its last process closed.
  def handle_info({:followers, pids}, state) do
    state = flush_output(state)
    key = {state.thread_id, state.terminal_id}
    event = %{"type" => "snapshot", "snapshot" => snapshot(state)}

    subscribers =
      Enum.reduce(pids, state.subscribers, fn pid, subscribers ->
        if is_map_key(subscribers, pid) do
          subscribers
        else
          send(pid, {:hal_c2_terminal, key, event})
          Map.put(subscribers, pid, Process.monitor(pid))
        end
      end)

    {:noreply, %{state | subscribers: subscribers}}
  end

  # From a restarted `HalC2.Terminal.Hub`, which lost its list.
  def handle_info(:report, state) do
    Hub.upsert(summary(state), self())
    {:noreply, state}
  end

  def handle_info(:persist, state) do
    persist(state)
    {:noreply, %{state | persist_timer: nil}}
  end

  # From `HalC2.Terminal.Hub`: the command running in the shell changed.
  def handle_info({:activity, subprocess, label}, state) do
    if {subprocess, label} == {state.subprocess, state.child_label} or state.os_pid == nil do
      {:noreply, state}
    else
      state = %{state | subprocess: subprocess, child_label: label}

      {:noreply,
       emit(state, %{
         "type" => "activity",
         "hasRunningSubprocess" => subprocess,
         "label" => label(state)
       })}
    end
  end

  # `HalC2.Orchestration.SettleAction` stops it with what it left running.
  def handle_info({:close_idle, _wanted?}, %{stop_on_settle: true} = state),
    do: {:noreply, state}

  # Lines typed while the process list was read are in the mailbox by now. The second
  # message is behind them, so it is handled once they are, and finds `used` changed.
  def handle_info({:close_idle, wanted?}, %{os_pid: os_pid, shell: shell} = state)
      when os_pid != nil and shell != nil do
    if quiet?(state) and Hub.idle?(os_pid, shell),
      do: send(self(), {:close_idle, wanted?, state.used})

    {:noreply, state}
  end

  def handle_info({:close_idle, wanted?, used}, %{os_pid: os_pid, used: used} = state)
      when os_pid != nil do
    if wanted?.(),
      do: {:stop, :normal, state |> stop_shell() |> retire(false)},
      else: {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A terminal from before the attach capture, the client sizes, `close_idle/2` or
  # `close_launch/3` has no field for them; without a `shell` the third leaves it open. The
  # answers are read with a default instead, a suspend that timed out never getting here.
  @impl true
  def code_change(_old, state, _extra),
    do:
      {:ok,
       Map.merge(
         %{
           attach_capture: nil,
           sizes: %{},
           shell: nil,
           worked_at: nil,
           used: nil,
           launch: make_ref(),
           stop_on_settle: false
         },
         state
       )}

  @impl true
  def terminate(_reason, state) do
    # Unregister here: the registry drops a dead process's key only afterwards, and
    # until then a lookup finds the terminal that is already closing.
    Registry.unregister(@registry, {state.thread_id, state.terminal_id})
    state = stop_shell(state)
    if state.persist_timer, do: persist(state)
    :ok
  end

  defp given_work(state),
    do: state |> Map.put(:worked_at, System.monotonic_time(:millisecond)) |> used()

  # A client is at the terminal: a `close_idle/2` still deciding leaves it open.
  defp used(state), do: Map.put(state, :used, make_ref())

  # Long enough since for the process list to show what the shell was given.
  defp quiet?(%{worked_at: at}) do
    quiet_ms = Application.get_env(:hal_c2, :terminal_quiet_ms, @quiet_ms)
    System.monotonic_time(:millisecond) - at >= quiet_ms
  end

  # Whether attaching with `input` starts a shell.
  defp attach_starts?(state, input) do
    input["cwd"] != nil and
      (state.cwd == nil or (state.os_pid == nil and input["restartIfNotRunning"] == true))
  end

  # The end of the process, its followers left with the hub for the next one.
  defp retire(state, delete_history) do
    state = emit(state, %{"type" => "closed"})
    Hub.closed(state.thread_id, state.terminal_id, Map.keys(state.subscribers))
    forget_detached(state)
    unless delete_history, do: persist(state)
    %{state | persist_timer: nil, cwd: nil}
  end

  # Detaches that arrived while the close was stopping the shell, too late for the
  # list `Hub.closed` took: the hub hears of them after it, from this process, so it
  # drops them. One that arrives later still finds the hub told, as `detach/3` tells
  # the hub after this process.
  defp forget_detached(state) do
    receive do
      {:"$gen_cast", {:detach, subscriber}} ->
        Hub.forget(state.thread_id, state.terminal_id, subscriber)
        forget_detached(state)
    after
      0 -> :ok
    end
  end

  # Starts the shell, or updates a running one, the way `terminal.open` does: a new
  # cwd, worktree, or env replaces the shell and its scrollback; an exited shell is
  # started again with empty scrollback.
  defp open_session(state, input) do
    worktree = Map.get(input, "worktreePath", state.worktree_path)
    ended? = state.status in ["exited", "error"]

    changed =
      state.cwd != nil and
        (state.cwd != input["cwd"] or state.env != env_input(input) or
           state.worktree_path != worktree)

    state =
      cond do
        changed or ended? ->
          state
          |> stop_shell()
          |> launch_context(input)
          |> Map.put(:history, History.new())
          |> schedule_persist()

        state.cwd == nil ->
          launch_context(state, input)

        true ->
          state
      end

    # A running shell keeps its size unless the open asks for one.
    asked? = is_map_key(input, "cols") or is_map_key(input, "rows")

    {cols, rows} =
      if state.os_pid && !asked?, do: {state.cols, state.rows}, else: fit(state, input)

    if state.os_pid,
      do: resize_to(state, cols, rows),
      else:
        start_shell(
          %{state | cols: cols, rows: rows},
          if(ended?, do: "restarted", else: "started"),
          input["command"]
        )
  end

  # The running shell goes on for something else than the action it was started for.
  defp keep_on_settle(state, %{"stopOnSettle" => false}),
    do: Map.put(state, :stop_on_settle, false)

  defp keep_on_settle(state, _input), do: state

  # A new shell is as large as the smallest attached client too. `Map.merge/2` for the
  # fields a terminal that missed `code_change/3` has not got.
  defp launch_context(state, input) do
    {cols, rows} = fit(state, input)

    %{
      state
      | cwd: input["cwd"],
        worktree_path: Map.get(input, "worktreePath", state.worktree_path),
        env: env_input(input),
        cols: cols,
        rows: rows
    }
    |> Map.merge(%{launch: make_ref(), stop_on_settle: input["stopOnSettle"] == true})
  end

  defp env_input(input) do
    case input["env"] do
      env when is_map(env) and map_size(env) > 0 -> env
      _ -> nil
    end
  end

  @doc """
  Whether this MC can open a terminal: a container can leave out the device they come
  from, and Windows has none.
  """
  def available?, do: File.exists?(Application.get_env(:hal_c2, :pty_device, "/dev/ptmx"))

  defp start_shell(state, event, command \\ nil) do
    state = stop_shell(state)

    options = [
      :stdin,
      :stdout,
      # stderr on the pty too: bash is interactive only when fd 2 is a terminal;
      # otherwise it prints no prompt and Ctrl-C ends the shell itself.
      {:stderr, :stdout},
      :pty,
      # erlexec turns the pty's echo off by default, and readline follows it,
      # so nothing the user typed would show.
      :pty_echo,
      :monitor,
      {:winsz, {state.rows, state.cols}},
      {:cd, String.to_charlist(state.cwd)},
      {:env, [:clear | spawn_env(state.env) ++ [started_for(state)]]},
      {:kill_timeout, 1}
    ]

    case shell() do
      nil ->
        failed(state, "No shell found (tried #{Enum.map_join(shells(), ", ", &hd/1)})")

      shell ->
        argv = scoped(command_argv(shell, command))

        case :exec.run(argv, options) do
          {:ok, exec_pid, os_pid} ->
            # `:exec.run_link` would drop the DOWN message. Linked, the shell is killed
            # with the terminal even when `terminate/2` never runs (a killed terminal).
            Process.link(exec_pid)

            state = %{
              state
              | status: "running",
                os_pid: os_pid,
                exit_code: nil,
                exit_signal: nil,
                subprocess: false,
                child_label: nil,
                carry: ""
            }

            state = state |> Map.put(:shell, hd(shell)) |> given_work() |> advance()
            event = %{"type" => event, "snapshot" => snapshot(state)}
            emit(state, event, advance: false)

          {:error, reason} ->
            failed(state, "Could not start #{hd(shell)}: #{inspect(reason)}")
        end
    end
  end

  # What runs in the terminal names it by this (`HalC2.LocalServers.Owner`).
  defp started_for(state),
    do: HalC2.LocalServers.Owner.env(state.thread_id, state.terminal_id)

  defp failed(state, message) do
    Logger.warning("terminal #{state.terminal_id}: #{message}")

    state =
      emit(%{state | status: "error", os_pid: nil}, %{"type" => "error", "message" => message})

    %{
      state
      | error: %{
          "type" => "error",
          "message" => message,
          "threadId" => state.thread_id,
          "terminalId" => state.terminal_id,
          "sequence" => state.seq
        }
    }
  end

  # The shell in a scope of the agents' slice where there is a user manager
  # (`HalC2.Subprocess.Scopes`), held to the same limits as agents. Through the same pid:
  # `systemd-run --scope` execs it. Its scope ends with what runs in it, as before.
  defp scoped(argv) do
    if Scopes.available?(),
      do: Scopes.wrap_argv(argv, Scopes.terminal_unit()),
      else: argv
  end

  defp stop_shell(%{os_pid: nil} = state), do: state

  # `:exec.stop` only signals the shell, and an interactive shell ignores its SIGTERM.
  # erlexec's own SIGKILL waits for its event loop to fall idle, which output from any
  # other process it runs can put off indefinitely, so the kill is sent from here. The
  # monitor's DOWN says the shell is gone, so a close or restart that returns has freed
  # the OS process.
  defp stop_shell(state) do
    state = if :exec.stop(state.os_pid) == :ok, do: kill_unless_gone(state), else: state
    %{flush_output(state) | os_pid: nil}
  end

  defp kill_unless_gone(state) do
    case await_down(state, @term_ms) do
      {:gone, state} ->
        state

      {:running, state} ->
        :exec.kill(state.os_pid, 9)
        {_, state} = await_down(state, @stop_ms)
        state
    end
  end

  # erlexec sends all of a shell's output before its DOWN; what arrives in between is
  # still the shell's and belongs in the scrollback a close saves. `ms` bounds the
  # whole wait, so a shell that keeps printing cannot renew it.
  defp await_down(state, ms),
    do: await_until(state, System.monotonic_time(:millisecond) + ms)

  defp await_until(%{os_pid: os_pid} = state, deadline) do
    receive do
      {:stdout, ^os_pid, data} -> await_until(take_output(state, data), deadline)
      {:DOWN, ^os_pid, :process, _pid, _reason} -> {:gone, state}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:running, state}
    end
  end

  # Output of the shell: into the scrollback and the batch sent after `@output_ms`. What
  # waits behind it is taken along: a command can print small pieces faster than they are
  # stored one by one, and a clear or a resize would wait behind all of them.
  defp take_output(state, data) do
    data = [data | waiting_output(state.os_pid, @taken_bytes - byte_size(data))]
    {text, carry} = History.utf8(state.carry, IO.iodata_to_binary(data))

    state = %{
      state
      | carry: carry,
        history: History.append(state.history, text),
        output: [state.output, text]
    }

    state =
      if state.output_timer,
        do: state,
        else: %{state | output_timer: Process.send_after(self(), :output, @output_ms)}

    schedule_persist(state)
  end

  defp waiting_output(_os_pid, left) when left <= 0, do: []

  defp waiting_output(os_pid, left) do
    receive do
      {:stdout, ^os_pid, data} -> [data | waiting_output(os_pid, left - byte_size(data))]
    after
      0 -> []
    end
  end

  defp put_size(state, pid, cols, rows) when is_integer(cols) and is_integer(rows),
    do: Map.put(state, :sizes, Map.put(Map.get(state, :sizes, %{}), pid, {cols, rows}))

  defp put_size(state, _pid, _cols, _rows), do: state

  # A client left: its size no longer counts, and another answers the program.
  defp gone(state, pid) do
    answers = state |> Map.get(:answers, %{}) |> Answers.leave(pid)
    state |> Map.put(:answers, answers) |> drop_size(pid)
  end

  # A client that left no longer holds the terminal small.
  defp drop_size(state, pid) do
    sizes = Map.get(state, :sizes, %{})

    if is_map_key(sizes, pid),
      do: state |> Map.put(:sizes, Map.delete(sizes, pid)) |> refit(),
      else: state
  end

  # The smallest of the attached clients' sizes, else the size `input` asks for (else
  # the current one).
  defp fit(state, input) do
    case Map.values(Map.get(state, :sizes, %{})) do
      [] ->
        {input["cols"] || state.cols, input["rows"] || state.rows}

      sizes ->
        {sizes |> Enum.map(&elem(&1, 0)) |> Enum.min(),
         sizes |> Enum.map(&elem(&1, 1)) |> Enum.min()}
    end
  end

  defp refit(state), do: resize_shared(state, fit(state, %{}))

  # Resizes the running shell and tells the other clients the new grid, on `activity`:
  # older clients reject event types they do not know.
  defp resize_shared(state, {cols, rows}) do
    changed? = {cols, rows} != {state.cols, state.rows}
    state = resize_to(state, cols, rows)
    told? = state.subscribers != %{} or Map.get(state, :attach_capture) != nil

    if changed? and state.os_pid != nil and told?,
      do:
        emit(state, %{
          "type" => "activity",
          "hasRunningSubprocess" => state.subprocess,
          "label" => label(state),
          "cols" => cols,
          "rows" => rows
        }),
      else: state
  end

  defp resize_to(state, cols, rows) do
    if state.os_pid && {cols, rows} != {state.cols, state.rows},
      do: :exec.winsz(state.os_pid, rows, cols)

    %{state | cols: cols, rows: rows}
  end

  defp flush_output(%{output: []} = state), do: state

  defp flush_output(state) do
    if state.output_timer, do: Process.cancel_timer(state.output_timer)
    data = IO.iodata_to_binary(state.output)
    state = %{state | output: [], output_timer: nil}
    if data == "", do: state, else: emit(state, %{"type" => "output", "data" => data})
  end

  # Sends an event to attached clients (the `started` snapshot goes out as
  # `snapshot`) and keeps the hub's summary current.
  defp emit(state, event, opts \\ []) do
    state = if Keyword.get(opts, :advance, true), do: advance(state), else: state

    event =
      Map.merge(event, %{
        "threadId" => state.thread_id,
        "terminalId" => state.terminal_id,
        "sequence" => state.seq
      })

    attach_event =
      if event["type"] == "started",
        do: %{"type" => "snapshot", "snapshot" => event["snapshot"]},
        else: event

    key = {state.thread_id, state.terminal_id}
    for {pid, _} <- state.subscribers, do: send(pid, {:hal_c2_terminal, key, attach_event})

    # An attach in flight left its pid out above; it is told as an attach event
    # instead (see `handle_call({:attach, …})`) — except an error, which the
    # attach handler sends the attacher itself, as the plain event, so the
    # attacher is told exactly once.
    if capture = Map.get(state, :attach_capture),
      do:
        unless(event["type"] == "error",
          do: send(capture, {:hal_c2_terminal_attach, key, attach_event})
        )

    if event["type"] in ~w(started restarted exited error activity),
      do: Hub.upsert(summary(state), self())

    state
  end

  defp advance(state), do: %{state | seq: state.seq + 1, updated_at: now()}

  @doc """
  The most bytes of history the client of an attach `input` asked for
  (`maxHistoryBytes`), or nil for all there is.
  """
  def history_limit(%{"maxHistoryBytes" => limit}) when is_integer(limit) and limit > 0, do: limit
  def history_limit(_input), do: nil

  defp snapshot(state, limit \\ nil) do
    state
    |> summary()
    |> Map.drop(["hasRunningSubprocess"])
    |> Map.merge(%{
      "history" => History.replay(state.history, limit),
      "sequence" => state.seq,
      "cols" => state.cols,
      "rows" => state.rows
    })
  end

  defp summary(state),
    do: %{
      "threadId" => state.thread_id,
      "terminalId" => state.terminal_id,
      "cwd" => state.cwd,
      "worktreePath" => state.worktree_path,
      "status" => state.status,
      "pid" => state.os_pid,
      "exitCode" => state.exit_code,
      "exitSignal" => state.exit_signal,
      "hasRunningSubprocess" => state.subprocess,
      "label" => label(state),
      "updatedAt" => state.updated_at
    }

  defp label(%{subprocess: true, child_label: label}) when is_binary(label) and label != "",
    do: String.slice(label, 0, 128)

  defp label(%{terminal_id: terminal_id}) do
    case Regex.run(~r/^term(?:inal)?-(\d+)$/i, terminal_id) do
      [_, n] -> "Terminal #{n}"
      nil -> String.slice(terminal_id, 0, 128)
    end
  end

  # --- shell and env --------------------------------------------------------------

  # The user's shell first, then common ones (`:terminal_shells` replaces the
  # common ones, for tests of a machine without them). zsh must not print its partial-line
  # marker into a fresh terminal.
  @doc """
  The shell a terminal starts, as its argv: the program `SHELL` names when it is there,
  else the first fallback that is; nil when none is.
  """
  def shell, do: Enum.find(shells(), &File.exists?(hd(&1)))

  @doc "What a shell's program goes by, whatever its folder: `pwsh`, `cmd`, `nu`, `zsh`."
  def shell_name(program) do
    program
    |> Path.basename()
    |> String.downcase()
    |> String.replace_suffix(".exe", "")
  end

  # How a startup command is handed to the shell that will run it: PowerShell
  # takes `-Command`, cmd `/c`, Nushell `-c` with the login flag that makes it read its
  # config, and POSIX shells `-ic`. No command, no extras.
  defp command_argv(shell, nil), do: shell

  defp command_argv(shell, command) do
    case shell_name(hd(shell)) do
      name when name in ["pwsh", "powershell"] -> shell ++ ["-Command", command]
      "cmd" -> shell ++ ["/c", command]
      "nu" -> shell ++ ["-l", "-c", command]
      _posix -> shell ++ ["-ic", command]
    end
  end

  defp shells do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} -> windows_shells()
      _ -> posix_shells()
    end
  end

  # PowerShell 7 first, then Windows PowerShell, then the command prompt:
  # the first installed, by the name it is on the path under.
  defp windows_shells do
    for name <- ~w(pwsh powershell cmd),
        path = HalC2.Executable.find(name),
        path != nil,
        do: [path]
  end

  defp posix_shells do
    requested = "SHELL" |> System.get_env("") |> requested_shell()

    [requested | Application.get_env(:hal_c2, :terminal_shells, @fallback_shells)]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.map(&[&1 | startup_flags(Path.basename(&1))])
  end

  # `SHELL` is one path, spaces and all (`/Users/Jane Doe/.local/bin/fish`). Only when
  # there is no such file is it read as a path and flags (`/bin/bash -l`): the path up
  # to the first flag, else its first word. The flags are not the terminal's to pass.
  defp requested_shell(value) do
    whole = String.trim(value)
    [before_flags | _] = String.split(whole, ~r/\s+-/, parts: 2)
    paths = [whole, before_flags, whole |> String.split() |> List.first()]

    if whole != "", do: Enum.find(paths, before_flags, &(is_binary(&1) and File.regular?(&1)))
  end

  defp startup_flags("zsh"), do: ["-o", "nopromptsp"]

  # macOS terminals start login shells, and people there keep their Bash setup in
  # `~/.bash_profile`, which no other Bash reads.
  defp startup_flags("bash") do
    if match?({:unix, :darwin}, Application.get_env(:hal_c2, :os_type, :os.type())),
      do: ["-l"],
      else: []
  end

  defp startup_flags(_shell), do: []

  defp spawn_env(runtime_env) do
    base =
      for {key, value} <- HalC2.Subprocess.Env.clean(),
          upper = String.upcase(key),
          upper not in @excluded_env,
          not String.starts_with?(upper, @excluded_env_prefixes),
          into: %{},
          do: {key, value}

    # `TERM_PROGRAM` in the MC's own environment names the terminal the MC was started
    # from, not this one, so it goes; what the client or the provider instance sets is
    # the user's and stays (one set in the shell's startup files wins after this).
    env =
      base
      |> without_appimage()
      |> Map.merge(%{
        "TERM_PROGRAM" => "hal-c2",
        "TERM_PROGRAM_VERSION" => to_string(Application.spec(:hal_c2, :vsn))
      })
      |> Map.merge(runtime_env || %{})
      |> without_fish_queries()
      |> Map.put("TERM", "xterm-256color")
      |> Map.put_new("COLORTERM", "truecolor")
      |> with_registry_agents()

    for {key, value} <- env, value != "" or key == "COLORTERM", do: {key, value}
  end

  # The commands of installed registry agents, so `acme login` runs by name. They come
  # last: one never hides a tool of the user's.
  defp with_registry_agents(%{"PATH" => path} = env) when path != "" do
    dirs = HalC2.Acp.Catalog.command_dirs() -- String.split(path, ":")
    %{env | "PATH" => Enum.join([path | dirs], ":")}
  end

  defp with_registry_agents(env), do: env

  # fish 4.1 and newer asks the terminal what it can do before its first prompt, and
  # waits about ten seconds for an answer that may not come. `fish_features` is a comma
  # separated list; one that already says either way about the queries is the user's.
  defp without_fish_queries(env) do
    flags = env |> Map.get("fish_features", "") |> String.split([",", " "], trim: true)

    if Enum.any?(flags, &(&1 in ["query-term", "no-query-term"])),
      do: env,
      else: Map.put(env, "fish_features", Enum.join(flags ++ ["no-query-term"], ","))
  end

  # Started from an AppImage, the MC's environment describes the AppImage: its markers,
  # and search paths into its temporary mount. A shell resolving tools there would run
  # the bundle's, so only the user's entries are left, and a search path with none goes,
  # for its consumers to use their defaults.
  defp without_appimage(env) when is_map_key(env, "APPIMAGE") or is_map_key(env, "APPDIR") do
    mount = env |> Map.get("APPDIR", "") |> String.trim_trailing("/")
    env = Map.drop(env, @appimage_env)

    if mount == "",
      do: env,
      else: Enum.reduce(@appimage_search_paths, env, &drop_mount(&2, &1, mount))
  end

  defp without_appimage(env), do: env

  defp drop_mount(env, key, mount) when is_map_key(env, key) do
    kept =
      env[key]
      |> String.split(":", trim: true)
      |> Enum.reject(&(&1 == mount or String.starts_with?(&1, mount <> "/")))

    if kept == [], do: Map.delete(env, key), else: Map.put(env, key, Enum.join(kept, ":"))
  end

  defp drop_mount(env, _key, _mount), do: env

  # --- history on disk ------------------------------------------------------------

  defp schedule_persist(%{persist_timer: nil} = state),
    do: %{state | persist_timer: Process.send_after(self(), :persist, @persist_ms)}

  defp schedule_persist(state), do: state

  defp persist(state) do
    write_history(state.thread_id, state.terminal_id, History.value(state.history))
  rescue
    error -> Logger.warning("terminal history not saved: #{Exception.message(error)}")
  end

  # The newest `max` bytes, from the start of a character.
  defp read_history(thread_id, terminal_id, max \\ %History{}.max_bytes) do
    path = history_path(thread_id, terminal_id)
    adopt_older_name(thread_id, terminal_id, path)

    case File.stat(path) do
      {:ok, %{size: size}} when size > max ->
        {:ok, file} = File.open(path, [:read, :binary])
        {:ok, data} = :file.pread(file, size - max, max)
        File.close(file)
        drop_continuation(data)

      {:ok, _} ->
        File.read!(path)

      {:error, _} ->
        if adopt_thread_log(thread_id, terminal_id, path),
          do: read_history(thread_id, terminal_id, max),
          else: ""
    end
  end

  # A character is at most 4 bytes: at most 3 of a cut one are left.
  defp drop_continuation(data, left \\ 3)

  defp drop_continuation(<<byte, rest::binary>>, left) when left > 0 and byte in 0x80..0xBF,
    do: drop_continuation(rest, left - 1)

  defp drop_continuation(data, _left), do: data

  # A history an older MC saved under a longer name than this one uses. This MC keeps
  # none there, so when there is one an older MC wrote it last.
  # Both paths are built from encoded or hashed ids: `history_path/3`.
  # sobelow_skip ["Traversal.FileModule"]
  defp adopt_older_name(thread_id, terminal_id, path) do
    older = older_path(thread_id, terminal_id)

    if older != path and File.exists?(older),
      do: with(:ok <- File.write(id_path(path), terminal_id), do: File.rename(older, path))
  end

  # An older layout kept one log per thread, which is the default terminal's history.
  defp adopt_thread_log(thread_id, @default_terminal_id, path) do
    case legacy_log(thread_id) do
      nil -> false
      legacy -> File.rename(legacy, path) == :ok
    end
  end

  defp adopt_thread_log(_thread_id, _terminal_id, _path), do: false

  @uuid "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
  @word "[a-zA-Z0-9.-]+"
  @owns_legacy_log ~r/\A(?:#{@word}|(?:#{@word}[^a-zA-Z0-9.-])?#{@uuid}(?:[^a-zA-Z0-9.-]#{@word})?)\z/

  # The older layout's `terminals/<name>.log`, when it can only be this thread's. That
  # layout wrote no `.id` beside its logs, and the name is the thread id with every
  # character outside `[a-zA-Z0-9._-]` made `_`, so ids that differ only where the name
  # has `_` share it. Reading adopts the log, and cleanup removes it, only when the
  # name is the thread's alone, which takes one of two shapes of id:
  # - no `_` and nothing the naming replaced (a bare UUID, `thread-1`): the name is
  #   the id itself, and every other id maps to another name;
  # - a UUID with at most one word before and after it, each set off by one character
  #   (`thread:<uuid>`, `mcp:<uuid>`, `mcp:<uuid>:fork`): another id with that name
  #   differs only in those separators, so it carries the same 128-bit UUID, and
  #   nothing mints a second id from one UUID with other separators.
  # Any other log may be another thread's, and stays where it is. Ids that put a
  # caller's text beside a parent's UUID (`thread:mcp:<parent>:launch:<key>`) are of
  # that kind; only the MC mints them, and it never wrote this layout. A name too
  # long for a file was never written either, and asking the disk for it fails.
  # A name with the current layout's own prefix (`history_path/2`), in any letter case
  # since a disk may fold it, can be the log of a terminal some other thread has.
  defp legacy_log(thread_id) do
    name = String.replace(thread_id, ~r/[^a-zA-Z0-9._-]/, "_") <> ".log"

    if thread_id =~ @owns_legacy_log and byte_size(name) <= @max_file_name and
         not String.starts_with?(String.downcase(name), "terminal_"),
       do: terminals_path(name)
  end

  @doc """
  A thread's saved scrollback as `[{terminal_id, text}]`, read from disk so it works
  whether or not its terminals are running. A thread file carries it.
  """
  def saved_scrollback(thread_id),
    do: for(id <- saved_ids(thread_id), do: {id, read_history(thread_id, id)})

  # Reads at most the newest `max` bytes; tests cut the window small.
  @doc false
  def read_scrollback(thread_id, terminal_id, max), do: read_history(thread_id, terminal_id, max)

  @doc "Saves scrollback for a thread's terminal, as a thread file brings it."
  def put_scrollback(thread_id, terminal_id, text),
    do: write_history(thread_id, terminal_id, text)

  @doc "Removes the saved scrollback of a thread's terminal."
  def delete_scrollback(thread_id, terminal_id), do: delete_history(thread_id, terminal_id)

  defp write_history(thread_id, terminal_id, text) do
    path = history_path(thread_id, terminal_id)
    File.mkdir_p!(Path.dirname(path))
    if hashed_history?(path), do: File.write!(id_path(path), terminal_id)
    File.write!(path, text)
    remove_older_name(thread_id, terminal_id, path)
  end

  defp remove_older_name(thread_id, terminal_id, path) do
    older = older_path(thread_id, terminal_id)
    if older == path, do: :ok, else: remove(older)
  end

  # A file that is already gone is removed. The `.id` beside a hashed log goes only
  # after the log, so a log that stays is still listed and its removal tried again.
  defp delete_history(thread_id, terminal_id) do
    path = history_path(thread_id, terminal_id)

    with :ok <- remove_older_name(thread_id, terminal_id, path),
         :ok <- remove(path),
         :ok <- if(hashed_history?(path), do: remove(id_path(path)), else: :ok),
         :ok <- remove_legacy_log(thread_id, terminal_id) do
      {:ok, nil}
    else
      {:error, reason} ->
        {:error,
         "The saved output of terminal #{terminal_id} could not be removed: #{:file.format_error(reason)}."}
    end
  end

  defp remove(path) do
    case File.rm(path) do
      {:error, reason} when reason in [:enoent, :enametoolong] -> :ok
      other -> other
    end
  end

  # The default terminal's log from the older layout, unless a read adopted it, when
  # it can only be this thread's (see `legacy_log/1`).
  defp remove_legacy_log(thread_id, @default_terminal_id) do
    case legacy_log(thread_id) do
      nil -> :ok
      legacy -> remove(legacy)
    end
  end

  defp remove_legacy_log(_thread_id, _terminal_id), do: :ok

  # The ids of a thread's terminals with scrollback on disk.
  defp saved_ids(thread_id) do
    prefix = "terminal_#{encode_id(thread_id)}_"

    named =
      for path <- Path.wildcard(terminals_path(prefix <> "*.log")),
          name = Path.basename(path, ".log"),
          {:ok, id} <- [
            Base.url_decode64(String.replace_prefix(name, prefix, ""), padding: false)
          ],
          do: id

    hashed =
      for path <- Path.wildcard(terminals_path("#{@hashed_prefix}#{hash_id(thread_id)}_*.id")),
          {:ok, id} <- [File.read(path)],
          do: id

    # Under both names, until it is read, when an older MC ran after this one.
    Enum.uniq(named ++ hashed)
  end

  # The ids are in the file name so that the name alone says whose scrollback it is.
  # Ids too long for that are hashed, with the terminal's id in a file beside it.
  defp history_path(thread_id, terminal_id, max_name \\ @max_history_name) do
    name = "terminal_#{encode_id(thread_id)}_#{encode_id(terminal_id)}.log"

    if byte_size(name) <= max_name,
      do: terminals_path(name),
      else: terminals_path("#{@hashed_prefix}#{hash_id(thread_id)}_#{hash_id(terminal_id)}.log")
  end

  defp older_path(thread_id, terminal_id),
    do: history_path(thread_id, terminal_id, @max_file_name)

  defp hashed_history?(path), do: String.starts_with?(Path.basename(path), @hashed_prefix)
  defp id_path(path), do: Path.rootname(path, ".log") <> ".id"
  defp terminals_path(name), do: Path.join([HalC2.Paths.state_dir(), "terminals", name])
  defp encode_id(id), do: Base.url_encode64(id, padding: false)
  defp hash_id(id), do: encode_id(:crypto.hash(:sha256, id))

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @signals %{sighup: 1, sigint: 2, sigquit: 3, sigkill: 9, sigsegv: 11, sigpipe: 13, sigterm: 15}
  defp signal_number(signal) when is_integer(signal), do: signal
  defp signal_number(signal), do: Map.get(@signals, signal)
end

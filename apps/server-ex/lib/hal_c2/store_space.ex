defmodule HalC2.StoreSpace do
  @moduledoc """
  The store's size and the space it could give back, for Settings → Storage, and the
  reclaim Settings can ask for.

  A store made before the MC could give free pages back while running
  (`HalC2.Store`, `auto_vacuum` off) keeps every page compaction frees until the
  doctor rewrites it (`HalC2.Doctor`). Once it holds `@suggest_at` (1 GiB) or more,
  the status suggests reclaiming it, with the doctor command that targets this MC's
  store. An MC running from a checkout on the development profile publishes no
  status: its store is a dev store, not the one the user keeps.

  Watchers (`subscribe/2`) are sent `{:hal_c2_store_space, node(), status}` only when
  the status changed: compaction refreshes it (`refresh/0`), and a run that freed
  nothing sends nothing.

  `dismiss/0` hides the suggestion on every client until the store holds another
  `@suggest_at` beyond what it held when dismissed; it is forgotten once the space was
  given back.

  `reclaim/0` is the reclaim from Settings, for an MC a background service runs: it
  checks the disk has room for the rewrite, leaves a request next to the store and
  stops the MC with the restart status, so the service starts it again. On the way
  out, once the store is closed, `run_requested/1` makes the doctor's repairs; a
  repair that fails leaves its reason for the status, until the next request.

  The `:store_space` application env stands in for what the MC reads from its
  machine (tests): `:space` (a fun of the store path), `:home`, `:release_root`,
  `:managed`, `:free_disk` (a fun of a directory) and `:restart` (a fun of nothing).
  """

  use GenServer

  require Logger

  alias HalC2.Store

  @gib 1024 * 1024 * 1024
  @suggest_at @gib
  # The status a background service starts the MC again on (`rel/overlays/bin/hal-c2-service`).
  @restart_status 75
  # A store left open a moment after the MC stopped (a provider's helper) is waited for.
  @open_retries 10

  @type status :: %{String.t() => term} | nil

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Watches the status; answers `{:ok, status}`. See the moduledoc for what is sent."
  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})

  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  @doc "The status now, read again from the store."
  @spec status() :: status
  def status, do: GenServer.call(__MODULE__, :refresh)

  @doc "Reads the status again and tells the watchers when it changed. Answers `:ok`."
  def refresh do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, :refresh)
    :ok
  end

  @doc """
  The reclaim Settings asks for: `{:ok, %{}}` once the MC is about to stop for it,
  or `{:error, reason}` saying why it will not.
  """
  @spec reclaim() :: {:ok, map} | {:error, String.t()}
  def reclaim, do: GenServer.call(__MODULE__, :reclaim, :timer.seconds(30))

  @doc "Hides the suggestion to reclaim on every client. Answers the status."
  @spec dismiss() :: status
  def dismiss, do: GenServer.call(__MODULE__, :dismiss)

  @doc """
  The files kept next to the store at `path`: a reclaim's request and its failure,
  and the bytes the store could reclaim when its suggestion was dismissed.
  """
  def files(path) do
    dir = Path.dirname(path)

    %{
      request: Path.join(dir, "reclaim-requested"),
      failure: Path.join(dir, "reclaim-failed"),
      dismissed: Path.join(dir, "reclaim-dismissed")
    }
  end

  @doc """
  Makes the doctor's repairs on the store at `path` when Settings asked for them
  (`reclaim/0`), once, as the MC stops with the store closed and its home's lock still
  held. A failure is kept for the status. Answers `:ok`, or `:none` when nothing was
  asked.
  """
  # The reclaim files sit beside this MC's own store (`files/1`), named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  def run_requested(path, opts \\ []) do
    %{request: request, failure: failure} = files(path)

    if File.exists?(request) do
      # One attempt per request, so a repair that dies midway is not run on every stop.
      File.rm(request)
      Logger.info("Reclaiming the store's space before the restart. This can take minutes.")

      case repair(path, Keyword.get(opts, :retries, @open_retries)) do
        {:ok, text} ->
          File.rm(failure)
          File.rm(files(path).dismissed)
          Logger.info("Reclaimed the store's space:\n" <> text)

        {:error, reason} ->
          File.write!(failure, reason)
          Logger.warning("Reclaiming the store's space failed: " <> reason)
      end

      :ok
    else
      :none
    end
  rescue
    error ->
      reason = Exception.message(error)
      File.write(files(path).failure, reason)
      Logger.warning("Reclaiming the store's space failed: " <> reason)
      :ok
  end

  defp repair(path, retries) do
    case HalC2.Doctor.fix(path) do
      {:error, :open} when retries > 0 ->
        Process.sleep(1_000)
        repair(path, retries - 1)

      {:error, :open} ->
        {:error,
         "Another program kept the store open. Close other HAL-C2 commands on this machine, then try again."}

      result ->
        result
    end
  end

  @doc """
  The status of a store with `space` (`HalC2.Store.space/1`) under `context`
  (`:home`, `:release_root`, `:managed`, `:path`, `:failure`, `:dismissed`), or nil
  for a dev store.
  """
  @spec status_of(map, map) :: status
  def status_of(space, context) do
    case doctor_command(context) do
      nil ->
        nil

      command ->
        gives_back = space.vacuum == :incremental
        dismissed = Map.get(context, :dismissed)
        hidden = dismissed != nil and space.free < dismissed + @suggest_at

        %{
          "storeBytes" => space.size,
          "reclaimableBytes" => space.free,
          "givesSpaceBack" => gives_back,
          "suggestReclaim" => not gives_back and not hidden and space.free >= @suggest_at,
          "doctorCommand" => command,
          "canReclaim" => context.managed and not gives_back
        }
        |> then(&if context.failure, do: Map.put(&1, "reclaimFailure", context.failure), else: &1)
    end
  end

  @doc """
  The command that repairs this MC's store from a terminal, with the MC stopped:
  the release's `hal-c2-service doctor --fix`, or `mix hal_c2.doctor --fix` from a
  checkout, with the flags that pick the MC's home. Nil on the development profile.
  """
  def doctor_command(%{home: :dev}), do: nil

  def doctor_command(context) do
    target =
      case context.home do
        dir when is_binary(dir) -> ["--store", context.path]
        home -> HalC2.Paths.home_args(home)
      end

    launcher =
      if context.release_root,
        do: [Path.join([context.release_root, "bin", "hal-c2-service"]), "doctor"],
        else: ["mix", "hal_c2.doctor"]

    Enum.map_join(launcher ++ ["--fix"] ++ target, " ", &shell_quote/1)
  end

  defp shell_quote(arg) do
    if arg =~ ~r/^[\w@%+=:,.\/-]+$/,
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  # --- server --------------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok,
     %{
       path: Keyword.get_lazy(opts, :path, fn -> Store.path() end),
       status: :unread,
       watchers: %{}
     }}
  end

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
    state = read(state)

    {:reply, {:ok, state.status},
     %{state | watchers: HalC2.Watchers.add(state.watchers, pid, ref)}}
  end

  def handle_call(:refresh, _from, state) do
    state = read(state)
    {:reply, state.status, state}
  end

  # The reclaim files sit beside this MC's own store (`files/1`), named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  def handle_call(:dismiss, _from, state) do
    space = Map.get(env(), :space, &Store.space/1).(state.path)
    File.write!(files(state.path).dismissed, Integer.to_string(space.free))
    state = read(state)
    {:reply, state.status, state}
  end

  def handle_call(:reclaim, _from, state) do
    case request(state) do
      :ok ->
        state = read(state)
        restart = Map.get(env(), :restart, fn -> System.stop(@restart_status) end)

        # After the reply has gone out: the restart closes the client's connection.
        spawn(fn ->
          Process.sleep(500)
          restart.()
        end)

        Logger.info("Restarting to reclaim the store's space")
        {:reply, {:ok, %{}}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, read(state)}

  def handle_cast({:unsubscribe, pid, ref}, state),
    do: {:noreply, %{state | watchers: HalC2.Watchers.remove(state.watchers, pid, ref)}}

  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _}, state),
    do: {:noreply, %{state | watchers: HalC2.Watchers.down(state.watchers, monitor, pid)}}

  # Reads the status, telling the watchers only when it changed.
  defp read(state) do
    status = current(state.path)

    if state.status != :unread and status != state.status,
      do: HalC2.Watchers.notify(state.watchers, {:hal_c2_store_space, node(), status})

    %{state | status: status}
  end

  # The reclaim files sit beside this MC's own store (`files/1`), named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  defp current(path) do
    env = env()
    space = Map.get(env, :space, &Store.space/1).(path)
    context = context(path, env)

    # The space was given back (the doctor ran): a new suggestion is a new one.
    context =
      if context.dismissed && space.free < context.dismissed do
        File.rm(files(path).dismissed)
        %{context | dismissed: nil}
      else
        context
      end

    status_of(space, context)
  end

  # The reclaim files sit beside this MC's own store (`files/1`), named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  defp context(path, env) do
    %{failure: failure_file, dismissed: dismissed_file} = files(path)

    failure =
      case File.read(failure_file) do
        {:ok, text} -> text
        _ -> nil
      end

    dismissed =
      with {:ok, text} <- File.read(dismissed_file),
           {bytes, _} <- Integer.parse(text),
           do: bytes,
           else: (_ -> nil)

    %{
      home: Map.get_lazy(env, :home, fn -> Application.get_env(:hal_c2, :home) end),
      release_root: Map.get_lazy(env, :release_root, &HalC2.Upgrade.release_root/0),
      managed: Map.get_lazy(env, :managed, &HalC2.Service.managed?/0),
      path: path,
      failure: failure,
      dismissed: dismissed
    }
  end

  defp env, do: Map.new(Application.get_env(:hal_c2, :store_space, []))

  # The reclaim files sit beside this MC's own store (`files/1`), named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  defp request(state) do
    env = env()
    space = Map.get(env, :space, &Store.space/1).(state.path)
    context = context(state.path, env)
    status = status_of(space, context)

    cond do
      status == nil ->
        {:error, "This MC runs from a checkout on its development store. Nothing to reclaim."}

      space.vacuum == :incremental ->
        {:error, "This store already gives space back on its own. Nothing to reclaim."}

      not context.managed ->
        {:error,
         "Nothing would start this MC again. Stop it, then run: " <> status["doctorCommand"]}

      shortfall = shortfall(state.path, space.size - space.free, env) ->
        {needed, free} = shortfall

        {:error,
         "Reclaiming needs #{gib(needed)} of free disk space on this machine. #{gib(free)} is free."}

      true ->
        %{request: request, failure: failure} = files(state.path)
        File.rm(failure)
        File.write!(request, Integer.to_string(System.os_time(:millisecond)))
        :ok
    end
  end

  @doc false
  def gib(bytes), do: :erlang.float_to_binary(bytes / @gib, decimals: 1) <> " GiB"

  # `{needed, free}` when a disk has less room than a reclaim needs.
  defp shortfall(path, live, env) do
    Enum.find_value(room(path, live, env), fn {_dir, needed, free} ->
      if free < needed, do: {needed, free}
    end)
  end

  @doc """
  The free disk space rewriting a store of `live` bytes needs, as `{dir, needed, free}`
  for each disk it needs some on. VACUUM copies the live pages to a temporary file,
  then writes them again through the WAL next to the store. `free` is 0 when the
  system cannot tell. `env` may give `:free_disk`, asked for a directory's free bytes.
  """
  @spec room(String.t(), non_neg_integer, map) ::
          [{String.t(), non_neg_integer, non_neg_integer}]
  def room(path, live, env \\ %{}) do
    free_disk = Map.get(env, :free_disk, &free_disk/1)
    copy = ceil(live * 1.1)
    dir = Path.dirname(path)
    temp = sqlite_temp_dir()

    if same_disk?(dir, temp),
      do: [{dir, 2 * copy, free_disk.(dir)}],
      else: for(d <- [dir, temp], do: {d, copy, free_disk.(d)})
  end

  # SQLite's search order for its temporary files (unixTempFileDir in os_unix.c).
  defp sqlite_temp_dir do
    [System.get_env("SQLITE_TMPDIR"), System.get_env("TMPDIR"), "/var/tmp", "/usr/tmp", "/tmp"]
    |> Enum.find(".", &(&1 not in [nil, ""] and File.dir?(&1)))
  end

  defp same_disk?(a, b) do
    with {:ok, %{major_device: x}} <- File.stat(a),
         {:ok, %{major_device: y}} <- File.stat(b),
         do: x == y,
         else: (_ -> true)
  end

  # Bytes free to this user on the disk holding `dir`; 0 when `df` cannot tell.
  defp free_disk(dir) do
    case HalC2.Executable.cmd("df", ["-Pk", dir], stderr_to_stdout: true) do
      {out, 0} ->
        with [_, line | _] <- String.split(out, "\n", trim: true),
             [_, _, _, available | _] <- String.split(line),
             {kib, ""} <- Integer.parse(available),
             do: kib * 1024,
             else: (_ -> 0)

      _ ->
        0
    end
  rescue
    _ -> 0
  end
end

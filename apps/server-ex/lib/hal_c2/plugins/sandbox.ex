defmodule HalC2.Plugins.Sandbox do
  @moduledoc """
  Where a plugin's pure code runs: a VM of its own outside the MC's, which can compute
  and nothing else. A plugin's MC code (`mc/*.ex`) runs inside the MC, so its
  permissions are consent rather than a lock (`HalC2.Plugins.Host`); its pure code
  (`pure/*.ex`) runs here, where there is no network, no home folder, no environment,
  no programs to start and nothing to write but a small scratch directory. A node type
  the plugin marks `pure: true` in `contributes.nodeTypes` runs here, through
  `run_node/6`, which returns what the module's `run/3` returns in the MC.

  One sandbox per running plugin with pure code, a child of the plugin's supervisor, so
  it stops with the plugin. The plugin host boots it as the plugin starts (about a
  second) and it stays up; it tells the host its node types' specs (`spec/0`) each time
  it is ready, so the palette lists them without waiting on it.
  The MC never compiles or loads the pure code: the sandbox compiles it as it boots
  (`HalC2.Plugins.Sandbox.Runner`), so compile-time code is sandboxed too.

  The sandbox is bubblewrap (`bwrap`) under `prlimit`, on Linux only:

    * every namespace unshared (network, user, pid, ipc, uts, cgroup), with no
      user namespaces inside, a new session, and the environment cleared;
    * read-only: the system libraries the VM links, the runtime's own OTP and Elixir
      libraries under `/otp`, the runner under `/runner` and the plugin's `pure/`
      under `/plugin`. Nothing from the home folder, `/etc` or `/usr/bin`, so no shell;
    * a 16 MB `/scratch` in memory, its working directory, and nothing else to write;
    * at most 1 GB of address space for the VM (`prlimit --as`), 128 MB for any one
      call (`+hmax`), one scheduler, and each call's own timeout.

  JSON lines cross stdin and stdout, so no Erlang term from the sandbox is ever
  decoded in the MC. A call that raises, runs out of time or memory fails alone. A VM
  that dies or stops answering fails the calls it had and boots again on the next call;
  past the plugin's restart limits (`HalC2.Plugins`) it stays down, and calls say why,
  until the plugin starts again.
  """

  use GenServer

  require Logger

  alias HalC2.Plugins.Sandbox.Runner
  alias HalC2.Subprocess

  @default_timeout 5_000
  # How long past a call's own timeout the MC waits for the sandbox to say it failed.
  @grace 2_000
  # Booting compiles the plugin's pure code.
  @boot_timeout 30_000
  @memory 1024 * 1024 * 1024
  @scratch 16 * 1024 * 1024
  # Words: 128 MB on a 64-bit VM.
  @heap div(128 * 1024 * 1024, 8)
  # Below what `HalC2.Plugins.Sandbox.Runner` and `HalC2.Subprocess` take.
  @max_request 8 * 1024 * 1024
  # How often listing the plugins may ask a refused sandbox to probe again (`wake/1`).
  @wake_ms 60_000
  @apps [:kernel, :stdlib, :compiler, :elixir, :logger]
  @purpose "Sandboxed plugin code"
  @namespaces ~w(--unshare-all --unshare-user --disable-userns)

  @type server :: String.t() | GenServer.server()

  @doc """
  Starts plugin `id`'s sandbox for the pure sources in `dir`. Options, for tests: `:name`,
  `:command` (a function answering `{:ok, argv}`), `:grace`, `:boot_timeout`,
  `:max_restarts`, `:max_seconds` and `:now` (a function answering the monotonic clock
  in milliseconds, which `wake/1` reads). `boot: true` boots it at once rather than on the
  first call, and `:notify` is sent `{:sandbox_specs, id, specs}` each time it is ready
  and `{:sandbox_down, id, reason}` each time a boot fails with a reason it did not
  give last.
  """
  def start_link({id, dir}), do: start_link({id, dir, []})

  def start_link({id, dir, opts}) do
    name = Keyword.get(opts, :name, via(id))
    GenServer.start_link(__MODULE__, {id, dir, opts}, name: name)
  end

  def child_spec(arg), do: %{id: :sandbox, start: {__MODULE__, :start_link, [arg]}}

  defp via(id), do: {:via, Registry, {__MODULE__.Registry, id}}

  @doc """
  Calls `module.function(args...)` in plugin `plugin`'s sandbox, `module` being one of
  its pure modules, and answers what it returned: `{:ok, value}` and `{:error, reason}`
  as they were, any other value as itself. Arguments and results are JSON, so maps come
  back with string keys. Any failure of the sandbox or the call is `{:error, message}`;
  it never raises or exits.
  """
  @spec call(server, String.t(), String.t(), list, pos_integer) :: term
  def call(plugin, module, function, args, timeout \\ @default_timeout)
      when is_binary(module) and is_binary(function) and is_list(args) and is_integer(timeout) and
             timeout > 0 do
    with {:ok, body} <- body(module, function, args) do
      GenServer.call(server(plugin), {:call, body, timeout}, timeout + @boot_timeout + 2 * @grace)
    end
  catch
    :exit, {:noproc, _} -> {:error, "#{label(plugin)}'s sandbox is not running."}
    :exit, reason -> {:error, "#{label(plugin)}'s sandbox: #{Exception.format_exit(reason)}"}
  end

  @doc """
  Runs pure node type `module`'s `run(inputs, config, ctx)` in the sandbox: what an
  in-VM node type's `run/3` answers, `{:ok, outputs}` or `{:error, reason}`. `ctx`
  crosses as JSON, so it holds only what a pure node may know (ids, not processes).
  """
  @spec run_node(server, String.t(), map, map, map, pos_integer) ::
          {:ok, map} | {:error, String.t()}
  def run_node(plugin, module, inputs, config, ctx, timeout \\ @default_timeout) do
    case call(plugin, module, "run", [inputs, config, ctx], timeout) do
      {:ok, outputs} when is_map(outputs) ->
        {:ok, outputs}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      other ->
        {:error,
         "#{module}.run/3 answered #{inspect(other, limit: 5)}, not {:ok, outputs} or {:error, reason}."}
    end
  end

  @doc """
  Asks plugin `plugin`'s sandbox to boot now if its last boot could not start (this
  machine refused it, say), as `boot: true` does at start, since the user may have fixed
  the machine since; at most once a minute, so a machine that keeps refusing is not
  probed on every listing. Any other sandbox, one whose script stopped as it started
  included, is left alone: only its next call boots it. Never waits.
  """
  @spec wake(server) :: :ok
  def wake(plugin), do: GenServer.cast(server(plugin), :boot)

  @doc "Pure node type `module`'s `spec/0`, from the sandbox."
  @spec spec(server, String.t()) :: {:ok, map} | {:error, String.t()}
  def spec(plugin, module) do
    case call(plugin, module, "spec", []) do
      spec when is_map(spec) -> {:ok, spec}
      {:error, reason} -> {:error, reason}
      other -> {:error, "#{module}.spec/0 answered #{inspect(other, limit: 5)}, not a map."}
    end
  end

  @doc """
  The specs the plugin's pure modules answered from `spec/0` when its sandbox last
  booted, by module name; empty before that. Never waits for a boot.
  """
  @spec specs(server) :: %{String.t() => map}
  def specs(plugin) do
    GenServer.call(server(plugin), :specs)
  catch
    :exit, _ -> %{}
  end

  defp server(plugin) when is_binary(plugin), do: via(plugin)
  defp server(plugin), do: plugin

  defp label(plugin) when is_binary(plugin), do: plugin
  defp label(_), do: "The plugin"

  # The request without its id and timeout, which the server adds.
  defp body(module, function, args) do
    body = [
      ~s("module":),
      JSON.encode!(module),
      ~s(,"function":),
      JSON.encode!(function),
      ~s(,"args":),
      JSON.encode!(args)
    ]

    if IO.iodata_length(body) > @max_request,
      do: {:error, "The arguments for #{module}.#{function} are larger than 8 MB."},
      else: {:ok, body}
  rescue
    _ -> {:error, "The arguments for #{module}.#{function} are not JSON."}
  end

  @doc """
  Whether this machine can sandbox plugin code: `:ok`, or `{:error, reason}` saying
  what it lacks. Linux with bubblewrap and prlimit only, for now, and only where
  bubblewrap may create user namespaces, which it tries once by running `true` in them
  (`HalC2.Bwrap.namespaces/4`, kept for the MC's life; a sandbox about to start asks
  again after a refusal).
  """
  @spec check() :: :ok | {:error, String.t()}
  def check do
    with {:ok, _tools} <- tools([]), do: :ok
  end

  # The tools, once bubblewrap has shown it can make the sandbox's namespaces
  # (`HalC2.Bwrap`, shared with the agent sandbox).
  defp tools(opts) do
    with {:ok, bwrap} <- HalC2.Bwrap.executable(@purpose),
         {:ok, prlimit} <- prlimit(),
         :ok <- HalC2.Bwrap.namespaces(bwrap, @namespaces, @purpose, opts) do
      {:ok, %{bwrap: bwrap, prlimit: prlimit}}
    end
  end

  defp prlimit do
    case HalC2.Bwrap.find("prlimit") do
      nil -> {:error, "#{@purpose} needs prlimit (util-linux), which this machine lacks."}
      prlimit -> {:ok, prlimit}
    end
  end

  @doc """
  The command that runs the sandbox for the pure sources in `dir`, or why it cannot.
  It writes the runner's compiled code under the MC's cache first.
  """
  @spec command(String.t() | nil) :: {:ok, [String.t()]} | {:error, String.t()}
  def command(dir) when not is_binary(dir),
    do: {:error, "The plugin's directory is missing."}

  def command(dir) do
    with {:ok, tools} <- tools(retry: true),
         {:ok, boot} <- boot_file(),
         {:ok, runner} <- write_runner() do
      root = to_string(:code.root_dir())
      erts = "erts-#{:erlang.system_info(:version)}"
      libs = for app <- @apps, do: to_string(:code.lib_dir(app))

      {:ok,
       [tools.prlimit, "--as=#{@memory}", tools.bwrap] ++
         @namespaces ++
         ~w(--die-with-parent --new-session --clearenv) ++
         ["--setenv", "ROOTDIR", "/otp", "--setenv", "BINDIR", "/otp/#{erts}/bin"] ++
         ~w(--setenv EMU beam --setenv PROGNAME erl) ++
         system_libraries() ++
         ["--ro-bind", Path.join(root, erts), "/otp/#{erts}"] ++
         ["--ro-bind", boot, "/otp/bin/start_clean.boot"] ++
         Enum.flat_map(libs, &["--ro-bind", &1, "/otp/lib/#{Path.basename(&1)}"]) ++
         ["--ro-bind", runner, "/runner", "--ro-bind", dir, "/plugin"] ++
         ["--size", "#{@scratch}", "--tmpfs", "/scratch"] ++
         ~w(--proc /proc --dev /dev --remount-ro /dev --remount-ro / --chdir /scratch) ++
         ["/otp/#{erts}/bin/erlexec", "-boot", "/otp/bin/start_clean"] ++
         ~w(+MIscs 128 +fnu +S 1:1 +SDcpu 1:1 +SDio 1 +A 1 +P 4096) ++
         ["+hmax", "#{@heap}", "+hmaxk", "true", "+hmaxib", "true"] ++
         ~w(-noinput -noshell -pa /runner -eval) ++
         ["'#{Runner}':main()."]}
    end
  end

  # The libraries the VM links, read-only where the system keeps them; merged-usr
  # systems link `/lib` and `/lib64` into `/usr`, and the sandbox does the same.
  defp system_libraries do
    Enum.flat_map(~w(/usr/lib /usr/lib64 /lib /lib64), fn path ->
      case File.lstat(path) do
        {:ok, %{type: :symlink}} -> ["--symlink", File.read_link!(path), path]
        {:ok, %{type: :directory}} -> ["--ro-bind", path, path]
        _ -> []
      end
    end)
  end

  # A release's clean boot, else the runtime's: kernel and stdlib, no MC.
  defp boot_file do
    release =
      with root when is_binary(root) <- System.get_env("RELEASE_ROOT"),
           vsn when is_binary(vsn) <- System.get_env("RELEASE_VSN"),
           do: Path.join([root, "releases", vsn, "start_clean.boot"])

    runtime = Path.join([to_string(:code.root_dir()), "bin", "start_clean.boot"])

    case Enum.find([release, runtime], &(is_binary(&1) and File.regular?(&1))) do
      nil -> {:error, "The runtime has no clean boot file for the sandbox."}
      boot -> {:ok, boot}
    end
  end

  # The runner's code as this MC has it, written whole before it replaces the last.
  # A fixed folder in the MC's cache and the runner's own module name: no plugin input.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_runner do
    dir = Path.join(HalC2.Paths.cache_dir(), "plugin-sandbox")
    {Runner, binary, _} = :code.get_object_code(Runner)
    file = Path.join(dir, "#{Runner}.beam")
    part = "#{file}.#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(part, binary),
         :ok <- File.rename(part, file) do
      {:ok, dir}
    else
      {:error, reason} ->
        File.rm(part)
        {:error, "The sandbox's runner could not be written: #{:file.format_error(reason)}"}
    end
  end

  # --- server ---------------------------------------------------------------------------

  @impl true
  def init({id, dir, opts}) do
    Process.flag(:trap_exit, true)

    state = %{
      id: id,
      # The plugin's directory the default command binds in, kept as data: a fun
      # closing over it would point into the code a hot load purges.
      dir: dir,
      registered: not Keyword.has_key?(opts, :name),
      notify: Keyword.get(opts, :notify),
      specs: %{},
      command: Keyword.get(opts, :command),
      grace: Keyword.get(opts, :grace, @grace),
      boot_timeout: Keyword.get(opts, :boot_timeout, @boot_timeout),
      max_restarts: Keyword.get(opts, :max_restarts, 3),
      max_ms: Keyword.get(opts, :max_seconds, 5) * 1_000,
      # :idle (no VM), :booting, :ready, or {:gave_up, reason}
      status: :idle,
      sub: nil,
      boot_timer: nil,
      boot_error: nil,
      # Whether the last boot could not start (`wake/1` boots only then), what it said
      # (logged and told once per reason), and when `wake/1` last booted it.
      refused: false,
      down: nil,
      woken_at: nil,
      now: Keyword.get(opts, :now),
      # Calls waiting for the VM to boot, oldest first.
      queue: [],
      # Calls the VM has, by request id.
      pending: %{},
      next: 1,
      # When the VM crashed, newest first, within the restart window.
      crashes: []
    }

    if Keyword.get(opts, :boot, false), do: {:ok, state, {:continue, :boot}}, else: {:ok, state}
  end

  # A state from before the directory was kept as data holds it only inside the
  # old command fun, and its clock was one too: both die with the purge. The
  # directory is taken back out of the fun while it still lives.
  @impl true
  def code_change(_old, state, _extra) do
    state =
      state
      |> Map.put_new(:dir, captured_dir(state[:command]))
      |> Map.put(:command, HalC2.Upgrade.kept_fun(state[:command]))
      |> Map.put(:now, HalC2.Upgrade.kept_fun(state[:now]))

    {:ok, state}
  end

  # Kept as it was captured, there or not just now: a directory restored later
  # must still find its sandbox able to boot.
  defp captured_dir(fun) when is_function(fun, 0) do
    {:env, env} = :erlang.fun_info(fun, :env)
    Enum.find(env, &is_binary/1)
  end

  defp captured_dir(_fun), do: nil

  defp now_ms(%{now: nil}), do: System.monotonic_time(:millisecond)
  defp now_ms(%{now: now}), do: now.()

  @impl true
  def handle_continue(:boot, %{status: :idle} = state) do
    case boot(state) do
      {:ok, state} ->
        {:noreply, state}

      {:error, message} ->
        {:noreply, refused(state, message)}
    end
  end

  def handle_continue(:boot, state), do: {:noreply, state}

  @impl true
  def handle_cast(:boot, %{refused: true} = state) do
    now = now_ms(state)

    if state.woken_at == nil or now - state.woken_at >= @wake_ms,
      do: handle_continue(:boot, %{state | woken_at: now}),
      else: {:noreply, state}
  end

  def handle_cast(:boot, state), do: {:noreply, state}

  @impl true
  def handle_call(:specs, _from, state), do: {:reply, state.specs, state}

  def handle_call({:call, _body, _timeout}, _from, %{status: {:gave_up, reason}} = state),
    do: {:reply, {:error, reason}, state}

  def handle_call({:call, body, timeout}, from, %{status: :ready} = state),
    do: {:noreply, send_request(state, {from, body, timeout})}

  def handle_call({:call, body, timeout}, from, %{status: :booting} = state),
    do: {:noreply, %{state | queue: state.queue ++ [{from, body, timeout}]}}

  def handle_call({:call, body, timeout}, from, %{status: :idle} = state) do
    case boot(state) do
      {:ok, state} -> {:noreply, %{state | queue: [{from, body, timeout}]}}
      {:error, message} -> {:reply, {:error, message}, refused(state, message)}
    end
  end

  defp boot(state) do
    with {:ok, argv} <- if(state.command, do: state.command.(), else: command(state.dir)),
         {:ok, sub} <- start(argv) do
      timer = Process.send_after(self(), {:boot_overdue, sub.reader}, state.boot_timeout)

      {:ok,
       %{
         state
         | sub: sub,
           status: :booting,
           boot_timer: timer,
           boot_error: nil,
           refused: false,
           down: nil
       }}
    else
      {:error, message} when is_binary(message) ->
        {:error, "#{state.id}'s sandbox cannot start: #{message}"}

      {:error, reason} ->
        {:error, "#{state.id}'s sandbox cannot start: #{inspect(reason)}"}
    end
  end

  # A machine that keeps refusing says so once, not on each try.
  defp refused(state, message) do
    if message != state.down do
      Logger.warning(message)
      down(state, message)
    end

    %{state | refused: true, down: message}
  end

  defp down(state, message),
    do: if(state.notify, do: send(state.notify, {:sandbox_down, state.id, message}))

  defp start(argv) do
    Subprocess.start(argv, stderr_tail: true, scope: false)
  catch
    :exit, reason -> {:error, reason}
  end

  defp send_request(state, {from, body, timeout}) do
    id = state.next
    line = [~s({"id":#{id},"timeout":#{timeout},), body, ?}]

    case Subprocess.write_line(state.sub, line) do
      :ok ->
        timer = Process.send_after(self(), {:overdue, id}, timeout + state.grace)
        %{state | next: id + 1, pending: Map.put(state.pending, id, {from, timer})}

      {:error, reason} ->
        GenServer.reply(from, {:error, "#{state.id}'s sandbox: #{inspect(reason)}"})
        %{state | next: id + 1}
    end
  end

  @impl true
  def handle_info({:subprocess_lines, reader, lines}, %{sub: %{reader: reader}} = state) do
    state = Enum.reduce(lines, state, &line/2)
    Subprocess.ack(state.sub)
    {:noreply, state}
  end

  def handle_info({:boot_overdue, reader}, %{status: :booting, sub: %{reader: reader}} = state) do
    Subprocess.stop(state.sub, 1_000)

    {:noreply,
     booted_not(
       %{state | sub: nil},
       "did not start within #{div(state.boot_timeout, 1000)} s"
     )}
  end

  def handle_info({:overdue, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:noreply, state}

      {{from, _timer}, pending} ->
        GenServer.reply(from, {:error, "#{state.id}'s sandbox did not answer in time."})
        Subprocess.stop(state.sub, 1_000)
        {:noreply, crashed(%{state | sub: nil, pending: pending}, "stopped answering")}
    end
  end

  def handle_info(message, %{sub: sub} = state) when sub != nil do
    case Subprocess.exit_status(sub, message) do
      {:ok, status} -> {:noreply, exited(state, status)}
      :error -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp line(text, state) do
    case JSON.decode(text) do
      {:ok, %{"id" => id} = reply} when is_integer(id) ->
        answered(state, id, reply)

      {:ok, %{"ready" => true} = ready} when state.status == :booting ->
        ready(state, ready["specs"])

      {:ok, %{"failed" => message}} when state.status == :booting ->
        %{state | boot_error: message}

      _ ->
        state
    end
  end

  defp ready(state, specs) do
    Process.cancel_timer(state.boot_timer)
    specs = if is_map(specs), do: Map.filter(specs, fn {_, spec} -> is_map(spec) end), else: %{}
    if state.notify, do: send(state.notify, {:sandbox_specs, state.id, specs})
    queued = state.queue
    state = %{state | status: :ready, boot_timer: nil, queue: [], specs: specs}
    Enum.reduce(queued, state, &send_request(&2, &1))
  end

  defp answered(state, id, reply) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {{from, timer}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, result(reply))
        %{state | pending: pending}
    end
  end

  defp result(%{"tag" => "ok", "value" => value}), do: {:ok, value}
  defp result(%{"tag" => "error", "value" => value}), do: {:error, value}
  defp result(%{"tag" => "value", "value" => value}), do: value
  defp result(%{"failed" => message}) when is_binary(message), do: {:error, message}
  defp result(_), do: {:error, "The sandbox answered something it should not."}

  defp exited(%{status: :booting} = state, status) do
    why =
      state.boot_error ||
        case Subprocess.stderr_tail(state.sub) do
          "" -> "stopped as it started (status #{status})"
          tail -> "stopped as it started (status #{status}): #{tail}"
        end

    booted_not(%{state | sub: nil}, why)
  end

  defp exited(state, status), do: crashed(%{state | sub: nil}, "stopped (status #{status})")

  # A VM that never got ready fails what waited for it; the next call tries again.
  defp booted_not(state, why) do
    if state.boot_timer, do: Process.cancel_timer(state.boot_timer)
    Logger.warning("plugin #{state.id}'s sandbox #{why}")
    message = "#{state.id}'s sandbox #{why}"
    down(state, message)
    Enum.each(state.queue, fn {from, _, _} -> GenServer.reply(from, {:error, message}) end)
    %{state | status: :idle, queue: [], boot_timer: nil, boot_error: nil}
  end

  # A VM that crashed or hung fails the calls it had and boots again on the next,
  # until it has crashed more often than the plugin may restart in its window.
  defp crashed(state, why) do
    fail_pending(state, "#{state.id}'s sandbox #{why}.")
    now = System.monotonic_time(:millisecond)
    crashes = [now | Enum.filter(state.crashes, &(now - &1 < state.max_ms))]

    status =
      if length(crashes) > state.max_restarts do
        Logger.warning("plugin #{state.id}'s sandbox #{why} too often; it stays off")

        {:gave_up,
         "#{state.id}'s sandbox stopped #{length(crashes)} times in #{div(state.max_ms, 1000)} s, " <>
           "so it stays off until the plugin starts again."}
      else
        Logger.warning("plugin #{state.id}'s sandbox #{why}")
        :idle
      end

    %{state | status: status, pending: %{}, crashes: crashes}
  end

  defp fail_pending(state, message) do
    for {_id, {from, timer}} <- state.pending do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, message})
    end
  end

  @impl true
  def terminate(_reason, state) do
    # Now rather than when the registry hears of the exit, so the plugin starting
    # again at once can name its new sandbox. A registry already gone has forgotten it.
    if state.registered do
      try do
        Registry.unregister(__MODULE__.Registry, state.id)
      rescue
        ArgumentError -> :ok
      end
    end

    if state.sub, do: Subprocess.stop(state.sub, 1_000)
    fail_pending(state, "#{state.id}'s sandbox stopped with the plugin.")

    Enum.each(state.queue, fn {from, _, _} ->
      GenServer.reply(from, {:error, "#{state.id}'s sandbox stopped with the plugin."})
    end)
  end
end

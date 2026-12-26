defmodule HalC2.AgentSandbox.Bubblewrap do
  @moduledoc """
  The agent sandbox on Linux, made with bubblewrap: the system read-only, a private
  `/tmp` and `/run` (with mounted drives still shown), the home folder an empty tmpfs
  with only what the agent needs shown in it (`HalC2.AgentSandbox.Paths`), writes only
  to the checkout and the spec's
  writable folders, and a network namespace of its own whose only way out is the MC's
  egress proxy. A review sees less of the system: only the folders that hold programs and
  their settings (`Paths.system_for_review/0`), so no mounted drive or other user's files.

  socat carries the proxy in: one listener on the sandbox's loopback forwards to the
  proxy's Unix socket, whose folder is bound in (so a durable agent finds the socket the
  next MC makes there), and another serves the MC's own port through the proxy, so the
  agent's MCP connection to HAL-C2 works unchanged. git's SSH goes out through the
  first (`ssh_proxy/1`), signing with the user's SSH agent, whose socket alone is bound
  in (omitted when `spec.ssh` is false).

  A spec without an `endpoint` has no way out at all, and so no socat (`HalC2.Git`'s
  commands in a contained project). `guard/3` is for a program of the user's own, which
  is only kept from writing elsewhere.

  No `--disable-userns`: Codex and Claude Code make their own sandboxes inside this one.
  """

  @behaviour HalC2.AgentSandbox

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Paths

  @purpose "The agent sandbox"
  @namespaces ~w(--unshare-user --unshare-ipc --unshare-pid --unshare-net --unshare-uts
                 --unshare-cgroup-try)
  # Where the proxy's socket folder appears, and the port its bridge listens on.
  @egress "/run/hal-c2-egress"
  # `/run` is hidden (the user's session bus and runtime folder, container sockets),
  # but for these: mounted drives and the resolver's files.
  @run_shown ~w(/run/media /run/mnt /run/systemd/resolve /run/current-system)
  @run_shown_for_review ~w(/run/systemd/resolve /run/current-system)
  @proxy_port 39_281

  # Every contained launch checks; a kept refusal is probed again, so a machine the user
  # fixes sandboxes the next turn.
  @impl true
  def check do
    with {:ok, bwrap} <- HalC2.Bwrap.executable(@purpose),
         {:ok, _socat} <- socat() do
      HalC2.Bwrap.namespaces(bwrap, @namespaces, @purpose, retry: true)
    end
  end

  @doc "The port the sandbox's own loopback serves the proxy on."
  def proxy_port(spec) do
    reserved = AgentSandbox.loopback_ports(spec)
    Enum.find(@proxy_port..(@proxy_port + 100), &(&1 not in reserved)) || @proxy_port + 101
  end

  @doc """
  ssh's way out: socat speaks CONNECT to the proxy's bridge on the sandbox's loopback.
  """
  @impl true
  def ssh_proxy(spec) do
    case socat() do
      {:ok, socat} -> "#{socat} - PROXY:127.0.0.1:%h:%p,proxyport=#{proxy_port(spec)}"
      {:error, _} -> nil
    end
  end

  @impl true
  def wrap(argv, env, spec) do
    {:ok, bwrap} = HalC2.Bwrap.executable(@purpose)
    {:ok, socat} = socat()
    [bwrap | arguments(argv, env, spec, socat)]
  end

  # The machine as the user has it, but read-only outside `writable`. The network, the
  # user's session and their sockets stay: a credential helper or an SSH agent needs them.
  @impl true
  def guard(argv, writable, dir) do
    {:ok, bwrap} = HalC2.Bwrap.executable(@purpose)
    writable = writable |> Enum.map(&Paths.real/1) |> Enum.uniq() |> Enum.sort_by(&depth/1)

    [bwrap | ~w(--die-with-parent --new-session --unshare-user --unshare-pid
                --ro-bind / / --dev-bind /dev /dev --proc /proc)] ++
      Enum.flat_map(writable, &["--bind", &1, &1]) ++ ["--chdir", dir, "--" | argv]
  end

  @doc """
  bubblewrap's arguments for `argv`, without the program: what `wrap/3` runs, and what
  tests read.
  """
  def arguments(argv, env, spec, socat \\ "socat") do
    lookup = AgentSandbox.lookup(env)
    home = HalC2.Paths.user_home()

    ssh =
      if Map.get(spec, :ssh, true),
        do: AgentSandbox.ssh(lookup),
        else: %{agent: nil, known_hosts: nil}

    rw =
      Enum.uniq(
        [spec.workspace | spec.writable] ++
          AgentSandbox.provider_dirs_for(spec, lookup) ++ List.wrap(ssh.agent)
      )

    review? = Map.get(spec, :review, false)

    # A review hides the MC's own folders outside the home folder as it hides the home.
    hidden = if review?, do: Paths.hidden_for_review(), else: []
    {system, shown} = system(review?)
    empty = ["/tmp", "/run", home | hidden]

    # What the system shows already is not bound again: binding over a path there that is
    # a symlink (`/bin` on a merged-usr system) fails.
    ro =
      (spec.readable ++
         Paths.for_launch(Map.get(spec, :programs, argv), lookup, review?) ++
         if(spec.endpoint, do: Paths.for_launch([socat], lookup, review?), else: []) ++
         List.wrap(ssh.known_hosts))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in rw))
      |> Enum.filter(fn path ->
        Enum.any?(empty, &AgentSandbox.within?(path, &1)) or
          not Enum.any?(shown, &AgentSandbox.within?(path, &1))
      end)

    # The sandbox before the binds: what it shows of the system, and its empty folders.
    base = for(dir <- shown, do: {nil, dir, dir}) ++ for(dir <- empty, do: {nil, dir, nil})
    base = if review?, do: [{nil, "/", nil} | base], else: base

    mounts =
      binds(Enum.map(ro, &{"--ro-bind-try", &1}) ++ Enum.map(rw, &{"--bind-try", &1}), base)

    unset =
      if review?,
        do: Enum.flat_map(AgentSandbox.review_unset_env(spec), &["--unsetenv", &1]),
        else: []

    ~w(--die-with-parent --new-session) ++
      @namespaces ++
      system ++
      ["--tmpfs", home] ++
      Enum.flat_map(hidden, &["--tmpfs", &1]) ++
      Enum.flat_map(mounts, fn {flag, where, _shows} -> [flag, where, where] end) ++
      Enum.flat_map(protected(spec.protected, mounts, base), &["--ro-bind-try", &1, &1]) ++
      egress(spec.endpoint) ++
      unset ++
      ["--chdir", Map.get(spec, :dir, spec.workspace)] ++
      if(spec.endpoint, do: ["/bin/sh", "-c", bridge(spec, socat), "sh"], else: []) ++
      AgentSandbox.Carried.revealing(argv, env)
  end

  # What the sandbox shows of the system: bubblewrap's arguments, and the folders shown.
  # A review starts from an empty root, in which a link to a system folder (`/bin` on a
  # merged-usr system) is made again.
  defp system(review?) do
    {root, shown, run} =
      if review? do
        dirs = Paths.system_for_review()
        # An empty device in place of a file that may hold a token.
        hides = for file <- Paths.hidden_system_for_review(), do: ["--ro-bind", "/dev/null", file]
        {Enum.flat_map(dirs, &system_folder/1) ++ Enum.concat(hides), dirs, @run_shown_for_review}
      else
        {~w(--ro-bind / /), ["/"], @run_shown}
      end

    args =
      root ++
        ~w(--dev /dev --proc /proc --tmpfs /tmp --tmpfs /run) ++
        Enum.flat_map(run, &["--ro-bind-try", &1, &1])

    {args, shown ++ run}
  end

  defp system_folder(dir) do
    case File.read_link(dir) do
      {:ok, target} -> ["--symlink", target, dir]
      {:error, _} -> ["--ro-bind", dir, dir]
    end
  end

  # The binds as {flag, where, what it shows}, in the order they apply. A path that leads
  # through a symlink is bound where the link leads, so a program that resolves it (a
  # realpath'd working folder) gets the same access there, and at the path itself as
  # well, unless that crosses a symlink inside the sandbox (mise's
  # `installs/<tool>/latest` in a bound folder): bubblewrap cannot mount on one, and it
  # leads to the bind where it leads anyway.
  #
  # The order rule: a mount covers whatever was mounted inside it before it, so a folder
  # comes before what is inside it (the shallower path first), and at the same place a
  # writable bind wins over a read-only one. A read-only bind right inside another
  # read-only one is left out; inside a writable one it stays, or it would be writable.
  defp binds(binds, base) do
    binds
    |> Enum.flat_map(fn {flag, path} ->
      real = Paths.real(path)
      for where <- Enum.uniq([real, path]), do: {flag, where, real}
    end)
    |> Enum.sort_by(fn {flag, where, _} -> {depth(where), flag == "--ro-bind-try"} end)
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.reduce([], fn {_, where, real} = bind, mounts ->
      if where == real or plain?(where, mounts, base), do: [bind | mounts], else: mounts
    end)
    |> Enum.reverse()
    |> then(fn mounts ->
      Enum.reject(mounts, fn {flag, where, _} = bind ->
        flag == "--ro-bind-try" and
          match?({"--ro-bind-try", _, _}, covering(where, List.delete(mounts, bind)))
      end)
    end)
  end

  # The protected paths, read-only both where they are and where they lead.
  defp protected(paths, mounts, base) do
    for path <- paths,
        real = Paths.real(path),
        where <- Enum.uniq([real, path]),
        where == real or plain?(where, mounts, base),
        do: where
  end

  # Whether no part of `path` is a symlink inside the sandbox, with the binds `mounts`
  # over the sandbox's own (`base`): the system shown read-only, and the empty tmpfs
  # folders, in which bubblewrap makes the folders a bind needs. A mount is
  # {flag, where, shows}.
  defp plain?(path, mounts, base) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.all?(fn part ->
      case covering(part, mounts ++ base) do
        # A tmpfs folder, or a mount's own place, which bubblewrap made a folder.
        {_, where, shows} when shows == nil or where == part ->
          true

        {_, where, shows} ->
          shown = Path.join(shows, Path.relative_to(part, where))
          not match?({:ok, %File.Stat{type: :symlink}}, File.lstat(shown))
      end
    end)
  end

  # The deepest of `mounts` that `path` is at or inside.
  defp covering(path, mounts) do
    mounts
    |> Enum.filter(fn {_, where, _} -> AgentSandbox.within?(path, where) end)
    |> Enum.max_by(fn {_, where, _} -> depth(where) end, fn -> nil end)
  end

  defp depth(path), do: path |> Path.split() |> length()

  defp egress(nil), do: []
  defp egress(%{socket: socket}), do: ["--ro-bind", Path.dirname(socket), @egress]

  # The bridges start before the agent, which may connect at once: the script waits,
  # briefly, until every listener is up. First it checks the agent can start in here, as
  # the nice prelude outside checks only bubblewrap (`HalC2.Subprocess.Priority.start_check/0`).
  defp bridge(spec, socat) do
    proxy = proxy_port(spec)
    ports = AgentSandbox.loopback_ports(spec)

    forwards =
      Enum.map_join(ports, "\n", fn port ->
        "#{socat} -d0 TCP-LISTEN:#{port},bind=127.0.0.1,fork,reuseaddr PROXY:127.0.0.1:127.0.0.1:#{port},proxyport=#{proxy} &"
      end)

    checks =
      [proxy | ports]
      |> Enum.uniq()
      |> Enum.map_join(" && ", &"grep -q ':#{hex(&1)} ' /proc/net/tcp")

    HalC2.Subprocess.Priority.start_check() <>
      """
      #{socat} -d0 TCP-LISTEN:#{proxy},bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:#{@egress}/s &
      #{forwards}
      hal_c2_wait=0
      until { #{checks}; } || [ $hal_c2_wait -ge 300 ]; do
        hal_c2_wait=$((hal_c2_wait + 1)); sleep 0.01
      done
      exec "$@"
      """
  end

  defp hex(port), do: port |> Integer.to_string(16) |> String.pad_leading(4, "0")

  defp socat do
    case HalC2.Bwrap.find("socat") do
      nil -> {:error, "#{@purpose} needs socat, which this machine lacks."}
      path -> {:ok, path}
    end
  end
end

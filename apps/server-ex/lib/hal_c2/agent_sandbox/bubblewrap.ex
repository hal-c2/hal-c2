defmodule HalC2.AgentSandbox.Bubblewrap do
  @moduledoc """
  The agent sandbox on Linux, made with bubblewrap: the system read-only, a private
  `/tmp` and `/run` (with mounted drives still shown), the home folder an empty tmpfs
  with only what the agent needs shown in it (`HalC2.AgentSandbox.Paths`), writes only
  to the checkout and the spec's
  writable folders, and a network namespace of its own whose only way out is the MC's
  egress proxy.

  socat carries the proxy in: one listener on the sandbox's loopback forwards to the
  proxy's Unix socket, whose folder is bound in (so a durable agent finds the socket the
  next MC makes there), and another serves the MC's own port through the proxy, so the
  agent's MCP connection to HAL-C2 works unchanged. git's SSH goes out through the
  first (`ssh_proxy/1`), signing with the user's SSH agent, whose socket alone is bound
  in.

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
  @proxy_port 39_281

  @impl true
  def check do
    with {:ok, bwrap} <- HalC2.Bwrap.executable(@purpose),
         {:ok, _socat} <- socat() do
      HalC2.Bwrap.namespaces(bwrap, @namespaces, @purpose)
    end
  end

  @doc "The port the sandbox's own loopback serves the proxy on."
  def proxy_port(%{mc_port: @proxy_port}), do: @proxy_port + 1
  def proxy_port(_spec), do: @proxy_port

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

  @doc """
  bubblewrap's arguments for `argv`, without the program: what `wrap/3` runs, and what
  tests read.
  """
  def arguments(argv, env, spec, socat \\ "socat") do
    lookup = AgentSandbox.lookup(env)
    home = HalC2.Paths.user_home()
    ssh = AgentSandbox.ssh(lookup)

    rw =
      Enum.uniq(
        [spec.workspace | spec.writable] ++
          AgentSandbox.provider_dirs(spec.provider, lookup) ++ List.wrap(ssh.agent)
      )

    # The rest of the system is already shown read-only, and binding over a path there
    # that is a symlink (`/bin` on a merged-usr system) fails.
    ro =
      (spec.readable ++
         Paths.for_launch(argv, lookup) ++
         Paths.for_launch([socat], lookup) ++ List.wrap(ssh.known_hosts))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in rw))
      |> Enum.filter(fn path ->
        Enum.any?([home, "/tmp", "/run"], &AgentSandbox.within?(path, &1))
      end)

    binds = binds(Enum.map(ro, &{"--ro-bind-try", &1}) ++ Enum.map(rw, &{"--bind-try", &1}))

    ~w(--die-with-parent --new-session) ++
      @namespaces ++
      ~w(--ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run) ++
      Enum.flat_map(@run_shown, &["--ro-bind-try", &1, &1]) ++
      ["--tmpfs", home] ++
      Enum.flat_map(binds, fn {flag, path} -> [flag, path, path] end) ++
      Enum.flat_map(spec.protected, &["--ro-bind-try", &1, &1]) ++
      egress(spec.endpoint) ++
      ["--chdir", spec.workspace, "/bin/sh", "-c", bridge(spec, socat), "sh" | argv]
  end

  # The binds in the order they apply: a folder before what is inside it, or the outer
  # bind would hide it. A path inside another bound one that leads through a symlink is
  # bound where the link leads, since bubblewrap cannot mount on a symlink (mise's
  # `installs/<tool>/latest`); one read-only inside another read-only is left out.
  defp binds(binds) do
    paths = Enum.map(binds, &elem(&1, 1))

    binds
    |> Enum.map(fn {flag, path} ->
      inside? = Enum.any?(paths, &(&1 != path and AgentSandbox.within?(path, &1)))
      real = Paths.real(path)
      {flag, if(inside? and real != path, do: real, else: path)}
    end)
    |> Enum.uniq_by(&elem(&1, 1))
    |> then(fn binds ->
      shown = for {"--ro-bind-try", path} <- binds, do: path

      Enum.reject(binds, fn {flag, path} ->
        flag == "--ro-bind-try" and
          Enum.any?(shown, &(&1 != path and AgentSandbox.within?(path, &1)))
      end)
    end)
    |> Enum.sort_by(fn {_, path} -> path |> Path.split() |> length() end)
  end

  defp egress(%{socket: socket}), do: ["--ro-bind", Path.dirname(socket), @egress]

  # The bridges start before the agent, which may connect at once: the script waits,
  # briefly, until both listen.
  defp bridge(spec, socat) do
    proxy = proxy_port(spec)
    mc = spec.mc_port

    """
    #{socat} -d0 TCP-LISTEN:#{proxy},bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:#{@egress}/s &
    #{socat} -d0 TCP-LISTEN:#{mc},bind=127.0.0.1,fork,reuseaddr PROXY:127.0.0.1:127.0.0.1:#{mc},proxyport=#{proxy} &
    i=0
    until { grep -q ':#{hex(proxy)} ' /proc/net/tcp && grep -q ':#{hex(mc)} ' /proc/net/tcp; } || [ $i -ge 300 ]; do
      i=$((i + 1)); sleep 0.01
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

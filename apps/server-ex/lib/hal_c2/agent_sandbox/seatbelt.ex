defmodule HalC2.AgentSandbox.Seatbelt do
  @moduledoc """
  The agent sandbox on macOS: `sandbox-exec` with a Seatbelt profile written for the
  launch. Reads are open but for the home folder, of which only the toolchains, the
  provider's folders and the checkout show; writes go only to the checkout, the spec's
  writable folders, the temp folders and the provider's folders; the network reaches
  only the loopback ports of the MC's egress proxy and of the MC itself, and the proxy
  decides the rest.

  Not yet run on a Mac (the scenario is `@backlog`): the profile is unit-tested.
  """

  @behaviour HalC2.AgentSandbox

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Paths

  @sandbox_exec "/usr/bin/sandbox-exec"

  @impl true
  def check do
    if File.exists?(@sandbox_exec),
      do: :ok,
      else: {:error, "The agent sandbox needs sandbox-exec, which this Mac lacks."}
  end

  @doc "The proxy's loopback port."
  def proxy_port(%{endpoint: %{port: port}}), do: port

  @doc "ssh's way out: macOS's netcat speaks CONNECT to the proxy's loopback port."
  @impl true
  def ssh_proxy(spec), do: "/usr/bin/nc -X connect -x 127.0.0.1:#{proxy_port(spec)} %h %p"

  @impl true
  # The agent behind the start check, which outside sees only sandbox-exec.
  def wrap(argv, env, spec) do
    inside = argv |> AgentSandbox.Carried.revealing(env) |> HalC2.Subprocess.Priority.checked()
    [@sandbox_exec, "-p", profile(argv, env, spec) | inside]
  end

  @impl true
  def guard(argv, writable, _dir), do: [@sandbox_exec, "-p", guard_profile(writable) | argv]

  @doc "The Seatbelt profile that keeps a program from writing outside `writable`."
  @spec guard_profile([String.t()]) :: String.t()
  def guard_profile(writable) do
    """
    (version 1)
    (allow default)
    (deny file-write*)
    (allow file-write* #{writable |> Enum.map(&Paths.real/1) |> subpaths()} (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/"))
    """
  end

  @doc "The Seatbelt profile that contains `argv` by `spec`."
  @spec profile([String.t()], [{String.t(), String.t()}], AgentSandbox.spec()) :: String.t()
  def profile(argv, env, spec) do
    lookup = AgentSandbox.lookup(env)
    home = HalC2.Paths.user_home()

    rw =
      Enum.uniq([spec.workspace | spec.writable] ++ AgentSandbox.provider_dirs_for(spec, lookup))

    ssh =
      if Map.get(spec, :ssh, true),
        do: AgentSandbox.ssh(lookup),
        else: %{agent: nil, known_hosts: nil}

    review? = Map.get(spec, :review, false)

    ro =
      Enum.uniq(
        spec.readable ++
          Paths.for_launch(Map.get(spec, :programs, argv), lookup, review?) ++
          List.wrap(ssh.known_hosts)
      )

    # A review hides the MC's own folders outside the home folder as it hides the home.
    hidden = if review?, do: Paths.hidden_for_review(), else: []

    """
    (version 1)
    (allow default)
    (deny file-read* #{subpaths([home | hidden])})
    (allow file-read* #{subpaths(ro ++ rw)})
    (deny file-write*)
    (allow file-write* #{subpaths(rw)} (subpath "/private/tmp") (subpath "/private/var/folders") (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/"))
    #{protect(spec.protected)}(deny network*)
    #{network(spec)}
    #{agent(ssh.agent)}
    """
  end

  # Without an endpoint there is no way out: a rule with no filter would allow them all.
  defp network(%{endpoint: nil}), do: ""

  defp network(spec) do
    ports =
      [spec.endpoint.port | AgentSandbox.loopback_ports(spec)]
      |> Enum.uniq()
      |> Enum.map_join(" ", &~s[(remote ip "localhost:#{&1}")])

    "(allow network* #{ports})"
  end

  # The user's SSH agent, which git's SSH signs with; its keys stay outside.
  defp agent(nil), do: ""

  defp agent(socket),
    do: "(allow network-outbound (remote unix-socket (path-literal #{string(socket)})))"

  # A rule with no filter would cover every path, so none is written for no paths.
  defp protect([]), do: ""
  defp protect(paths), do: "(deny file-write* #{subpaths(paths)})\n"

  defp subpaths([]), do: ""
  defp subpaths(paths), do: Enum.map_join(paths, " ", &"(subpath #{string(&1)})")

  # A Seatbelt string: backslashes and quotes escaped.
  defp string(path),
    do: ~s("#{path |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")}")
end

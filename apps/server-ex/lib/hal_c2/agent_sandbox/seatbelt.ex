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

  @impl true
  def wrap(argv, env, spec), do: [@sandbox_exec, "-p", profile(argv, env, spec) | argv]

  @doc "The Seatbelt profile that contains `argv` by `spec`."
  @spec profile([String.t()], [{String.t(), String.t()}], AgentSandbox.spec()) :: String.t()
  def profile(argv, env, spec) do
    lookup = AgentSandbox.lookup(env)
    home = HalC2.Paths.user_home()

    rw =
      Enum.uniq(
        [spec.workspace | spec.writable] ++ AgentSandbox.provider_dirs(spec.provider, lookup)
      )

    ro = Enum.uniq(spec.readable ++ Paths.for_launch(argv, lookup))

    """
    (version 1)
    (allow default)
    (deny file-read* (subpath #{string(home)}))
    (allow file-read* #{subpaths(ro ++ rw)})
    (deny file-write*)
    (allow file-write* #{subpaths(rw)} (subpath "/private/tmp") (subpath "/private/var/folders") (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/"))
    #{protect(spec.protected)}(deny network*)
    (allow network* (remote ip "localhost:#{spec.endpoint.port}") (remote ip "localhost:#{spec.mc_port}"))
    """
  end

  # A rule with no filter would cover every path, so none is written for no paths.
  defp protect([]), do: ""
  defp protect(paths), do: "(deny file-write* #{subpaths(paths)})\n"

  defp subpaths([]), do: ""
  defp subpaths(paths), do: Enum.map_join(paths, " ", &"(subpath #{string(&1)})")

  # A Seatbelt string: backslashes and quotes escaped.
  defp string(path),
    do: ~s("#{path |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")}")
end

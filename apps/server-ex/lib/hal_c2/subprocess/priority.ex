defmodule HalC2.Subprocess.Priority do
  @moduledoc """
  Agent programs start at an absolute nice of #{10}, below the user's own work, whatever
  priority the MC itself has (hal-c2/hal-c2#1481). A terminal that ananicy raises to −4
  would otherwise hand −4 to every agent and everything it starts.

  The nice is set in the program's own exec chain, not computed in the MC: the process
  that forks the program (Exile's spawner, erl_child_setup) may not share the MC's
  current nice, since a renice reaches only the threads it names. `wrap/1` puts a `sh`
  in front of the program that reads its inherited nice with `ps` and execs `nice` by
  the difference, so the program keeps the pid it was started with. A nice already at
  or past #{10} is left alone; one `ps` cannot read counts as 0, and with no `nice` on
  `PATH` the program starts at the inherited nice rather than not at all.

  `config :hal_c2, :agent_nice_probe` replaces the `ps` call (tests: a fixed inherited
  nice, as an MC raised above the test runner's own would have).
  """

  @agent_nice 10
  @probe "ps -o nice= -p $$"

  @doc "The nice every agent program starts at."
  @spec agent_nice() :: integer
  def agent_nice, do: @agent_nice

  @doc "`cmd` started at nice #{@agent_nice}, through the same pid. Unchanged on Windows."
  @spec wrap([String.t()]) :: [String.t()]
  def wrap(cmd) do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} -> cmd
      _ -> ["sh", "-c", script(), "agent-nice" | cmd]
    end
  end

  defp script do
    probe = Application.get_env(:hal_c2, :agent_nice_probe, @probe)

    """
    n=$({ #{probe} | tr -d ' '; } 2>/dev/null)
    case $n in ''|-|*[!0-9-]*) n=0 ;; esac
    d=$((#{@agent_nice} - n))
    if [ "$d" -gt 0 ] && command -v nice >/dev/null 2>&1; then exec nice -n "$d" "$@"; fi
    exec "$@"
    """
  end
end

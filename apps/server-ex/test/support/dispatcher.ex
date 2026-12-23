defmodule HalC2.Test.Dispatcher do
  @moduledoc """
  A stand-in for Omarchy's agent dispatchers, which run the next CLI of their name on the
  PATH. As the real ones do, it skips every dispatcher folder and not only its own: two
  that find each other would start one another without end.
  """

  @doc "Writes the dispatcher of the CLI `name` under `dir`, running `first` before it looks."
  def write(dir, name, first \\ ":") do
    path = Path.join([dir, "omarchy/agent-accounts/bin", name])
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    #{first}
    IFS=:
    for dir in $PATH; do
      case "$dir" in */omarchy/agent-accounts/bin) continue ;; esac
      [ ! -x "$dir/#{name}" ] || exec "$dir/#{name}" "$@"
    done
    exit 127
    """)

    File.chmod!(path, 0o755)
    path
  end

  @doc "A PATH of `dirs` and the system's own folders, without the developer's."
  def path(dirs) do
    system = String.split(System.get_env("PATH") || "", ":")
    Enum.join(dirs ++ Enum.filter(system, &(&1 in ["/usr/bin", "/bin"])), ":")
  end
end

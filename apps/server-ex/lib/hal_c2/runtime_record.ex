defmodule HalC2.RuntimeRecord do
  @moduledoc """
  `<state dir>/server-runtime.json`: where local tools (the TUI) find a running MC.

  Written once the listener is bound and removed when the MC stops, with the field
  names an earlier install wrote, so a tool can read either. An MC killed without
  stopping leaves it behind; readers check `pid`.
  Starts after `HalC2.Web` so it stops before the listener does.
  """
  use GenServer

  defmodule Unreadable do
    @moduledoc "A runtime record that is there but cannot be read: whether its MC runs is unknown."
    defexception [:message]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The record's path under the MC's state directory."
  def path, do: Path.join(HalC2.Paths.state_dir(), "server-runtime.json")

  @doc """
  The record this MC writes: `version`, `pid`, `port`, `origin`, `startedAt`,
  `pairCommand` (`HalC2.Pair.command_line/1`, for a pairing command of another version,
  which cannot pair with this MC itself), `host` when one is set, and `serviceManaged`
  when a background service runs it.
  """
  def record do
    host = Application.get_env(:hal_c2, :host)
    port = HalC2.Web.port()

    %{
      "version" => 1,
      "pid" => String.to_integer(System.pid()),
      "port" => port,
      "origin" => origin(host, port),
      "startedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "pairCommand" => HalC2.Pair.command_line(Application.get_env(:hal_c2, :home))
    }
    |> then(&if(host, do: Map.put(&1, "host", host), else: &1))
    |> then(&if(HalC2.Service.managed?(), do: Map.put(&1, "serviceManaged", true), else: &1))
  end

  @doc """
  The MC running with no HAL-C2 home configured, for a tool started with none either
  (`own` is its `:home`, `nil` or `:dev`): `{home, record}` of the profile that has a
  live record, the tool's own profile first, or nil when neither runs. So
  `mix hal_c2.pair` from a checkout pairs with its own MC when that runs and finds
  the installed MC when only that one does, and the other way round.
  `installed` is where the installed MC keeps its files when that is not the installed
  profile (a `HAL_C2_HOME` root a checkout's own `:home` ignores). A tool given a
  chosen home looks at that home alone.
  """
  def locate(own, installed \\ nil)

  def locate(own, installed) when own in [nil, :dev] do
    Enum.find_value(Enum.uniq([own, installed, nil, :dev]), fn home ->
      if record = running(home), do: {home, record}
    end)
  end

  # A chosen home (`HAL_C2_HOME`, `HAL_C2_MC_HOME`) is one MC's own: no other profile to try.
  def locate(own, _installed), do: if(record = running(own), do: {own, record})

  @doc """
  The live record of the MC of one home (`nil` the installed profile, `:dev` one run
  from a checkout, or a chosen home as the application's `:home` holds it), or nil when
  that one is not running: for a tool that was told which it means, as
  `mix hal_c2.pair --release` is. A record that is there but cannot be read raises
  `Unreadable` rather than passing for no MC: the MC writes it whole (`init/1`), so a
  damaged one is worth a look, not a second MC on the same files.
  """
  def running(home) do
    state = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home()).state
    live(Path.join(state, "server-runtime.json"))
  end

  @doc """
  The record at `path` when its MC still runs, or nil: for a tool that knows the file,
  as `HalC2.Doctor` does to name what holds its home. Raises `Unreadable` as `running/1`.
  """
  # The file is `<state>/server-runtime.json` under the home this MC or its operator named.
  # sobelow_skip ["Traversal.FileModule"]
  def live(path) do
    case File.read(path) do
      {:error, reason} when reason in [:enoent, :enotdir] ->
        nil

      {:error, reason} ->
        raise Unreadable, unreadable(path, :file.format_error(reason))

      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, %{"pid" => pid, "origin" => origin} = record}
          when is_integer(pid) and is_binary(origin) ->
            if alive?(pid), do: record

          {:ok, _} ->
            raise Unreadable, unreadable(path, "it names no process and origin")

          {:error, _} ->
            raise Unreadable, unreadable(path, "it is not JSON")
        end
    end
  end

  defp unreadable(path, reason),
    do: "the runtime record #{path} cannot be read (#{reason}); if no MC runs there, remove it"

  # A record outlives an MC that was killed; its process does not.
  defp alive?(pid) do
    case HalC2.Paths.platform() do
      :windows ->
        # tasklist exits 0 either way; a pid that is gone gets a line of prose instead.
        {out, 0} = HalC2.Executable.cmd("tasklist", ["/FI", "PID eq #{pid}", "/FO", "CSV", "/NH"])
        String.contains?(out, ",\"#{pid}\",")

      :unix ->
        match?(
          {_, 0},
          HalC2.Executable.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
        )
    end
  rescue
    _ -> false
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    contents = JSON.encode!(record()) <> "\n"
    path = path()
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, contents)
    File.rename!(tmp, path)
    {:ok, %{path: path, contents: contents}}
  end

  @impl true
  def terminate(_reason, %{path: path, contents: contents}) do
    # Another MC may have taken the state directory over since; leave its record alone.
    if File.read(path) == {:ok, contents}, do: File.rm(path)
    :ok
  end

  @doc """
  Where programs on this machine reach an MC bound to `host` (nil is the default bind):
  an MC listening on one address answers there alone, a wildcard bind on loopback.
  """
  def origin(host, port), do: "http://#{origin_host(host)}:#{port}"

  defp origin_host(host) when host in [nil, "0.0.0.0", "::"], do: "127.0.0.1"
  defp origin_host(host), do: if(String.contains?(host, ":"), do: "[#{host}]", else: host)
end

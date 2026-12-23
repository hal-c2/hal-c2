defmodule HalC2.Service.Env do
  @moduledoc """
  `<config dir>/service.env`: variables the user gives the MC a background service
  starts, such as `HTTPS_PROXY`. Installing or updating rewrites the unit, so what the
  user adds goes here, in a file nothing in HAL-C2 writes.

  `config/runtime.exs` loads it before it reads the environment, and only for an MC the
  service started: one run by hand has its shell's environment.

  The file is `NAME=value` lines, with an optional `export`, and `#` comments. A value in
  double quotes, single quotes or backticks may span lines; `\\n`, `\\"` and `\\\\` are
  read in double quotes only.
  """

  # What the unit, the service manager and the release's scripts set for the MC. The
  # address is `install --lan`'s to choose, so `status` never says "this machine only" of
  # an MC the network reaches. The folders are the user's (every variable `HalC2.Paths`
  # reads one from), so the MC of a default home finds its files, this one among them,
  # where `status`, `doctor` and the next MC look for them.
  @own ~w(PATH HAL_C2_HOME HAL_C2_MC_HOME HAL_C2_MC_HOST HAL_C2_HOST HAL_C2_SERVICE
          HAL_C2_WAIT_FOR_HOME NOTIFY_SOCKET
          HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR
          USERPROFILE APPDATA LOCALAPPDATA HAL_C2_TMPDIR T3CODE_HOME T3_HOME)

  @doc "Where the file of the MC of `home` (`HalC2.Paths`) is."
  def path(home) do
    dirs = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home())
    Path.join(dirs.config, "service.env")
  end

  @doc """
  The variables the file of `home` sets, without those the service sets for itself; none
  when there is no file. `{:error, message}` when it cannot be read.
  """
  # The file is under the home this MC or its operator named.
  # sobelow_skip ["Traversal.FileModule"]
  def vars(home) do
    path = path(home)

    case File.read(path) do
      {:ok, text} -> {:ok, text |> parse() |> Map.reject(fn {name, _} -> own?(name) end)}
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, "#{path} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Puts the variables into this process's environment, over what it inherited. An MC whose
  file cannot be read starts without it and says so in the service's log, since a remote
  user could not repair one that is down.
  """
  def load(home) do
    case vars(home) do
      {:ok, vars} ->
        System.put_env(vars)

      {:error, message} ->
        IO.puts(:stderr, "Starting without the service's variables: #{message}")
    end
  end

  @doc "The variables `text` sets, as a map; the last of two lines for one name wins."
  def parse(text) do
    ~r/^[ \t]*(?:export[ \t]+)?([A-Za-z_]\w*)[ \t]*=[ \t]*(?:"((?:[^"\\]++|\\.)*+)"|'([^']*+)'|`([^`]*+)`|([^\n]*))/ms
    |> Regex.scan(String.replace(text, "\r\n", "\n"), capture: :all_but_first)
    |> Enum.map(fn
      [name, double] -> {name, unescape(double)}
      [name, _, single] -> {name, single}
      [name, _, _, backtick] -> {name, backtick}
      [name, _, _, _, bare] -> {name, bare |> String.replace(~r/(^|\s)#.*/, "") |> String.trim()}
    end)
    |> Enum.reject(fn {_name, value} -> String.contains?(value, <<0>>) end)
    |> Map.new()
  end

  defp unescape(value) do
    Regex.replace(~r/\\(["\\n])/, value, fn
      _, "n" -> "\n"
      _, char -> char
    end)
  end

  # Windows reads names in either case.
  defp own?(name) do
    name = String.upcase(name)
    name in @own or String.starts_with?(name, "RELEASE_")
  end
end

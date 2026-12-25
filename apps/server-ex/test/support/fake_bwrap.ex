defmodule HalC2.Test.FakeBwrap do
  @moduledoc """
  An agent sandbox (`HalC2.AgentSandbox`) for tests of who starts contained: a stand-in
  for bubblewrap that contains nothing, runs what it is given and tells it so with
  `FAKE_CONTAINED=1`. The test starts `HalC2.Settings` and makes the project itself.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias HalC2.Test.Env

  @missing "The agent sandbox needs bubblewrap (bwrap), which this machine lacks."

  @doc """
  Turns the sandbox of `projects` (an id or several) on, on a machine whose bubblewrap is
  the stand-in in `dir`.
  """
  def sandbox(dir, projects) do
    sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
    Env.put_app(:agent_sandbox_socket_dir, sockets)
    on_exit(fn -> File.rm_rf!(sockets) end)
    start_supervised!(HalC2.AgentSandbox.Proxy)

    {settings, version} = HalC2.Settings.get()
    overrides = Map.new(List.wrap(projects), &{&1, %{"agentSandbox" => "os"}})

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    paths = programs(dir)
    Env.put_app(:os_type, {:unix, :linux})
    Env.put_app(:bwrap_paths, paths)
  end

  @doc "Makes the stand-in in `dir`; returns the `:bwrap_paths` of a machine that has it."
  def programs(dir) do
    # What follows the folder: the bridge to the proxy, which it leaves out.
    bwrap = Path.join(dir, "bwrap")

    File.write!(bwrap, """
    #!/bin/sh
    while [ $# -gt 0 ]; do
      if [ "$1" = --chdir ]; then
        shift 6
        FAKE_CONTAINED=1 exec "$@"
      fi
      shift
    done
    """)

    File.chmod!(bwrap, 0o755)
    %{"bwrap" => bwrap, "socat" => "/usr/bin/socat"}
  end

  @doc "Takes bubblewrap away again, after `sandbox/2`; returns what the user is told."
  def missing do
    Application.put_env(:hal_c2, :bwrap_paths, %{"bwrap" => false})
    @missing
  end

  @doc """
  `command` run through a shell that first notes the start in `log`, for `starts/1`.
  """
  def logged(command, log) do
    note =
      ~S|printf '%s\t%s\t%s\t%s\n' "$FAKE_CONTAINED" "$OPENCODE_DISABLE_PROJECT_CONFIG" "$PWD" "$*" >> "$0"; exec "$@"|

    ["sh", "-c", note, log | command]
  end

  @doc "`logged/2` as a program at `path`, for a provider's `binaryPath`; returns `path`."
  def logged_program(path, command, log) do
    line = Enum.map_join(logged(command, log), " ", &HalC2.Test.Shell.sh/1)
    File.write!(path, "#!/bin/sh\nexec #{line} \"$@\"\n")
    File.chmod!(path, 0o755)
    path
  end

  @doc """
  Each start of a `logged/2` command in `folder`: `%{contained, project_config, cwd,
  command}`. The MC checks its providers in the background (`--version`), in folders of
  its own; those are no project's.
  """
  def starts(log, folder) do
    case File.read(log) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            [contained, off, cwd, command] = String.split(line, "\t", parts: 4),
            cwd == folder do
          %{
            contained: contained == "1",
            project_config: off != "1",
            cwd: cwd,
            command: command
          }
        end

      {:error, :enoent} ->
        []
    end
  end
end

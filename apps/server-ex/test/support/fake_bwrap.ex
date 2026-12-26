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
    # What follows the folder: the bridge to the proxy, which it leaves out, or with no
    # network the program itself.
    bwrap = Path.join(dir, "bwrap")

    File.write!(bwrap, """
    #!/bin/sh
    while [ $# -gt 0 ]; do
      if [ "$1" = --chdir ]; then
        shift 2
        [ "$1" = -- ] && shift
        [ "$1" = /bin/sh ] && [ "$2" = -c ] && shift 4
        FAKE_CONTAINED=1 exec "$@"
      fi
      shift
    done
    """)

    File.chmod!(bwrap, 0o755)
    %{"bwrap" => bwrap, "socat" => "/usr/bin/socat"}
  end

  @doc """
  Runs `project`'s agents in a microVM, on a machine whose launcher contains nothing, and
  whose home folder does not hold the scratch folder. Returns a function that reads the
  launches: the `argv` and `mounts` each asked for.
  """
  def microvm(dir, project) do
    sandbox(dir, project)
    {settings, version} = HalC2.Settings.get()
    overrides = %{project => %{"agentSandbox" => "microvm"}}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    [home, image, kvm, log] = for name <- ~w(user image kvm launches), do: Path.join(dir, name)
    for made <- [home, image], do: File.mkdir_p!(made)
    File.write!(kvm, "")

    script = Path.join(dir, "launch.py")

    File.write!(script, """
    import json, os, sys
    request = json.load(open(sys.argv[1]))
    argv = request["argv"][request["argv"].index("agent-start") + 1:]
    with open(#{inspect(log)}, "a") as log:
        log.write(json.dumps({"argv": argv, "mounts": request["mounts"]}) + "\\n")
    os.chdir(request["cwd"])
    os.execvpe(argv[0], argv, {**os.environ, **request["env"]})
    """)

    # A python3 that is a version manager's needs the real home folder.
    launcher = "#!/bin/sh\nHOME='#{System.get_env("HOME")}' exec python3 '#{script}' \"$@\"\n"

    for name <- ~w(cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz) do
      path = Path.join(image, name)
      File.write!(path, if(name == "hal-c2-agent-microvm", do: launcher, else: ""))
      File.chmod!(path, 0o755)
    end

    HalC2.Test.FakeMicroVM.put_guest(image)

    # Outside the checkout too, which a sandbox shows.
    [run, scratch] =
      for name <- ~w(v s),
          do: Path.join(System.tmp_dir!(), "#{name}#{System.unique_integer([:positive])}")

    on_exit(fn -> for made <- [run, scratch], do: File.rm_rf!(made) end)
    Env.put_system("HAL_C2_TMPDIR", scratch)
    Env.put_app(:agent_microvm, image_dir: image, kvm: kvm, run_dir: run)
    Env.put_app(:system_architecture, "x86_64-pc-linux-gnu")
    Env.put_system("HOME", home)
    for name <- ~w(CONFIG DATA CACHE STATE), do: Env.delete_system("XDG_#{name}_HOME")

    fn -> for line <- File.stream!(log), do: JSON.decode!(line) end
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

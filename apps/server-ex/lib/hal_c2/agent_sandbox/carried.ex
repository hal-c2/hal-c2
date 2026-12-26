defmodule HalC2.AgentSandbox.Carried do
  @moduledoc """
  A project's own variables (`HalC2.ProjectEnvironment`) on their way into the agent
  sandbox.

  An agent launch is one environment for everything it starts: the shell, `nice` and
  `systemd-run` outside the sandbox, the sandbox's driver, and the agent in it. The
  project's agent may write the files that name the project's variables, so a `PATH` or an
  `LD_LIBRARY_PATH` from there would pick what runs outside, and a `CLAUDE_CONFIG_DIR`
  which folder the sandbox shows. So each travels under a name nothing reads (`hide/1`)
  and gets its own back inside, right before the agent starts: in a shell for the OS
  sandboxes (`revealing/2`), in the launch request for a microVM (`reveal/1`). The values
  stay in the environment, never in the arguments, which every user can read.
  """

  @type env :: [{String.t(), String.t()}]

  @prefix "HAL_C2_CARRIED_"

  # What a shell sets for itself or lets nobody set: an `export` of one would end it.
  @shell_owned ~w(_ IFS PWD OLDPWD SHLVL OPTIND OPTARG OPTERR PPID UID EUID GROUPS FUNCNAME
                  BASHOPTS SHELLOPTS BASH_VERSINFO)

  # Those a plain one of the launch does not win from: the thread's temp folder and the
  # `PATH` that finds the agent's CLI (`HalC2.ProviderCli.env/3`) are defaults under them.
  @temp ~w(TMPDIR TMP TEMP CLAUDE_CODE_TMPDIR)
  @over ["PATH" | @temp]

  @doc "The variables `env` under the names they travel by; those a shell keeps are left out."
  @spec hide(env) :: env
  def hide(env) do
    for {name, value} <- env,
        name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/,
        name not in @shell_owned,
        do: {@prefix <> name, value}
  end

  @doc "The name the agent gets a variable under."
  @spec plain(String.t()) :: String.t()
  def plain(@prefix <> name), do: name
  def plain(name), do: name

  @doc """
  `env` without the carried variables that it sets itself: what the launch and the sandbox
  set wins. A carried temp folder stays only where `writable?` says the agent can write it.
  """
  @spec settle(env, (String.t() -> boolean)) :: env
  def settle(env, writable?) do
    set = MapSet.new(env, &elem(&1, 0))

    Enum.filter(env, fn
      {@prefix <> name, value} when name in @temp -> writable?.(value)
      {@prefix <> name, _} -> name in @over or not MapSet.member?(set, name)
      _plain -> true
    end)
  end

  @doc "`env` as the agent gets it: the carried variables under their own names."
  @spec reveal(env) :: env
  def reveal(env) do
    carried = for {@prefix <> name, value} <- env, do: {name, value}
    names = MapSet.new(carried, &elem(&1, 0))

    Enum.reject(env, fn {name, _} ->
      String.starts_with?(name, @prefix) or MapSet.member?(names, name)
    end) ++ carried
  end

  @doc """
  `argv` run inside the sandbox with the variables `env` carries, or as it is when there are
  none. It checks that the program can start (`HalC2.Subprocess.Priority.start_check/0`),
  which the driver's own check, before this, does not see.
  """
  @spec revealing([String.t()], env) :: [String.t()]
  def revealing(argv, env) do
    case for {@prefix <> name, _} <- env, do: name do
      [] ->
        argv

      names ->
        exports =
          Enum.map_join(names, fn name ->
            ~s(export #{name}="$#{@prefix}#{name}"; unset #{@prefix}#{name}\n)
          end)

        script = exports <> HalC2.Subprocess.Priority.start_check() <> ~s(exec "$@"\n)
        ["/bin/sh", "-c", script, "agent-env" | argv]
    end
  end
end

defmodule HalC2.Test.OwnVm do
  @moduledoc "Starts an MC in a VM of its own, as a release does, for starts that halt it."

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  Starts an MC on `{:mc, home}` from this checkout, with `app_env` over the tests' config:
  its output and exit status (0 once it is up). HOME and the XDG directories are in a
  folder beside `home`, so nothing it does reaches the user's own. `opts` may give the
  emulator's flags (`erl:`, a list) and code to run once it is up (`up:`).
  """
  def boot(home, app_env \\ [], opts \\ []) do
    user = home <> "-user"
    env_file = Path.join(user, "app-env")
    File.mkdir_p!(user)

    app_env =
      [start_mc: true, home: {:mc, home}, port: 0, migrate: false]
      |> Keyword.merge(app_env)
      |> HalC2.Test.PeerEnv.app_env()

    File.write!(env_file, :erlang.term_to_binary(app_env))

    expr = """
    for {key, value} <- :erlang.binary_to_term(File.read!(#{inspect(env_file)})),
      do: Application.put_env(:hal_c2, key, value)
    IO.inspect(Application.ensure_all_started(:hal_c2), label: "started")
    #{opts[:up]}
    System.halt(0)
    """

    xdg =
      for kind <- ~w(config data state cache),
          do: {"XDG_#{String.upcase(kind)}_HOME", Path.join(user, kind)}

    unset =
      for name <- ~w(NOTIFY_SOCKET HAL_C2_SERVICE HAL_C2_WAIT_FOR_HOME HAL_C2_BOOTSTRAP_STDIN
                     HAL_C2_HOME HAL_C2_MC_HOME RELEASE_ROOT MISE_TASK_NAME),
          do: {name, nil}

    env = [{"HOME", user} | xdg] ++ unset

    erl = if opts[:erl], do: ["--erl", Enum.join(opts[:erl], " ")], else: []
    args = erl ++ Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)]) ++ ["-e", expr]
    elixir = System.find_executable("elixir") || flunk("these steps need elixir")
    System.cmd("timeout", ["120", elixir | args], stderr_to_stdout: true, env: env)
  end
end

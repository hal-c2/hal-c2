defmodule HalC2.Test.PeerEnv do
  @moduledoc """
  The `:hal_c2` settings a `:peer` MC boots with in a test. A peer VM reads no Mix
  config, so without these it boots as a user's MC does: it runs the login shell,
  starts systemd user scopes, durable programs and provider CLIs found on the PATH,
  and checks for updates over the network. These are the tests' own config
  (`config/test.exs`, which the test VM runs with) with `overrides` on top, such as
  the peer's `start_mc`, `home` and `port`.

      for {key, value} <- HalC2.Test.PeerEnv.app_env(start_mc: true, home: home, port: 0),
          do: :ok = :erpc.call(peer, Application, :put_env, [:hal_c2, key, value])
  """

  def app_env(overrides), do: Keyword.merge(config(), overrides)

  @doc """
  The `:peer` `env:` that keeps a peer MC from the developer's sign-ins: the GitHub
  CLI's (which boot reads to choose how git reaches GitHub, asking GitHub over SSH),
  Claude's and Codex's, each a folder under `dir`.
  """
  def os_env(dir) do
    for {name, folder} <- [GH_CONFIG_DIR: "gh", CLAUDE_CONFIG_DIR: "claude", CODEX_HOME: "codex"],
        do: {~c"#{name}", ~c"#{Path.join(dir, folder)}"}
  end

  # Read once a run: the files do not change under it.
  defp config do
    with nil <- :persistent_term.get(__MODULE__, nil) do
      project = Mix.Project.config()

      env =
        project[:config_path]
        |> Config.Reader.read!(env: Mix.env(), target: Mix.target())
        |> Keyword.get(:hal_c2, [])

      :persistent_term.put(__MODULE__, env)
      env
    end
  end
end

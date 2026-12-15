defmodule HalC2.Test.PeerEnv do
  @moduledoc """
  How a test boots an MC on a `:peer` VM. A peer reads no Mix config, so left alone
  it boots as a user's MC does: it runs the login shell, starts systemd user scopes,
  durable programs and provider CLIs found on the PATH, checks for updates over the
  network, and asks GitHub over SSH with the developer's GitHub CLI sign-in. A peer
  MC gets the tests' own config instead (`config/test.exs`, which the test VM runs
  with), with the peer's settings on top.

      PeerEnv.start_mc(&:erpc.call(node, &1, &2, &3), start_mc: true, home: home, port: 0)
  """

  @doc """
  Starts `:hal_c2` on a peer with the tests' settings and `overrides` (which carry
  its `home`) on top, and with the GitHub CLI's, Claude's and Codex's sign-ins in a
  folder beside that home. `call` runs a function on the peer: pass
  `&:erpc.call(node, &1, &2, &3)`, or `&:peer.call(peer, &1, &2, &3, timeout)` for a
  peer controlled over its standard io.
  """
  def start_mc(call, overrides) do
    user = Keyword.fetch!(overrides, :home) <> "-user"

    sign_ins =
      for {name, folder} <- [
            GH_CONFIG_DIR: "gh",
            CLAUDE_CONFIG_DIR: "claude",
            CODEX_HOME: "codex"
          ],
          do: {"#{name}", Path.join(user, folder)}

    :ok = call.(System, :put_env, [sign_ins])

    for {key, value} <- app_env(overrides),
        do: :ok = call.(Application, :put_env, [:hal_c2, key, value])

    {:ok, _} = call.(Application, :ensure_all_started, [:hal_c2])
    :ok
  end

  @doc """
  The tests' `:hal_c2` settings with `overrides` on top, for a peer that starts its
  MC some other way than `start_mc/2` and sets the sign-ins' variables itself.
  """
  def app_env(overrides), do: Keyword.merge(config(), overrides)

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

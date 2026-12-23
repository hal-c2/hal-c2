defmodule Mix.Tasks.HalC2.Server do
  @shortdoc "Runs the MC and prints its client URL"
  @moduledoc """
  Starts the MC in the foreground and prints the WebSocket URL with its token.

      mix hal_c2.server [--home-dir <dir> | --base-dir <dir>]

  - `--home-dir <dir>` keeps every file of the MC's under `dir`, as
    `HAL_C2_MC_HOME` does: `<dir>/config`, `<dir>/data`, `<dir>/state`, `<dir>/cache`.
  - `--base-dir <dir>` makes `dir` the HAL-C2 home, as `HAL_C2_HOME` does: the MC's
    files go one `elixir` level down, `<dir>/data/elixir` and so on.

  A flag wins over `HAL_C2_MC_HOME` and `HAL_C2_HOME`. Without one, the MC run from
  a checkout uses the `hal-c2-dev` profile (`HalC2.Paths`).

  It clusters when the VM was booted for it (`mise run mc`, `HalC2.Cluster`).
  """

  use Mix.Task

  @impl true
  def run(args) do
    if Enum.any?(args, &(&1 in ~w(-h --help))) do
      Mix.Task.run("help", ["hal_c2.server"])
    else
      case HalC2.Paths.home_flags(args) do
        {:ok, home, []} ->
          serve(home)
          Process.sleep(:infinity)

        {:ok, _home, [arg | _]} ->
          Mix.raise("Unknown argument #{arg}. See `mix help hal_c2.server`.")

        {:error, message} ->
          Mix.raise(message <> " See `mix help hal_c2.server`.")
      end
    end
  end

  # config/runtime.exs takes the flag's home over the environment's. Persistent, since
  # compiling the app may load it anew.
  defp serve(home) do
    if home, do: Application.put_env(:hal_c2, :flag_home, home, persistent: true)
    Mix.Task.run("app.config")
    Mix.Task.run("app.start")
    announce()
  end

  @doc """
  Prints the running MC's WebSocket URL with its access token, and how to pair a
  client: the access token is for local tools, and pairing takes a one-time code.
  """
  def announce do
    Mix.shell().info(
      "HAL-C2 MC #{node()} #{HalC2.Web.base_url("ws")}/ws?protocol=#{HalC2.Web.Protocol.version()}&token=#{HalC2.Web.token()}"
    )

    Mix.shell().info(
      "To pair a client, run `#{HalC2.Pair.command_line(Application.get_env(:hal_c2, :home))}` (add `--tailscale` to reach it from other devices); the token above is not a pairing code."
    )
  end
end

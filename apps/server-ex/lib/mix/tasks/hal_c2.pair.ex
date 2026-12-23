defmodule Mix.Tasks.HalC2.Pair do
  @shortdoc "Prints a one-time pairing URL for this MC"
  @moduledoc """
  Mints a pairing token (valid 5 minutes, single use) and prints the URL a client
  opens or pastes to pair with this MC:

      mix hal_c2.pair [BASE_URL]
      mix hal_c2.pair --tailscale [--tailscale-serve-port PORT]
      mix hal_c2.pair --release [BASE_URL | --tailscale]

  See `HalC2.Pair`. An installed MC has the same command as `hal-c2-service pair ...`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    configure()

    case HalC2.Pair.logging_to_stderr(fn -> HalC2.Pair.command(args) end) do
      {:ok, lines} ->
        for {device, text} <- HalC2.Pair.show(lines, HalC2.Pair.columns()) do
          if device == :stdio, do: Mix.shell().info(text), else: IO.puts(:stderr, text)
        end

      {:error, message} ->
        Mix.raise(message)
    end
  end

  # What a compile says goes to standard error: standard output is the link's.
  defp configure do
    output = Process.group_leader()
    Process.group_leader(self(), Process.whereis(:standard_error))

    try do
      Mix.Task.run("app.config")
    after
      Process.group_leader(self(), output)
    end
  end
end

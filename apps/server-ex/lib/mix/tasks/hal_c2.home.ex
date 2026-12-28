defmodule Mix.Tasks.HalC2.Home do
  @moduledoc false
  # The home flags of an MC Mix task that reads a home (`HalC2.Paths.take_home_flags/1`).

  @doc """
  `args` without `--home-dir` and `--base-dir`, whose home is now this VM's. Runs
  `app.config` first, so a flag's home goes over the one `config/runtime.exs` read,
  and raises on a bad flag.
  """
  def take_flags!(args) do
    configure()

    case HalC2.Paths.take_home_flags(args) do
      {:ok, rest} -> rest
      {:error, message} -> Mix.raise(message)
    end
  end

  @doc """
  Runs `app.config`. What a compile says goes to standard error: standard output is the
  command's own, for a script to read.
  """
  def configure do
    output = Process.group_leader()
    Process.group_leader(self(), Process.whereis(:standard_error))

    try do
      Mix.Task.run("app.config")
    after
      Process.group_leader(self(), output)
    end
  end
end

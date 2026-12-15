defmodule Mix.Tasks.HalC2.Home do
  @moduledoc false
  # The home flags of an MC Mix task that reads a home (`HalC2.Paths.take_home_flags/1`).

  @doc """
  `args` without `--home-dir` and `--base-dir`, whose home is now this VM's. Runs
  `app.config` first, so a flag's home goes over the one `config/runtime.exs` read,
  and raises on a bad flag.
  """
  def take_flags!(args) do
    Mix.Task.run("app.config")

    case HalC2.Paths.take_home_flags(args) do
      {:ok, rest} -> rest
      {:error, message} -> Mix.raise(message)
    end
  end
end

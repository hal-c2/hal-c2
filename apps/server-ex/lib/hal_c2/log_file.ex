defmodule HalC2.LogFile do
  @moduledoc """
  The MC's own log file, `<state>/logs/server.log`, written on every run (a dev MC
  too), so an incident can be traced after its terminal is gone.

  An Erlang `:logger` file handler (`logger_std_h`) with the console's formatter does
  the writing, and its own rotation bounds the disk: 4 files of 2 MB, 8 MB at most
  (`server.log`, then `server.log.0` to `.2`, compressed as they rotate). The
  console keeps its output.

  An installed MC's unit also sends stdout to `boot-service.log`, which is where the
  output from before this handler starts and a crash land. So that a unit-run MC
  (`HAL_C2_WAIT_FOR_HOME` is set by the unit, `HalC2.Service`) does not write every
  line twice, its console, and with it that file, takes only warnings once the file
  handler is up; `server.log` has everything.
  """

  @handler :hal_c2_log_file
  @max_bytes 2_000_000
  @max_files 4

  @doc "The log file's path."
  def path, do: Path.join([HalC2.Paths.state_dir(), "logs", "server.log"])

  @doc "Adds the file handler; idempotent. `{:error, reason}` leaves the console as it was."
  # The path is the MC's own state directory plus a fixed name; no request names it.
  # sobelow_skip ["Traversal.FileModule"]
  def install do
    path = path()

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- add(path) do
      quiet_console()
      :ok
    end
  end

  @doc "Removes the file handler."
  def uninstall do
    _ = :logger.remove_handler(@handler)
    :ok
  end

  defp add(path) do
    config = %{
      config: %{
        file: String.to_charlist(path),
        max_no_bytes: @max_bytes,
        max_no_files: @max_files,
        compress_on_rotate: true,
        file_check: 1000
      },
      formatter: console_formatter()
    }

    case :logger.add_handler(@handler, :logger_std_h, config) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The console handler's own formatter, so the two read alike.
  defp console_formatter do
    case :logger.get_handler_config(:default) do
      {:ok, %{formatter: formatter}} -> formatter
      _ -> {Logger.Formatter, Logger.Formatter.new()}
    end
  end

  defp quiet_console do
    if System.get_env("HAL_C2_WAIT_FOR_HOME") do
      _ = :logger.set_handler_config(:default, :level, :warning)
    end

    :ok
  end
end

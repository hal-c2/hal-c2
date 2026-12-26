defmodule HalC2.HomeMarker do
  @moduledoc """
  The file every MC keeps in each of its directories, saying whose the directory is.

  An MC knows its own directories from its configuration, and no other MC's: one run
  with a scratch home inside a project (`HAL_C2_MC_HOME`) looks like any new folder
  there to the MC the project is open in. By the marker that MC tells it for what it is
  (`HalC2.Workspace.OtherHomes`), and keeps its credentials and databases out of status,
  checkpoints and commits.

  Anyone can write one, an agent or a cloned repository included, so a marker alone
  proves nothing: `HalC2.Workspace.OtherHomes` says when one counts.
  """

  require Logger

  @name ".hal-c2-mc"
  @line "This folder belongs to a HAL-C2 MC.\n"
  @text @line <>
          """

          It holds the MC's settings, credentials, databases or logs. HAL-C2 leaves the folder
          out of the status, checkpoints and commits of a git repository around it, unless git
          tracks files here. The MC writes this file again when it starts.
          """

  @doc "The marker's file name."
  def name, do: @name

  @doc """
  Marks `dir` as an MC's, unless it is marked. One that cannot be written is logged: an
  MC starts without it.
  """
  @spec write(Path.t()) :: :ok
  def write(dir) do
    with false <- in?(dir),
         {:error, reason} <- HalC2.Paths.write_replace(Path.join(dir, @name), @text, 0o600) do
      Logger.warning(
        "could not mark #{dir} as this MC's (#{:file.format_error(reason)}): " <>
          "another MC does not know it for one"
      )
    end

    :ok
  end

  @doc """
  Whether `dir` has a marker in it: a file, not a link to one, that starts with the
  marker's first line. No more of it is read. Asked with raw calls, as
  `HalC2.Workspace.real/1` is.
  """
  @spec in?(Path.t()) :: boolean
  def in?(dir) do
    path = Path.join(dir, @name)

    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         %File.Stat{type: :regular} <- File.Stat.from_record(info),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      start = :file.read(file, byte_size(@line))
      :file.close(file)
      start == {:ok, @line}
    else
      _ -> false
    end
  end
end

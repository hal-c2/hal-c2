defmodule Mix.Tasks.HalC2.Project do
  @shortdoc "Adds, renames, removes or lists this MC's projects"
  @moduledoc """
      mix hal_c2.project add FOLDER [--title TITLE]
      mix hal_c2.project rename PROJECT TITLE
      mix hal_c2.project remove PROJECT [--force]
      mix hal_c2.project list

  See `HalC2.ProjectCommand`. An installed MC has the same command as
  `hal-c2-service project ...`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")

    case HalC2.ProjectCommand.run(args) do
      {:ok, lines} -> Enum.each(lines, fn line -> Mix.shell().info(line) end)
      {:error, message} -> Mix.raise(message)
    end
  end
end

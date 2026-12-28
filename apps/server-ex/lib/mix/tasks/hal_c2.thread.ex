defmodule Mix.Tasks.HalC2.Thread do
  @shortdoc "Starts, messages and waits on threads of the running MC"
  @moduledoc """
  Drives threads of the running MC from a terminal or script (`HalC2.ThreadCommand`):

      mix hal_c2.thread start MESSAGE [--project FOLDER] [--title TITLE]
                              [--access supervised|auto-accept|full]
      mix hal_c2.thread send THREAD MESSAGE
      mix hal_c2.thread wait THREAD [--timeout SECONDS]

  `start` takes the project that holds `--project`, or this folder without it. `wait`
  exits 0 with the reply, 1 when the run failed or was stopped, 2 when it waits for an
  answer. An installed MC has the same command as `hal-c2-service thread ...`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:inets)

    case HalC2.ThreadCommand.run(args) do
      {:ok, lines, status} ->
        Enum.each(lines, fn line -> Mix.shell().info(line) end)
        if status != 0, do: exit({:shutdown, status})

      {:error, message} ->
        Mix.raise(message)
    end
  end
end

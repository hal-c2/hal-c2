defmodule Mix.Tasks.HalC2.Triage do
  @shortdoc "Starts a coding agent to investigate this HAL-C2 install"
  @moduledoc """
  Writes a triage context and prompt for this home and hands them to the installed
  agent CLI (`HalC2.Triage`), as `hal-c2-service triage` does for a release.

      mix hal_c2.triage
      mix hal_c2.triage --agent codex --model gpt-5
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")

    case HalC2.Triage.command(args) do
      {:ok, 0} -> :ok
      {:ok, status} -> exit({:shutdown, status})
      {:error, message} -> Mix.raise(message)
    end
  end
end

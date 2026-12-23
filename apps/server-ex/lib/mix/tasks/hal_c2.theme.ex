defmodule Mix.Tasks.HalC2.Theme do
  @shortdoc "Shows or sets the theme this MC's clients switch to"
  @moduledoc """
  Inspects and sets the environment's theme:

      mix hal_c2.theme set ID                # a built-in or published theme
      mix hal_c2.theme set FILE [--id ID]    # publishes a theme file, then sets it
      mix hal_c2.theme clear                 # clients keep the theme they have
      mix hal_c2.theme show                  # the theme and the published themes

  `--home-dir DIR` or `--base-dir DIR` picks the MC home it acts on. See
  `HalC2.ThemeCommand`; an installed MC has the same command as
  `hal-c2-service theme ...`.

  Connected clients switch when it is set; each set applies once,
  so a theme a user picks afterwards sticks until the next set. It edits the MC's
  settings.json, which a running MC checks every couple of seconds.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")

    case HalC2.ThemeCommand.run(args) do
      {:ok, lines} -> Enum.each(lines, fn line -> Mix.shell().info(line) end)
      {:error, message} -> Mix.raise(message)
    end
  end
end

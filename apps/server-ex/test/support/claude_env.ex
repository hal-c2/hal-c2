defmodule HalC2.Test.ClaudeEnv do
  @moduledoc """
  Keeps the running agent's Claude settings out of the tests (`mix test`, `mix features`,
  `mix prop`).

  An agent inside an MC runs them with its own `ANTHROPIC_*` and Claude Code variables
  set, such as `ANTHROPIC_BASE_URL` for a proxied instance. The MC reads them as this
  machine's Claude setup, so a test of the plain Claude would see a gateway instead. The
  variables that mark a Claude Code session (`CLAUDECODE` and its id) change how the MC
  starts `claude` (`HalC2.Claude.Provider.scrubbed_command/2`), so a test sets those it
  is about itself (`HalC2.Test.Env`; hal-c2/hal-c2#3840). A `mix test` that includes the
  live `:claude` tests keeps them all: they are its sign-in.
  """

  @inherited ~r/^(ANTHROPIC_|CLAUDE_CODE_USE_|CLAUDE_CONFIG_DIR$|CLAUDECODE$|CLAUDE_CODE_(SESSION_ID|TOOL_USE_ID|CHILD_SESSION|ENTRYPOINT)$)/

  @doc "Drops the inherited Claude settings from this VM's environment; called from the test helpers."
  def scrub do
    System.get_env()
    |> Map.keys()
    |> Enum.filter(&(&1 =~ @inherited))
    |> Enum.each(&System.delete_env/1)
  end
end

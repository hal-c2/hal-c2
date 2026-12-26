defmodule HalC2.Orchestration.LiveSession do
  @moduledoc """
  What a provider's process was started with, and which changes of it end the process.

  A run records what it started or continued its provider's process with on the
  instance's provider session (`"launched"`): the folder, the access mode and the
  model selection. A later change is compared with that, not with the thread's
  settings, which may have moved on during the turn. A change must not end a Claude
  process that still runs background work: `HalC2.Orchestration.Handoff` refuses it.

  The project's trust is not the run's to say: the process reads it as it starts, and
  the MC may not be able to then. A Claude turn records what its process started under
  beside this, as `"launchedTrusted"` (`HalC2.Orchestration.TurnWriter`). Once the
  project's trust is another, the process is replaced whatever it runs.
  """

  alias HalC2.Claude

  @typedoc ~S(What a process runs with: `"cwd"`, `"runtimeMode"` and `"modelSelection"`.)
  @type launched :: %{required(String.t()) => term}

  @doc "What a run in `cwd`, on `mode` and `selection`, runs its provider's process with."
  @spec launched(String.t(), String.t() | nil, map | nil) :: launched
  def launched(cwd, mode, selection),
    do: %{
      "cwd" => cwd,
      "runtimeMode" => mode || "full-access",
      "modelSelection" => Map.take(selection || %{}, ["model", "options"])
    }

  @doc """
  Whether the Claude process `instance` runs as `running` has to be replaced to run as
  `wanted`. It takes the access mode live, and of the selection what
  `HalC2.Claude.LiveSettings` says. False when what it was started with was never
  recorded (a session from an older MC).

  False for every other provider. Codex takes all of it with each turn. An agent over
  ACP, Pi and Muse do get a new process for some changes, and that is let through: it
  loads the same conversation, where OpenCode's background subagents go on, and the
  runtime ends the rows of what did not come along.
  """
  @spec restarts?(String.t(), launched | nil, launched) :: boolean
  def restarts?(_instance, nil, _wanted), do: false

  def restarts?(instance, running, wanted) do
    HalC2.Orchestration.driver_for(instance) == "claudeAgent" and
      (running["cwd"] != wanted["cwd"] or relaunched?(instance, running, wanted))
  end

  defp relaunched?(instance, running, wanted) do
    launch = fn %{"modelSelection" => selection} ->
      options =
        for %{"id" => id, "value" => value} <- List.wrap(selection["options"]),
            into: %{},
            do: {id, value}

      Claude.Provider.launch(selection["model"], options, instance)
    end

    Claude.LiveSettings.change(launch.(running), launch.(wanted)) == :restart
  end
end

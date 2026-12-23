defmodule HalC2.Claude.Ending do
  @moduledoc """
  Why a `HalC2.Claude.Session` ended, from its exit reason: in words for the user, on the
  turn it cut short (`failure/1`), and in short for the MC's log (`summary/1`). Neither
  shows a term it does not know, which could hold a prompt, an environment or a launch's
  arguments; what Claude said on stderr is shown with its secrets replaced.
  """

  alias HalC2.Acp.Stderr
  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.Subprocess.Priority

  @retry "Retry the turn; if it keeps failing, check the provider and server logs."

  @doc """
  What the user is told of a turn whose session ended for `reason`. A code review runs
  again on words that read as a dropped connection or a timeout (the code-review plugin's
  `transient?/1`), so none of these sentences use them.
  """
  @spec failure(term) :: String.t()
  # The spawner could not exec the CLI: where to fix it.
  def failure({:shutdown, :cannot_start}),
    do: "Claude could not start: #{Priority.binary_hint("Claude")}"

  # The kernel ended the CLI's scope for using too much memory.
  def failure({:shutdown, :oom_killed}), do: UserFacingErrors.turn_failure(:oom_killed)

  # A CLI that ended on its own: how it ended, and what it said on stderr when it said
  # nothing else, for the user to retry or fix.
  def failure({:shutdown, {:exited, status, stderr}}) do
    case Stderr.sanitize(stderr) do
      "" -> "Claude #{exit_text(status)}. #{@retry}"
      said -> "Claude #{exit_text(status)}: #{said}"
    end
  end

  def failure({:shutdown, {:write, _reason}}),
    do: "Claude stopped taking input before the turn ended. #{@retry}"

  def failure({:shutdown, :mcp_servers_unanswered}),
    do: "Claude never confirmed the MCP servers it was given, so the turn did not run. #{@retry}"

  # Ended from outside, with no more to say.
  def failure(reason) when reason in [:normal, :shutdown, :killed],
    do: UserFacingErrors.turn_failure(:event_stream)

  # The session's own crash, whose reason is for the log.
  def failure(_reason),
    do:
      "The MC's session with Claude stopped on an internal error. " <>
        "Retry the turn; if it keeps failing, check the server logs."

  @doc "`reason` on one line for the log: its kind and where it struck, never an unknown term."
  @spec summary(term) :: String.t()
  def summary({:shutdown, reason}), do: summary(reason)

  def summary({:exited, status, stderr}) do
    case text(stderr) do
      "" -> exit_text(status)
      said -> "#{exit_text(status)}: #{said}"
    end
  end

  def summary(reason) when is_atom(reason), do: inspect(reason)
  def summary(reason) when is_binary(reason), do: text(reason)
  def summary(%{"message" => message}) when is_binary(message), do: text(message)
  def summary(%{__exception__: true, __struct__: module}), do: inspect(module)

  def summary({reason, [{m, f, a, _} | _]}), do: "#{summary(reason)} in #{mfa(m, f, a)}"
  def summary({reason, {m, f, a}}) when is_list(a), do: "#{summary(reason)} in #{mfa(m, f, a)}"
  def summary({kind, reason}) when is_atom(kind), do: "#{inspect(kind)}, #{summary(reason)}"
  def summary(_reason), do: "a reason the MC does not know"

  defp mfa(m, f, a), do: Exception.format_mfa(m, f, if(is_list(a), do: length(a), else: a))

  defp text(said),
    do:
      said
      |> Stderr.sanitize()
      |> UserFacingErrors.sanitize_failure()
      |> String.replace(~r/\s*\n\s*/, " / ")

  # A program a signal ended exits with 128 plus the signal's number, as shells report it.
  @signals %{
    1 => "SIGHUP",
    2 => "SIGINT",
    3 => "SIGQUIT",
    4 => "SIGILL",
    6 => "SIGABRT",
    8 => "SIGFPE",
    9 => "SIGKILL",
    11 => "SIGSEGV",
    13 => "SIGPIPE",
    14 => "SIGALRM",
    15 => "SIGTERM"
  }

  # A program the MC keeps leaves no status when it, or what was to start it, went before
  # it could be told.
  defp exit_text(nil), do: "ended without an exit status"

  defp exit_text(status) when status > 128 and status < 160,
    do: "was terminated by #{Map.get(@signals, status - 128, "signal #{status - 128}")}"

  defp exit_text(status), do: "exited with code #{status}"
end

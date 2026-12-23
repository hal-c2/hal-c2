defmodule HalC2.ProviderEnding do
  @moduledoc """
  How a provider's process ended: in words for the user, on the turn it cut short
  (`failure/2`, `exited/2`), and on one line for the MC's log (`log/4`). Neither shows a
  term it does not know, which could hold a prompt, an environment or a launch's
  arguments; what the program said on stderr is shown as `HalC2.Acp.Stderr` leaves it.

  Two shapes of ending come here: a `HalC2.Claude.Session`'s exit reason, and the end a
  `HalC2.JsonRpc.Connection` names, as its exit reason or as the error its open calls
  failed with.
  """

  require Logger

  alias HalC2.Acp.Stderr
  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.Subprocess.Priority

  @retry "Retry the turn; if it keeps failing, check the provider and server logs."

  @doc """
  What the user is told of a turn whose session with `name` ended for `reason`. A code
  review runs again on words that read as a dropped connection or a timeout (the
  code-review plugin's `transient?/1`), so none of these sentences use them; what the
  program itself said may, and `own_words/1` leaves it out.
  """
  @spec failure(String.t(), term) :: String.t()
  # The spawner could not exec the CLI: where to fix it.
  def failure(name, {:shutdown, :cannot_start}),
    do: "#{name} could not start: #{Priority.binary_hint(name)}"

  def failure(name, {:shutdown, {:write, _reason}}),
    do: "#{name} stopped taking input before the turn ended. #{@retry}"

  def failure(name, {:shutdown, :mcp_servers_unanswered}),
    do: "#{name} never confirmed the MCP servers it was given, so the turn did not run. #{@retry}"

  # Ended from outside, with no more to say.
  def failure(_name, reason) when reason in [:normal, :shutdown, :killed],
    do: UserFacingErrors.turn_failure(:event_stream)

  # A program that ended on its own, or the session's own crash, whose reason is for the log.
  def failure(name, reason) do
    exited(name, reason) ||
      "The MC's session with #{name} stopped on an internal error. " <>
        "Retry the turn; if it keeps failing, check the server logs."
  end

  @doc """
  The failure of a turn whose program ended on its own: how it ended, then what it said on
  stderr, its only account of why, or with nothing said what to do next. An out-of-memory
  kill has its own words. nil for any other ending, which the caller words.
  """
  @spec exited(String.t(), term) :: String.t() | nil
  def exited(name, {:shutdown, reason}), do: exited(name, reason)
  def exited(name, {:ended, error}), do: exited(name, error)

  # The kernel ended the program's scope for using too much memory.
  def exited(_name, :oom_killed), do: UserFacingErrors.turn_failure(:oom_killed)
  def exited(name, %{"ended" => true, "oom" => true}), do: exited(name, :oom_killed)

  def exited(name, %{"ended" => true, "exitCode" => status} = error) when is_integer(status),
    do: exited(name, {:exited, status, error["stderr"]})

  def exited(name, {:exited, status, stderr}) do
    ended = "#{name} #{exit_text(status)}"

    # The end of what it said is kept, in the room a failure has left beside `ended`.
    case Stderr.sanitize(stderr, Stderr.max() - String.length(ended) - 2) do
      "" -> "#{ended}. #{@retry}"
      said -> "#{ended}: #{said}"
    end
  end

  def exited(_name, _reason), do: nil

  # The exit, up to what the program said after it: these sentences' or the connection's
  # ("ACP process exited with code 1\n...").
  @exit ~r/\A[^\n:]*?\b(?:exited with code \d+|was terminated by (?:SIG[A-Z]+|signal \d+)|ended without an exit status)(?=[:.\n]|\z)/

  @doc """
  `failure` without what a program that exited printed, for a caller that decides by its
  words: a program's last words may name a rate limit or a timeout, and the exit is final
  all the same. Any other failure is returned whole.
  """
  @spec own_words(String.t()) :: String.t()
  def own_words(failure) do
    case Regex.run(@exit, failure) do
      [ended] -> ended
      nil -> failure
    end
  end

  @doc """
  Logs that the session of `driver` on the thread ended for `reason` without the MC asking:
  a warning when it took a turn with it, whose failure points at the server's log. An MC
  that is stopping ends its sessions itself, and logs none.
  """
  @spec log(String.t(), String.t(), boolean, term) :: :ok
  def log(driver, thread_id, in_turn?, reason) do
    {level, during} = if in_turn?, do: {:warning, "its turn"}, else: {:info, "no turn"}

    if HalC2.Orchestration.Recovery.stopping?(),
      do: :ok,
      else:
        Logger.log(
          level,
          "#{driver} #{thread_id}: the session ended during #{during}: #{summary(reason)}"
        )
  end

  @doc "`reason` on one line for the log: its kind and where it struck, never an unknown term."
  @spec summary(term) :: String.t()
  def summary({:shutdown, reason}), do: summary(reason)
  def summary({:ended, %{"ended" => true} = error}), do: summary(error)
  def summary(%{"ended" => true, "oom" => true}), do: summary(:oom_killed)

  def summary(%{"ended" => true, "exitCode" => status} = error) when is_integer(status),
    do: summary({:exited, status, error["stderr"]})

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

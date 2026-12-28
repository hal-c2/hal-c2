defmodule HalC2.ProviderEnding do
  @moduledoc """
  How a provider's process ended: in words for the user, on the turn it cut short
  (`failure/2`, `exited/2`), and on one line for the MC's log (`log/4`). Neither shows a
  term it does not know, which could hold a prompt, an environment or a launch's
  arguments; what the program said on stderr is shown as `HalC2.Acp.Stderr` leaves it.

  `words/1` is for what kept a program from starting, or a call to one from its answer:
  the reason that follows "Claude could not start:".

  Two shapes of ending come here: a `HalC2.Claude.Session`'s exit reason, and the end a
  `HalC2.JsonRpc.Connection` names, as its exit reason or as the error its open calls
  failed with.
  """

  require Logger

  alias HalC2.Acp.Stderr
  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.Subprocess.Priority

  @retry "Retry the turn; if it keeps failing, check the provider and server logs."
  @logs "Check the MC's logs for details."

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

  def exited(name, %{"ended" => true, "tooLarge" => true}),
    do: "#{name} sent a message too large to read."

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

  @doc """
  The failure of a turn whose agent, with `name`, ended while the MC opened its session
  (`error` marked `"opening"`): how, and where the rest is, in the MC's logs (upstream
  #28419). nil for anything else, which the caller words. What it printed is not in it.
  """
  @spec opening(String.t(), term) :: String.t() | nil
  def opening(name, %{"opening" => true, "ended" => true} = error) do
    cond do
      error["oom"] || error["tooLarge"] ->
        exited(name, error)

      how = opening_how(error["exitCode"]) ->
        "#{name} ended while opening its session, #{how}. #{@logs}"

      true ->
        "#{name} ended while opening its session. #{@logs}"
    end
  end

  def opening(_name, _reason), do: nil

  defp opening_how(status) when not is_integer(status), do: nil

  defp opening_how(status) do
    case signal(status) do
      nil -> "with exit code #{status}"
      "SIG" <> _ = name -> ~s(by the signal "#{name}")
      unnamed -> "by #{unnamed}"
    end
  end

  @doc """
  `reason`, an error of starting a provider's program or of a call to it, as the words
  after "could not start:" say it. What the provider or the MC already said in words
  stays as it is, with what a dead program printed. A reason nobody has words for is
  logged as `summary/1` has it, and the user sent to that log.
  """
  @spec words(term) :: String.t()
  def words(reason) when is_binary(reason), do: reason

  def words(%{"message" => message} = error) when is_binary(message),
    do: Stderr.last_words(message, error)

  def words({wrapper, reason}) when wrapper in [:error, :shutdown, :durable, :ended],
    do: words(reason)

  def words(:no_start_time),
    do: "the MC could not read when its program started, so it stopped the program"

  def words({:untracked, reason}),
    do:
      "the MC runs only programs it could stop after a crash of its own, " <>
        "and #{untracked(reason)}"

  def words({:spawn_failed, message}) when is_binary(message),
    do: "its program could not be run: #{message}"

  def words(:program_gone), do: "its program had already ended"
  def words(:timeout), do: "it did not answer in time"

  def words(reason) when reason in [:closed, :noproc, :normal, :shutdown, :killed],
    do: "it stopped"

  # `:httpc` could not connect to a provider's own server.
  def words({:failed_connect, details} = reason) when is_list(details) do
    case List.keyfind(details, :inet, 0) do
      {:inet, _options, cause} when is_atom(cause) ->
        "it could not be reached: #{system_error(cause) || cause}"

      _ ->
        unexplained(reason)
    end
  end

  # An exit of a call to a process: what it was called with is for no one to read.
  def words({reason, {m, f, a}}) when is_atom(m) and is_atom(f) and is_list(a),
    do: words(reason)

  # What a command of the MC's own said as it failed.
  def words({said, status} = reason) when is_binary(said) and is_integer(status) do
    case Stderr.sanitize(said) do
      "" -> unexplained(reason)
      said -> said
    end
  end

  def words(reason) do
    exited("its program", reason) || system_error(reason) || unexplained(reason)
  end

  defp untracked(:no_start_time), do: "it could not read when a program starts"

  defp untracked(:scopes_unreaped),
    do: "agents from before are still running that it could not stop. Try again in a moment"

  defp untracked(:scope_unmarked),
    do: "an agent from before is still running that it could not stop. Restart the MC"

  defp untracked(:no_records_dir),
    do: "it could not make the folder it keeps their records in. Check the server logs"

  defp untracked(reason),
    do:
      "it could not record this one" <>
        if(error = system_error(reason), do: ": #{error}", else: ". Check the server logs")

  # With its code, which is what people search for: "permission denied (EACCES)".
  defp system_error(reason) when is_atom(reason) do
    case to_string(:file.format_error(reason)) do
      "unknown POSIX error" <> _ -> nil
      text -> "#{text} (#{reason |> to_string() |> String.upcase()})"
    end
  end

  defp system_error(_reason), do: nil

  defp unexplained(reason) do
    Logger.warning("a provider failed for a reason with no words of its own: #{summary(reason)}")
    "the MC met an internal error. Check the server logs"
  end

  # The exit, up to what the program said after it: these sentences' or the connection's
  # ("ACP process exited with code 1\n...").
  @exit ~r/\A[^\n:]*?\b(?:exited with code \d+|was terminated by (?:SIG[A-Z]+|signal \d+)|ended without an exit status|ended while opening its session(?:, (?:with exit code \d+|by the signal "SIG[A-Z]+"|by signal \d+))?)(?=[:.\n]|\z)/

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
  `reason` without what the program that ended printed (`HalC2.JsonRpc.Connection`'s
  `"stderr"`), for the log of a provider whose output may hold prompts and credentials.
  """
  @spec unprinted(term) :: term
  def unprinted(%{"stderr" => _} = error), do: Map.delete(error, "stderr")
  def unprinted({:exited, status, _stderr}), do: {:exited, status, ""}
  def unprinted({kind, reason}), do: {kind, unprinted(reason)}
  def unprinted(reason), do: reason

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

  defp exit_text(status) do
    if signal = signal(status),
      do: "was terminated by #{signal}",
      else: "exited with code #{status}"
  end

  defp signal(status) when status > 128 and status < 160,
    do: Map.get(@signals, status - 128, "signal #{status - 128}")

  defp signal(_status), do: nil
end

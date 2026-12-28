defmodule HalC2.ProviderEndingTest do
  # What the end of a provider's process tells the user and the log (hal-c2/hal-c2#3631,
  # hal-c2/hal-c2#3706): the reason, and nothing an unknown one may hold.
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.ProviderEnding

  @generic UserFacingErrors.turn_failure(:event_stream)
  @oom UserFacingErrors.turn_failure(:oom_killed)
  @retry "Retry the turn; if it keeps failing, check the provider and server logs."

  # Every way `HalC2.Claude.Session` ends by itself.
  @ends [
    {{:shutdown, {:exited, 0, ""}}, "Claude exited with code 0. #{@retry}", "exited with code 0"},
    {{:shutdown, {:exited, nil, ""}}, "Claude ended without an exit status. #{@retry}",
     "ended without an exit status"},
    {{:shutdown, {:exited, nil, "No user bus"}},
     "Claude ended without an exit status: No user bus",
     "ended without an exit status: No user bus"},
    {{:shutdown, {:exited, 134, ""}}, "Claude was terminated by SIGABRT. #{@retry}",
     "was terminated by SIGABRT"},
    {{:shutdown, {:write, :epipe}},
     "Claude stopped taking input before the turn ended. #{@retry}", ":write, :epipe"},
    {{:shutdown, :mcp_servers_unanswered},
     "Claude never confirmed the MCP servers it was given, so the turn did not run. #{@retry}",
     ":mcp_servers_unanswered"}
  ]

  test "each way a Claude session ends by itself has words of its own" do
    for {reason, failure, summary} <- @ends do
      assert ProviderEnding.failure("Claude", reason) == failure
      assert ProviderEnding.summary(reason) == summary
    end
  end

  # The code-review plugin runs a review again on words like these.
  test "no ending reads as a dropped connection or a timeout" do
    for {reason, _, _} <- @ends do
      failure = ProviderEnding.failure("Claude", reason)
      refute HalC2.PullRequests.transient?(failure)
      refute failure =~ ~r/connection|socket|EPIPE|ECONNRESET/i
    end
  end

  test "a session killed from outside keeps the general failure" do
    assert ProviderEnding.failure("Claude", :killed) == @generic
    assert ProviderEnding.summary(:killed) == ":killed"
  end

  # What follows "Claude could not start:", for each reason a start is refused with.
  @refusals [
    {"the provider's session is busy", "the provider's session is busy"},
    {%{"message" => "no such model", "code" => -32_602}, "no such model"},
    {:no_start_time, "the MC could not read when its program started, so it stopped the program"},
    {{:durable, :no_start_time},
     "the MC could not read when its program started, so it stopped the program"},
    {{:untracked, :no_start_time},
     "the MC runs only programs it could stop after a crash of its own, and it could not " <>
       "read when a program starts"},
    {{:untracked, :scopes_unreaped},
     "the MC runs only programs it could stop after a crash of its own, and agents from " <>
       "before are still running that it could not stop. Try again in a moment"},
    {{:untracked, :scope_unmarked},
     "the MC runs only programs it could stop after a crash of its own, and an agent from " <>
       "before is still running that it could not stop. Restart the MC"},
    {{:untracked, :no_records_dir},
     "the MC runs only programs it could stop after a crash of its own, and it could not " <>
       "make the folder it keeps their records in. Check the server logs"},
    {{:untracked, :enospc},
     "the MC runs only programs it could stop after a crash of its own, and it could not " <>
       "record this one: no space left on device (ENOSPC)"},
    {{:untracked, :not_started},
     "the MC runs only programs it could stop after a crash of its own, and it could not " <>
       "record this one. Check the server logs"},
    {{:spawn_failed, "too many open files"}, "its program could not be run: too many open files"},
    {{:shutdown, {:exited, 1, "no config"}}, "its program exited with code 1: no config"},
    {:closed, "it stopped"},
    {{:noproc, {GenServer, :call, [self: "secret"]}}, "it stopped"},
    {{:timeout, {GenServer, :call, ["secret", 5_000]}}, "it did not answer in time"},
    {{:failed_connect, [{:to_address, {~c"127.0.0.1", 1}}, {:inet, [:inet], :econnrefused}]},
     "it could not be reached: connection refused (ECONNREFUSED)"},
    {:enoent, "no such file or directory (ENOENT)"},
    {:epipe, "broken pipe (EPIPE)"}
  ]

  test "each reason a provider could not start with has words" do
    for {reason, words} <- @refusals, do: assert(ProviderEnding.words(reason) == words)
  end

  test "a reason nobody has words for is in the log, and its terms in neither" do
    for reason <- [
          :some_new_atom,
          {:some_new_atom, %{env: "secret"}},
          %{"env" => "secret"},
          {:badarg, [{File, :read, ["secret"], []}]}
        ] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ProviderEnding.words(reason) ==
                   "the MC met an internal error. Check the server logs"
        end)

      assert log =~ ProviderEnding.summary(reason)
      refute log =~ "secret"
    end
  end

  test "no provider's start is refused with a bare atom" do
    for label <- ["Claude", "Codex", "Cursor", "Muse Code"],
        reason <- [:no_start_time, {:untracked, :no_start_time}, {:durable, :no_start_time}] do
      failure = HalC2.Orchestration.TurnWriter.start_failure(label, reason)
      assert failure == "#{label} could not start: #{ProviderEnding.words(reason)}"
      refute failure =~ "no_start_time"
    end
  end

  # The end `HalC2.JsonRpc.Connection` names, as `error` and as its exit reason.
  defp ended(status, stderr \\ nil) do
    error = %{
      "message" => "Peer process exited with code #{status}",
      "exitCode" => status,
      "ended" => true
    }

    error = if stderr, do: Map.put(error, "stderr", stderr), else: error
    [error, {:shutdown, {:ended, error}}]
  end

  test "a connection's end says the same from its exit and from the call it failed" do
    for {ends, says} <- [
          {ended(0), "exited with code 0"},
          {ended(3), "exited with code 3"},
          {ended(137), "was terminated by SIGKILL"},
          {ended(159), "was terminated by signal 31"},
          {ended(255), "exited with code 255"}
        ],
        reason <- ends do
      assert ProviderEnding.exited("Muse Code", reason) == "Muse Code #{says}. #{@retry}"
      assert ProviderEnding.failure("Muse Code", reason) == "Muse Code #{says}. #{@retry}"
      assert ProviderEnding.summary(reason) == says
    end

    for reason <- ended(1, "no config\nsee --help") do
      assert ProviderEnding.exited("Pi", reason) == "Pi exited with code 1: no config\nsee --help"
      assert ProviderEnding.summary(reason) == "exited with code 1: no config / see --help"
    end
  end

  test "an out-of-memory kill keeps its own words" do
    error = %{"message" => "killed", "exitCode" => 137, "ended" => true, "oom" => true}

    for reason <- [error, {:shutdown, {:ended, error}}, {:shutdown, :oom_killed}] do
      assert ProviderEnding.exited("Codex", reason) == @oom
      assert ProviderEnding.summary(reason) == ":oom_killed"
    end
  end

  test "a message too large to read says so, and asks for no retry" do
    error = %{"message" => "Peer sent a message too large", "tooLarge" => true, "ended" => true}

    for reason <- [error, {:shutdown, {:ended, error}}] do
      assert ProviderEnding.exited("Codex", reason) == "Codex sent a message too large to read."
      assert ProviderEnding.summary(reason) == error["message"]
    end
  end

  test "an ending that is not the program's exit is left to its provider's words" do
    for reason <- [
          :normal,
          :shutdown,
          :killed,
          :closed,
          {:shutdown, {:write_failed, %{"message" => "Pi stopped taking input."}}},
          {:shutdown, {:ended, %{"message" => "Pi input stream ended.", "ended" => true}}},
          %{"message" => "refused", "exitCode" => 1}
        ],
        do: assert(ProviderEnding.exited("Pi", reason) == nil)

    input = %{"message" => "Pi input stream ended.", "ended" => true}
    assert ProviderEnding.summary({:shutdown, {:ended, input}}) == "Pi input stream ended."
  end

  test "a crash names its error and place, never what it held" do
    state = %{env: [{"API_KEY", "hunter2"}], argv: ["claude", "--mcp-config", "hunter2"]}

    for {reason, summary} <- [
          {{%KeyError{key: :gone, term: state}, [{HalC2.Claude.Session, :handle_info, 2, []}]},
           "KeyError in HalC2.Claude.Session.handle_info/2"},
          {{:function_clause, [{HalC2.Claude.Session, :init, [state], []}]},
           ":function_clause in HalC2.Claude.Session.init/1"},
          {{{:badmatch, state}, [{HalC2.Claude.Session, :init, 1, []}]},
           ":badmatch, a reason the MC does not know in HalC2.Claude.Session.init/1"},
          {{:timeout, {GenServer, :call, [self(), state, 5_000]}},
           ":timeout in GenServer.call/3"},
          {{:durable, {state, 1}}, ":durable, a reason the MC does not know"},
          {state, "a reason the MC does not know"}
        ] do
      assert ProviderEnding.summary(reason) == summary
      failure = ProviderEnding.failure("Claude", reason)
      assert failure =~ "stopped on an internal error"
      refute failure =~ "hunter2"
    end
  end

  test "secrets in a program's stderr reach neither the user nor the log" do
    said = "bad key sk-ant-api03-AbC_dEf123\nAuthorization: Bearer abcdef1234567890"

    for reason <- [{:shutdown, {:exited, 1, said}} | ended(1, said)] do
      for text <- [ProviderEnding.failure("Grok", reason), ProviderEnding.summary(reason)] do
        assert text =~ "exited with code 1: bad key [redacted]"
        refute text =~ "AbC_dEf123"
        refute text =~ "abcdef1234567890"
      end

      refute ProviderEnding.summary(reason) =~ "\n"
    end
  end

  test "a program's stderr reaches no one with its escape sequences, and hides no secret in them" do
    said =
      "\e[31mbad key sk-ant-\e[1mapi03-AbC_dEf123\e[0m\r\n" <>
        "\e]0;a title\a\e]8;;http://x\e\\a link\e]8;;\e\\ \u202Eback\u202C\0\b"

    for reason <- ended(1, said) do
      assert ProviderEnding.exited("Codex", reason) ==
               "Codex exited with code 1: bad key [redacted]\na link back"

      assert ProviderEnding.summary(reason) ==
               "exited with code 1: bad key [redacted] / a link back"
    end
  end

  test "a failure keeps the end of a long stderr, in the length a thread keeps" do
    said = String.duplicate("noise ", 2_000) <> "the last word"

    for reason <- ended(1, said) do
      failure = ProviderEnding.exited("Antigravity", reason)
      assert String.starts_with?(failure, "Antigravity exited with code 1: ")
      assert String.ends_with?(failure, "the last word")
      assert String.length(failure) <= 4_096
      assert UserFacingErrors.sanitize_failure(failure) == failure
    end
  end

  # Upstream #28419.
  test "an agent that ended while its session opened says how, and where to look" do
    logs = "Check the MC's logs for details."

    for {error, how} <- [
          {%{"exitCode" => 3}, "Acme ended while opening its session, with exit code 3. #{logs}"},
          {%{"exitCode" => 137},
           ~s(Acme ended while opening its session, by the signal "SIGKILL". #{logs})},
          {%{"exitCode" => 159}, "Acme ended while opening its session, by signal 31. #{logs}"},
          {%{}, "Acme ended while opening its session. #{logs}"},
          {%{"oom" => true, "exitCode" => 137}, UserFacingErrors.turn_failure(:oom_killed)}
        ] do
      error = Map.merge(%{"ended" => true, "message" => "ACP process exited"}, error)
      assert ProviderEnding.opening("Acme", Map.put(error, "opening", true)) == how
      # Ended at any other time, it has the words of that.
      assert ProviderEnding.opening("Acme", error) == nil
      assert ProviderEnding.own_words(how <> "\nrate limit") =~ how |> String.split(". ") |> hd()

      unless error["oom"],
        do: refute(ProviderEnding.own_words(how <> "\nrate limit") =~ "rate limit")
    end

    assert ProviderEnding.opening("Acme", :closed) == nil
  end

  test "a reason for the log keeps how the program ended and none of what it printed" do
    said = "sk-live-4242 was refused"
    error = %{"ended" => true, "message" => "Pi exited", "stderr" => said}

    for reason <- [error, {:exited, 1, said}, {:exited, {:exited, 1, said}}, {:error, error}] do
      logged = ProviderEnding.unprinted(reason)
      refute inspect(logged) =~ said
      assert inspect(logged) =~ "exited"
    end

    assert ProviderEnding.unprinted(:closed) == :closed
  end

  test "an exit's own words leave out what the program said" do
    for {failure, words} <- [
          {"Codex exited with code 1: 429 rate limit", "Codex exited with code 1"},
          {"Muse Code was terminated by SIGKILL: timed out",
           "Muse Code was terminated by SIGKILL"},
          {"Pi was terminated by signal 31. #{@retry}", "Pi was terminated by signal 31"},
          {"Claude ended without an exit status: rate limit",
           "Claude ended without an exit status"},
          {"ACP process exited with code 2\nrate limit", "ACP process exited with code 2"},
          # Not an exit: these words are the provider's own account.
          {"Usage limit reached: the tool exited with code 1",
           "Usage limit reached: the tool exited with code 1"},
          {"Rate limited\nCodex exited with code 1", "Rate limited\nCodex exited with code 1"},
          {"", ""}
        ],
        do: assert(ProviderEnding.own_words(failure) == words)
  end
end

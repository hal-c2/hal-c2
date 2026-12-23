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

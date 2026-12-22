defmodule HalC2.ClaudeEndingTest do
  # What a Claude session's end tells the user and the log (hal-c2/hal-c2#3631): the
  # reason, and nothing an unknown one may hold.
  use ExUnit.Case, async: true

  alias HalC2.Claude.Ending
  alias HalC2.Orchestration.UserFacingErrors

  @generic UserFacingErrors.turn_failure(:event_stream)

  # Every way `HalC2.Claude.Session` ends by itself.
  @ends [
    {{:shutdown, {:exited, 0, ""}}, "Claude exited with code 0.", "exited with code 0"},
    {{:shutdown, {:exited, nil, ""}}, "Claude ended without an exit status.",
     "ended without an exit status"},
    {{:shutdown, {:exited, nil, "No user bus"}},
     "Claude ended without an exit status: No user bus",
     "ended without an exit status: No user bus"},
    {{:shutdown, {:exited, 134, ""}}, "Claude was terminated by SIGABRT.",
     "was terminated by SIGABRT"},
    {{:shutdown, {:write, :epipe}}, "Claude stopped taking input", ":write, :epipe"},
    {{:shutdown, :mcp_servers_unanswered}, "Claude never confirmed the MCP servers",
     ":mcp_servers_unanswered"}
  ]

  test "each way a session ends by itself has words of its own" do
    for {reason, failure, summary} <- @ends do
      assert String.starts_with?(Ending.failure(reason), failure)
      assert Ending.summary(reason) == summary
    end
  end

  # The code-review plugin runs a review again on words like these.
  test "no ending reads as a dropped connection or a timeout" do
    for {reason, _, _} <- @ends do
      refute HalC2.PullRequests.transient?(Ending.failure(reason))
      refute Ending.failure(reason) =~ ~r/connection|socket|EPIPE|ECONNRESET/i
    end
  end

  test "a session killed from outside keeps the general failure" do
    assert Ending.failure(:killed) == @generic
    assert Ending.summary(:killed) == ":killed"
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
      assert Ending.summary(reason) == summary
      assert Ending.failure(reason) =~ "stopped on an internal error"
      refute Ending.failure(reason) =~ "hunter2"
    end
  end

  test "secrets in Claude's stderr reach neither the user nor the log" do
    said = "bad key sk-ant-api03-AbC_dEf123\nAuthorization: Bearer abcdef1234567890"
    reason = {:shutdown, {:exited, 1, said}}

    for text <- [Ending.failure(reason), Ending.summary(reason)] do
      assert text =~ "exited with code 1: bad key [redacted]"
      refute text =~ "AbC_dEf123"
      refute text =~ "abcdef1234567890"
    end

    refute Ending.summary(reason) =~ "\n"
  end
end

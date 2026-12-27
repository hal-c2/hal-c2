defmodule HalC2.CodexAllowancesTest do
  # Upstream #19635: "Always allow this session" on Codex allows the kind of request, not only
  # the one command. `prop/hal_c2/codex_allowances_prop_test.exs` holds the model of a session.
  use ExUnit.Case, async: true

  alias HalC2.Codex.{Allowances, ThreadRuntime}

  @command "item/commandExecution/requestApproval"
  @file_change "item/fileChange/requestApproval"
  @supervised "approval-required"

  defp allowing(params \\ %{"threadId" => "t"}) do
    Allowances.new(@supervised)
    |> Allowances.asked("r1", Allowances.kind(@command, params))
    |> Allowances.answered("r1", "acceptForSession", @supervised)
  end

  defp allowed?(allowances, method, params \\ %{"threadId" => "t"}),
    do: Allowances.allowed?(allowances, Allowances.kind(method, params))

  test "an always-allowed command allows commands, and no file change" do
    assert allowed?(allowing(), @command)
    refute allowed?(allowing(), @file_change)
    # An older Codex names its thread otherwise.
    assert allowed?(allowing(), "execCommandApproval", %{"conversationId" => "t"})
  end

  test "a subagent's thread asks for itself" do
    refute allowed?(allowing(), @command, %{"threadId" => "child"})
  end

  test "a request for more than its command always asks, and its answer allows nothing" do
    for wider <- ~w(networkApprovalContext additionalPermissions grantRoot) do
      params = %{"threadId" => "t", wider => %{"host" => "example.test"}}
      refute allowed?(allowing(), @command, params)
      refute allowed?(allowing(params), @command)
    end

    refute allowed?(allowing(), "item/permissions/requestApproval")
  end

  test "allowing one command, or an approval of an earlier turn, allows nothing" do
    asked =
      Allowances.asked(Allowances.new(@supervised), "r1", {"t", "command"})

    once = Allowances.answered(asked, "r1", "accept", @supervised)
    refute allowed?(once, @command)
    # Answered already.
    refute allowed?(Allowances.answered(once, "r1", "acceptAlways", @supervised), @command)

    late = asked |> Allowances.turn(@supervised)
    refute allowed?(Allowances.answered(late, "r1", "acceptAlways", @supervised), @command)

    moved = Allowances.answered(asked, "r1", "acceptAlways", "full-access")
    refute allowed?(moved, @command)
  end

  test "a turn in the same mode keeps the allowance, one in another mode ends it" do
    assert allowing() |> Allowances.turn(@supervised) |> allowed?(@command)

    refute allowing()
           |> Allowances.turn("auto-accept-edits")
           |> Allowances.turn(@supervised)
           |> allowed?(@command)
  end

  # Codex has 32 requests waiting on the user, the most it may have.
  test "an allowed command is accepted however many requests wait, another is refused" do
    state = %{
      turn: %{},
      interrupting: nil,
      conn: self(),
      requests: Map.new(1..32, &{"r#{&1}", &1}),
      allowances: allowing()
    }

    ask = fn id, method ->
      request = {:request, id, method, %{"threadId" => "t"}}
      assert {:noreply, ^state} = ThreadRuntime.handle_info({:json_rpc, self(), request}, state)
    end

    ask.(33, @command)
    assert_received {:"$gen_cast", {:respond, 33, {:ok, %{"decision" => "accept"}}}}
    ask.(34, @file_change)
    assert_received {:"$gen_cast", {:respond, 34, {:error, %{"code" => -32001}}}}
  end

  test "a runtime from before allowances were kept starts with none" do
    assert {:ok, %{allowances: allowances}} = ThreadRuntime.code_change(nil, %{turn: nil}, nil)
    assert allowances == Allowances.new()
  end
end

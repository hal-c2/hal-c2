defmodule HalC2.AcpClientPolicyTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.ClientPolicy

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {:ok, tmp} = HalC2.Paths.real(tmp)
    cwd = Path.join(tmp, "w")
    File.mkdir_p!(Path.join(cwd, "src"))
    File.mkdir_p!(Path.join(tmp, "beside"))
    %{tmp: tmp, cwd: cwd}
  end

  defp turn(cwd, mode, more \\ %{}),
    do: Map.merge(%{cwd: cwd, runtime_mode: mode, ids: %{run: "run-1"}}, more)

  defp write(path, cwd) do
    case ClientPolicy.resolve(path, cwd) do
      {:ok, real} -> {:write, real}
      :error -> {:write, nil}
    end
  end

  test "the mode decides what no approval covers", %{cwd: cwd, tmp: tmp} do
    inside = write("src/new/a.ts", cwd)
    outside = write(Path.join(tmp, "w-beside/a.ts"), cwd)

    for {mode, more, expected} <- [
          {"full-access", %{}, [:allow, :allow, :allow]},
          {"full-access", %{read_only: true}, [:deny, :deny, :deny]},
          {"full-access", %{interaction_mode: "plan"}, [:deny, :deny, :deny]},
          {"auto-accept-edits", %{}, [:allow, :deny, :deny]},
          {"approval-required", %{}, [:ask, :ask, :ask]}
        ] do
      decided =
        for op <- [inside, outside, :execute],
            do: ClientPolicy.decide(turn(cwd, mode, more), [], op)

      assert {mode, more, decided} == {mode, more, expected}
    end
  end

  test "an approval widens the mode for its kind, folder and scope", %{cwd: cwd, tmp: tmp} do
    ask = turn(cwd, "approval-required")
    next = %{ask | ids: %{run: "run-2"}}
    commands = ClientPolicy.grant([], ask, :execute, :turn)

    assert ClientPolicy.decide(ask, commands, :execute) == :allow
    assert ClientPolicy.decide(ask, commands, write("a.ts", cwd)) == :ask
    assert ClientPolicy.decide(next, commands, :execute) == :ask

    folder = ClientPolicy.grant([], ask, {:write, ["src"]}, :session)
    assert ClientPolicy.decide(next, folder, write("src/app/main.ts", cwd)) == :allow
    assert ClientPolicy.decide(next, folder, write("src-other/main.ts", cwd)) == :ask
    assert ClientPolicy.decide(next, folder, write("src/../docs.md", cwd)) == :ask
    assert ClientPolicy.decide(next, folder, :execute) == :ask

    any = ClientPolicy.grant([], ask, {:write, []}, :turn)
    assert ClientPolicy.decide(ask, any, write(Path.join(tmp, "beside/a"), cwd)) == :allow
    assert ClientPolicy.decide(ask, any, :execute) == :ask

    # Nothing the user approved reaches past a turn that only reads.
    plan = Map.put(ask, :interaction_mode, "plan")
    refute ClientPolicy.granted?(plan, any, {:write, ["a.ts"]})
    assert ClientPolicy.decide(plan, any, write("a.ts", cwd)) == :deny
  end

  test "a turn's approvals go once another turn's are added", %{cwd: cwd} do
    ask = turn(cwd, "approval-required")
    grants = ClientPolicy.grant([], ask, :execute, :turn)
    grants = ClientPolicy.grant(grants, %{ask | ids: %{run: "run-2"}}, {:write, []}, :session)
    assert grants == [{:session, :write, :any}]
  end

  test "a link leads where it points, and nowhere when that is gone", %{cwd: cwd, tmp: tmp} do
    File.ln_s!(Path.join(tmp, "beside"), Path.join(cwd, "out"))
    File.ln_s!(Path.join(tmp, "gone"), Path.join(cwd, "dangling"))
    edits = turn(cwd, "auto-accept-edits")

    assert ClientPolicy.resolve("out/new/a", cwd) == {:ok, Path.join(tmp, "beside/new/a")}
    assert ClientPolicy.decide(edits, [], write("out/new/a", cwd)) == :deny

    for path <- ["dangling", "dangling/a", "none/../a", "a\0b"] do
      assert {path, ClientPolicy.resolve(path, cwd)} == {path, :error}
      assert ClientPolicy.decide(edits, [], write(path, cwd)) == :deny
    end
  end

  test "an approval covers what its tool call names" do
    assert ClientPolicy.covers(%{"kind" => "execute"}) == :execute
    assert ClientPolicy.covers(%{"kind" => "read"}) == nil
    assert ClientPolicy.covers(%{"title" => "Something"}) == nil
    assert ClientPolicy.covers({"command", "ls"}) == :execute
    assert ClientPolicy.covers({"file-change", "/w/a"}) == {:write, ["/w/a"]}
    assert ClientPolicy.covers({"permission", "Memory"}) == nil
    assert ClientPolicy.covers(%{"kind" => "edit"}) == {:write, []}

    assert ClientPolicy.covers(%{
             "kind" => "edit",
             "locations" => [%{"path" => "/w/a"}],
             "content" => [%{"type" => "diff", "path" => "/w/b"}],
             "rawInput" => %{"file_path" => "/w/a"}
           }) == {:write, ["/w/a", "/w/b"]}
  end
end

defmodule HalC2.Acp.ProgressTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.Progress
  alias HalC2.Orchestration.CommandTail

  # Reports `{about, output}` one after another; which were shown, and the progress.
  defp reported(reports, kind \\ :tool) do
    Enum.map_reduce(reports, nil, fn {about, output}, progress ->
      Progress.report(progress, kind, about, output)
    end)
  end

  defp x(n), do: String.duplicate("x", n)

  test "the first output is shown, whenever it comes" do
    assert {[false, true], progress} = reported([{%{title: "Index"}, nil}, {%{}, "a"}])
    assert progress.output == "a"
    assert Progress.held(progress) == nil
  end

  test "a tool that starts with nothing printed has not shown its first output" do
    assert {[false, false, true, false], _} =
             reported([{%{}, ""}, {%{title: "Index"}, ""}, {%{}, "a"}, {%{}, "ab"}])
  end

  test "output that changes a little is held back until the tenth change" do
    {shown, progress} = reported(for n <- 1..12, do: {%{}, x(n)})
    assert shown == [true] ++ List.duplicate(false, 9) ++ [true, false]
    assert Progress.held(progress) == x(12)
  end

  test "256 new characters are shown at once, counted as characters" do
    assert {[true, false, true], _} = reported([{%{}, x(1)}, {%{}, x(256)}, {%{}, x(257)}])
    euros = &String.duplicate("€", &1)

    assert {[true, false, true], _} =
             reported([{%{}, euros.(1)}, {%{}, euros.(256)}, {%{}, euros.(257)}])
  end

  test "output that shrinks by as much is shown too" do
    assert {[true, false, true], _} = reported([{%{}, x(400)}, {%{}, x(399)}, {%{}, x(100)}])
  end

  test "a new title or status shows the output, also one held back before" do
    running = %{title: "Index", status: "in_progress"}
    assert {[true, true], _} = reported([{running, "a"}, {%{title: "Index lib"}, "ab"}])

    assert {[true, false, true], progress} =
             reported([{running, "a"}, {%{}, "ab"}, {%{status: "pending"}, nil}])

    assert Progress.held(progress) == nil
  end

  test "a report that says nothing new is not counted" do
    {shown, progress} = reported(List.duplicate({%{title: "Index"}, "a"}, 20))
    assert shown == [true] ++ List.duplicate(false, 19)
    assert Progress.held(progress) == nil
  end

  # Cut to its newest part, repetitive output looks the same as it grows.
  test "output past what the thread keeps still counts as new" do
    {shown, progress} = reported([{%{}, x(9_000)}, {%{}, x(9_001)}, {%{}, x(9_300)}])
    assert shown == [true, false, true]
    assert progress.output == "[Earlier output truncated]\n\n" <> x(8_000)
  end

  # What a full buffer keeps does not grow, however much more is printed.
  test "output that lost its start before it was reported is counted with what it lost" do
    printed = String.duplicate("0123456789", 200)

    {shown, _} =
      Enum.map_reduce([0, 100, 256, 300, 600], nil, fn cut, progress ->
        Progress.report(progress, :command, %{}, binary_part(printed, cut, 1_000), cut)
      end)

    assert shown == [true, false, true, false, true]
  end

  test "a command keeps what every provider's command does" do
    long = x(CommandTail.kept()) <> "end"
    assert Progress.tail(:command, "short") == "short"
    assert Progress.tail(:command, long) == CommandTail.cut(long, CommandTail.kept())
    assert String.ends_with?(Progress.tail(:command, long), "xend")
  end
end

defmodule HalC2.Claude.SubagentTranscriptTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.SubagentTranscript

  @moduletag :tmp_dir

  test "tells the first reply's model and effort", %{tmp_dir: dir} do
    write(dir, [
      line(%{"type" => "user", "message" => %{"role" => "user", "content" => "Go"}}),
      line(reply(%{"model" => "<synthetic>"}, %{})),
      line(reply(%{"model" => "claude-error"}, %{"isApiErrorMessage" => true})),
      line(reply(%{"model" => "claude-meta"}, %{"isMeta" => true})),
      "not json\n",
      line(reply(%{"model" => "claude-first"}, %{"effort" => "low"})),
      line(reply(%{"model" => "claude-second"}, %{"effort" => "high"}))
    ])

    assert {:ok, %{model: "claude-first", effort: "low"}} = read(dir)
  end

  test "names neither when the reply does not", %{tmp_dir: dir} do
    write(dir, [line(reply(%{"model" => ""}, %{"effort" => 3}))])
    assert {:ok, %{model: nil, effort: nil}} = read(dir)
  end

  test "has no reply while its line is being written", %{tmp_dir: dir} do
    write(dir, [String.trim_trailing(line(reply(%{"model" => "claude-first"}, %{})))])
    assert :unanswered = read(dir)
    write(dir, [])
    assert :unanswered = read(dir)
  end

  test "is an error when it cannot be read, or is not a file of Claude's", %{tmp_dir: dir} do
    assert :error = read(dir)

    secret = Path.join(dir, "secret")
    File.write!(secret, line(reply(%{"model" => "claude-first"}, %{})))
    path = write(dir, [])
    File.rm!(path)
    File.ln_s!(secret, path)
    assert :error = read(dir)

    assert :error = SubagentTranscript.read(dir, "session-1", "../../../secret")
    assert :error = SubagentTranscript.read(dir, nil, "task-1")
  end

  defp read(dir), do: SubagentTranscript.read(dir, "session-1", "task-1")

  defp write(dir, lines) do
    folder = Path.join([dir, "projects", "-work-shop", "session-1", "subagents"])
    File.mkdir_p!(folder)
    path = Path.join(folder, "agent-task-1.jsonl")
    File.write!(path, lines)
    path
  end

  defp reply(message, fields),
    do: Map.merge(%{"type" => "assistant", "message" => message}, fields)

  defp line(entry), do: JSON.encode!(entry) <> "\n"
end

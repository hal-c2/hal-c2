defmodule HalC2.Claude.FilePatch do
  @moduledoc """
  The diff of a change Claude's Edit or Write made. The result's text only says that the
  file changed; the change is in the structured result Claude Code sends beside it, as the
  hunks it placed (upstream T3 Code's `claudeFileChangePatch`, pingdotgg/t3code#26529).

  A subagent's results carry no hunks as a rule, and nor does NotebookEdit's: those calls
  have no diff.
  """

  alias HalC2.Orchestration.FileDiff

  @results ~w(tool_use_result toolUseResult)

  @doc """
  `message`, one of Claude's own or a line of a transcript, with the diff of the file change
  it reports on its result block as `"fileDiff"` (`FileDiff.fields/1`). The structured result
  is dropped then: it holds the whole file as it was. The message does not say which call it
  is about, so one with several results is left as it is.
  """
  @spec mark(map) :: map
  def mark(%{"message" => %{"content" => [_ | _] = content}} = message) do
    with %{"filePath" => path, "structuredPatch" => hunks} = result
         when is_binary(path) and is_list(hunks) <- Enum.find_value(@results, &message[&1]),
         [_one] <- Enum.filter(content, &result?/1) do
      diff = FileDiff.fields([part(path, hunks, result)])

      content =
        Enum.map(content, &if(diff && result?(&1), do: Map.put(&1, "fileDiff", diff), else: &1))

      message |> Map.drop(@results) |> put_in(["message", "content"], content)
    else
      _ -> message
    end
  end

  def mark(message), do: message

  defp result?(block), do: match?(%{"type" => "tool_result"}, block)

  # A new file has no hunks, only its text.
  defp part(path, [], %{"type" => "create", "content" => text}) when is_binary(text),
    do: FileDiff.change(path, nil, text)

  defp part(path, hunks, result), do: FileDiff.placed(path, hunks, result["type"] == "create")

  @doc """
  What the item of a file change keeps of its result (`FileDiff.ended/4`): its diff, and
  Claude's words, without the tags it puts around an error.
  """
  @spec ended(String.t(), String.t(), map) :: map
  def ended(status, text, result) do
    said = Regex.replace(~r/\A\s*<tool_use_error>(.*?)(?:<\/tool_use_error>)?\s*\z/s, text, "\\1")
    FileDiff.ended(status, said, if(status == "completed", do: result["fileDiff"]))
  end
end

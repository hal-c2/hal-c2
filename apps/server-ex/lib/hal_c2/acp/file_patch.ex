defmodule HalC2.Acp.FilePatch do
  @moduledoc """
  The diff of the files an ACP tool call changes, from the `{"type": "diff"}` blocks of its
  content (upstream T3 Code's pingdotgg/t3code#28631). A block holds either one file's text
  before and after, or a patch in git's format with the files it changes. A call may have
  several, each a file of its own.
  """

  alias HalC2.Orchestration.FileDiff

  @doc "The diff blocks of a call's content."
  @spec blocks(term) :: [map]
  def blocks(content) when is_list(content), do: Enum.filter(content, &diff?/1)
  def blocks(_content), do: []

  @doc "What a call's content says beside its diff blocks."
  @spec rest(term) :: term
  def rest(content) when is_list(content), do: Enum.reject(content, &diff?/1)
  def rest(content), do: content

  @doc "The fields of the change all `blocks` make together (`FileDiff.fields/1`)."
  @spec fields([map]) :: map | nil
  def fields(blocks), do: blocks |> Enum.map(&part/1) |> FileDiff.fields()

  defp diff?(block), do: match?(%{"type" => "diff"}, block)

  defp part(%{"patch" => %{"text" => text}} = block), do: FileDiff.patch(text, file(block))

  defp part(%{"path" => path, "newText" => new} = block) when is_binary(path),
    do: FileDiff.piece(path, block["oldText"], new)

  defp part(_block), do: nil

  # The one file of a patch that may hold only its hunks.
  defp file(%{"changes" => [%{"path" => path} = change]}) when is_binary(path) do
    %{
      path: path,
      old: if(is_binary(change["oldPath"]), do: change["oldPath"]),
      new: change["operation"] == "add",
      deleted: change["operation"] == "delete"
    }
  end

  defp file(_block), do: nil
end

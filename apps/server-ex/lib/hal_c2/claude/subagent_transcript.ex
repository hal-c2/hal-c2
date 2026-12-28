defmodule HalC2.Claude.SubagentTranscript do
  @moduledoc """
  What a subagent of Claude's ran on, which Claude Code reports nowhere but in the
  transcript it keeps of it:
  `<config folder>/projects/<project>/<session>/subagents/agent-<task>.jsonl`.
  """

  # A first reply follows the subagent's prompt closely; no more of a file is read.
  @most 512 * 1024
  @most_name 256
  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/

  @doc """
  The model and effort of the first reply of the subagent Claude knows as `task`, in session
  `session` under `config_dir`; either is nil when the reply does not name it.
  `:unanswered` when no reply is written yet, `:error` when there is no transcript to read.
  """
  @spec read(Path.t(), String.t() | nil, String.t() | nil) ::
          {:ok, %{model: String.t() | nil, effort: String.t() | nil}} | :unanswered | :error
  def read(config_dir, session, task) do
    with true <- named?(session) and named?(task),
         path when is_binary(path) <- file(Path.join(config_dir, "projects"), session, task),
         {:ok, text} <- head(path) do
      # The last line may still be on its way to disk, or cut by the bound.
      text |> String.split("\n") |> Enum.drop(-1) |> Enum.find_value(:unanswered, &reply/1)
    else
      _ -> :error
    end
  end

  defp named?(id), do: is_binary(id) and id =~ @id

  # Claude names the project's folder in a way of its own, so the session is looked for.
  defp file(projects, session, task) do
    with {:ok, folders} <- File.ls(projects) do
      folders
      |> Enum.map(&Path.join([projects, &1, session, "subagents", "agent-#{task}.jsonl"]))
      |> Enum.find(&match?({:ok, %{type: :regular}}, File.lstat(&1)))
    end
  end

  # Only the regular file `file/3` found, up to a bound.
  # sobelow_skip ["Traversal.FileModule"]
  defp head(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @most)) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      {:ok, :eof} -> {:ok, ""}
      _ -> :error
    end
  end

  defp reply(line) do
    case JSON.decode(line) do
      {:ok, %{"type" => "assistant", "message" => %{} = message} = entry} ->
        # What Claude Code writes in a reply's place, such as an API error, is no reply.
        if entry["isMeta"] != true and entry["isApiErrorMessage"] != true and
             message["model"] != "<synthetic>",
           do: {:ok, %{model: name(message["model"]), effort: name(entry["effort"])}}

      _ ->
        nil
    end
  end

  defp name(name) when is_binary(name) and name != "" and byte_size(name) <= @most_name, do: name
  defp name(_name), do: nil
end

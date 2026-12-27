defmodule HalC2.Acp.ClientPolicy do
  @moduledoc """
  What an ACP agent may have the MC do for it: write a file (`fs/write_text_file`) or run a
  command (`terminal/create`). The turn's mode decides, and what the user approved widens
  it: a grant names a kind of work, for a file change the files or folders it covers, and
  whether it ends with the turn.

  A path is compared once its links resolve, so a link cannot lead out of a folder that was
  allowed.
  """

  alias HalC2.Paths

  # The oldest is dropped past this many, and the user asked again.
  @grants 128

  @typedoc "What an approval covers: commands, or changes to these files, all of them for `[]`."
  @type covers :: :execute | {:write, [String.t()]}
  @typedoc "`{:turn, run}` or `:session`, the kind of work, and the real path it is under or `:any`."
  @type grant :: {:session | {:turn, String.t()}, :execute | :write, String.t() | :any}
  @type operation :: :execute | {:write, String.t() | nil}

  @doc """
  Whether the turn's agent runs in a sandbox. The MC is outside it: what it did for the
  agent would be a way out.
  """
  @spec contained?(map) :: boolean
  def contained?(turn) do
    Map.get(turn, :contain) != nil or Map.get(turn, :sandbox, false) or
      Map.get(turn, :review_sandbox, false)
  end

  @doc """
  Whether the turn lets its agent do `operation`, refuses it, or leaves it to the user. A
  file is given as `resolve/2` found it, nil when it could not.
  """
  @spec decide(map, [grant], operation) :: :allow | :ask | :deny
  def decide(turn, grants, operation) do
    cond do
      read_only?(turn) ->
        :deny

      turn.runtime_mode == "full-access" ->
        :allow

      Enum.any?(grants, &grants?(&1, turn, operation)) ->
        :allow

      turn.runtime_mode == "auto-accept-edits" ->
        if in_workspace?(turn, operation), do: :allow, else: :deny

      operation == {:write, nil} ->
        :deny

      true ->
        :ask
    end
  end

  @doc "Whether the user approved all of `covers` already, for this turn or the session."
  @spec granted?(map, [grant], covers) :: boolean
  def granted?(turn, grants, covers) do
    operations =
      case covers do
        :execute -> [:execute]
        {:write, []} -> [{:write, nil}]
        {:write, paths} -> Enum.map(paths, &{:write, resolved(&1, turn.cwd)})
      end

    not read_only?(turn) and
      Enum.all?(operations, fn operation -> Enum.any?(grants, &grants?(&1, turn, operation)) end)
  end

  @doc "The grants once the user approved `covers`, for the session or the turn alone."
  @spec grant([grant], map, covers, :turn | :session) :: [grant]
  def grant(grants, turn, covers, scope) do
    scope = if scope == :turn, do: {:turn, turn.ids.run}, else: :session

    new =
      case covers do
        :execute ->
          [{scope, :execute, :any}]

        {:write, []} ->
          [{scope, :write, :any}]

        {:write, paths} ->
          for path <- paths, {:ok, real} <- [resolve(path, turn.cwd)], do: {scope, :write, real}
      end

    # Another turn's are over.
    kept = Enum.filter(grants, fn {scope, _, _} -> scope in [:session, {:turn, turn.ids.run}] end)
    Enum.take(Enum.uniq(new ++ kept), @grants)
  end

  @doc """
  What an approval of the tool call covers, nil for a tool it does not say runs a command or
  changes files: approving that lets the agent do nothing through the client. A call asked
  about by its id alone is given as what the thread shows of it, `{kind, prompt}`.
  """
  @spec covers(map | {String.t(), String.t()}) :: covers | nil
  def covers({"command", _}), do: :execute
  def covers({"file-change", file}) when is_binary(file), do: {:write, [file]}
  def covers(%{"kind" => "execute"}), do: :execute

  def covers(%{"kind" => kind} = call) when kind in ["edit", "delete", "move"] do
    input = if is_map(call["rawInput"]), do: call["rawInput"], else: %{}
    named = Enum.map(~w(path filePath file_path), &input[&1])

    listed =
      for list <- [call["locations"], call["content"]],
          is_list(list),
          %{"path" => path} <- list,
          do: path

    {:write, Enum.uniq(for path <- listed ++ named, is_binary(path) and path != "", do: path)}
  end

  def covers(_call), do: nil

  @doc """
  The real path of a file that may not exist yet, `path` read against `cwd`: the links of
  what exists are followed, and the rest is kept. `:error` where a link leads nowhere, or
  the path goes back up from a folder that does not exist.
  """
  @spec resolve(String.t(), String.t()) :: {:ok, String.t()} | :error
  def resolve(path, cwd) do
    if String.contains?(path, <<0>>),
      do: :error,
      else: resolve_from(Path.join(cwd_of(path, cwd), path), [])
  end

  @doc "What the agent is told of an `operation` the turn does not let it do."
  @spec refusal(:ask | :deny, String.t(), String.t() | nil) :: map
  def refusal(decision, method, path \\ nil) do
    what = if path, do: "#{method} for '#{path}'", else: method

    message =
      if decision == :ask,
        do:
          "requires approval for #{what}. Request permission with session/request_permission before retrying.",
        else: "does not allow #{what}."

    %{"code" => -32603, "message" => "The active HAL-C2 runtime policy #{message}"}
  end

  defp cwd_of(path, cwd), do: if(Path.type(path) == :absolute, do: "/", else: cwd)

  defp resolve_from(path, missing) do
    case File.lstat(path) do
      {:ok, _} ->
        with {:ok, real} <- Paths.real(path),
             do: {:ok, Path.join([real | missing])},
             else: (_ -> :error)

      {:error, :enoent} when path != "/" ->
        case Path.basename(path) do
          ".." -> :error
          "." -> resolve_from(Path.dirname(path), missing)
          name -> resolve_from(Path.dirname(path), [name | missing])
        end

      _ ->
        :error
    end
  end

  defp resolved(path, cwd) do
    case resolve(path, cwd) do
      {:ok, real} -> real
      :error -> nil
    end
  end

  defp read_only?(turn),
    do: Map.get(turn, :interaction_mode) == "plan" or Map.get(turn, :read_only, false) == true

  defp in_workspace?(turn, {:write, real}) when is_binary(real) do
    case Paths.real(turn.cwd) do
      {:ok, root} -> under?(real, root)
      _ -> false
    end
  end

  defp in_workspace?(_turn, _operation), do: false

  defp grants?({{:turn, run}, _, _}, %{ids: %{run: now}}, _operation) when run != now, do: false
  defp grants?({_scope, :execute, _}, _turn, operation), do: operation == :execute
  defp grants?({_scope, :write, :any}, _turn, operation), do: match?({:write, _}, operation)

  defp grants?({_scope, :write, root}, _turn, {:write, real}) when is_binary(real),
    do: under?(real, root)

  defp grants?(_grant, _turn, _operation), do: false

  @doc false
  def under?(path, root),
    do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")
end

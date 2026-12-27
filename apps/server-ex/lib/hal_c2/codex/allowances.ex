defmodule HalC2.Codex.Allowances do
  @moduledoc """
  What the user answered "Always allow this session" for in a thread's Codex session.

  Codex remembers such an answer for the exact command or patch it was given for, so the
  next command would ask again. This remembers the kind of request instead (`kind/2`), for
  the native thread that asked: a subagent's thread asks for itself. The user gave it for
  one access mode, so a turn in another mode ends it (`turn/2`), and so does Codex
  opening the native thread anew (`new/1`), which forgets its own session approvals too.
  """

  @type kind :: {thread :: String.t() | nil, String.t()}

  # `mode`: the access mode of the latest turn. `kinds`: what is allowed. `asked`: the
  # turn's open approvals an answer can allow the kind of.
  @type t :: %{
          mode: String.t() | nil,
          kinds: [kind()],
          asked: %{optional(String.t()) => kind()}
        }

  @commands ["item/commandExecution/requestApproval", "execCommandApproval"]
  @file_changes ["item/fileChange/requestApproval", "applyPatchApproval"]

  # A request that carries one of these asks for more than its command or its patch: a
  # host to reach, a wider sandbox, a folder to write in from then on.
  @wider ~w(networkApprovalContext additionalPermissions grantRoot)

  @spec new(String.t() | nil) :: t()
  def new(mode \\ nil), do: %{mode: mode, kinds: [], asked: %{}}

  @doc "A turn starts in `mode`. An approval of an earlier turn answered from here on allows nothing."
  @spec turn(t(), String.t() | nil) :: t()
  def turn(%{mode: mode} = allowances, mode), do: %{allowances | asked: %{}}
  def turn(_allowances, mode), do: new(mode)

  @doc "The kind an approval request's answer can allow, or nil for one that always asks."
  @spec kind(String.t(), map()) :: kind() | nil
  def kind(method, params) do
    cond do
      Enum.any?(@wider, &(params[&1] != nil)) -> nil
      method in @commands -> {thread(params), "command"}
      method in @file_changes -> {thread(params), "file-change"}
      true -> nil
    end
  end

  defp thread(params), do: params["threadId"] || params["conversationId"]

  @spec allowed?(t(), kind() | nil) :: boolean()
  def allowed?(allowances, kind), do: kind != nil and kind in allowances.kinds

  @doc "The user is asked: approval `request_id` is open, for `kind`."
  @spec asked(t(), String.t(), kind() | nil) :: t()
  def asked(allowances, _request_id, nil), do: allowances
  def asked(allowances, request_id, kind), do: put_in(allowances.asked[request_id], kind)

  @doc """
  The user answered approval `request_id` with `decision` while the thread is in `mode`:
  one they moved to another mode since the turn started allows nothing from then on.
  """
  @spec answered(t(), String.t(), String.t(), String.t()) :: t()
  def answered(allowances, request_id, decision, mode) do
    case Map.pop(allowances.asked, request_id) do
      {kind, asked}
      when kind != nil and decision in ["acceptForSession", "acceptAlways"] and
             mode == allowances.mode ->
        %{allowances | asked: asked, kinds: Enum.uniq([kind | allowances.kinds])}

      {_kind, asked} ->
        %{allowances | asked: asked}
    end
  end
end

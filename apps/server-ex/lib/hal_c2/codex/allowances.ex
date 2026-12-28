defmodule HalC2.Codex.Allowances do
  @moduledoc """
  What the user answered "Always allow this session" for in a thread's Codex session.

  Codex could remember such an answer itself, but only for the exact command or patch, and
  in every access mode until its session ends. So it is told to accept once, and this
  remembers the kind of request instead (`kind/2`), for the native thread that asked: a
  subagent's thread asks for itself. The user gave it for one access mode, so any change of
  the thread's mode ends it (`forget/1`), and so does a turn in another mode (`turn/2`) and
  Codex opening the native thread anew (`new/1`), which forgets its own session approvals
  too. What is not plainly a request the user has allowed asks.
  """

  @type kind :: {thread :: String.t() | nil, String.t()}

  # `mode`: the access mode of the latest turn. `kinds`: what is allowed. `asked`: the
  # turn's open approvals an answer can allow the kind of.
  @type t :: %{
          mode: String.t() | nil,
          kinds: [kind()],
          asked: %{optional(String.t()) => kind()}
        }

  # What a request for a command or a patch, and no more, may carry, by method: the
  # `*Params.json` schemas in `codex-rs/app-server-protocol/schema/json` of openai/codex,
  # the same at `rust-v0.166.0` (the pinned version) and `rust-v0.180.0`, and the fields
  # only `codex app-server generate-json-schema --experimental` lists. Left out are those
  # that ask for more: a host to reach (`networkApprovalContext`,
  # `proposedNetworkPolicyAmendments`), a wider sandbox (`additionalPermissions`) and a
  # folder to write in from then on (`grantRoot`). A field Codex adds or renames is not
  # here either, so a request that carries it asks.
  @plain %{
    "item/commandExecution/requestApproval" =>
      {"command", ~w(approvalId availableDecisions command commandActions cwd environmentId
                     itemId kind proposedExecpolicyAmendment reason startedAtMs threadId turnId)},
    "item/fileChange/requestApproval" =>
      {"file-change", ~w(itemId reason startedAtMs threadId turnId)},
    "execCommandApproval" =>
      {"command", ~w(approvalId callId command conversationId cwd parsedCmd reason)},
    "applyPatchApproval" => {"file-change", ~w(callId conversationId fileChanges reason)}
  }

  @spec new(String.t() | nil) :: t()
  def new(mode \\ nil), do: %{mode: mode, kinds: [], asked: %{}}

  @doc "A turn starts in `mode`. An approval of an earlier turn answered from here on allows nothing."
  @spec turn(t(), String.t() | nil) :: t()
  def turn(%{mode: mode} = allowances, mode), do: %{allowances | asked: %{}}
  def turn(_allowances, mode), do: new(mode)

  @doc """
  Ends what the user allowed, and an approval open now allows nothing once answered: they
  set the thread's access mode, back to the turn's or to the same one included, or the
  runtime goes on from a saved state that may be older than that.
  """
  @spec forget(t()) :: t()
  def forget(allowances), do: %{allowances | kinds: [], asked: %{}}

  @doc "The kind an approval request's answer can allow, or nil for one that always asks."
  @spec kind(String.t(), map()) :: kind() | nil
  def kind(method, %{} = params) do
    with {kind, fields} <- @plain[method],
         [] <- for({field, value} <- params, value != nil, field not in fields, do: field),
         true <- runs_command?(params["kind"]) do
      {thread(params), kind}
    else
      _ -> nil
    end
  end

  def kind(_method, _params), do: nil

  # Codex also asks before it types into a terminal that already runs (`writeStdin`).
  defp runs_command?(kind), do: kind in [nil, "command"]

  defp thread(params), do: params["threadId"] || params["conversationId"]

  @spec allowed?(t(), kind() | nil) :: boolean()
  def allowed?(allowances, kind), do: kind != nil and kind in allowances.kinds

  @doc "The user is asked: approval `request_id` is open, for `kind`."
  @spec asked(t(), String.t(), kind() | nil) :: t()
  def asked(allowances, request_id, nil),
    do: %{allowances | asked: Map.delete(allowances.asked, request_id)}

  def asked(allowances, request_id, kind), do: put_in(allowances.asked[request_id], kind)

  @doc """
  Approval `request_id` was answered with `decision` while the thread is in `mode`: one
  moved to another mode since the turn started allows nothing from then on. Neither does
  an answer that is not the user's own (`by_user?`).
  """
  @spec answered(t(), String.t(), String.t(), String.t(), boolean()) :: t()
  def answered(allowances, request_id, decision, mode, by_user?) do
    {kind, asked} = Map.pop(allowances.asked, request_id)

    always? = by_user? and decision in ["acceptForSession", "acceptAlways"]

    if kind != nil and always? and mode == allowances.mode,
      do: %{allowances | asked: asked, kinds: Enum.uniq([kind | allowances.kinds])},
      else: %{allowances | asked: asked}
  end
end

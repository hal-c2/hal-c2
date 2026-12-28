defmodule HalC2.Orchestration.SecretRequests do
  @moduledoc """
  The cards an agent asks the user for a secret on (`HalC2.Mcp.Tools.Secrets`): questions
  of the calling turn whose answer goes from the client's command straight to a private
  file (`HalC2.SecretFiles`) and never into the thread. The request's `secret` says what
  was asked for and, once the user saved it, the file's path; the answer itself is recorded
  nowhere.

  A card is a question like any other to a client that knows nothing of secrets, and
  closes with its turn. Asking again for the same thing joins the open card, or gives the
  file already saved while it is there.

  The user may answer with a secret provider reference (`HalC2.SecretProviders`) in place
  of the value: the MC reads it once (`HalC2.SecretResolver.read_once/1`) and the file
  keeps what it read, as it keeps a typed value. A reference that cannot be read leaves
  the card open, with the reason, to unlock the provider and try again or type the value.
  Such an answer reads the user's vault, which typing a value does not, so a client needs
  more than it does to answer a card (`HalC2.Rpc.required_scopes/2`).
  """

  require Logger

  alias HalC2.{Orchestration, SecretFiles, StreamState}
  alias HalC2.Orchestration.{Delegation, Entities, TurnWriter}

  @question "secret"
  @max_bytes 64 * 1024
  # What names a request: asking for all of these again is the same request.
  @asked ~w(delivery label reason signInUrl)
  @active ~w(starting running waiting)

  @type wanted :: %{String.t() => String.t()}
  @type status ::
          {:saved, map} | {:waiting, String.t()} | :declined | {:error, String.t()}

  @doc "Whether a runtime request asks for a secret."
  def secret?(request), do: is_map(request) and is_map(request["secret"])

  @doc "The most bytes a secret may have."
  def max_bytes, do: @max_bytes

  @doc """
  Asks the user of `thread_id` for a secret, or finds what became of the same request:
  the file it was saved to, the card still open, or that the user closed it this turn.
  """
  @spec ask(String.t(), wanted) :: status
  def ask(thread_id, wanted) do
    case HalC2.Streams.transact(thread_id, :thread, &decide(&1, thread_id, wanted)) do
      {:opened, id} ->
        # A worker's card is told to the agent that delegated it, as its questions are.
        Task.start(Delegation, :request_opened, [thread_id, id])
        {:waiting, id}

      found ->
        found
    end
  end

  @doc "What became of the card `request_id`."
  @spec status(String.t(), String.t()) :: status
  def status(thread_id, request_id) do
    case HalC2.Streams.get(thread_id, "runtime-request", request_id) do
      %{"status" => "pending"} -> {:waiting, request_id}
      %{"status" => "resolved", "secret" => secret} -> saved(secret)
      _closed -> :declined
    end
  end

  # A record that came late, after its answer was refused, names a file that is gone.
  defp saved(secret) do
    if SecretFiles.live?(secret["path"]),
      do: {:saved, secret},
      else: {:error, "The saved file is gone. Ask again."}
  end

  @doc """
  Saves the user's answer to the card `request` and closes it. The first answer wins: a
  card that closed meanwhile refuses it, and keeps nothing of it. No error names what was
  typed.
  """
  @spec answer(String.t(), map, map) :: :ok | {:error, String.t()}
  def answer(thread_id, request, command) do
    with :ok <- pending(request),
         {:ok, value} <- value(command),
         {:ok, file} <- save(value) do
      recorded = record(thread_id, request["id"], file)
      # Whatever stopped the record, the file it does not name goes at once.
      if recorded != :ok, do: SecretFiles.delete(file.path)
      recorded
    end
  end

  @doc """
  Whether a client's `answers` to a card have the MC read a secret provider, in any of
  the shapes `answer/3` takes one in.
  """
  @spec reference?(term) :: boolean
  def reference?(answers), do: HalC2.SecretProviders.reference?(given(answers))

  @doc "Closes the card `request` without an answer."
  @spec dismiss(String.t(), map) :: :ok | {:error, String.t()}
  def dismiss(thread_id, request) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case open(state, request["id"]) do
        nil -> {[], pending(nil)}
        request -> {closed(state, request, "cancelled", request["secret"]), :ok}
      end
    end)
  end

  @doc """
  The changes that close the cards run `run_id` left open, for the transaction that ends
  it: nothing waits for their answers any more.
  """
  @spec ended(StreamState.t(), String.t()) :: [tuple]
  def ended(state, run_id) do
    for request <- StreamState.list(state, "runtime-request"),
        secret?(request) and request["status"] == "pending" and
          request["secret"]["runId"] == run_id,
        change <- closed(state, request, "cancelled", request["secret"]),
        do: change
  end

  @doc "Saves `value`, which the user already gave the agent, without asking."
  @spec save(binary) :: {:ok, map} | {:error, String.t()}
  def save(value) do
    with {:error, reason} <- SecretFiles.save(value) do
      Logger.error("could not write a private secret file: #{inspect(reason)}")
      {:error, "The secret could not be saved to a private file on this machine."}
    end
  end

  # --- asking ----------------------------------------------------------------------

  defp decide(state, thread_id, wanted) do
    same =
      for request <- StreamState.all(state, "runtime-request"),
          secret?(request) and Map.take(request["secret"], @asked) == wanted,
          do: request

    run = active_run(state)

    cond do
      saved = Enum.find(same, &SecretFiles.live?(&1["secret"]["path"])) ->
        {[], {:saved, saved["secret"]}}

      asked = Enum.find(same, &open(state, &1["id"])) ->
        {[], {:waiting, asked["id"]}}

      run == nil ->
        {[], {:error, "Only a thread's running turn can ask the user for a secret."}}

      Enum.any?(same, &(&1["status"] == "cancelled" and &1["secret"]["runId"] == run["id"])) ->
        {[], :declined}

      true ->
        id = HalC2.Environment.uuid4()

        {asked(state, ids(state, thread_id, run), id, Map.put(wanted, "runId", run["id"])),
         {:opened, "runtime-request:secret:" <> id}}
    end
  end

  defp active_run(state) do
    state
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] in @active))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)
  end

  defp ids(state, thread_id, run) do
    provider = StreamState.get(state, "provider-thread")[run["providerThreadId"]] || %{}
    attempt = StreamState.get(state, "run-attempt")[run["activeAttemptId"]] || %{}

    %{
      thread: thread_id,
      run: run["id"],
      root_node: run["rootNodeId"],
      provider_thread: run["providerThreadId"],
      provider_turn: attempt["providerTurnId"],
      instance: run["providerInstanceId"],
      session: provider["providerSessionId"]
    }
  end

  defp asked(state, ids, id, secret) do
    at = Entities.now()
    request_id = "runtime-request:secret:" <> id
    node_id = "node:secret:" <> id
    item_id = "turn-item:secret:" <> id

    Enum.filter(
      [
        TurnWriter.woken_by_request(state, ids.thread, at),
        Orchestration.create(
          "node",
          node_id,
          Entities.node(ids, node_id, "user_input_request", "waiting", at, %{
            "runtimeRequestId" => request_id
          })
        ),
        Orchestration.create("runtime-request", request_id, %{
          "id" => request_id,
          "nodeId" => node_id,
          "providerTurnId" => ids.provider_turn,
          "nativeRequestRef" => nil,
          "kind" => "user_input",
          "status" => "pending",
          "responseCapability" => %{
            "type" => "live",
            "providerSessionId" =>
              ids.session || Entities.provider_session_id(ids.instance, ids.thread)
          },
          "secret" => secret,
          "createdAt" => at,
          "resolvedAt" => nil
        }),
        Orchestration.create(
          "turn-item",
          item_id,
          Entities.turn_item(
            Map.put(ids, :node, node_id),
            item_id,
            "user_input_request",
            Orchestration.next_ordinal(state),
            "waiting",
            at,
            %{"requestId" => request_id, "questions" => [question(secret)]}
          )
        )
      ],
      &is_tuple/1
    )
  end

  # What the card says is in the question's own text, so a client that does not know the
  # `secret` mark shows it too.
  defp question(secret) do
    text =
      [
        secret["reason"],
        secret["signInUrl"] && "Sign in at: " <> secret["signInUrl"],
        "The value stays out of chat, in a private file this agent's commands can read for 24 hours."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    %{
      "id" => @question,
      "header" => secret["label"],
      "question" => text,
      "options" => [],
      "multiSelect" => false,
      "allowCustomAnswer" => true,
      "secret" => true
    }
    |> then(&if(url = secret["signInUrl"], do: Map.put(&1, "signInUrl", url), else: &1))
  end

  # --- answering -------------------------------------------------------------------

  defp pending(%{"status" => "pending"}), do: :ok

  defp pending(_request),
    do: {:error, "This card is closed, so what you entered was not kept."}

  # A client adds the links of files and review comments to what was typed, and the value
  # must stay as it was typed.
  defp value(command) do
    attached =
      Enum.any?(command["attachmentsByQuestionId"] || %{}, &(elem(&1, 1) != [])) or
        command["context"] != nil

    if attached,
      do: {:error, "A secret card takes only the value, without files or comments."},
      else: answered(given(command["answers"]))
  end

  # The shapes a client sends one answer in; `nil` for anything else.
  defp given(%{@question => %{"answers" => [one]}}), do: one
  defp given(%{@question => [one]}), do: one
  defp given(%{@question => one}), do: one
  defp given(_answers), do: nil

  defp answered(typed) when is_binary(typed), do: sized(typed)

  defp answered(%{} = answer) do
    if HalC2.SecretProviders.reference?(answer),
      do: resolved(answer),
      else: {:error, "Enter the value first."}
  end

  defp answered(_answer), do: {:error, "Enter the value first."}

  # A user who keeps the secret in a secret provider answers with its reference. It is
  # read here, once, and what it holds goes to the private file as a typed value does:
  # nothing else keeps it, and a read that fails leaves the card open to try again.
  defp resolved(reference) do
    settings = HalC2.Settings.settings() || %{}

    case HalC2.SecretProviders.reference_issue(settings, reference) do
      nil ->
        case HalC2.SecretResolver.read_once(reference) do
          {:ok, value} -> sized(value)
          {:error, _reason} -> {:error, unread(settings, reference)}
        end

      issue ->
        {:error, issue}
    end
  end

  # Unlike a provider's own reference, a card's can be answered by hand instead.
  defp unread(settings, reference) do
    label = HalC2.SecretProviders.label(settings, reference["provider"])

    "The secret could not be read from \"#{label}\". Unlock it in Settings and try " <>
      "again, or enter the value."
  end

  defp sized(typed) do
    cond do
      String.trim(typed) == "" -> {:error, "Enter the value first."}
      byte_size(typed) > @max_bytes -> {:error, "The value is longer than 64 KB."}
      true -> {:ok, typed}
    end
  end

  defp record(thread_id, request_id, file) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case open(state, request_id) do
        nil ->
          {[], pending(nil)}

        request ->
          saved = %{"path" => file.path, "expiresAt" => file.expires_at}
          {closed(state, request, "resolved", Map.merge(request["secret"], saved)), :ok}
      end
    end)
  catch
    kind, _reason ->
      Logger.error("saving a secret card's answer failed (#{kind})")
      {:error, "The secret could not be saved. Try again."}
  end

  # A card is open while the turn that asked runs.
  defp open(state, request_id) do
    with %{"status" => "pending", "secret" => %{"runId" => run_id}} = request <-
           StreamState.fetch(state, "runtime-request", request_id),
         %{"status" => status} when status in @active <- StreamState.get(state, "run")[run_id] do
      request
    else
      _ -> nil
    end
  end

  defp closed(state, request, status, secret) do
    at = Entities.now()
    ended = %{"status" => if(status == "resolved", do: "completed", else: status)}
    ended = Map.put(ended, "completedAt", at)
    item_id = String.replace_prefix(request["nodeId"], "node:", "turn-item:")

    Enum.filter(
      [
        Orchestration.upsert(
          state,
          "runtime-request",
          request["id"],
          &Map.merge(&1, %{"status" => status, "resolvedAt" => at, "secret" => secret})
        ),
        Orchestration.upsert(state, "node", request["nodeId"], &(&1 && Map.merge(&1, ended))),
        Orchestration.upsert(
          state,
          "turn-item",
          item_id,
          &(&1 && Map.merge(&1, Map.put(ended, "updatedAt", at)))
        )
      ],
      &is_tuple/1
    )
  end
end

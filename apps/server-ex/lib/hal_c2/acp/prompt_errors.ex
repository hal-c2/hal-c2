defmodule HalC2.Acp.PromptErrors do
  @moduledoc """
  What the errors ACP agents answer a prompt with mean for the turn, where the protocol
  has no word for it.
  """

  @busy "Agent is already processing"

  @lost [
    "session event delivery failed: session not found: ",
    "session lock unavailable during is_session_generation_current: acquisition timed out"
  ]

  @doc """
  The agent was still at its last turn and did not take the prompt (upstream #35463):
  the same prompt goes again after `retry_pause/0`.
  """
  @spec busy?(term) :: boolean
  def busy?({:error, %{"message" => @busy <> _}}), do: true
  def busy?(_result), do: false

  @doc "How long a busy agent is left alone before it is sent the prompt again."
  def retry_pause, do: Application.get_env(:hal_c2, :acp_busy_retry_ms, 1_000)

  @doc """
  Copilot lost the session, or could not lock it, and answers every later prompt the same
  way until its process is started again (upstream #26651).
  """
  @spec session_lost?(term) :: boolean
  def session_lost?({:error, %{"code" => -32603} = error}) do
    details = with %{"data" => %{"details" => details}} <- error, do: details

    for(said <- [error["message"], details], is_binary(said), do: said)
    |> Enum.any?(&String.contains?(&1, @lost))
  end

  def session_lost?(_result), do: false

  @doc """
  The error of an agent that says it went idle on one, having taken the prompt (upstream
  #24615); nil for any other update.
  """
  @spec idle(map) :: map | nil
  def idle(%{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "error"} = u) do
    error = if is_map(u["error"]), do: u["error"], else: %{}
    message = error["message"]

    if is_binary(message) and String.trim(message) != "",
      do: %{"message" => message, "code" => error["code"]},
      else: %{"message" => "Provider turn failed.", "code" => nil}
  end

  def idle(_update), do: nil

  @doc "The failure a thread keeps of an error in the agent's own words."
  @spec failure(String.t(), term) :: map
  def failure(message, code) do
    %{
      "class" => "provider_error",
      "message" => message,
      "code" => if(is_integer(code) or is_binary(code), do: to_string(code)),
      "retryable" => nil
    }
  end

  # Mistral Vibe's own code, which is no other agent's.
  @vibe_rate_limited -31001

  @doc "As `failure/2`, of Mistral Vibe, whose rate limit has a code of its own."
  @spec vibe_failure(String.t(), term) :: map
  def vibe_failure(message, code) do
    failure = failure(message, code)
    if code == @vibe_rate_limited, do: %{failure | "class" => "usage_limit"}, else: failure
  end

  @doc "Why Mistral Vibe sends a model request again, from its `_session/retrying`."
  @spec vibe_retry(term, String.t()) :: map
  def vibe_retry(category, detail) do
    class =
      case category do
        "rate_limited" -> "usage_limit"
        down when down in ["server_error", "timed_out", "connection"] -> "transport_error"
        _ -> "provider_error"
      end

    %{"class" => class, "message" => detail, "code" => nil}
  end
end

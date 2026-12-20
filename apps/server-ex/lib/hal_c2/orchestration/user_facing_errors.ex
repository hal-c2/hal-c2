defmodule HalC2.Orchestration.UserFacingErrors do
  @moduledoc """
  The words a client is told when a command is refused or fails: refusals for
  something a provider cannot do name the provider and what it cannot do, and a
  failure wrapped in the engine's general dispatch errors is reported with its
  most specific reason.

  Ported from upstream T3 Code's `orchestration-v2/UserFacingErrors.ts` (see
  `features/mc/orchestration/commands.feature`).
  """

  @generic_prefixes [
    "Failed to dispatch orchestration V2 command",
    "Failed to dispatch orchestration command",
    "Provider adapter failed while dispatching orchestration command"
  ]

  @capability_messages %{
    queued_messages: "cannot queue messages behind an active run.",
    active_steering: "cannot redirect an active run. Stop it first, then send the message.",
    interrupt_restart_steering:
      "cannot redirect an active run. Stop it first, then send the message.",
    interrupt: "cannot stop a run once it has started.",
    native_fork: "cannot fork this thread natively.",
    fork_from_turn: "cannot fork from an earlier point in this thread.",
    rollback:
      "cannot rewind its conversation, so this checkpoint cannot be restored on this thread.",
    rollback_snapshot:
      "did not report its rewound conversation state, so the checkpoint was not restored.",
    context_handoff: "cannot receive the context handoff needed for this switch.",
    strong_terminal_status: "cannot confirm when its runs finish reliably enough for this."
  }

  @max_failure 4_096

  @url ~r{[a-zA-Z][a-zA-Z0-9+.\-]*://[^\s"'<>]+}

  # An `Authorization` header's value, with its scheme kept.
  @authorization ~r/((?i:authorization)["']?\s*[:=]\s*["']?(?:(?i:bearer|basic|token)\s+)?)[^\s"',\}\[]+/

  # A bearer or basic credential outside a header: eight or more token characters that
  # are not, as a whole, plain words ("auth", "Authentication.", "authorization/token"),
  # so "basic auth failed" reads as written while `sk-proj-…` and dotted tokens are caught.
  @scheme_token ~r/\b((?i:bearer|basic)\s+)(?!(?:[A-Z]?[a-z]+|[A-Z]+)(?:\/(?:[A-Z]?[a-z]+|[A-Z]+))*[.\/]*(?![A-Za-z0-9._~+\/=-]))[A-Za-z0-9._~+\/=-]{8,}/

  # `name=value` or `"name": "value"` for a secret-looking name, also under a prefix
  # (`OPENAI_API_KEY`, `x-auth`).
  @assignment ~r/((?<![A-Za-z0-9])(?:[A-Za-z0-9]+[_-])*(?i:api[-_ ]?key|api[-_ ]?token|access[-_ ]?token|refresh[-_ ]?token|client[-_ ]?secret|token|password|passwd|secret|auth)["']?\s*[:=]\s*["']?)[^\s"',\}&]+/

  @doc """
  A provider's failure text as a thread may record it: credentials in URLs, authorization
  values and secret-looking assignments are replaced, and the text is cut to
  #{@max_failure} characters ending with "…". A structured failure is cleaned in its
  `"message"`.
  """
  @spec sanitize_failure(String.t() | map | nil) :: String.t() | map | nil
  def sanitize_failure(%{"message" => message} = failure) when is_binary(message),
    do: %{failure | "message" => sanitize_failure(message)}

  def sanitize_failure(message) when is_binary(message) do
    message
    |> then(&Regex.replace(@url, &1, fn url -> safe_url(url) end))
    |> then(&Regex.replace(@authorization, &1, "\\1[REDACTED]"))
    |> then(&Regex.replace(@scheme_token, &1, "\\1[REDACTED]"))
    |> then(&Regex.replace(@assignment, &1, "\\1[REDACTED]"))
    |> truncate_failure()
  end

  def sanitize_failure(failure), do: failure

  @max_name 256

  @doc """
  A repository name or link the user gave, as a failure may name it: a URL in it
  without its user name, password, query or fragment, each control character (a line
  break, a tab) shown as a space, cut to its first #{@max_name} characters.
  Ported from upstream T3 Code's `transportSafeSourceControlErrorValue`.
  """
  @spec safe_name(String.t()) :: String.t()
  def safe_name(name) when is_binary(name) do
    name
    |> String.replace_invalid()
    # URLs first: a control byte inside a password must not split the URL
    # before its credentials are dropped.
    |> then(&Regex.replace(@url, &1, fn url -> safe_url(url) end))
    |> String.replace(~r/[\x00-\x1F\x7F]/, " ")
    |> String.slice(0, @max_name)
  end

  @doc """
  A host's failure text that may echo `names` the user gave: each is shown as
  `safe_name/1` shows it, then the whole is `sanitize_failure/1`'d.
  """
  @spec scrub_names(String.t(), [term]) :: String.t()
  def scrub_names(text, names) when is_binary(text) do
    case for(name <- names, is_binary(name), name != "", do: name) do
      [] -> text
      names -> String.replace(text, Enum.uniq(names), &safe_name/1)
    end
    |> sanitize_failure()
  end

  @doc """
  One URL as clients may see it: its host and path, without the user name, password,
  query or fragment a pasted address can carry a token in. A `file:` URL stays as it
  is, and one that cannot be parsed becomes `[REDACTED_URL]`.
  """
  @spec safe_url(String.t()) :: String.t()
  def safe_url(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme}} when scheme in ["file", "FILE"] ->
        url

      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" ->
        URI.to_string(%URI{uri | userinfo: nil, query: nil, fragment: nil})

      _ ->
        "[REDACTED_URL]"
    end
  end

  defp truncate_failure(message) do
    if String.length(message) > @max_failure,
      do: String.slice(message, 0, @max_failure - 1) <> "…",
      else: message
  end

  # What a failed run tells the user when the provider gave no reason of its
  # own, or refused for a reason the MC knows: what went wrong and what to do.
  # Ported from upstream T3 Code #16303 and #26782.
  @turn_failures %{
    attachment_unreadable: "An attachment could not be read. Attach it again.",
    previous_turn_active: "The previous turn is still running. Wait for it to finish.",
    open_session:
      "The provider session could not be opened. Check that the provider is installed and signed in, then retry the turn.",
    resume_thread:
      "The provider conversation could not be resumed. Retry the turn; if it keeps failing, check the provider and server logs.",
    turn_start:
      "The provider could not start this turn. Retry the turn; if it keeps failing, check the provider setup and server logs.",
    event_stream:
      "The provider event stream closed unexpectedly. Retry the turn; if it keeps failing, check the provider and server logs.",
    database:
      "The MC could not write its database. Check free disk space and that its data folder is writable, then retry the turn.",
    # The kernel killed the agent's systemd scope (`HalC2.Subprocess.oom_killed?/1`).
    oom_killed: "Killed: out of memory.",
    preparation: "Run preparation failed.",
    internal: "Provider turn failed."
  }

  @doc "The message a run that failed for `cause` shows."
  @spec turn_failure(atom) :: String.t()
  def turn_failure(cause), do: Map.fetch!(@turn_failures, cause)

  @doc "The refusal for `capability`, in the provider instance's name."
  @spec capability_message(String.t(), atom) :: String.t()
  def capability_message(instance, capability),
    do: "#{provider_display_name(instance)} #{Map.fetch!(@capability_messages, capability)}"

  @doc "The refusal for a delivery mode the provider supports no form of right now."
  @spec unsupported_delivery_message(String.t()) :: String.t()
  def unsupported_delivery_message(instance),
    do: "#{provider_display_name(instance)} cannot deliver a message that way right now."

  @doc """
  How a provider instance is named to the user: its display name where the MC
  has one, and after its instance otherwise — `acmeAgent` reads as "Acme".
  """
  @spec provider_display_name(String.t()) :: String.t()
  def provider_display_name(instance) when is_binary(instance) do
    case HalC2.ThreadMove.provider_name(instance) do
      ^instance -> humanize(instance)
      name -> name
    end
  end

  # The instance id with a trailing "Agent" dropped and the first letter
  # capitalized, the way a product name reads.
  defp humanize(instance) do
    instance
    |> String.replace(~r/Agent$/i, "")
    |> String.trim()
    |> String.capitalize()
  end

  @doc """
  The most specific reason in `error`: nested causes are walked to the deepest
  message, and the engine's general dispatch wrappers never reach the client.
  A capability refusal (`{:capability, instance, capability}` or its map shape)
  is told in the provider's name.
  """
  @spec message(term) :: String.t()
  def message(error) do
    messages =
      error
      |> collect([])
      |> Enum.uniq()
      |> Enum.reject(&(&1 == ""))

    specific = Enum.reject(messages, &generic?/1)

    case specific do
      [] -> List.first(messages) || "The command failed."
      _ -> List.last(specific)
    end
  end

  defp generic?(message),
    do: Enum.any?(@generic_prefixes, &String.starts_with?(message, &1))

  # Every message in the error, outermost first: a capability refusal reads as
  # its user-facing sentence, a wrapper keeps the reason it wraps after it.
  defp collect({:capability, instance, capability}, acc),
    do: acc ++ [capability_message(instance, capability)]

  defp collect({:error, error}, acc), do: collect(error, acc)

  defp collect(%{"_tag" => "CommandPolicyCapabilityUnsupportedError"} = error, acc) do
    capability =
      Enum.find(
        Map.keys(@capability_messages),
        &(to_string(&1) == error["capability"])
      )

    if capability,
      do: acc ++ [capability_message(error["providerInstanceId"], capability)],
      else: collect(Map.delete(error, "_tag"), acc)
  end

  defp collect(%_{} = error, acc) do
    if is_exception(error),
      do: acc ++ [Exception.message(error)],
      else: acc
  end

  defp collect(%{} = error, acc) do
    own =
      case error["detail"] || error["message"] do
        message when is_binary(message) -> [message]
        _ -> []
      end

    acc = acc ++ own
    acc = collect(error["cause"], acc)
    acc = collect(error["error"], acc)
    collect(error["errors"], acc)
  end

  defp collect(errors, acc) when is_list(errors),
    do: Enum.reduce(errors, acc, &collect/2)

  defp collect(message, acc) when is_binary(message) do
    # A wrapper and its reason in one string ("Failed to dispatch …: reason")
    # carries both; the reason is the specific one.
    case Enum.find(@generic_prefixes, &String.starts_with?(message, &1)) do
      nil ->
        acc ++ [message]

      prefix ->
        rest =
          message
          |> String.trim_leading(prefix)
          |> String.trim_leading()
          |> String.trim_leading(":")
          |> String.trim()

        acc ++ [message] ++ if(rest == "", do: [], else: [rest])
    end
  end

  defp collect(_error, acc), do: acc
end

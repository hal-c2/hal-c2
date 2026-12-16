defmodule HalC2.Orchestration.Compact do
  @moduledoc """
  The provider commands a user sends as a message: a bare `/compact` or `/logout`,
  and the failure of a bare `/compact` on a provider that cannot compact.
  """

  @doc """
  The command `message` is by itself, `"/compact"` or `"/logout"`, however it is
  spaced or cased; nil for anything else, also either one sent with attachments,
  which is an ordinary message.
  """
  def bare(message) do
    text = String.downcase(String.trim(message["text"] || ""))
    if (message["attachments"] || []) == [] and text in ~w(/compact /logout), do: text
  end

  @doc """
  The failure of `message` on a provider whose adapter declares `capabilities`
  (`HalC2.Plugins.ProviderAdapter`), nil when it does not fail: a bare `/compact`
  where `:compact` is not declared has nothing to compact with, and retrying cannot
  help (upstream #33269). A provider that declares nothing (nil) is not refused.
  """
  def unsupported(message, capabilities) do
    if bare(message) == "/compact" and is_list(capabilities) and :compact not in capabilities do
      %{
        "class" => "provider_error",
        "code" => "compact_unsupported",
        "message" => "This provider does not support context compaction.",
        "retryable" => false
      }
    end
  end
end

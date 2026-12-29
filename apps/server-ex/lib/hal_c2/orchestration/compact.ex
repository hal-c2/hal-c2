defmodule HalC2.Orchestration.Compact do
  @moduledoc """
  The provider commands a user sends as a message: a bare `/compact` or `/logout`,
  the failure of a bare `/compact` on a provider that cannot compact, and which
  `/compact`s the MC sent itself (`HalC2.Claude.IdleCompaction`).
  """

  # The ids of the messages the MC compacts an idle thread with, which only it mints.
  @idle "idle-compact:"
  @returning "idle-compact:return:"

  @doc """
  The command `message` is by itself, `"/compact"` or `"/logout"`, however it is
  spaced or cased; nil for anything else, also either one sent with attachments,
  which is an ordinary message.
  """
  def bare(message) do
    text = String.downcase(String.trim(message["text"] || ""))
    if (message["attachments"] || []) == [] and text in ~w(/compact /logout), do: text
  end

  @doc "The id of the MC's compaction before the prompt cache of run `run_id` expires."
  def before_expiry_id(run_id), do: @idle <> run_id

  @doc "The id of the MC's compaction before it sends the user's message `message_id`."
  def on_return_id(message_id), do: @returning <> message_id

  @doc "Whether message `id` is a compaction the MC started for an idle thread."
  def idle?(id), do: is_binary(id) and String.starts_with?(id, @idle)

  @doc """
  Whether nobody asked for the compaction message `id` is: the one before the prompt
  cache expires. The one before a message the user sent is part of that send.
  """
  def unasked?(id), do: idle?(id) and not String.starts_with?(id, @returning)

  @doc """
  What the timeline says of the compaction message `id` asked for, under way or
  `:completed`. One the MC started says why, as nothing else does (upstream #24334).
  """
  def title(id, state) do
    case {unasked?(id), idle?(id), state} do
      {true, _, :completed} -> "Context automatically compacted before cache expiry"
      {true, _, _} -> "Compacting before the cache expires…"
      {_, true, :completed} -> "Context compacted after being idle"
      {_, true, _} -> "Compacting after being idle…"
      {_, _, :completed} -> "Context compacted"
      _ -> "Compacting context"
    end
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

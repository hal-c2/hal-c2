defmodule HalC2.CompactPropTest do
  @moduledoc """
  The laws `HalC2.Orchestration.Compact` promises, which decide what a message
  saying `/compact` does on a thread: it is the provider's command only by itself,
  however it is spaced or cased, and never with attachments (then it is an ordinary
  message); and on a provider whose adapter does not declare `compact` exactly a bare
  `/compact` fails, saying why and that retrying cannot help (upstream #33269).

  Plain `forall`s: both are pure over the message and the declared capabilities.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.Compact

  @capabilities HalC2.Plugins.ProviderAdapter.capabilities()

  property "a message is a provider command only by itself, with nothing attached",
    numtests: HalC2.Prop.numtests(300) do
    forall {text, attachments} <- {text(), attachments()} do
      expected =
        if attachments == [] and String.downcase(String.trim(text)) in ~w(/compact /logout),
          do: String.downcase(String.trim(text))

      Compact.bare(%{"text" => text, "attachments" => attachments}) == expected
    end
  end

  property "only a bare compact fails on a provider without compaction, and not as retryable",
    numtests: HalC2.Prop.numtests(300) do
    forall {text, attachments, capabilities} <- {text(), attachments(), capabilities()} do
      message = %{"text" => text, "attachments" => attachments}
      failure = Compact.unsupported(message, capabilities)

      fails? =
        Compact.bare(message) == "/compact" and is_list(capabilities) and
          :compact not in capabilities

      if fails? do
        match?(%{"code" => "compact_unsupported", "retryable" => false}, failure) and
          not (failure["message"] =~ ~r/retry|try again/i)
      else
        failure == nil
      end
    end
  end

  # Commands and near misses, spaced and cased every way, and other words.
  defp text do
    let {word, before, after_, upper?} <-
          {oneof([
             "/compact",
             "/logout",
             "/goal",
             "/compact now",
             "compact",
             "/compactx",
             "Hi",
             ""
           ]), oneof(["", " ", "\n", "  \t"]), oneof(["", " ", "\n"]), boolean()} do
      before <> if(upper?, do: String.upcase(word), else: word) <> after_
    end
  end

  defp attachments,
    do: oneof([[], [%{"type" => "image", "id" => "a1", "name" => "shot.png"}]])

  # nil for a bundled provider, whose runtime the core knows.
  defp capabilities,
    do: oneof([nil, [], @capabilities, @capabilities -- [:compact], [:compact]])
end

defmodule HalC2.DocumentTextCutPropTest do
  @moduledoc """
  The cut of a document's text for the agent (`HalC2.Attachments.DocumentText.cut/2`),
  over any run of text and structural limits (`:cut`) and any character limit.

  The promise: the text is the start of what came before the first limit, at most the
  limit long; it ends with the notice exactly once when anything was left out, and
  never when nothing was.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Attachments.DocumentText

  @notice "\n\n[The rest of this document's text was left out: it is past the limits of what the agent is given.]"

  property "a document's text is cut at its limits with one notice",
    numtests: HalC2.Prop.numtests(500) do
    forall {parts, max} <- {list(oneof([:cut, utf8()])), integer(0, 40)} do
      {kept, rest} = Enum.split_while(parts, &(&1 != :cut))
      whole = Enum.join(kept)
      text = DocumentText.cut(parts, max)
      chars = String.to_charlist(whole)
      left_out? = rest != [] or length(chars) > max
      body = if left_out?, do: String.replace_suffix(text, @notice, ""), else: text

      body == chars |> Enum.take(max) |> List.to_string() and
        String.ends_with?(text, @notice) == left_out? and
        length(String.split(text, @notice)) - length(String.split(whole, @notice)) ==
          if(left_out?, do: 1, else: 0)
    end
  end
end

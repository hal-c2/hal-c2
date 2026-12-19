defmodule HalC2.SafeNamePropTest do
  @moduledoc """
  The laws of `HalC2.Orchestration.UserFacingErrors.safe_name/1`, how a failure names a
  repository or link the user gave: whatever credential, query or fragment a URL in it
  carries never survives, no control character does, it is never longer than 256
  characters, and showing it twice changes nothing.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.UserFacingErrors

  # A secret long enough that it cannot turn up in the rest of the name by chance.
  defp secret do
    let chars <- vector(16, oneof([range(?a, ?z), range(?A, ?Z), range(?0, ?9)])) do
      "S" <> List.to_string(chars)
    end
  end

  defp text,
    do:
      let(
        chars <- list(oneof([range(?a, ?z), ?/, ?., ?-, ?\s, ?\n, ?\t, ?\r, 0, 127])),
        do: List.to_string(chars)
      )

  defp name(secret) do
    let {kind, before, path, after_} <-
          {oneof([:userinfo, :query, :fragment, :plain]), text(), text(), text()} do
      path = String.replace(path, ~r/[\s\x00-\x1F\x7F]/, "")

      case kind do
        :userinfo -> "#{before}https://sam:#{secret}@example.com/#{path} #{after_}"
        :query -> "#{before}https://example.com/#{path}?token=#{secret} #{after_}"
        :fragment -> "#{before}https://example.com/#{path}##{secret} #{after_}"
        :plain -> before <> path <> after_
      end
    end
  end

  property "a shown name carries no secret, no control character, and at most 256 characters" do
    forall secret <- secret() do
      forall named <- name(secret) do
        shown = UserFacingErrors.safe_name(named)

        not String.contains?(shown, secret) and not (shown =~ ~r/[\x00-\x1F\x7F]/) and
          String.length(shown) <= 256 and UserFacingErrors.safe_name(shown) == shown
      end
    end
  end
end

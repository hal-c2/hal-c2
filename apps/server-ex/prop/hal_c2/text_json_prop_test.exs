defmodule HalC2.TextJSONPropTest do
  @moduledoc """
  `HalC2.TextJSON`: any term of strings, lists and maps encodes, whatever bytes its
  strings hold; a term that `JSON` already encodes comes out byte for byte as `JSON`
  makes it; and repairing twice changes nothing more than repairing once.
  """
  use ExUnit.Case, async: true
  use PropCheck

  import ExUnit.CaptureLog

  alias HalC2.TextJSON

  # Strings, numbers and booleans nested in lists and maps, a few levels deep.
  defp term(text), do: resize(12, sized(n, term(text, n)))

  defp term(text, 0), do: oneof([text, integer(), boolean(), nil])

  defp term(text, n) do
    inner = term(text, div(n, 3))

    oneof([
      term(text, 0),
      list(inner),
      let(pairs <- list({text, inner}), do: Map.new(pairs))
    ])
  end

  # Any bytes, so cut characters and stray continuation bytes turn up; or valid text.
  defp bytes, do: oneof([binary(), utf8(), let(t <- utf8(), do: t <> <<0xE2>>)])

  defp encoded(term, encoder) do
    {json, _log} = with_log(fn -> IO.iodata_to_binary(encoder.(term)) end)
    json
  end

  property "every term encodes, to JSON whose strings are valid" do
    forall term <- term(bytes()) do
      json = encoded(term, &TextJSON.encode_to_iodata!(&1, "prop"))
      String.valid?(json) and JSON.decode!(json) == elem(TextJSON.repair(term), 0)
    end
  end

  property "a term JSON already encodes is encoded as JSON encodes it, and is not repaired" do
    forall term <- term(utf8()) do
      TextJSON.repair(term) == {term, []} and
        encoded(term, &TextJSON.encode_to_iodata!(&1, "prop")) == JSON.encode!(term) and
        encoded(term, &elem(TextJSON.checked(&1, "prop"), 1)) == JSON.encode!(term)
    end
  end

  property "repair is idempotent" do
    forall term <- term(bytes()) do
      {once, _paths} = TextJSON.repair(term)
      TextJSON.repair(once) == {once, []}
    end
  end
end

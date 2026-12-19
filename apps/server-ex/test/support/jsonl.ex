defmodule HalC2.Test.Jsonl do
  @moduledoc """
  Reads the JSON-lines logs the fake providers append to while a test reads them.
  Only lines ended by a newline count: a last line without one is a line the fake
  is still writing, and decoding it fails with "unexpected end of JSON binary". It
  is left for the next read.
  """

  @doc "The complete lines of `body`, blank ones dropped."
  def lines(body), do: body |> String.split("\n") |> Enum.drop(-1) |> Enum.reject(&(&1 == ""))

  @doc "Each complete line of `body`, decoded."
  def decode(body), do: Enum.map(lines(body), &JSON.decode!/1)
end

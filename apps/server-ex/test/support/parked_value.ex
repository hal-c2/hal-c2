defmodule HalC2.ParkedValue do
  @moduledoc """
  A value that parks whoever encodes it as JSON: it sends `{:parked, pid}` to `test`
  and waits for `:go`. A test uses it to hold a writer at a known point, after it has
  read a file and before it writes it back, without a sleep. It is a struct in
  `test/support` so its `JSON.Encoder` impl is there when protocols are consolidated.
  """
  defstruct [:test]

  defimpl JSON.Encoder do
    def encode(%{test: test}, encoder) do
      send(test, {:parked, self()})

      receive do
        :go -> JSON.Encoder.encode(1, encoder)
      end
    end
  end
end

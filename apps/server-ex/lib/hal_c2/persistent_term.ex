defmodule HalC2.PersistentTerm do
  @moduledoc """
  `:persistent_term.put/2` with every binary in the value given its own bytes. The MC
  stores persistent terms only through `put/2` (`mix credo` flags a bare
  `:persistent_term.put/2`).

  ERTS (OTP 27 to at least 29.1) mishandles a sub-binary built on the heap from a
  binary that is itself a literal: a part of a string read from another persistent
  term, or from a module's code. `:persistent_term.put/2` copies the sub-binary's
  reference to the underlying binary without counting it, so when the term or module
  holding that binary goes away (a newer `put/2` of it, an erase, or a code purge in
  a hot upgrade) its bytes are freed while the new term still points at them, and
  later read as whatever reuses the memory: other sessions' output, pointers, ids.
  `String.trim/1` of a description in Claude's cached capabilities was one such part
  (hal-c2/hal-c2#2753).

  Copying the binaries first leaves the stored term no reference to a literal. A
  closure's captured values are not copied; store data, not closures over parts of
  literals.
  """

  @doc "Stores `value` under `key`, as `:persistent_term.put/2` does."
  @spec put(term, term) :: :ok
  def put(key, value), do: :persistent_term.put(own(key), own(value))

  defp own(value) when is_binary(value), do: :binary.copy(value)

  # A bitstring that is not a whole number of bytes is not a binary, but can still be a
  # reference into one: rebuild it from a copy of its whole bytes plus its trailing bits.
  defp own(value) when is_bitstring(value) do
    bytes = div(bit_size(value), 8)
    <<whole::binary-size(^bytes), rest::bitstring>> = value
    <<:binary.copy(whole)::binary, rest::bitstring>>
  end

  defp own([head | tail]), do: [own(head) | own(tail)]

  defp own(value) when is_map(value),
    do: :maps.from_list(for {k, v} <- :maps.to_list(value), do: {own(k), own(v)})

  defp own(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&own/1) |> List.to_tuple()

  defp own(value), do: value
end

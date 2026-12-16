defmodule HalC2.PersistentTermTest do
  use ExUnit.Case, async: true

  # hal-c2/hal-c2#2753: Claude's workspace snapshot stored `String.trim/1` of a
  # description from the cached capabilities, another persistent term. Once the cache
  # was replaced, the snapshot's descriptions read as freed memory.
  test "a part of another term's string keeps its bytes after that term is replaced" do
    for round <- 1..5 do
      caps = {__MODULE__, :capabilities, round}
      snapshot = {__MODULE__, :snapshot, round}
      description = String.duplicate("a", 4000)

      # The capabilities: Claude's reply decoded from its output, a part of a larger
      # binary that nothing else holds once the reader is gone.
      run(fn ->
        output = ~s({"description":"#{description}\n"})
        HalC2.PersistentTerm.put(caps, %{"description" => binary_part(output, 16, 4001)})
      end)

      run(fn ->
        cached = :persistent_term.get(caps)
        HalC2.PersistentTerm.put(snapshot, %{"description" => String.trim(cached["description"])})
      end)

      # The capabilities refresh, then work that reuses the freed memory.
      HalC2.PersistentTerm.put(caps, %{})
      reuse = for i <- 1..2000, do: :binary.copy(<<rem(i, 90) + 33>>, 4040)

      assert :persistent_term.get(snapshot) == %{"description" => description}
      assert length(reuse) == 2000

      :persistent_term.erase(caps)
      :persistent_term.erase(snapshot)
    end
  end

  test "keys, lists, maps and tuples hold the stored values" do
    key = {__MODULE__, "key"}
    value = %{"a" => [1, "two" | "three"], {:t, "u"} => {"v", %{w: "x"}}, atom: :y}

    HalC2.PersistentTerm.put(key, value)

    assert :persistent_term.get(key) == value
    :persistent_term.erase(key)
  end

  test "a bitstring that is not a whole number of bytes is stored equal" do
    key = {__MODULE__, "bits"}
    value = %{bits: <<"abcdef", 5::3>>, nested: [<<1::5>>, {<<"xy", 1::1>>}]}

    HalC2.PersistentTerm.put(key, value)

    assert :persistent_term.get(key) == value
    :persistent_term.erase(key)
  end

  defp run(fun) do
    {pid, ref} = spawn_monitor(fun)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> assert reason == :normal
    end
  end
end

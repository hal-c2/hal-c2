defmodule HalC2.SecretsPropTest do
  @moduledoc """
  One named secret (`HalC2.Secrets.get_or_create/2`, which keeps the MC's signing keys)
  against a model of its file: it is missing, empty (a write cut short, upstream #32053),
  or holds bytes. Callers ask for it alone or several at once, and between them the
  file is removed, emptied or written.

  The promise: a secret with bytes is never replaced; a missing or empty one is created
  once, so every caller of a race gets the one value written; and the file then holds
  that value, owner-only.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Secrets

  @moduletag timeout: :infinity

  @name "prop-key"

  property "a secret is created once and never replaced",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      HalC2.Prop.scratch_home("secrets")
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- model ------------------------------------------------------------------

  # stored: nil (no file), "" (an empty file) or the bytes the file holds.
  def initial_state, do: %{stored: nil}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :ask, [value()]}},
      {3, {:call, __MODULE__, :race, [vector(4, value())]}},
      {2, {:call, __MODULE__, :empty, []}},
      {1, {:call, __MODULE__, :remove, []}},
      {1, {:call, Secrets, :put, [@name, value()]}}
    ])
  end

  defp value, do: let(n <- pos_integer(), do: "v#{n}-" <> :crypto.strong_rand_bytes(4))

  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, _, fun, _}) when fun in [:ask, :race],
    do: %{state | stored: created(state, result)}

  def next_state(state, _result, {:call, _, :empty, []}), do: %{state | stored: ""}
  def next_state(state, _result, {:call, _, :remove, []}), do: %{state | stored: nil}
  def next_state(state, _result, {:call, _, :put, [_, value]}), do: %{state | stored: value}

  # What a secret holds after it is asked for: what it held, or what the ask created
  # (a race's callers all got it, and while commands are generated it is symbolic).
  defp created(%{stored: stored}, _result) when stored not in [nil, ""], do: stored
  defp created(_state, [value | _]), do: value
  defp created(_state, value), do: value

  def postcondition(state, {:call, _, :ask, [offered]}, value),
    do: value == expected(state, [offered]) and file_holds?(value)

  def postcondition(state, {:call, _, :race, [offered]}, values) do
    case Enum.uniq(values) do
      [value] -> value == expected(state, offered) and file_holds?(value)
      _split -> false
    end
  end

  def postcondition(_state, _call, result), do: result == :ok

  # A secret with bytes is what every caller gets; otherwise one of the values offered.
  defp expected(%{stored: stored}, _offered) when stored not in [nil, ""], do: stored

  defp expected(_state, offered) do
    {:ok, value} = File.read(path())
    if value in offered, do: value, else: {:not_offered, value}
  end

  defp file_holds?(value) do
    File.read!(path()) == value and Bitwise.band(File.stat!(path()).mode, 0o777) == 0o600
  end

  # --- commands ---------------------------------------------------------------

  def ask(value), do: Secrets.get_or_create(@name, fn -> value end)

  # Several callers at once, each offering its own value.
  def race(values) do
    values
    |> Enum.map(fn value -> Task.async(fn -> ask(value) end) end)
    |> Task.await_many()
  end

  def empty do
    File.mkdir_p!(Path.dirname(path()))
    File.write!(path(), "")
  end

  def remove, do: Secrets.remove(@name)

  defp path, do: Path.join([HalC2.Paths.data_dir(), "secrets", @name <> ".bin"])
end

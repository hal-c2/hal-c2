defmodule HalC2.Test.Shell do
  @moduledoc """
  Quoting for shell text a test writes: fake scripts, `sh -c` bodies and hooks. A temp
  path holds whatever the test's name holds, `'` and `$(...)` included, so a path pasted
  into shell text goes through `sh/1`, never between literal quotes.
  """

  @doc "`value` as one shell word that is exactly `value`: single-quoted, each `'` closed, escaped and reopened."
  def sh(value), do: "'" <> String.replace(to_string(value), "'", ~S('\'')) <> "'"
end

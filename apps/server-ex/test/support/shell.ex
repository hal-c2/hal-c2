defmodule HalC2.Test.Shell do
  @moduledoc """
  Quoting for shell text a test writes: fake scripts, `sh -c` bodies and hooks. A temp
  path holds whatever the test's name holds, `'` and `$(...)` included, so a path pasted
  into shell text goes through `sh/1`, never between literal quotes.
  """

  @doc "`value` as one shell word that is exactly `value`: single-quoted, each `'` closed, escaped and reopened."
  def sh(value), do: "'" <> String.replace(to_string(value), "'", ~S('\'')) <> "'"

  @doc """
  Shell text that says the fds its shell has open, as `fds 0 1 2`. A glob lists the fd it
  reads the directory with too, which is closed again by the time each is looked at.
  """
  def fds do
    ~S(open=fds; for f in /dev/fd/*; do [ -e "$f" ] && open="$open ${f##*/}"; done; echo "$open")
  end
end

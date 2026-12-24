defmodule HalC2.TextFold do
  @moduledoc """
  The form of a text that search compares: lower case and without accents in any script
  (SQLite's `LIKE` folds only ASCII case), and with curly apostrophes written straight.
  """

  @doc "`text` folded, so two spellings a reader takes as the same are equal."
  @spec fold(String.t()) :: String.t()
  def fold(text) do
    text
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(["’", "‘", "ʼ"], "'")
  end

  @doc """
  `text` folded for a plain ASCII name, such as a branch: a Latin letter with no plain
  form (`ß`) is left out, so it does not split its word.
  """
  @spec fold_name(String.t()) :: String.t()
  def fold_name(text), do: text |> fold() |> String.replace(~r/(?![a-z])\p{Latin}/u, "")
end

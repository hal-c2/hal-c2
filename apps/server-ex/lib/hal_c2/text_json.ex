defmodule HalC2.TextJSON do
  @moduledoc """
  JSON encoding that survives text which is not UTF-8. `JSON` raises on such a
  string, which takes the whole answer with it: a provider list holding one
  bad label failed every `orchestrator_capabilities` call as an empty HTTP 500
  (#2729). Here the bad bytes become U+FFFD and the log names where they were,
  so the source can be found and fixed. Valid terms encode as `JSON` does, at
  its cost.
  """

  require Logger

  @doc """
  Decodes the JSON text of a file a person may have edited. Windows editors save one as
  "UTF-8 with BOM", which `JSON` refuses, so one byte-order mark at the very start is
  left out; anywhere else it is as wrong as any stray character.
  """
  @spec decode_file(binary) :: {:ok, term} | {:error, term}
  def decode_file(text), do: text |> drop_bom() |> JSON.decode()

  @doc "`text` without the one byte-order mark it may start with."
  @spec drop_bom(binary) :: binary
  def drop_bom("\uFEFF" <> text), do: text
  def drop_bom(text), do: text

  @kept_paths 5

  @doc """
  `term` as JSON iodata. `context` says in the log what was being encoded when
  a string had to be repaired; `encode` is what encodes the term.
  """
  @spec encode_to_iodata!(term, String.t(), (term -> iodata)) :: iodata
  def encode_to_iodata!(term, context, encode \\ &JSON.encode_to_iodata!/1) do
    encode.(term)
  rescue
    error in ErlangError ->
      if invalid_text?(error),
        do: term |> repaired(context) |> encode.(),
        else: reraise(error, __STACKTRACE__)
  end

  @doc """
  `{term, json}`: `term` with every string made valid UTF-8 if any was not, and
  that term as a JSON binary.
  """
  @spec checked(term, String.t()) :: {term, String.t()}
  def checked(term, context) do
    {term, JSON.encode!(term)}
  rescue
    error in ErlangError ->
      if invalid_text?(error) do
        term = repaired(term, context)
        {term, JSON.encode!(term)}
      else
        reraise error, __STACKTRACE__
      end
  end

  @doc """
  `term` with every string made valid UTF-8, for a term that is not encoded
  here. Walks the term without encoding it; logs like `encode_to_iodata!/2`.
  """
  @spec valid(term, String.t()) :: term
  def valid(term, context) do
    case repair(term) do
      {term, []} -> term
      {term, paths} -> logged(term, paths, context)
    end
  end

  @doc """
  `{term, paths}`: `term` with each string that is not UTF-8 repaired, and the
  paths (`providers[3].models[0].label`) of the first few it repaired.
  """
  @spec repair(term) :: {term, [String.t()]}
  def repair(term) do
    {term, paths} = repair(term, "$", [])
    {term, Enum.reverse(paths)}
  end

  # `:unexpected_end` is a string that stops inside a character.
  defp invalid_text?(%ErlangError{original: {:invalid_byte, _}}), do: true
  defp invalid_text?(%ErlangError{original: :unexpected_end}), do: true
  defp invalid_text?(_error), do: false

  defp repaired(term, context) do
    {term, paths} = repair(term)
    logged(term, paths, context)
  end

  defp logged(term, paths, context) do
    Logger.error("#{context}: replaced text that is not UTF-8 at #{Enum.join(paths, ", ")}")
    term
  end

  defp repair(text, path, paths) when is_binary(text) do
    if String.valid?(text),
      do: {text, paths},
      else: {String.replace_invalid(text), keep(path, paths)}
  end

  defp repair(list, path, paths) when is_list(list) do
    {list, {_, paths}} =
      Enum.map_reduce(list, {0, paths}, fn item, {index, paths} ->
        {item, paths} = repair(item, "#{path}[#{index}]", paths)
        {item, {index + 1, paths}}
      end)

    {list, paths}
  end

  # Structs encode through their own `JSON.Encoder`; they are left as they are.
  defp repair(%_{} = struct, _path, paths), do: {struct, paths}

  defp repair(%{} = map, path, paths) do
    {pairs, paths} =
      Enum.map_reduce(map, paths, fn {key, value}, paths ->
        {key, paths} = repair(key, "#{path}.#{label(key)} (key)", paths)
        {value, paths} = repair(value, "#{path}.#{label(key)}", paths)
        {{key, value}, paths}
      end)

    {Map.new(pairs), paths}
  end

  defp repair(other, _path, paths), do: {other, paths}

  defp label(key) when is_binary(key), do: String.replace_invalid(key)
  defp label(key), do: inspect(key)

  defp keep(path, paths) when length(paths) < @kept_paths, do: [path | paths]
  defp keep(_path, paths), do: paths
end

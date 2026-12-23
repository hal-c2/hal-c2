defmodule HalC2.Test.Loaderless do
  @moduledoc """
  A program that passes the start check and still cannot be exec'd: `true` with the
  loader its ELF header names renamed away, as one built for another libc has it
  (hal-c2/hal-c2#2930).
  """

  @doc "Why no such program can be made here (for `@tag skip:`), or false."
  @spec unavailable() :: String.t() | false
  def unavailable, do: loader(true_bin()) == nil && "a static true names no loader"

  @doc "Writes one at `path` and returns the path; nil where `unavailable/0`."
  @spec copy(String.t()) :: String.t() | nil
  def copy(path) do
    program = true_bin()

    if loader = loader(program) do
      gone = String.replace(loader, "/ld-", "/xx-")
      File.write!(path, :binary.replace(program, loader, gone))
      File.chmod!(path, 0o755)
      path
    end
  end

  defp true_bin, do: "true" |> System.find_executable() |> File.read!()

  defp loader(program) do
    case Regex.run(~r{/[[:alnum:]_/.-]*/ld-[[:alnum:]_.-]+}, program) do
      [loader] -> loader
      nil -> nil
    end
  end
end

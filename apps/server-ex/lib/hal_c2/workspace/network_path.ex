defmodule HalC2.Workspace.NetworkPath do
  @moduledoc """
  Paths that name another machine or a device on Windows: `\\\\host\\share`, `//host/share`,
  `/\\host`, `\\\\?\\UNC\\…`. Windows signs in to the host with the user's credentials as soon
  as anything looks such a path up, so one an agent wrote in a reply, or a client asks for,
  is judged by its name alone, before any lookup. Only a project the user keeps on a share
  is read from one. On other systems these are ordinary paths.
  """

  @doc "Whether looking `path` up would reach another machine or a device."
  @spec network?(String.t()) :: boolean
  def network?(<<a, b, _::binary>>) when a in [?/, ?\\] and b in [?/, ?\\], do: windows?()
  # `\??\UNC\host`, the name `\\?\UNC\host` stands for.
  def network?(<<a, "??", b, _::binary>>) when a in [?/, ?\\] and b in [?/, ?\\], do: windows?()
  def network?(_path), do: false

  @doc """
  Whether `path` may be looked up for something that belongs to `roots`: any path that is
  no network path, and a network path in one of those of them that are on a share. A
  network path with a `.` or `..` in it is in none: Windows takes `\\\\?\\` paths as written.
  """
  @spec allowed?(String.t(), [String.t() | nil]) :: boolean
  def allowed?(path, roots) do
    not network?(path) or
      Enum.any?(roots, &(is_binary(&1) and network?(&1) and inside?(names(path), names(&1))))
  end

  @doc """
  Whether a client's `cwd` may be looked up: a folder on a share only in a project or
  worktree this MC has.
  """
  @spec known?(String.t()) :: boolean
  def known?(cwd), do: not network?(cwd) or allowed?(cwd, HalC2.Projects.roots())

  defp inside?(path, root),
    do: List.starts_with?(path, root) and Enum.all?(path, &(&1 not in [".", ".."]))

  # Windows tells no case apart, nor one separator from two.
  defp names(path), do: path |> String.downcase() |> String.split(["/", "\\"], trim: true)

  defp windows?, do: match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type()))
end

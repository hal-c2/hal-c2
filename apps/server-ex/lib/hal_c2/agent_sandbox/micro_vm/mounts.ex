defmodule HalC2.AgentSandbox.MicroVM.Mounts do
  @moduledoc """
  The host-checked mount plan for one microVM. Every requested path is expanded
  and every existing symlink resolved before a share is made. A path written as
  part of the workspace must still be inside the real workspace afterwards.
  """

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Paths

  @type mode :: :ro | :rw | :rw_no_delete
  @type mount :: %{host: String.t(), guest: String.t(), mode: mode, kind: :directory | :file}

  @spec resolve(map, [String.t()], [{String.t(), String.t()}]) ::
          {:ok, [mount]} | {:error, String.t()}
  def resolve(spec, argv, env) do
    lookup = AgentSandbox.lookup(env)
    home = HalC2.Paths.user_home()
    workspace = Path.expand(spec.workspace)

    with real_workspace when is_binary(real_workspace) <- HalC2.Paths.canonical(workspace),
         :ok <- require_directory(real_workspace, workspace) do
      entries =
        [{workspace, :rw, :directory, true}] ++
          Enum.map(
            spec.writable ++ AgentSandbox.provider_dirs_for(spec, lookup),
            &{&1, :rw, nil, false}
          ) ++
          Enum.map(Map.get(spec, :no_delete, []), &{&1, :rw_no_delete, nil, false}) ++
          Enum.map(
            spec.readable ++ launch_paths(argv, lookup, home, spec),
            &{&1, :ro, nil, false}
          ) ++
          Enum.map(spec.protected, &{&1, :ro, nil, false})

      entries
      |> Enum.uniq_by(fn {path, mode, _, _} -> {Path.expand(path), mode} end)
      |> Enum.reduce_while({:ok, []}, fn entry, {:ok, mounts} ->
        case mount(entry, workspace, real_workspace) do
          {:ok, mount} -> {:cont, {:ok, [mount | mounts]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, mounts} ->
          {:ok, mounts |> Enum.reverse() |> prune() |> group_home(home, spec) |> order()}

        error ->
          error
      end
    else
      nil -> {:error, "The agent microVM found a symlink loop in #{workspace}."}
      {:error, reason} -> {:error, reason}
    end
  end

  defp launch_paths(argv, lookup, home, spec) do
    argv
    |> Paths.for_launch(lookup, Map.get(spec, :review, false))
    |> Enum.filter(&AgentSandbox.within?(&1, home))
  end

  defp mount({path, mode, kind, workspace_path?}, workspace, real_workspace) do
    expanded = Path.expand(path)
    spelled_inside? = String.starts_with?(path, String.trim_trailing(workspace, "/") <> "/")
    workspace_child? = AgentSandbox.within?(expanded, workspace) or spelled_inside?

    case HalC2.Paths.canonical(expanded) do
      nil ->
        {:error, "The agent microVM found a symlink loop in #{expanded}."}

      real ->
        cond do
          workspace_path? and real != real_workspace ->
            {:error,
             "The workspace symlink #{expanded} resolves to #{real}, not #{real_workspace}."}

          workspace_child? and not AgentSandbox.within?(real, real_workspace) ->
            {:error, "The workspace mount #{expanded} escapes it through a symlink to #{real}."}

          mode in [:rw, :rw_no_delete] and real in ["/", Path.expand(home())] ->
            {:error, "The agent microVM refuses to share #{real} writable."}

          true ->
            kind = kind || kind(real, expanded)
            {:ok, %{host: real, guest: expanded, mode: mode, kind: kind}}
        end
    end
  end

  defp home, do: HalC2.Paths.user_home()

  defp kind(real, requested) do
    cond do
      File.dir?(real) -> :directory
      File.exists?(real) -> :file
      Path.basename(requested) in [".claude.json", ".git"] -> :file
      true -> :directory
    end
  end

  defp require_directory(real, requested) do
    if File.dir?(real),
      do: :ok,
      else: {:error, "The agent microVM workspace is not a directory: #{requested}."}
  end

  # A read-only parent already enforces a read-only child. Writable and
  # no-delete children stay mounted over their parents; read-only children do
  # too, since they narrow a writable parent.
  defp prune(mounts) do
    Enum.reject(mounts, fn mount ->
      mount.mode == :ro and
        Enum.any?(mounts, fn parent ->
          parent.mode == :ro and parent.kind == :directory and parent.host != mount.host and
            AgentSandbox.within?(mount.host, parent.host)
        end)
    end)
    |> Enum.uniq_by(&{&1.host, &1.guest, &1.mode, &1.kind})
  end

  # One daemon can carry every read-only path under home. The guest mounts that
  # share only in a root-only staging directory and binds each selected source. A
  # review runs a stranger's code, so not even its guest's root is given home: each
  # of its few paths is shared by itself.
  defp group_home(mounts, _home, %{review: true}), do: mounts

  defp group_home(mounts, home, _spec) do
    Enum.map(mounts, fn mount ->
      if mount.mode == :ro and AgentSandbox.within?(mount.host, home) do
        Map.merge(mount, %{share: home, source: Path.relative_to(mount.host, home)})
      else
        mount
      end
    end)
  end

  defp order(mounts) do
    Enum.sort_by(mounts, fn mount ->
      {mount.guest |> Path.split() |> length(), mount.guest}
    end)
  end

  @doc "Whether `operation` is allowed by `mode`."
  def allows?(:read, _mode), do: true
  def allows?(:write, mode), do: mode in [:rw, :rw_no_delete]
  def allows?(:delete, :rw), do: true
  def allows?(:delete, _mode), do: false
  def allows?(:rename, :rw), do: true
  def allows?(:rename, _mode), do: false
end

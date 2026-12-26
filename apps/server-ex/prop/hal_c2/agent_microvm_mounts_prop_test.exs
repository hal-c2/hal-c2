defmodule HalC2.AgentMicroVMMountsPropTest do
  @moduledoc """
  Mount paths are authorized only after canonicalization. Internal symlinks are
  shared where they lead; symlinks, `..` spellings and loops that escape the real
  workspace never become mounts. Independently, writes require `rw` or
  `rw_no_delete`, and deletion and rename require plain `rw`.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.Mounts

  property "symlink and parent traversal cannot turn a workspace path into an outside mount",
    numtests: HalC2.Prop.numtests(100) do
    forall kind <- oneof([:inside, :escape, :dotdot, :loop]) do
      dir =
        Path.join(
          System.tmp_dir!(),
          "microvm-mounts-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      workspace = Path.join(dir, "workspace")
      outside = Path.join(dir, "outside")
      real = Path.join(workspace, "real")
      File.mkdir_p!(real)
      File.mkdir_p!(outside)

      {path, expected} =
        case kind do
          :inside ->
            link = Path.join(workspace, "link")
            File.ln_s!(real, link)
            {link, :ok}

          :escape ->
            link = Path.join(workspace, "link")
            File.ln_s!(outside, link)
            {link, :error}

          :dotdot ->
            {workspace <> "/sub/../../outside", :error}

          :loop ->
            a = Path.join(workspace, "a")
            b = Path.join(workspace, "b")
            File.ln_s!(b, a)
            File.ln_s!(a, b)
            {a, :error}
        end

      result =
        try do
          Mounts.resolve(%{spec(workspace) | writable: [path]}, [], [])
        after
          File.rm_rf!(dir)
        end

      accepted? =
        case {expected, result} do
          {:ok, {:ok, mounts}} -> Enum.any?(mounts, &(&1.host == real))
          {:error, {:error, _}} -> true
          _ -> false
        end

      accepted?
      |> when_fail(IO.puts("#{kind}: #{inspect(result)}"))
      |> aggregate([kind])
    end
  end

  property "a review shares only the paths it was given, a file's folder at the widest",
    numtests: HalC2.Prop.numtests(100) do
    forall {tools, review?} <- {non_empty(list(tool())), boolean()} do
      dir =
        Path.join(
          System.tmp_dir!(),
          "microvm-shares-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      home = Path.join(dir, "home")
      workspace = Path.join(dir, "workspace")
      File.mkdir_p!(workspace)
      before = System.get_env("HOME")

      paths =
        for {kind, name} <- tools do
          path = Path.join([home, "tools", "#{kind}-#{name}"])
          File.mkdir_p!(Path.dirname(path))
          if kind == :file, do: File.write!(path, ""), else: File.mkdir_p!(path)
          path
        end

      result =
        try do
          System.put_env("HOME", home)
          Mounts.resolve(Map.put(%{spec(workspace) | readable: paths}, :review, review?), [], [])
        after
          if before, do: System.put_env("HOME", before), else: System.delete_env("HOME")
          File.rm_rf!(dir)
        end

      {:ok, mounts} = result

      # As the native launcher picks the folder a mount's daemon serves.
      shared =
        for %{mode: :ro} = mount <- mounts do
          mount[:share] || if(mount.kind == :file, do: Path.dirname(mount.host), else: mount.host)
        end

      ok? =
        if review?,
          do:
            home not in shared and Enum.all?(shared, &(&1 in [Path.join(home, "tools") | paths])),
          else: Enum.uniq(shared) == [home]

      ok?
      |> when_fail(IO.puts("#{review?}: #{inspect(mounts)}"))
      |> aggregate([review?])
    end
  end

  defp tool, do: {oneof([:file, :directory]), integer(0, 5)}

  property "write and delete decisions follow the mount mode",
    numtests: HalC2.Prop.numtests(100) do
    forall {mode, operation} <-
             {oneof([:ro, :rw, :rw_no_delete]), oneof([:read, :write, :delete, :rename])} do
      expected =
        case operation do
          :read -> true
          :write -> mode in [:rw, :rw_no_delete]
          op when op in [:delete, :rename] -> mode == :rw
        end

      Mounts.allows?(operation, mode) == expected
    end
  end

  defp spec(workspace) do
    %{
      driver: MicroVM,
      tier: "microvm",
      provider: "unknown",
      workspace: workspace,
      writable: [],
      readable: [],
      protected: [],
      no_delete: [],
      hosts: [],
      endpoint: %{socket: "/run/egress/s"},
      mc_port: 3780,
      key: "key"
    }
  end
end

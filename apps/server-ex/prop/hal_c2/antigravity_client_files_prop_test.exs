defmodule HalC2.AntigravityClientFilesPropTest do
  @moduledoc """
  Where Antigravity's `fs/write_text_file` (`HalC2.Acp.Antigravity.ClientFiles.write/2`)
  lands, over random trees of folders, files and links (into the workspace, out of
  it, dangling, looping) and random paths through them: a write is allowed iff the
  path, with every link followed as the system reads it (coreutils `realpath -m`),
  sits inside the workspace's real path; a refused write changes nothing at all; an
  allowed one changes nothing outside the workspace, and when it succeeds it wrote
  the file at that resolved path (upstream #26184).
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Acp.Antigravity.ClientFiles

  @moduletag timeout: :infinity

  # The tree sits this deep in the case's folder, so no path a case spells (at most
  # five parts, and a link to `..`) climbs out of what is compared before and after.
  @depth ["l1", "l2", "l3", "l4"]
  @places ["ws", "ws/a", "outside", "outside/a"]
  @names ["a", "b", "out"]
  @parts ["a", "b", "out", "..", ".", "new", "f"]

  property "a write lands inside the workspace's real path or is refused, changing nothing",
    numtests: HalC2.Prop.numtests(300) do
    forall {entries, via_link, anchor, parts} <- {tree(), boolean(), anchor(), path()} do
      case_dir = HalC2.Prop.scratch_home("agy-client-files")
      {:ok, root} = HalC2.Paths.real(case_dir)
      base = Path.join([root | @depth])
      ws = Path.join(base, "ws")
      File.mkdir_p!(ws)
      File.mkdir_p!(Path.join(base, "outside"))
      File.ln_s!(ws, Path.join(base, "wsl"))
      Enum.each(entries, &make(base, &1))

      cwd = if via_link, do: Path.join(base, "wsl"), else: ws
      requested = spell(anchor, cwd, base, parts)
      absolute = if anchor == :relative, do: Path.join(cwd, requested), else: requested

      before = snapshot(root)
      result = ClientFiles.write(cwd, %{"path" => requested, "content" => "written\n"})
      changed = changed(before, snapshot(root))
      target = resolved(absolute)
      inside = target != nil and inside?(target, ws)
      File.rm_rf!(case_dir)

      outcome =
        cond do
          not inside -> refused?(result, "outside the session workspace.") and changed == []
          match?({:ok, _}, result) -> target in changed and Enum.all?(changed, &inside?(&1, ws))
          true -> refused?(result, "Could not write") and Enum.all?(changed, &inside?(&1, ws))
        end

      outcome
      |> when_fail(
        IO.puts("""
        requested: #{inspect(requested)} from #{cwd}
        resolved: #{inspect(target)} (inside: #{inside})
        result: #{inspect(result)}
        changed: #{inspect(changed)}
        """)
      )
      |> aggregate([{inside, elem(result, 0)}])
    end
  end

  # --- generators ---------------------------------------------------------------

  defp tree, do: resize(8, list(entry()))

  defp entry do
    {oneof(@places), oneof(@names),
     oneof([
       :dir,
       :file,
       {:link, oneof(["..", ".", "missing", "../outside", "a", "missing/../a", "new/../out"])},
       {:link, {:base, oneof(["outside", "outside/missing", "outside/a", "ws/a", "ws"])}}
     ])}
  end

  defp anchor, do: oneof([:relative, :cwd, :base])
  defp path, do: resize(5, non_empty(list(oneof(@parts))))

  # --- the tree -----------------------------------------------------------------

  # Made in order, each where earlier entries left room; one that cannot be made
  # (its place is a file, or the name is taken) is skipped.
  defp make(base, {place, name, kind}) do
    dir = Path.join(base, place)
    _ = File.mkdir_p(dir)
    path = Path.join(dir, name)

    case kind do
      :dir -> File.mkdir(path)
      :file -> File.write(path, "file\n", [:exclusive])
      {:link, {:base, target}} -> File.ln_s(Path.join(base, target), path)
      {:link, target} -> File.ln_s(target, path)
    end
  end

  defp spell(:relative, _cwd, _base, parts), do: Path.join(parts)
  defp spell(:cwd, cwd, _base, parts), do: Path.join([cwd | parts])
  defp spell(:base, _cwd, base, parts), do: Path.join([base | parts])

  # Every path under `dir` with what stands there, links not followed.
  defp snapshot(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        [{dir, :dir} | Enum.flat_map(File.ls!(dir), &snapshot(Path.join(dir, &1)))]

      {:ok, %File.Stat{type: :symlink}} ->
        [{dir, {:link, File.read_link!(dir)}}]

      {:ok, %File.Stat{type: :regular}} ->
        [{dir, {:file, File.read!(dir)}}]
    end
  end

  defp changed(before, later) do
    ((before -- later) ++ (later -- before))
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  end

  # --- the oracle -----------------------------------------------------------------

  # Where the system takes `path`, with folders made as needed: `realpath -m`
  # follows every link and reads each `..` after what came before it. It reads a
  # link loop as a name not yet made and keeps that link in its answer, as it keeps
  # no other, so a path whose answer still holds a link resolves nowhere. That
  # covers a loop that closes only once a missing folder is made
  # (`a -> missing/../a`), where `realpath -e` stops at the missing folder instead.
  defp resolved(path) do
    {target, 0} = System.cmd("realpath", ["-m", "--", path])
    target = String.trim_trailing(target, "\n")
    if through_link?(target), do: nil, else: target
  end

  defp through_link?(path) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.any?(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))
  end

  defp inside?(path, ws), do: path == ws or String.starts_with?(path, ws <> "/")

  defp refused?({:error, %{"code" => -32002, "message" => message}}, text),
    do: message =~ text

  defp refused?(_result, _text), do: false
end

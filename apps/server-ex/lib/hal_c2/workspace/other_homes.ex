defmodule HalC2.Workspace.OtherHomes do
  @moduledoc """
  The directories of other MCs inside a repository, known by the marker each MC leaves
  in its own (`HalC2.HomeMarker`). `HalC2.Workspace.git_scope/1` leaves them out of what
  git is asked, and `HalC2.Workspace.mc_protected?/1` keeps clients out of them.

  An agent can write a marker, and a cloned repository can bring one, so that one must
  not hide work from the user's review. A folder counts as an MC's only

    * strictly inside a repository, and not as the top of one;
    * while git tracks nothing in it, in the index or in HEAD: whatever git has of the
      project shows as it did, a marker that is committed included. `git add -f` is thus
      the way to have the files of a marked folder after all.

  What is left is a folder of new files, which could as well hide itself with a
  `.gitignore` of its own. A commit that leaves one out says so
  (`HalC2.GitActions`), and a restore of a checkpoint that holds files of one is
  refused (`HalC2.Checkpoint`).
  """

  alias HalC2.{Git, HomeMarker, Workspace}

  # More of them in one repository than anyone runs MCs, or more pathspecs than a git
  # command has room for: then none counts, rather than have every git there fail.
  @most 64

  # Far more than git needs, for a question asked while a client waits for a file.
  @ask_ms 10_000

  @doc """
  The other MCs' directories in the repository at `top`, from its top and in path order;
  none is inside another. `untracked` are the untracked files git listed there, when the
  caller has them all; else git is asked for the markers among them, which reads what
  a status does and no ignored folder. `own` are this MC's directories, which are none of
  them.
  """
  @spec in_repository(Path.t(), [Path.t()], [String.t()] | nil) :: [String.t()]
  def in_repository(top, own, untracked \\ nil) do
    marked =
      for path <- untracked || markers(top),
          String.ends_with?(path, "/" <> HomeMarker.name()),
          # No argument of a git command can be another name: such a folder shows, as new files.
          String.valid?(path),
          uniq: true,
          do: Path.dirname(path)

    if length(marked) > @most do
      []
    else
      marked
      |> Enum.reject(&(Path.join(top, &1) in own))
      |> Enum.sort()
      |> Enum.filter(&(HomeMarker.in?(Path.join(top, &1)) and untracked?(top, &1) == true))
      |> outermost()
    end
  end

  @doc """
  The other MCs' directories that hold any of `paths` (real ones), or are one of them.
  Git is asked about a marked folder alone. One it cannot answer for counts, as this
  keeps an MC's credentials from clients.
  """
  @spec holding([Path.t()], [Path.t()]) :: [Path.t()]
  def holding(paths, own) do
    for dir <- folders(paths),
        HomeMarker.in?(dir),
        dir not in own,
        not Workspace.repository?(dir),
        top = Workspace.repository_top(Path.dirname(dir)),
        untracked?(top, Path.relative_to(dir, top)) != false,
        do: dir
  end

  @doc "The most pathspecs other MCs' directories may add to a git command."
  def most, do: @most

  @doc "The name of a folder as a message to the user has it: whoever marked it chose it."
  def named(dir), do: String.replace(dir, ~r/[[:cntrl:]]/u, "\uFFFD")

  @doc """
  The markers git lists among the untracked files of the repository at `top`, whoever wrote
  them; none when the listing fails. `opts` are `HalC2.Git.run/3`'s.
  """
  @spec markers(Path.t(), keyword) :: [String.t()]
  def markers(top, opts \\ []) do
    args =
      ~w(ls-files --others --exclude-standard -z --) ++ [":(top,glob)**/#{HomeMarker.name()}"]

    case Git.run(top, args, opts) do
      {:ok, %{status: 0, truncated: false, out: out}} -> String.split(out, <<0>>, trim: true)
      _ -> []
    end
  end

  # Whether git has no file under `dir`, in the index or in HEAD; nil when it cannot say.
  defp untracked?(top, dir) do
    list = fn tree ->
      args = ~w(ls-files --cached -z) ++ tree ++ ["--", ":(top,literal)" <> dir]
      Git.run(top, args, max_bytes: 4096, timeout: @ask_ms)
    end

    case list.(["--with-tree=HEAD"]) do
      {:ok, %{status: status, truncated: false}} when status != 0 ->
        # Before the first commit there is no HEAD to look in.
        with {:ok, %{status: 1}} <-
               Git.run(top, ~w(rev-parse --verify --quiet HEAD), timeout: @ask_ms),
             {:ok, %{status: 0, out: out}} <- list.([]) do
          out == ""
        else
          _ -> nil
        end

      {:ok, %{out: out}} ->
        out == ""

      {:error, _} ->
        nil
    end
  end

  defp outermost(dirs) do
    dirs
    |> Enum.reduce([], fn dir, kept ->
      if Enum.any?(kept, &Workspace.within?(&1, dir)), do: kept, else: [dir | kept]
    end)
    |> Enum.reverse()
  end

  # `paths` and every folder above them, each once.
  defp folders(paths) do
    Enum.reduce(paths, MapSet.new(), &with_above(&1, &2))
  end

  defp with_above(path, seen) do
    if MapSet.member?(seen, path) or Path.dirname(path) == path,
      do: seen,
      else: with_above(Path.dirname(path), MapSet.put(seen, path))
  end
end

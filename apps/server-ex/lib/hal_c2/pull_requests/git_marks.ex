defmodule HalC2.PullRequests.GitMarks do
  @moduledoc """
  What an answer git gave rests on, told from the files git keeps it in, so a sweep can
  see that nothing changed without running git. A mark is taken before the answer is
  read: a change made meanwhile leaves the answer with an old mark, and it is read again.
  Nil where the files cannot tell, which git is asked about every time.
  """

  alias HalC2.AgentSessions

  @doc """
  The mark of `worktree`'s HEAD and its reflog, which every commit, reset and branch
  switch there changes. A repository that keeps no reflog has one too: its log is absent
  until git starts it.
  """
  def head(worktree) do
    with git_dir when git_dir != nil <- AgentSessions.git_dir(worktree),
         {:ok, head} <- AgentSessions.read_regular(Path.join(git_dir, "HEAD")),
         {:ok, log} <- head_log(git_dir, head),
         do: {git_dir, head, log},
         else: (_ -> nil)
  end

  # A reftable repository keeps HEAD and its log in tables, listed in a file each write
  # replaces; its HEAD file names `.invalid`, for a git that does not know of them.
  defp head_log(git_dir, "ref: refs/heads/.invalid" <> _),
    do: AgentSessions.read_regular(Path.join([git_dir, "reftable", "tables.list"]))

  # An entry is appended, and an expired one is dropped by replacing the file.
  defp head_log(git_dir, _head) do
    case File.stat(Path.join([git_dir, "logs", "HEAD"])) do
      {:ok, stat} -> {:ok, {stat.inode, stat.size, stat.mtime}}
      {:error, :enoent} -> {:ok, nil}
      error -> error
    end
  end

  @doc """
  The mark of the configuration git reads in `root`: its repository's, the user's and the
  system's, with the files they include. Asks git which files those are; `config?/2` then
  needs only to read them. A user's or system's first configuration file is not noticed
  until one of the others changes.
  """
  def config(root) do
    checkout = AgentSessions.checkout_of(root)

    with {:ok, out} <-
           HalC2.Git.ok(root, ~w(config --list --show-origin --name-only -z)) do
      # `origin\0key\0` for each setting. The repository's own files are named from the
      # top of its checkout.
      top = if checkout, do: elem(checkout, 0), else: root

      files =
        for ["file:" <> path, _key] <- out |> String.split("\0") |> Enum.chunk_every(2),
            uniq: true,
            do: Path.expand(path, top)

      if digests = digests(files), do: {checkout, digests}
    else
      _ -> nil
    end
  end

  @doc "Whether `mark` (`config/1`) is still the mark of `root`'s configuration."
  def config?(root, {checkout, digests}),
    do: AgentSessions.checkout_of(root) == checkout and digests(Map.keys(digests)) == digests

  # Told by content: a file rewritten in place within a second can look the same.
  defp digests(files) do
    Enum.reduce_while(files, %{}, fn file, digests ->
      case AgentSessions.read_regular(file) do
        {:ok, text} -> {:cont, Map.put(digests, file, :crypto.hash(:sha256, text))}
        _ -> {:halt, nil}
      end
    end)
  end
end

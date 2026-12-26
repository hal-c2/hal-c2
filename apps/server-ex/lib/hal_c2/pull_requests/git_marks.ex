defmodule HalC2.PullRequests.GitMarks do
  @moduledoc """
  What an answer git gave rests on, told from the files git keeps it in, so a sweep can
  see that nothing changed without running git. A mark is taken before the answer is
  read: a change made meanwhile leaves the answer with an old mark, and it is read again.
  Where the files cannot tell there is no mark to go by, and git is asked every time.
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
  The mark of the ref that names `origin`'s default branch, for the checkout `dir` is in.
  A reftable repository keeps it with every other ref, so there any of them changing
  changes the mark.
  """
  def default_branch(dir) do
    with {_top, repository, _linked?} <- AgentSessions.checkout_of(dir) do
      for file <- ["reftable/tables.list", "refs/remotes/origin/HEAD"],
          do: repository |> Path.join(file) |> content()
    end
  end

  @doc """
  The mark of the configuration git reads in `root`: its repository's, the user's and the
  system's, with the files they include, there or not. Asks git which files those are;
  `config?/2` then needs only to read them. `{:ok, mark}`; `{:conditional, mark}` when one
  of them has an `includeIf`, whose answer rests on more than files (the branch, say), so
  that while the mark holds the configuration must still be asked for; or nil when git
  could not say, or the files changed meanwhile.

  Not seen: the first setting in a system configuration kept elsewhere than in
  `/etc/gitconfig` (Homebrew's git), until one of the other files changes.
  """
  def config(root) do
    with {top, _repository, _linked?} = checkout <- AgentSessions.checkout_of(root),
         {:ok, {conditional?, files}} = named <- config_files(root, top),
         digests = digests(files),
         # A file included after git named them would be missing from the mark for good.
         ^named <- config_files(root, top),
         do: {if(conditional?, do: :conditional, else: :ok), {checkout, digests}},
         else: (_ -> nil)
  end

  @doc "Whether `mark` (`config/1`) is still the mark of `root`'s configuration."
  def config?(root, {checkout, digests}),
    do: AgentSessions.checkout_of(root) == checkout and digests(Map.keys(digests)) == digests

  # `{:ok, {whether one has an includeIf, files}}`. Values can be secrets, so git is asked for
  # those of `include.path` alone.
  defp config_files(root, top) do
    with {:ok, settings} <- git_config(root, ~w(--list --name-only)),
         {:ok, includes} <- includes(root, settings) do
      named = for ["file:" <> file, _key] <- settings, uniq: true, do: Path.absname(file, top)

      # Relative to the file that names it.
      included =
        for [origin, target] <- includes do
          file = origin |> String.replace_prefix("file:", "") |> Path.absname(top)
          Path.absname(target, Path.dirname(file))
        end

      conditional? = Enum.any?(settings, &match?([_, "includeif." <> _], &1))
      {:ok, {conditional?, Enum.uniq(named ++ included ++ places(top))}}
    end
  end

  # Git leaves out a file that is absent or has no setting, so the included ones are read
  # off what includes them. It resolves `~/` itself.
  defp includes(root, settings) do
    if Enum.any?(settings, &match?([_, "include.path"], &1)),
      do: git_config(root, ~w(--type=path --get-all include.path)),
      else: {:ok, []}
  end

  # `[origin, key or value]` of each setting.
  defp git_config(root, args) do
    with {:ok, out} <- HalC2.Git.ok(root, ~w(config --show-origin -z) ++ args),
         do: {:ok, out |> String.split("\0") |> Enum.chunk_every(2, 2, :discard)}
  end

  # Where git looks for a configuration nothing includes, beside the repository's own.
  defp places(top) do
    home = System.get_env("HOME", "/")

    xdg =
      with dir when dir in [nil, ""] <- System.get_env("XDG_CONFIG_HOME"), do: "#{home}/.config"

    user =
      case System.get_env("GIT_CONFIG_GLOBAL") do
        nil -> ["#{home}/.gitconfig", "#{xdg}/git/config"]
        file -> [file]
      end

    [
      System.get_env("GIT_CONFIG_SYSTEM", "/etc/gitconfig"),
      Path.join(AgentSessions.git_dir(top), "config.worktree") | user
    ]
  end

  defp digests(files), do: Map.new(files, &{&1, content(&1)})

  # Told by content: a file rewritten in place within a second can look the same. One that
  # cannot be read is told by why: git, run as the same user, gets no more from it.
  defp content(file) do
    case AgentSessions.read_regular(file) do
      {:ok, text} -> :crypto.hash(:sha256, text)
      {:error, reason} -> reason
    end
  end
end

defmodule HalC2.AgentSandbox.Paths do
  @moduledoc """
  Which folders a sandboxed agent sees beyond the system: the home folder is hidden, so
  what the agent runs from there (toolchains, the provider's own install, HAL-C2's code
  that launches some providers) is shown read-only, and the checkout's git folders are
  writable with the parts that would run code outside the sandbox kept read-only.
  """

  alias HalC2.AgentSandbox

  # Toolchain folders under the home folder that programs on PATH resolve into.
  @toolchains ~w(.local/share/mise .config/mise .local/share/rtx .cargo .rustup .bun
                 .npm-global .nvm .volta .local/share/pnpm .local/share/fnm go .deno .pyenv
                 .rbenv .asdf .local/share/uv .local/lib)

  # Holds the user's `[env]`, tokens included. A review starts no shim that would read it
  # (`HalC2.AgentSandbox.Shim`).
  @mise_config ".config/mise"

  # User git settings: exposed in project sandboxes (so commits carry the user's author
  # identity), omitted in untrusted code-review sandboxes (which may point to credential
  # helpers or host git hooks).
  @git_config ~w(.gitconfig .config/git)

  @doc """
  The folders every sandboxed agent may read under the hidden home folder: toolchains,
  the user's git settings, and the MC's code and managed provider runtimes. Only those
  that exist.
  """
  @spec readable() :: [String.t()]
  def readable do
    home = HalC2.Paths.user_home()

    mc =
      [
        :code.root_dir() |> to_string(),
        checkout_root(),
        Path.join(HalC2.Paths.data_dir(), "providers"),
        HalC2.Attachments.dir()
      ]

    (Enum.map(@toolchains ++ @git_config, &Path.join(home, &1)) ++ mc)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.filter(&File.exists?/1)
    |> Enum.uniq()
  end

  @doc """
  The read-only folders a code-review sandbox shows under the hidden home folder:
  toolchains and the MC's own code/sidecars, without the user's mise config (its
  `[env]`), git config (credential helpers), other threads' attachments, or other
  providers' managed folders (the reviewing agent's own provider folders are mounted
  explicitly).
  """
  @spec readable_for_review() :: [String.t()]
  def readable_for_review do
    home = HalC2.Paths.user_home()

    mc =
      [
        :code.root_dir() |> to_string(),
        checkout_root()
      ]

    (Enum.map(@toolchains -- [@mise_config], &Path.join(home, &1)) ++ mc)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.filter(&File.exists?/1)
    |> Enum.uniq()
  end

  @doc """
  The MC's own folders (config, data with its attachments, state, cache) that lie
  outside the home folder, as an OS-service install keeps them. A sandbox hides the
  whole home folder already; a review sandbox hides these too, and binds back only
  what the spec names inside them (the checkout, its git folders, the review home).
  """
  @spec hidden_for_review() :: [String.t()]
  def hidden_for_review do
    home = HalC2.Paths.user_home()

    dirs =
      [
        HalC2.Paths.config_dir(),
        HalC2.Paths.data_dir(),
        HalC2.Attachments.dir(),
        HalC2.Paths.state_dir(),
        HalC2.Paths.cache_dir()
      ]
      # A folder reached through a symlink is hidden at both spellings.
      |> Enum.flat_map(&[Path.expand(&1), real(&1)])
      |> Enum.reject(&HalC2.AgentSandbox.within?(&1, home))
      |> Enum.filter(&File.dir?/1)
      |> Enum.uniq()

    Enum.reject(dirs, fn dir ->
      Enum.any?(dirs, &(&1 != dir and HalC2.AgentSandbox.within?(dir, &1)))
    end)
  end

  # The repository an MC run from a checkout lives in, which holds the sidecars some
  # providers start from (Cursor's `packages/cursor-acp`).
  defp checkout_root do
    root = Path.expand("../../../../..", __DIR__)
    if File.dir?(Path.join(root, "apps/server-ex")), do: root
  end

  @doc """
  The read-only folders a launch adds for `argv` and its `PATH`: the PATH entries under
  the home folder, and where the program and the absolute paths in its arguments
  resolve to.
  """
  @spec for_launch([String.t()], (String.t() -> String.t() | nil)) :: [String.t()]
  def for_launch([program | args], lookup) do
    home = HalC2.Paths.user_home()

    path_dirs =
      (lookup.("PATH") || "")
      |> String.split(":", trim: true)
      |> Enum.filter(&(AgentSandbox.within?(&1, home) and Path.expand(&1) != Path.expand(home)))

    executable =
      case find(program, lookup) do
        nil -> []
        path -> [path, resolve(path)]
      end

    files =
      for arg <- args,
          String.starts_with?(arg, "/"),
          File.exists?(arg),
          path <- [arg, resolve(arg)],
          do: path

    (executable ++ files)
    |> Enum.map(&shown(&1, home))
    |> Enum.concat(path_dirs)
    |> Enum.map(&Path.expand/1)
    |> Enum.filter(&File.exists?/1)
    |> Enum.uniq()
  end

  def for_launch([], _lookup), do: []

  # A file's folder, unless that is the home folder or above it: then the file alone.
  defp shown(path, home) do
    dir = Path.dirname(path)
    if AgentSandbox.within?(home, dir), do: path, else: dir
  end

  defp find(program, lookup) do
    if String.contains?(program, "/"),
      do: Path.expand(program),
      else: find_on_path(program, lookup.("PATH") || "")
  end

  defp find_on_path(program, path) do
    path
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(&1, program))
    |> Enum.find(&File.regular?/1)
  end

  @doc "Where `path` leads after following its symlinks, at most 32 of them."
  @spec resolve(String.t(), non_neg_integer) :: String.t()
  def resolve(path, hops \\ 32)
  def resolve(path, 0), do: path

  def resolve(path, hops) do
    case :file.read_link_all(String.to_charlist(path)) do
      {:ok, target} -> resolve(Path.expand(to_string(target), Path.dirname(path)), hops - 1)
      _ -> path
    end
  end

  @doc "`path` with every symlink along it followed, as `realpath` would give it."
  @spec real(String.t()) :: String.t()
  def real(path), do: path |> follow() |> elem(0)

  @doc """
  Where `path` leads (`real/1`), and every symlink on the way there, each at its real
  place: whoever can write one of those chooses where `path` leads.
  """
  @spec follow(String.t()) :: {String.t(), [String.t()]}
  def follow(path) do
    [root | parts] = path |> Path.expand() |> Path.split()
    follow(parts, root, 40, [])
  end

  # `at` is without symlinks, so `..` is the folder above it. At most `hops` links in all,
  # as many as Linux follows: a link's target leads through more.
  defp follow([], at, _hops, links), do: {at, links}
  defp follow([".." | parts], at, hops, links), do: follow(parts, Path.dirname(at), hops, links)
  defp follow(["." | parts], at, hops, links), do: follow(parts, at, hops, links)

  defp follow([part | parts], at, hops, links) do
    path = Path.join(at, part)

    case hops > 0 and :file.read_link_all(String.to_charlist(path)) do
      {:ok, target} ->
        case target |> to_string() |> Path.split() do
          ["/" | target] -> follow(target ++ parts, "/", hops - 1, [path | links])
          target -> follow(target ++ parts, at, hops - 1, [path | links])
        end

      _ ->
        follow(parts, path, hops, links)
    end
  end

  @doc """
  The checkout's git folders: `writable` (its repository's folder, which a commit
  writes, and a linked worktree's own) and `protected`, the parts that would run code
  when HAL-C2 or the user runs git outside the sandbox (settings, hooks, the `.git`
  file that says where the repository is), which stay read-only. Empty outside git.
  """
  @spec git(String.t()) :: %{writable: [String.t()], protected: [String.t()]}
  def git(workspace) do
    case System.cmd(
           "env",
           HalC2.Git.env_prefix_args() ++
             ~w(git rev-parse --path-format=absolute --git-common-dir --git-dir),
           cd: workspace,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        dirs = output |> String.split("\n", trim: true) |> Enum.uniq()
        dot_git = Path.join(workspace, ".git")

        protected =
          Enum.flat_map(
            dirs,
            &[Path.join(&1, "config"), Path.join(&1, "config.worktree"), Path.join(&1, "hooks")]
          ) ++
            if(File.regular?(dot_git), do: [dot_git], else: [])

        %{
          writable: Enum.reject(dirs, &AgentSandbox.within?(&1, workspace)),
          protected: Enum.filter(protected, &File.exists?/1)
        }

      _ ->
        %{writable: [], protected: []}
    end
  rescue
    _ in ErlangError -> %{writable: [], protected: []}
  end
end

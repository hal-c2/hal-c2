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

  # User git settings, so a project's agent commits as the user.
  @git_config ~w(.gitconfig .config/git)

  # The parts of those toolchains a review sees: the ones that hold programs. The folders
  # around them hold sign-ins (`.cargo/credentials.toml`, `.local/share/uv/credentials`)
  # and downloaded packages, private ones included. A part ending in `*` stands for every
  # name that starts so.
  @review_toolchains ~w(
    .local/share/mise/installs .local/share/mise/shims
    .local/share/rtx/installs .local/share/rtx/shims
    .cargo/bin .rustup/toolchains .rustup/settings.toml
    .bun/bin .bun/install/global
    .npm-global/bin .npm-global/lib
    .nvm/versions .nvm/alias
    .volta/bin .volta/tools
    .local/share/pnpm/bin .local/share/pnpm/global .local/share/pnpm/.tools
    .local/share/pnpm/nodejs .local/share/pnpm/store/*/links
    .local/share/fnm/node-versions .local/share/fnm/aliases
    go/bin go/pkg/mod/golang.org/toolchain@*
    .deno/bin
    .pyenv/bin .pyenv/libexec .pyenv/shims .pyenv/versions .pyenv/version
    .rbenv/bin .rbenv/libexec .rbenv/shims .rbenv/versions .rbenv/version
    .asdf/bin .asdf/lib .asdf/installs .asdf/plugins .asdf/shims .asdf/asdf.sh
    .local/share/uv/python .local/share/uv/tools
    .local/lib/node_modules .local/lib/python*
  )

  # Where `npm config set --global` writes a registry's token: beside the programs of the
  # Node it belongs to.
  @review_npmrc ~w(
    .local/share/mise/installs/node/*/etc/npmrc
    .local/share/rtx/installs/node/*/etc/npmrc
    .nvm/versions/node/*/etc/npmrc
    .volta/tools/image/node/*/etc/npmrc
    .local/share/pnpm/nodejs/*/etc/npmrc
    .local/share/fnm/node-versions/*/installation/etc/npmrc
    .local/share/fnm/aliases/*/etc/npmrc
    .asdf/installs/nodejs/*/etc/npmrc .asdf/installs/nodejs/*/.npm/etc/npmrc
  )

  # The same file of a Node the system has.
  @system_npmrc ~w(/etc/npmrc /usr/etc/npmrc /usr/local/etc/npmrc
                   /home/linuxbrew/.linuxbrew/etc/npmrc)

  # The system a review sees, where a project's agent sees all of `/`: programs, their
  # libraries and settings. Not other users' homes, mounted drives, `/var` or `/srv`.
  @review_system ~w(/usr /bin /sbin /lib /lib32 /lib64 /libx32 /etc /opt /nix /gnu /var/guix
                    /var/lib/ca-certificates /home/linuxbrew/.linuxbrew)

  # Names of folders that hold programs and nothing else.
  @program_dirs ~w(bin sbin .bin shims)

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
        code_root(),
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
  What a code-review sandbox shows read-only under the hidden home folder: the parts of
  the toolchains that hold programs. Not their sign-ins and downloaded packages, the
  user's mise and git settings, nor anything of the MC's: its code (a checkout's `.env`
  and scratch homes, a release's cluster cookie), attachments or providers' folders. What
  the review starts is shown by `for_launch/3`.
  """
  @spec readable_for_review() :: [String.t()]
  def readable_for_review do
    home = HalC2.Paths.user_home()
    npmrc = Enum.flat_map(@review_npmrc, &named(home, Path.split(&1)))

    @review_toolchains
    |> Enum.flat_map(&named(home, Path.split(&1)))
    |> Enum.flat_map(&without(&1, npmrc))
    |> Enum.uniq()
  end

  @doc "The system folders a code-review sandbox shows read-only, those that exist."
  @spec system_for_review() :: [String.t()]
  def system_for_review, do: Enum.filter(@review_system, &File.exists?/1)

  @doc "The files among those that may hold a registry's token, which a review must not read."
  @spec hidden_system_for_review() :: [String.t()]
  def hidden_system_for_review, do: Enum.filter(@system_npmrc, &File.exists?/1)

  @doc """
  What a review sees of the tool installed in `dir`: the folder, or what is in it but for
  a registry's token (`etc/npmrc`).
  """
  @spec install_for_review(String.t()) :: [String.t()]
  def install_for_review(dir), do: without(dir, named(dir, ["etc", "npmrc"]))

  # The paths under `dir` that `parts` names, those that exist.
  defp named(dir, []), do: if(File.exists?(dir), do: [dir], else: [])

  defp named(dir, [part | rest]) do
    if String.ends_with?(part, "*") do
      start = String.trim_trailing(part, "*")
      for name <- ls(dir), String.starts_with?(name, start), do: Path.join(dir, name)
    else
      [Path.join(dir, part)]
    end
    |> Enum.flat_map(&named(&1, rest))
  end

  # `path` without the files `hidden` inside it: the path itself when there are none, else
  # what is beside them.
  defp without(path, hidden) do
    case Enum.filter(hidden, &AgentSandbox.within?(&1, path)) do
      [] -> [path]
      inside -> if path in inside, do: [], else: children(path, inside)
    end
  end

  defp children(dir, hidden),
    do: dir |> ls() |> Enum.flat_map(&without(Path.join(dir, &1), hidden))

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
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
  defp code_root do
    root = Path.expand("../../../../..", __DIR__)
    if File.dir?(Path.join(root, "apps/server-ex")), do: root
  end

  @doc """
  The read-only folders a launch adds for `argv` and its `PATH`: the PATH entries under
  the home folder, and where the program and the absolute paths in its arguments
  resolve to.

  For a review (`review?`) only what it runs: of the PATH the folders named for programs
  (`bin`), the program's own folder, a path in the arguments alone, and for a script of an
  npm package the packages it loads. Never a folder that holds the user's other files.
  """
  @spec for_launch([String.t()], (String.t() -> String.t() | nil), boolean) :: [String.t()]
  def for_launch(argv, lookup, review? \\ false)

  def for_launch(argv, lookup, true) do
    home = HalC2.Paths.user_home()
    {program, args} = command(argv)

    path =
      for dir <- String.split(lookup.("PATH") || "", ":", trim: true), program_dir?(dir), do: dir

    programs =
      for found <- List.wrap(program && find(program, lookup)),
          file <- [found, resolve(found)],
          shown <- beside(file, home),
          do: shown

    named =
      for "/" <> _ = arg <- args, path <- [arg, resolve(arg)], do: packages(path) || path

    (programs ++ path ++ named)
    |> Enum.map(&Path.expand/1)
    # Never the home folder, nor one it is in.
    |> Enum.reject(
      &(AgentSandbox.within?(home, &1) or AgentSandbox.within?(real(home), real(&1)))
    )
    |> Enum.filter(&match?({:ok, _}, HalC2.Executable.stat(&1)))
    |> Enum.uniq()
  end

  def for_launch([program | args], lookup, false) do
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

  def for_launch([], _lookup, false), do: []

  # The program of `argv` and its arguments, past an `env` that only changes variables.
  # A microVM's launch names the guest's own `env` by its path.
  defp command([env | rest]) when env in ["env", "/usr/bin/env"], do: command_in_env(rest)
  defp command([program | args]), do: {program, args}
  defp command([]), do: {nil, []}

  defp command_in_env(["-u", _name | rest]), do: command_in_env(rest)

  defp command_in_env([word | rest] = argv),
    do: if(word =~ ~r/\A\w+=/, do: command_in_env(rest), else: command(argv))

  defp command_in_env([]), do: {nil, []}

  # A program with what it loads and starts from beside it: its folder. Of one that holds
  # more than the program (`shared?/2`), only the programs.
  defp beside(file, home) do
    dir = Path.dirname(file)

    cond do
      packages = packages(file) -> [packages]
      program_dir?(dir) or not shared?(dir, home) -> [dir]
      true -> [file | for(name <- ls(dir), path = Path.join(dir, name), program?(path), do: path)]
    end
  end

  # The home folder or one above it, a folder right inside it (a project, or a program's
  # settings and sign-in), or the top of a drive.
  defp shared?(dir, home) do
    real = real(dir)

    AgentSandbox.within?(home, dir) or AgentSandbox.within?(real(home), real) or
      Path.dirname(dir) == home or Path.dirname(real) == real(home) or
      device(real) != device(Path.dirname(real))
  end

  defp device(dir) do
    case File.stat(dir) do
      {:ok, stat} -> stat.major_device
      {:error, _} -> nil
    end
  end

  # The outermost `node_modules` that `path` is in, or nil.
  defp packages(path) do
    case path |> Path.split() |> Enum.split_while(&(&1 != "node_modules")) do
      {_, []} -> nil
      {above, _} -> Path.join(above ++ ["node_modules"])
    end
  end

  defp program_dir?(dir),
    do: Path.type(dir) == :absolute and Path.basename(dir) in @program_dirs

  defp program?(path),
    do:
      match?({:ok, %{type: :regular}}, File.stat(path)) and
        HalC2.ProviderInstall.executable?(path)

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
    |> Enum.find(&HalC2.Executable.regular?/1)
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

  @typedoc """
  A repository `repository/2` found: the checkout's root (`top`), its git folder (`dir`)
  and the folder its linked worktrees share (`common`, the same one outside those).
  """
  @type repository :: %{top: String.t(), dir: String.t(), common: String.t()}

  @doc """
  The repository the folder `dir` is in, read from its files without running git, when it
  can be told to be that checkout's own. A `.git` that leads out of `area`, the folder an
  agent may write, is one the agent could have pointed at any repository on the machine:
  it counts only when what it leads to names this checkout in turn, as a linked worktree
  and a submodule do. Nil outside git; paths have their symlinks followed.
  """
  @spec repository(String.t(), String.t()) ::
          {:ok, repository} | {:error, String.t()} | nil
  def repository(dir, area) do
    area = real(area)
    dir = real(dir)

    case checkout_root(dir) do
      nil -> if(bare?(dir), do: {:ok, %{top: dir, dir: dir, common: dir}})
      top -> of_checkout(top, area)
    end
  end

  defp checkout_root(dir) do
    cond do
      match?({:ok, _}, File.lstat(Path.join(dir, ".git"))) -> dir
      Path.dirname(dir) == dir -> nil
      true -> checkout_root(Path.dirname(dir))
    end
  end

  defp bare?(dir) do
    text(Path.join(dir, "HEAD")) != nil and File.dir?(Path.join(dir, "objects")) and
      File.dir?(Path.join(dir, "refs"))
  end

  defp of_checkout(top, area) do
    dot_git = Path.join(top, ".git")

    with target when target != nil <- git_target(dot_git, top),
         true <- File.dir?(target),
         common when common != nil <- common(target, top, area) do
      {:ok, %{top: top, dir: target, common: common}}
    else
      _ ->
        {:error,
         "#{dot_git} leads to a repository that does not name this folder as its checkout, " <>
           "so HAL-C2 does not use it for a project whose agent runs in the sandbox."}
    end
  end

  # Where a checkout's `.git` leads: itself when a folder, else what the file names.
  defp git_target(dot_git, top) do
    case File.lstat(dot_git) do
      {:ok, %{type: :regular}} ->
        with "gitdir: " <> target <- text(dot_git),
             do: target |> String.trim() |> Path.expand(top) |> real(),
             else: (_ -> nil)

      _ ->
        real(dot_git)
    end
  end

  # The folder shared by the repository's worktrees, or nil when `target` is not `top`'s.
  # It follows from where `target` is, never from its `commondir`, which could name any.
  defp common(target, top, area) do
    shared = target |> Path.dirname() |> Path.dirname()

    linked? =
      Path.basename(Path.dirname(target)) == "worktrees" and
        text(Path.join(shared, "HEAD")) != nil and
        path_in(Path.join(target, "gitdir"), target) == Path.join(top, ".git")

    cond do
      linked? -> shared
      AgentSandbox.within?(target, area) or target == Path.join(top, ".git") -> target
      submodule_of(target) == top -> target
      true -> nil
    end
  end

  # The path a one-line git file holds, its folder's symlinks followed but not its own:
  # a worktree's `.git` is named as the file it is.
  defp path_in(file, from) do
    with text when text != nil <- text(file) do
      path = text |> String.trim() |> Path.expand(from)
      Path.join(real(Path.dirname(path)), Path.basename(path))
    end
  end

  # The checkout a submodule's git folder says it is of (`core.worktree`).
  defp submodule_of(target) do
    with text when text != nil <- text(Path.join(target, "config")),
         [_, path] <- Regex.run(~r/^\s*worktree\s*=\s*"?([^"\n]+?)"?\s*$/m, text),
         do: path |> Path.expand(target) |> real(),
         else: (_ -> nil)
  end

  @doc "A small regular file's text, else nil: a link or a pipe an agent left is not read."
  @spec text(String.t()) :: String.t() | nil
  # sobelow_skip ["Traversal.FileModule"]
  def text(file) do
    with {:ok, %{type: :regular, size: size}} when size < 1_000_000 <- File.lstat(file),
         {:ok, text} <- File.read(file),
         do: text,
         else: (_ -> nil)
  end

  @doc """
  The checkout's git folders: `writable` (the repository's folder, which a commit
  writes, and a linked worktree's own) and `protected`, the parts that would run code
  when the user runs git there (settings, hooks) or say where the repository is, which
  stay read-only. Empty outside git, and for a `.git` that is not the checkout's own
  (`repository/2`).

  A lock on a file does not outlive another program replacing it, so what is here only
  helps the user's own git: the MC's never relies on it (`HalC2.Git.Contained`).
  """
  @spec git(String.t()) :: %{writable: [String.t()], protected: [String.t()]}
  def git(workspace) do
    case repository(workspace, workspace) do
      {:ok, %{top: top, dir: dir, common: common}} ->
        dirs = Enum.uniq([common, dir])
        area = real(workspace)

        # Bound itself, `.git` cannot be renamed away and another put in its place.
        protected =
          Enum.flat_map(
            dirs,
            &for(name <- ~w(config config.worktree hooks), do: Path.join(&1, name))
          ) ++
            for(name <- ~w(commondir gitdir), dir != common, do: Path.join(dir, name)) ++
            if(dir != Path.join(top, ".git"), do: [Path.join(top, ".git")], else: [])

        %{
          writable: Enum.reject(dirs, &(&1 == area)),
          protected: Enum.filter(protected, &File.exists?/1)
        }

      _ ->
        %{writable: [], protected: []}
    end
  end
end

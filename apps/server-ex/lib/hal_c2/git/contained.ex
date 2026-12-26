defmodule HalC2.Git.Contained do
  @moduledoc """
  The MC's own git in a project whose agent runs in the sandbox (`HalC2.AgentSandbox`).

  Such an agent may write the checkout and its `.git`, and so decides what git runs
  there: filters, hooks, a file system monitor, an ssh command, a nested repository's or a
  submodule's own settings. A git started outside the sandbox would run all of that as
  the user. No lock on those files holds (a rewrite of the file ends it, a folder
  above it can be renamed), so nothing the repository says is trusted. Which of three
  ways a command runs follows from what it needs:

  - Most of them, `status`, `diff` or `add`: in the sandbox, with no network.
  - Those that run hooks or fill the checkout, `commit` or `checkout`: in the sandbox, with
    what the project's agent may reach.
  - `fetch`, `pull`, `push` and `ls-remote`, which need the user's sign-ins: as the user,
    able to write only the repository, with a copy of its settings that names no program
    (`HalC2.Git.Contained.View`). A pull's merge is a command of the second kind.

  `HalC2.Git.run/3` asks `place/1` for every command and `run/5` carries it out.
  """

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Paths
  alias HalC2.Git.Contained.View

  # The commands that run the hooks of a commit, a checkout or a merge, or fetch.
  @as_agent ~w(am checkout cherry-pick clone commit merge rebase revert switch worktree submodule)
  @remote ~w(fetch pull push ls-remote)
  # Those that drop the record of a linked worktree whose folder they cannot see.
  @sees_worktrees ~w(worktree gc maintenance)

  # A git gone on its own to tidy up would outlive the sandbox it was started in.
  @quiet ~w(-c maintenance.auto=false -c gc.auto=0)

  @typedoc """
  Where a contained git runs: the folders the project's agent writes (`area`, the first
  the project's own), and what the agent may reach (`hosts`).
  """
  @type place :: %{area: [String.t()], hosts: [String.t()]}

  @doc """
  How git in `cwd` must run: nil as it is, a `t:place/0` contained, or why it cannot run.
  A folder counts when it is in a project whose agent is sandboxed, or shares its
  repository with one.
  """
  @spec place(String.t()) :: {:ok, place} | {:error, String.t()} | nil
  def place(cwd) do
    settings = HalC2.Settings.settings()
    if any?(settings), do: place(Path.expand(cwd), settings)
  end

  # Most users have no sandboxed project, and then no lookup is made.
  defp any?(settings) do
    overrides = settings["projectSettingsOverrides"]

    Enum.any?([settings | if(is_map(overrides), do: Map.values(overrides), else: [])], fn scope ->
      is_map(scope) and AgentSandbox.tier(scope["agentSandbox"]) != "off"
    end)
  end

  defp place(cwd, settings) do
    real = Paths.real(cwd)

    case Enum.find_value([cwd, real], &in_project(&1, settings)) || sharing(real, settings) do
      nil ->
        nil

      {root, resolved} ->
        root = Paths.real(root)

        # A link in the project's folder can lead a command anywhere.
        if AgentSandbox.within?(real, root),
          do: area(root, real, resolved),
          else: {:error, "#{cwd} leads out of #{root}, whose agent runs in the sandbox."}
    end
  end

  defp in_project(path, settings) do
    with {id, root} <- HalC2.Projects.place(path),
         resolved when resolved != nil <- settings_of(settings, id),
         do: {root, resolved},
         else: (_ -> nil)
  end

  # Another project, or none, in a checkout whose repository a sandboxed agent writes.
  defp sharing(cwd, settings) do
    with {top, repository, _linked?} <- HalC2.AgentSessions.checkout_of(cwd) do
      Enum.find_value(HalC2.Projects.workspaces(), fn {root, id} ->
        with resolved when resolved != nil <- settings_of(settings, id),
             {_top, ^repository, _linked?} <- HalC2.AgentSessions.checkout_of(root),
             do: {top, resolved},
             else: (_ -> nil)
      end)
    end
  end

  defp settings_of(settings, id) do
    resolved = HalC2.Settings.resolve(settings, id)
    if AgentSandbox.tier(resolved["agentSandbox"]) != "off", do: resolved
  end

  # The project's folder, and the repositories it and `cwd` are in.
  defp area(root, cwd, resolved) do
    Enum.reduce_while(Enum.uniq([root, cwd]), {:ok, [root]}, fn dir, {:ok, area} ->
      case Paths.repository(dir, root) do
        {:ok, repository} -> {:cont, {:ok, area ++ folders(repository)}}
        nil -> {:cont, {:ok, area}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, area} ->
        {:ok, %{area: Enum.uniq(area), hosts: List.wrap(resolved["agentSandboxAllowedHosts"])}}

      error ->
        error
    end
  end

  defp folders(%{top: top, dir: dir, common: common}), do: [top, common, dir]

  @doc """
  Runs `git args` in `cwd` at `place`. `launch` runs git as `HalC2.Git.run/3` does,
  `(cwd, args, opts)`, putting the finished command through `opts[:contain]`.
  """
  @spec run(place, String.t(), [String.t()], keyword, function) ::
          {:ok, HalC2.Git.result()} | {:error, term}
  def run(place, cwd, args, opts, launch) do
    {config, command} = split(args)

    case command do
      ["worktree", "add" | rest] -> add_worktree(place, cwd, args, rest, opts, launch)
      ["worktree", "remove" | rest] -> remove_worktree(place, cwd, args, rest, opts, launch)
      ["pull" | rest] -> pull(place, cwd, config, rest, opts, launch)
      [name | _] when name in @remote -> remote(place, cwd, args, opts, launch)
      _ -> sandboxed(place, cwd, args, opts, launch)
    end
  end

  @doc """
  `{:ok, argv, env}` that runs `argv`, a program that runs git with these `args` in `cwd`,
  contained as `run/5` contains git: for a git whose output the caller streams.
  """
  @spec wrap(place, String.t(), [String.t()], [String.t()], [{String.t(), String.t()}]) ::
          {:ok, [String.t()], [{String.t(), String.t()}]} | {:error, String.t()}
  def wrap(place, cwd, args, argv, env) do
    with {:ok, spec} <- spec(place, cwd, args, env: env), do: contain(spec).(argv, env)
  end

  @doc """
  `{:ok, argv, env}` that runs `argv`, a program the project's own files tell what to do, in
  `cwd` as the project's agent would: it writes the agent's folders and reaches what the
  agent may reach. It reads `files` too, and of the MC's variables gets what an agent gets.
  """
  @spec program(place, String.t(), [String.t()], [{String.t(), String.t()}], [String.t()]) ::
          {:ok, [String.t()], [{String.t(), String.t()}]} | {:error, String.t()}
  def program(place, cwd, argv, env, files) do
    with {:ok, spec} <-
           AgentSandbox.git_spec(%{
             dir: Paths.real(cwd),
             writable: place.area,
             readable: files,
             hosts: place.hosts
           }) do
      own = for {"HAL_C2_" <> _ = name, _} <- System.get_env(), do: {name, ""}

      argv
      |> AgentSandbox.launch(
        HalC2.Subprocess.Env.overlay(env ++ own),
        Map.put(spec, :programs, argv)
      )
    end
  end

  @doc """
  Runs `fun.(folder, env)` for the host CLI `exe`, asked something about the repository of
  `cwd`. `gh`, `glab` and `az` run git in their folder, so in a contained project they get
  an empty one instead, and in `env` a repository with the same refs and remotes whose
  settings name no program. What they would check out or write there is lost.
  """
  @spec for_cli(String.t(), String.t() | nil, (String.t() | nil, [{String.t(), String.t()}] ->
                                                 result)) ::
          result | {:error, String.t()}
        when result: var
  def for_cli(exe, cwd, fun) when exe in ~w(gh glab az) and is_binary(cwd) do
    case place(cwd) do
      nil ->
        fun.(cwd, [])

      {:error, reason} ->
        {:error, reason}

      {:ok, place} ->
        HalC2.Scratch.with_dir("git-cli", fn scratch ->
          with {:ok, env} <- View.alone(place.area, cwd, scratch, &HalC2.Git.launch/3),
               do: fun.(Path.join(scratch, "empty"), env)
        end)
    end
  end

  # The others read the repository themselves, and run nothing it names.
  def for_cli(_exe, cwd, fun), do: fun.(cwd, [])

  @doc false
  def split(args), do: split(args, [])
  defp split(["-c", pair | rest], config), do: split(rest, config ++ ["-c", pair])
  defp split(command, config), do: {config, command}

  defp sandboxed(place, cwd, args, opts, launch) do
    with {:ok, spec} <- spec(place, cwd, args, opts) do
      cwd
      |> launch.(@quiet ++ args, Keyword.put(opts, :contain, contain(spec)))
      |> unsigned()
    end
  end

  defp spec(place, cwd, args, opts) do
    {_config, command} = split(args)
    name = List.first(command) || ""
    given = for {name, value} <- opts[:env] || [], do: {to_string(name), to_string(value)}
    written = List.wrap(opts[:write])

    AgentSandbox.git_spec(%{
      dir: Paths.real(cwd),
      writable: place.area ++ named_folders(given) ++ written,
      readable:
        HalC2.Git.UserFiles.files() ++
          List.wrap(opts[:read]) ++
          if(name in @sees_worktrees,
            do:
              for(file <- worktree_files(cwd, place), Path.dirname(file) not in written, do: file),
            else: []
          ),
      hosts: if(name in @as_agent, do: place.hosts)
    })
  end

  # An index or object folder of the caller's own, which it names in the environment.
  defp named_folders(env) do
    for {name, value} when value != "" <- env,
        folder <-
          List.wrap(
            case name do
              "GIT_INDEX_FILE" -> Path.dirname(value)
              "GIT_OBJECT_DIRECTORY" -> value
              _ -> nil
            end
          ),
        Path.type(folder) == :absolute,
        do: folder
  end

  defp contain(spec) do
    fn argv, env ->
      # A smudge that cannot sign in leaves the pointer file, rather than no checkout.
      env = HalC2.Subprocess.Env.overlay([{"GIT_LFS_SKIP_DOWNLOAD_ERRORS", "1"} | env])
      AgentSandbox.launch(argv, env, spec)
    end
  end

  # The `.git` file of every linked worktree that is one: git forgets a worktree whose
  # file it does not find, and the home folder they are in is hidden.
  defp worktree_files(cwd, place) do
    with {:ok, %{common: common}} <- Paths.repository(cwd, hd(place.area)) do
      for entry <- Path.wildcard(Path.join(common, "worktrees/*"), match_dot: true),
          file = Paths.text(Path.join(entry, "gitdir")),
          file != nil,
          file = file |> String.trim() |> Path.expand(entry),
          Path.basename(file) == ".git",
          "gitdir: " <> target <- [Paths.text(file)],
          target |> String.trim() |> Path.expand(Path.dirname(file)) |> Paths.real() ==
            Paths.real(entry),
          do: file
    else
      _ -> []
    end
  end

  # The folder of a new worktree is made here, so that it alone can be shown to git.
  # sobelow_skip ["Traversal.FileModule"]
  defp add_worktree(place, cwd, args, rest, opts, launch) do
    case new_folder(rest, cwd) do
      nil ->
        sandboxed(place, cwd, args, opts, launch)

      path ->
        with :ok <- reachable(path, place), :ok <- mkdir(path) do
          result = sandboxed(place, cwd, args, write(opts, path), launch)
          # Only an empty folder goes: one a failed `worktree add` left behind.
          unless match?({:ok, %{status: 0}}, result), do: File.rmdir(path)
          result
        end
    end
  end

  # The folder of a worktree the MC adds, which `reachable/2` found in reach.
  # sobelow_skip ["Traversal.FileModule"]
  defp mkdir(path) do
    with {:error, reason} <- File.mkdir_p(path),
         do: {:error, "Could not make #{path}: #{:file.format_error(reason)}"}
  end

  # Git empties the folder and forgets the worktree, but cannot remove the folder itself,
  # which is where the sandbox shows it. So it is removed here, and that is a success.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_worktree(place, cwd, args, rest, opts, launch) do
    path = rest |> Enum.reject(&String.starts_with?(&1, "-")) |> List.last()
    path = path && Path.expand(path, cwd)

    with true <- path != nil and not inside?(path, place),
         :ok <- reachable(path, place) do
      case sandboxed(place, cwd, args, write(opts, path), launch) do
        {:ok, %{status: status} = result} when status != 0 ->
          if File.rmdir(path) == :ok,
            do: {:ok, %{result | status: 0, err: ""}},
            else: {:ok, result}

        result ->
          File.rmdir(path)
          result
      end
    else
      false -> sandboxed(place, cwd, args, opts, launch)
      error -> error
    end
  end

  # Options with a value, of `git worktree add`.
  @valued ~w(-b -B --reason --orphan)
  defp new_folder([option, _value | rest], cwd) when option in @valued, do: new_folder(rest, cwd)
  defp new_folder(["--" | rest], cwd), do: new_folder(rest, cwd)
  defp new_folder(["-" <> _ | rest], cwd), do: new_folder(rest, cwd)
  defp new_folder([path | _], cwd), do: Path.expand(path, cwd)
  defp new_folder([], _cwd), do: nil

  defp write(opts, path), do: Keyword.update(opts, :write, [path], &[path | List.wrap(&1)])

  defp inside?(path, place), do: Enum.any?(place.area, &AgentSandbox.within?(path, &1))

  # A path written as inside the agent's folders must be there: a link would have the MC
  # open another folder to what the repository names.
  defp reachable(path, place) do
    if inside?(path, place) and not inside?(Paths.real(path), place),
      do: {:error, "#{path} leads out of the project, whose agent runs in the sandbox."},
      else: :ok
  end

  # --- Remotes --------------------------------------------------------------------------

  defp pull(place, cwd, config, rest, opts, launch) do
    {options, named} = Enum.split_while(rest, &(&1 != "--" and String.starts_with?(&1, "-")))

    with {:ok, %{status: 0} = fetched} <-
           remote(place, cwd, config ++ ["fetch" | named], opts, launch),
         {:ok, merged} <-
           sandboxed(place, cwd, config ++ ["merge" | options] ++ ["FETCH_HEAD"], opts, launch),
         do: {:ok, %{merged | err: fetched.err <> merged.err}}
  end

  defp remote(place, cwd, args, opts, launch) do
    HalC2.Scratch.with_dir("git-remote", fn scratch ->
      with {:ok, driver} <- AgentSandbox.machine("os"),
           {:ok, view} <- View.open(place.area, cwd, args, opts[:env] || [], scratch, launch) do
        writable = [scratch | view.writable]

        contain = fn argv, env ->
          {:ok, driver.guard(argv, writable, Paths.real(cwd)), env}
        end

        opts =
          opts
          |> Keyword.put(:env, view.env)
          |> Keyword.put(:contain, contain)

        with {:ok, result} <- launch.(cwd, @quiet ++ view.config ++ args, opts) do
          for command <- View.changes(view, launch),
              do: sandboxed(place, cwd, command, Keyword.take(opts, [:timeout]), launch)

          {:ok, View.explain(result, view)}
        end
      end
    end)
  end

  @signing "HAL-C2 makes commits for this project in the sandbox, where GPG's agent is out of " <>
             "reach. Sign with an SSH key, or turn off commit.gpgSign for the project."

  defp unsigned({:ok, %{status: status, err: err} = result}) when status != 0 do
    {:ok, %{result | err: signing(err)}}
  end

  defp unsigned(result), do: result

  @doc "What a contained commit that failed said (`err`), with what to do about a signature."
  @spec signing(String.t()) :: String.t()
  def signing(err) do
    if err =~ ~r/gpg failed to sign|failed to sign the data/,
      do: String.trim_trailing(err) <> "\n" <> @signing <> "\n",
      else: err
  end
end

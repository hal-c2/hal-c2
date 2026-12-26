defmodule HalC2.Git.Contained.View do
  @moduledoc """
  A repository as `fetch`, `pull`, `push` and `ls-remote` see it when a sandboxed agent may
  write it (`HalC2.Git.Contained`): its own objects and refs, but a copy of its settings
  with only those that say what to talk to, and none of its hooks. These commands run as
  the user, sign-ins included, so nothing in it may name a program.

  git finds the copy through `GIT_COMMON_DIR`, a scratch folder of links to everything in
  the repository's folder but the settings and the hooks.
  """

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Paths

  # What is read of the repository's settings: names, patterns and switches. A name git
  # adds later is left out until it is known to run nothing.
  @kept [
    ~r/^remote\..+\.(url|pushurl|fetch|push|tagopt|mirror|prune|prunetags|skipdefaultupdate|skipfetchall|promisor|partialclonefilter|gh-resolved)$/s,
    ~r/^branch\..+\.(remote|pushremote|merge|rebase)$/s,
    ~r/^remote\.pushdefault$/,
    ~r/^core\.(repositoryformatversion|bare|filemode|ignorecase|precomposeunicode|logallrefupdates|sharedrepository|symlinks|compression|bigfilethreshold)$/,
    ~r/^extensions\.(objectformat|refstorage|partialclone|compatobjectformat)$/,
    ~r/^(fetch\.(prune|prunetags|all|parallel|writecommitgraph)|push\.(default|autosetupremote|followtags)|pull\.(ff|rebase)|protocol\.version|pack\.(threads|windowmemory))$/
  ]
  @rewrite ~r/^url\.(.+)\.(insteadof|pushinsteadof)$/s
  # A remote on another machine, by git's own reading: a scheme, or a colon before any slash.
  @elsewhere ~r{^(?:(?:https?|ssh|git)://|[^/:]+:(?!:))}

  # Those left out that somebody may have set for their own use, and will miss.
  @missed ~r/^(core\.(sshcommand|gitproxy|askpass|hookspath)|credential\..+|http\..+|remote\..+\.(uploadpack|receivepack|vcs|proxy|proxyauthmethod))$/s

  @settings ~w(-c protocol.ext.allow=never -c fetch.recurseSubmodules=false
               -c push.recurseSubmodules=no)

  defstruct [:env, :config, :writable, :file, :before, :missed]

  @type t :: %__MODULE__{
          env: [{String.t(), String.t()}],
          config: [String.t()],
          writable: [String.t()],
          file: String.t() | nil,
          before: [{String.t(), String.t() | nil}],
          missed: [String.t()]
        }

  @doc """
  The view of the repository `cwd` is in, made in the empty folder `scratch`: the
  environment (`env` with the view's variables), the settings and the folders to
  write for a git running `args`. `area` is what the agent writes, its project's folder
  first, and `launch` runs git (`HalC2.Git.Contained.run/5`).
  """
  @spec open(
          [String.t()],
          String.t(),
          [String.t()],
          [{String.t(), String.t()}],
          String.t(),
          function
        ) ::
          {:ok, t} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def open(area, cwd, args, env, scratch, launch) do
    named = with({_, dir} <- List.keyfind(env, "GIT_DIR", 0), do: Path.expand(dir, cwd))

    hooks = Path.join(scratch, "hooks")
    tmp = Path.join(scratch, "tmp")
    Enum.each([hooks, tmp], &File.mkdir!/1)
    env = env |> put("TMPDIR", tmp) |> ssh()
    config = @settings ++ ["-c", "core.hooksPath=" <> hooks]

    case Paths.repository(named || cwd, hd(area)) do
      nil ->
        # Outside git only a remote named in full can be reached, and nothing is read.
        env = put(env, "GIT_CEILING_DIRECTORIES", Path.dirname(Paths.real(cwd)))
        config = config ++ local(args, [], cwd, cwd, area)
        {:ok, %__MODULE__{env: env, config: config, writable: [], before: [], missed: []}}

      {:ok, %{top: top, dir: dir, common: common}} ->
        with {:ok, settings} <- settings(common, dir, scratch, launch) do
          {kept, left} = Enum.split_with(settings, &kept?/1)
          view = Path.join(scratch, "common")
          link(common, view)
          file = Path.join(view, "config")
          File.write!(file, Enum.map(kept, &line/1))
          if push?(args), do: lfs_hook(hooks, common)

          env = env |> put("GIT_DIR", dir) |> put("GIT_COMMON_DIR", view)

          {:ok,
           %__MODULE__{
             env: if(top == dir, do: env, else: put(env, "GIT_WORK_TREE", top)),
             config: config ++ local(args, kept, top, cwd, area),
             writable: Enum.uniq([common, dir]),
             file: file,
             before: kept,
             missed: for({name, _} <- left, name =~ @missed, uniq: true, do: name)
           }}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The environment for a program that asks git about the repository of `cwd` from the folder
  `empty` made in `scratch`: a repository of its own there, with the refs, objects and
  remotes of that one.
  """
  @spec alone([String.t()], String.t(), String.t(), function) ::
          {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def alone(area, cwd, scratch, launch) do
    empty = Path.join(scratch, "empty")
    File.mkdir!(empty)
    env = [{"GIT_CEILING_DIRECTORIES", scratch}, {"GIT_OPTIONAL_LOCKS", "0"}]

    case Paths.repository(cwd, hd(area)) do
      nil ->
        {:ok, env}

      {:ok, %{dir: dir, common: common}} ->
        with {:ok, settings} <- settings(common, dir, scratch, launch),
             head when head != nil <- Paths.text(Path.join(dir, "HEAD")) do
          view = Path.join(scratch, "common")
          link(common, view, ~w(HEAD index glab-cli))
          File.write!(Path.join(view, "HEAD"), head)

          kept =
            for {name, _} = setting <- settings, name != "core.bare", kept?(setting), do: setting

          File.write!(Path.join(view, "config"), Enum.map(kept, &line/1))
          {:ok, [{"GIT_DIR", view}, {"GIT_WORK_TREE", empty} | env]}
        else
          nil -> {:error, "#{cwd} has a repository without a HEAD."}
          error -> error
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put(env, name, value), do: List.keystore(env, name, 0, {name, value})

  # --- Settings ------------------------------------------------------------------------

  # Read as a file by a git that is in no repository, so that nothing in it applies.
  # sobelow_skip ["Traversal.FileModule"]
  defp settings(common, dir, scratch, launch) do
    files = Enum.uniq([Path.join(common, "config"), Path.join(dir, "config.worktree")])

    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, settings} ->
      with text when text != nil <- Paths.text(file),
           copy = Path.join(scratch, "settings"),
           :ok <- File.write(copy, text),
           {:ok, more} <- list(copy, launch) do
        {:cont, {:ok, settings ++ more}}
      else
        nil -> {:cont, {:ok, settings}}
        {:error, reason} -> {:halt, {:error, "Could not read #{file}: #{inspect(reason)}"}}
      end
    end)
  end

  defp list(file, launch) do
    case launch.("/", ["config", "--file", file, "--no-includes", "-z", "--list"], []) do
      {:ok, %{status: 0, out: out}} ->
        {:ok,
         for entry <- String.split(out, <<0>>, trim: true) do
           case String.split(entry, "\n", parts: 2) do
             [name, value] -> {name, value}
             [name] -> {name, nil}
           end
         end}

      {:ok, %{err: err}} ->
        {:error, String.trim(err)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp kept?({name, value}) do
    case Regex.run(@rewrite, name) do
      [_, base, _] -> base =~ @elsewhere and value != nil
      nil -> Enum.any?(@kept, &(name =~ &1))
    end
  end

  # One setting under a header of its own, quoted whole.
  defp line({name, value}) do
    [section | rest] = String.split(name, ".")
    {subsection, [key]} = Enum.split(rest, -1)

    header =
      if subsection == [],
        do: "[#{section}]\n",
        else: ~s([#{section} "#{subsection |> Enum.join(".") |> escape(["\\", "\""])}"]\n)

    if value == nil do
      [header, "\t", key, "\n"]
    else
      value =
        value
        |> escape(["\\", "\""])
        |> String.replace("\n", "\\n")
        |> String.replace("\t", "\\t")

      [header, "\t", key, ~s( = "), value, ~s("\n)]
    end
  end

  defp escape(text, characters), do: String.replace(text, characters, &("\\" <> &1))

  # --- The folder ----------------------------------------------------------------------

  # What git may still make in the repository's folder: a link to nothing yet leads there.
  @made ~w(packed-refs shallow)
  # sobelow_skip ["Traversal.FileModule"]
  defp link(common, view, without \\ []) do
    File.mkdir!(view)
    File.mkdir(Path.join(common, "logs"))
    {:ok, names} = File.ls(common)

    for name <- Enum.uniq(names ++ @made),
        name != "hooks" and name not in without,
        not String.starts_with?(name, "config"),
        do: File.ln_s!(Path.join(common, name), Path.join(view, name))
  end

  # The repository's own `pre-push` does not run, so what LFS sends with a push is sent by
  # one the MC writes.
  # sobelow_skip ["Traversal.FileModule"]
  defp lfs_hook(hooks, common) do
    if File.dir?(Path.join(common, "lfs")) and System.find_executable("git-lfs") do
      file = Path.join(hooks, "pre-push")
      File.write!(file, "#!/bin/sh\nexec git lfs pre-push \"$@\"\n")
      File.chmod!(file, 0o700)
    end
  end

  defp push?(args), do: match?({_, ["push" | _]}, HalC2.Git.Contained.split(args))

  # --- Remotes on this machine ---------------------------------------------------------

  # A push to a folder on this machine runs that repository's hooks and settings, and the
  # agent can name any folder, one of its own included. So there is none, and nothing is
  # fetched from a folder in the project either.
  defp local(args, kept, top, cwd, area) do
    remotes =
      for {"remote." <> rest, _} <- kept,
          do: rest |> String.split(".") |> Enum.drop(-1) |> Enum.join(".")

    configured =
      for {name, value} <- kept,
          is_binary(value),
          name =~
            ~r/^(remote\..+\.(url|pushurl)|branch\..+\.(remote|pushremote)|remote\.pushdefault)$/s,
          do: value

    {_config, [_command | rest]} = HalC2.Git.Contained.split(args)
    named = Enum.find(rest, &(not String.starts_with?(&1, "-")))

    folders =
      for remote <- Enum.uniq(["origin" | List.wrap(named) ++ configured]),
          remote not in remotes,
          not (remote =~ @elsewhere),
          path = String.replace_prefix(remote, "file://", ""),
          from <- Enum.uniq([top, cwd]),
          do: Path.expand(path, from)

    if push?(args) or Enum.any?(folders, &agents?(&1, area)),
      do: ~w(-c protocol.file.allow=never),
      else: []
  end

  # Whether the agent writes `path`, or a link on the way there.
  defp agents?(path, area) do
    {real, links} = Paths.follow(path)

    File.exists?(real) and
      Enum.any?([real | links], fn at -> Enum.any?(area, &AgentSandbox.within?(at, &1)) end)
  end

  # --- ssh ------------------------------------------------------------------------------

  # In a user namespace the system's ssh settings belong to nobody, and ssh refuses to
  # start on them. Naming the user's own leaves the system's out. A connection shared
  # through a control socket would outlive the sandbox.
  defp ssh(env) do
    if match?({:unix, :linux}, :os.type()) do
      command = given(env, "GIT_SSH_COMMAND") || user_ssh() || "ssh"
      file = Path.join(HalC2.Paths.user_home(), ".ssh/config")
      file = if File.regular?(file), do: file, else: "/dev/null"

      if given(env, "GIT_SSH") || command =~ ~r/(^|\s)-F/,
        do: env,
        else: put(env, "GIT_SSH_COMMAND", "#{command} -F '#{file}' -o ControlMaster=no")
    else
      env
    end
  end

  defp given(env, name) do
    case List.keyfind(env, name, 0, {name, System.get_env(name)}) do
      {_, value} when value not in [nil, ""] -> value
      _ -> nil
    end
  end

  defp user_ssh, do: HalC2.Git.UserFiles.setting("core", "sshcommand")

  # --- Afterwards ----------------------------------------------------------------------

  @doc """
  The git commands that carry over to the repository what the run changed in the copy of
  its settings: the upstream `push -u` records.
  """
  @spec changes(t, function) :: [[String.t()]]
  def changes(%{file: nil}, _launch), do: []

  def changes(view, launch) do
    case list(view.file, launch) do
      {:ok, settings} ->
        for {"branch." <> _ = name, value} <- settings -- view.before,
            is_binary(value),
            do: ["config", "--replace-all", name, value]

      _ ->
        []
    end
  end

  @local "The agent of this project runs in the sandbox, so HAL-C2 does not push to a folder on " <>
           "this machine for it, nor fetch from one in the project. Do it from a terminal."

  @doc "`result` with why the view may have made the run fail, when it did."
  @spec explain(HalC2.Git.result(), t) :: HalC2.Git.result()
  def explain(%{status: status, err: err} = result, view) when status != 0 do
    if err =~ "transport 'file' not allowed",
      do: %{result | err: String.trim_trailing(err) <> "\n" <> @local <> "\n"},
      else: left_out(result, view)
  end

  def explain(result, _view), do: result

  defp left_out(%{err: err} = result, %{missed: [_ | _] = missed}) do
    note =
      "HAL-C2 left out #{Enum.join(missed, ", ")} from this repository's own settings, as its " <>
        "agent runs in the sandbox and may write them. Set what you need in your own git config."

    %{result | err: String.trim_trailing(err) <> "\n" <> note <> "\n"}
  end

  defp left_out(result, _view), do: result
end

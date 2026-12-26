defmodule HalC2.AgentSandbox.Shim do
  @moduledoc """
  What a review runs in place of mise's shims: its agent and the interpreter of its agent's
  script (`resolve/3`, hal-c2/hal-c2#3707), and the tools the agent finds on the PATH
  (`with_tools/2`, hal-c2/hal-c2#3779).

  A shim is a link to mise, which reads the user's configuration and trust records to find
  the program it stands for. A review sees neither, and shown them mise would set the
  user's `[env]` in the review and let a config in the checkout choose the program. So the
  MC asks mise before the sandbox is made, from the user's home folder where nothing in
  the checkout applies, and the review gets the answer. An agent's shim that leads nowhere
  is an error for the user: the review does not start another way. The tools are not worth
  that: when mise cannot be asked for them, the review starts with the PATH it was given.

  Any other program is started as it was given.
  """

  require Logger

  alias HalC2.{AgentSandbox, ProviderCli, ProviderInstall}
  alias HalC2.AgentSandbox.Paths

  @mise_ms 5_000

  # Each of the two questions about the tools, which take mise some 10 ms.
  @tools_ms 2_000

  @typedoc """
  What to start in place of the launch's `argv` and `env`, and the folders of the tools
  mise named (`readable`), which the review must see to run them.
  """
  @type launch :: %{
          argv: [String.t()],
          env: [{String.t(), String.t()}],
          readable: [String.t()]
        }

  @doc """
  The launch of `argv` with `env` (the variables it adds to the MC's own) without its
  shims. `reviewed` are the folders the code under review may have written: nothing in them
  is run to find the program, nor taken for it.
  """
  @spec resolve([String.t()], [{String.t(), String.t()}], [String.t()]) ::
          {:ok, launch} | {:error, String.t()}
  def resolve(argv, env, reviewed) do
    {prefix, command} = unset_prefix(argv)
    launch = %{argv: argv, env: env, readable: []}
    found = found(List.first(command), path(env))

    with {:ok, program, mise, launch} <- program(found, prefix, command, launch, reviewed),
         do: interpreter(program, mise, launch, reviewed)
  end

  @doc """
  `launch` with the folders of the user's mise tools on its PATH in place of the shims
  (`in_place/2`), and their install folders in `readable`. `reviewed` as in `resolve/3`:
  no folder there, or reached through a link there, is asked, added or shown. mise names
  folders alone, never the user's `[env]`.
  """
  @spec with_tools(launch, [String.t()]) :: launch
        when launch: %{
               :env => [{String.t(), String.t()}],
               :readable => [String.t()],
               optional(atom) => term
             }
  def with_tools(launch, reviewed) do
    folders =
      for dir <- launch.env |> path() |> String.split(":") |> Enum.uniq(),
          do: folder(dir, reviewed)

    with mise when mise != nil <- Enum.find_value(folders, & &1.mise),
         {:ok, tools} <- tools(mise, reviewed) do
      dirs = in_place(folders, tools)
      installs = for tool <- tools, tool.dir in dirs, do: tool.install

      # A sandbox may show a folder at the spelling it is given alone.
      readable =
        for install <- installs,
            spelling <- [install, Paths.real(install)],
            path <- Paths.install_for_review(spelling),
            do: path

      %{put_path(launch, Enum.join(dirs, ":")) | readable: Enum.uniq(launch.readable ++ readable)}
    else
      nil ->
        launch

      {:error, why} ->
        Logger.warning("A review starts without the tools mise installed: #{why}")
        launch
    end
  end

  @doc """
  The PATH of `folders` with each of `tools` where the first shim of one of its programs
  is. A folder of nothing but shims goes: a shim no tool is for would hide the program
  behind it, which is what mise runs then. One with programs of its own (`own`) stays, and
  ahead of a tool that has a program of the same name.
  """
  @spec in_place(
          [%{:dir => String.t(), :shims => names, :own => names, optional(atom) => term}],
          [%{:dir => String.t(), :names => names, optional(atom) => term}]
        ) :: [String.t()]
        when names: MapSet.t(String.t())
  def in_place(folders, tools) do
    {dirs, _unused} =
      Enum.flat_map_reduce(folders, tools, fn folder, tools ->
        {placed, left} = Enum.split_with(tools, &shared?(&1.names, folder.shims))
        {behind, ahead} = Enum.split_with(placed, &shared?(&1.names, folder.own))
        only_shims? = MapSet.size(folder.shims) > 0 and MapSet.size(folder.own) == 0
        kept = if only_shims?, do: [], else: [folder]
        {Enum.map(ahead ++ kept ++ behind, & &1.dir), left}
      end)

    Enum.uniq(dirs)
  end

  defp shared?(names, others), do: not MapSet.disjoint?(names, others)

  # `env -u NAME` ahead of the program takes an inherited variable away.
  defp unset_prefix(["env" | rest]) do
    {unset, command} = unset(rest, [])
    if unset == [], do: {[], ["env" | rest]}, else: {["env" | unset], command}
  end

  defp unset_prefix(argv), do: {[], argv}

  defp unset(["-u", name | rest], unset), do: unset(rest, unset ++ ["-u", name])
  defp unset(rest, unset), do: {unset, rest}

  # The file that runs, and the mise that named it: nil when there is none, which the start
  # reports.
  defp program(nil, _prefix, _command, launch, _reviewed), do: {:ok, nil, nil, launch}

  defp program(found, prefix, [_ | args], launch, reviewed) do
    cond do
      ProviderCli.dispatcher?(found) ->
        behind_dispatcher(Path.basename(found), launch, reviewed)

      mise = mise_behind(found) ->
        with {:ok, tool} <- ask(mise, Path.basename(found), found, reviewed),
             do: {:ok, tool, mise, shown(%{launch | argv: prefix ++ [tool | args]}, tool)}

      true ->
        {:ok, found, nil, launch}
    end
  end

  # Omarchy's dispatcher runs the next CLI of its name on the PATH.
  defp behind_dispatcher(name, launch, reviewed) do
    behind =
      Enum.find(on_path(name, path(launch.env)), &(not ProviderCli.dispatcher?(&1)))

    case mise_behind(behind) do
      nil ->
        {:ok, behind, nil, launch}

      mise ->
        with {:ok, tool} <- ask(mise, name, behind, reviewed),
             do: {:ok, tool, mise, launch |> first_on_path(tool, name) |> shown(tool)}
    end
  end

  # The interpreter a script finds on the PATH (npm's launchers have `#!/usr/bin/env node`).
  # `mise`, which ran the script, puts its own ahead of the PATH's when it has one.
  defp interpreter(program, mise, launch, reviewed) do
    name = program && env_interpreter(program)
    found = name && found(name, path(launch.env))
    shim = mise_behind(found)
    asked = name && (shim || mise)

    case asked && ask(asked, name, found || program, reviewed) do
      {:ok, tool} -> {:ok, launch |> first_on_path(tool, name) |> shown(tool)}
      {:error, _} = refused when shim != nil -> refused
      _ -> {:ok, launch}
    end
  end

  # Reads the first line of the provider's own launcher.
  # sobelow_skip ["Traversal.FileModule"]
  defp env_interpreter(program) do
    with {:ok, "#!" <> _ = start} <- File.open(program, [:read, :binary], &IO.binread(&1, 256)),
         [_, name] <- Regex.run(~r/\A#![ \t]*\S*\/env[ \t]+(?:-S[ \t]*)?([\w.+-]+)/, start) do
      name
    else
      _ -> nil
    end
  end

  defp first_on_path(launch, tool, name) do
    put_path(launch, ProviderCli.ahead(path(launch.env), tool, name))
  end

  defp put_path(launch, path),
    do: %{launch | env: Enum.reject(launch.env, &match?({"PATH", _}, &1)) ++ [{"PATH", path}]}

  defp shown(launch, tool) do
    case install_folder(tool) do
      nil -> launch
      install -> %{launch | readable: launch.readable ++ Paths.install_for_review(install)}
    end
  end

  # A tool is its whole install folder (`<data>/installs/<tool>/<version>`), shown without a
  # registry's token: an npm package's launcher loads what is beside it.
  defp install_folder(path) do
    case Regex.run(~r{\A.+/installs/[^/]+/[^/]+(?=/)}, path) do
      [install] -> install
      nil -> nil
    end
  end

  # --- the tools -----------------------------------------------------------------------

  # A folder on the PATH, with its shims and the mise they run through. What the code under
  # review may have written holds none, whatever its links are named.
  defp folder(dir, reviewed) do
    names = if Path.type(dir) == :absolute and not in_any?(dir, reviewed), do: ls(dir), else: []

    shims =
      for name <- names,
          mise = mise_behind(Path.join(dir, name)),
          ProviderInstall.executable?(mise),
          into: %{},
          do: {name, mise}

    own =
      if shims == %{},
        do: [],
        else:
          Enum.filter(
            names,
            &(not is_map_key(shims, &1) and ProviderInstall.executable?(Path.join(dir, &1)))
          )

    %{
      dir: dir,
      mise: shims |> Map.values() |> List.first(),
      shims: MapSet.new(shims, &elem(&1, 0)),
      own: MapSet.new(own)
    }
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  # The folders of the tools mise has installed for the user's home folder. None at all is
  # an answer; output with no folder in it is not one.
  defp tools(mise, reviewed) do
    with :ok <- not_reviewed(mise, "mise", reviewed),
         {:ok, configs} <- configs(mise, reviewed),
         {:ok, out} <- answer(mise, ["bin-paths"]) do
      private = configs ++ private()

      case String.split(out, "\n", trim: true) do
        [] ->
          {:ok, []}

        lines ->
          tools = Enum.flat_map(lines, &tool_folder(&1, reviewed, private))

          if tools == [],
            do: {:error, "mise names no folder a review can use"},
            else: {:ok, tools}
      end
    end
  end

  # A configuration kept in the checkout (a dotfiles repository, say) is the reviewed code's.
  defp configs(mise, reviewed) do
    with {:ok, out} <- answer(mise, ["config", "ls", "--json"]) do
      case JSON.decode(out) do
        {:ok, configs} when is_list(configs) ->
          files = for %{"path" => file} when is_binary(file) <- configs, do: file

          with nil <- Enum.find(files, &in_any?(&1, reviewed)),
               do: {:ok, files},
               else: (file -> not_reviewed(file, "mise's #{Path.basename(file)}", reviewed))

        _ ->
          {:error, "mise does not say which configuration it reads"}
      end
    end
  end

  defp not_reviewed(path, what, reviewed) do
    if in_any?(path, reviewed),
      do: {:error, "#{what} at #{say(path)} is in the code under review"},
      else: :ok
  end

  # What no tool's folder may hold: the user's own files, the MC's and mise's trust records.
  defp private do
    home = HalC2.Paths.user_home()
    state = System.get_env("XDG_STATE_HOME") || Path.join(home, ".local/state")

    [home, System.get_env("MISE_STATE_DIR") || Path.join(state, "mise")] ++
      Map.values(HalC2.Paths.dirs())
  end

  # A `:` would make one folder two on the PATH, and `..` lead elsewhere than it reads.
  defp tool_folder(line, reviewed, private) do
    dir = String.trim_trailing(line, "/")
    install = install_folder(dir <> "/") || dir

    if Path.type(dir) == :absolute and Path.expand(dir) == dir and
         not String.contains?(dir, ":") and File.dir?(dir) and
         not in_any?(dir, reviewed) and not in_any?(install, reviewed) and
         not Enum.any?(private, &in_any?(&1, [install])),
       do: [%{dir: dir, install: install, names: MapSet.new(ls(dir))}],
       else: []
  end

  # Offline: for a version it has not resolved yet, mise would wait on the network.
  defp answer(mise, args) do
    opts = [
      cd: HalC2.Paths.user_home(),
      input: "",
      timeout: @tools_ms,
      env: [{"MISE_OFFLINE", "1"}]
    ]

    case HalC2.Command.run(mise, args, opts) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, out}
      {:ok, %{stderr: said}} -> {:error, "mise #{hd(args)} failed#{quoted(said)}"}
      {:error, {:timed_out, _}} -> {:error, "mise did not answer in time"}
      {:error, {_reason, said}} -> {:error, "mise could not be asked#{quoted(said)}"}
    end
  end

  # --- mise ----------------------------------------------------------------------------

  # The mise that `path` is a shim of: what its links lead through under that name.
  defp mise_behind(path, hops \\ 32)
  defp mise_behind(nil, _hops), do: nil
  defp mise_behind(_path, 0), do: nil

  defp mise_behind(path, hops) do
    with {:ok, link} <- :file.read_link_all(path),
         false <- Path.basename(path) == "mise" do
      target = Path.expand(to_string(link), Path.dirname(path))
      if Path.basename(target) == "mise", do: target, else: mise_behind(target, hops - 1)
    else
      _ -> nil
    end
  end

  # The program mise runs for `name` in the user's home folder. `shim` is what asked for it.
  defp ask(mise, name, shim, reviewed) do
    home = HalC2.Paths.user_home()

    cond do
      not ProviderInstall.executable?(mise) ->
        refuse(shim, "the mise it runs through is not at #{say(mise)}", "Install mise again")

      in_any?(mise, reviewed) ->
        refuse(shim, "the mise it runs through is in the code under review", "Install mise again")

      true ->
        case HalC2.Command.run(mise, ["which", name], cd: home, input: "", timeout: @mise_ms) do
          {:ok, %{code: 0, stdout: out}} ->
            tool(String.trim(out), name, shim, reviewed)

          {:ok, %{stderr: said}} ->
            refuse(shim, "mise finds no #{name} for it#{quoted(said)}", install(name))

          {:error, {:timed_out, _}} ->
            refuse(shim, "mise did not say in time which #{name} it runs", install(name))

          {:error, {_reason, said}} ->
            refuse(
              shim,
              "mise could not be asked which #{name} it runs#{quoted(said)}",
              install(name)
            )
        end
    end
  end

  defp tool(path, name, shim, reviewed) do
    cond do
      Path.type(path) != :absolute or not ProviderInstall.executable?(path) or
          mise_behind(path) != nil ->
        refuse(shim, "the #{name} mise names for it cannot be run", install(name))

      in_any?(path, reviewed) ->
        refuse(shim, "the #{name} mise names for it is in the code under review", install(name))

      true ->
        {:ok, path}
    end
  end

  # Itself, or a link on the way to it.
  defp in_any?(path, dirs) do
    {real, links} = Paths.follow(path)
    dirs = Enum.map(dirs, &Paths.real/1)
    Enum.any?([real | links], fn at -> Enum.any?(dirs, &AgentSandbox.within?(at, &1)) end)
  end

  defp install(name),
    do:
      "Make `mise which #{name}` name one in your home folder (`mise install`, or `mise use -g`)"

  defp refuse(shim, why, fix) do
    {:error,
     "The review did not start: #{say(shim)} is run by mise, and #{why}. #{fix}, or set the " <>
       "agent's Binary path under Settings › Providers to a program mise does not run."}
  end

  # The first error mise printed, else its first line.
  defp quoted(said) do
    lines = String.split(said, "\n", trim: true)

    case Enum.find(lines, List.first(lines), &(&1 =~ "ERROR")) do
      nil -> ""
      line -> " (" <> (line |> say() |> String.trim_trailing(".") |> String.slice(0, 200)) <> ")"
    end
  end

  defp say(text), do: HalC2.Acp.Stderr.redact(text)

  # --- the PATH ------------------------------------------------------------------------

  defp path(env) do
    given = List.last(for {"PATH", path} <- env, do: path)
    given || HalC2.Subprocess.Env.clean()["PATH"] || ""
  end

  defp found(nil, _path), do: nil

  defp found(program, path) do
    if String.contains?(program, "/"),
      do: if(Path.type(program) == :absolute, do: program),
      else: List.first(on_path(program, path))
  end

  # A broken shim counts: its mise is gone, which is what to tell the user.
  defp on_path(name, path) do
    for dir <- String.split(path, ":", trim: true),
        Path.type(dir) == :absolute,
        file = Path.join(dir, name),
        ProviderInstall.executable?(file) or mise_behind(file) != nil,
        do: file
  end
end

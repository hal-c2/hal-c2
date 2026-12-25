defmodule HalC2.AgentSandbox.Shim do
  @moduledoc """
  The program a review starts when its agent, or the interpreter of its agent's script, is
  a mise shim (hal-c2/hal-c2#3707).

  A shim is a link to mise, which reads the user's configuration and trust records to find
  the program it stands for. A review sees neither, and shown them mise would set the
  user's `[env]` in the review and let a config in the checkout choose the program. So the
  MC asks mise before the sandbox is made, from the user's home folder where nothing in
  the checkout applies, and the review starts the answer. A shim that leads nowhere is an
  error for the user: the review does not start another way.

  Any other program is started as it was given.
  """

  alias HalC2.{AgentSandbox, ProviderCli, ProviderInstall}
  alias HalC2.AgentSandbox.Paths

  @mise_ms 5_000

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
    path = ProviderCli.ahead(path(launch.env), tool, name)
    %{launch | env: Enum.reject(launch.env, &match?({"PATH", _}, &1)) ++ [{"PATH", path}]}
  end

  # A tool is its whole install folder (`<data>/installs/<tool>/<version>`), but for a
  # registry's token: an npm package's launcher loads what is beside it.
  defp shown(launch, tool) do
    case Regex.run(~r{\A.+/installs/[^/]+/[^/]+(?=/)}, tool) do
      [install] -> %{launch | readable: launch.readable ++ Paths.install_for_review(install)}
      nil -> launch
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

  # At either spelling, for a folder reached through a link.
  defp in_any?(path, dirs) do
    Enum.any?(dirs, fn dir ->
      AgentSandbox.within?(path, dir) or AgentSandbox.within?(Paths.real(path), Paths.real(dir))
    end)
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

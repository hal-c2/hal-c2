defmodule HalC2.Editors do
  @moduledoc """
  Editors this host can open a workspace in (`availableEditors`), and opening one
  (`shell.openInEditor`). The ids and launch styles mirror `EDITORS` in
  `packages/contracts/src/editor.ts`. The list only says how each editor takes a line;
  whatever the user set as their default text editor is offered too, as `default`.
  """

  require Logger

  # {id, commands, base args, how a `path:line:column` target is passed}
  @editors [
    {"cursor", ["cursor"], ["--classic"], :goto},
    {"trae", ["trae"], [], :goto},
    {"kiro", ["kiro"], ["ide"], :goto},
    {"vscode", ["code"], [], :goto},
    {"vscode-insiders", ["code-insiders"], [], :goto},
    {"vscodium", ["codium"], [], :goto},
    {"zed", ["zed", "zeditor"], [], :direct_path},
    {"sublime", ["subl"], [], :direct_path},
    {"antigravity", ["antigravity"], [], :goto},
    {"idea", ["idea"], [], :line_column},
    {"aqua", ["aqua"], [], :line_column},
    {"clion", ["clion"], [], :line_column},
    {"datagrip", ["datagrip"], [], :line_column},
    {"dataspell", ["dataspell"], [], :line_column},
    {"goland", ["goland"], [], :line_column},
    {"phpstorm", ["phpstorm"], [], :line_column},
    {"pycharm", ["pycharm"], [], :line_column},
    {"rider", ["rider"], [], :line_column},
    {"rubymine", ["rubymine"], [], :line_column},
    {"rustrover", ["rustrover"], [], :line_column},
    {"webstorm", ["webstorm"], [], :line_column}
  ]

  # VS Code opens a folder in the window used last, replacing what was there, unless told
  # otherwise. The builds of its own source take its flag; a fork whose CLI is not
  # documented is left as it was.
  @own_window ~w(vscode vscode-insiders vscodium)

  # The variables that lead a program to the user's desktop.
  @display ~w(DISPLAY WAYLAND_DISPLAY XAUTHORITY)

  # The variables that lead a program to the session bus, where the file manager answers.
  @session_bus ~w(DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR)

  # Mac editors found by their application bundle, `{bundle name, launcher in the bundle}`.
  # A bundle may carry a version (`IntelliJ IDEA 2026.1.4.app`) but no other word, so
  # `Visual Studio Code - Insiders.app` is not `Visual Studio Code`.
  @jetbrains ~w(idea aqua clion datagrip dataspell goland phpstorm pycharm rider rubymine rustrover webstorm)
  @jetbrains_apps %{
    "idea" => "IntelliJ IDEA",
    "aqua" => "Aqua",
    "clion" => "CLion",
    "datagrip" => "DataGrip",
    "dataspell" => "DataSpell",
    "goland" => "GoLand",
    "phpstorm" => "PhpStorm",
    "pycharm" => "PyCharm",
    "rider" => "Rider",
    "rubymine" => "RubyMine",
    "rustrover" => "RustRover",
    "webstorm" => "WebStorm"
  }
  @code_launcher "Contents/Resources/app/bin/code"
  @apps Map.merge(
          %{
            "zed" => {"Zed", "Contents/MacOS/cli"},
            "vscode" => {"Visual Studio Code", @code_launcher},
            "vscode-insiders" => {"Visual Studio Code - Insiders", @code_launcher}
          },
          Map.new(@jetbrains, &{&1, {Map.fetch!(@jetbrains_apps, &1), "Contents/MacOS/#{&1}"}})
        )

  @doc """
  The ids of the editors installed here: the host's default first, the file manager last.

  Every server config asks, so a scan is kept for `:editor_scan_cache_ms` (a minute by
  default; tests set 0): an editor installed meanwhile shows up within that minute. Only
  a finished scan is kept, so a caller that goes away mid-scan leaves the next one to
  scan again. The default editor and the file manager are looked up side by side, each
  within its own deadline.
  """
  def available do
    ttl = Application.get_env(:hal_c2, :editor_scan_cache_ms, 60_000)
    now = System.monotonic_time(:millisecond)

    case ttl > 0 && :persistent_term.get({__MODULE__, :available}, nil) do
      {expires, editors} when now < expires ->
        editors

      _ ->
        editors = scan()

        # The result is no fresher than the Windows association it may hold (or lack),
        # which is itself kept for a while: expire with whichever ends first.
        if ttl > 0 do
          expires = min(now + ttl, windows_editor_expiry())
          HalC2.PersistentTerm.put({__MODULE__, :available}, {expires, editors})
        end

        editors
    end
  end

  defp windows_editor_expiry do
    case :persistent_term.get({__MODULE__, :windows_editor}, nil) do
      {expires, _} -> expires
      nil -> :infinity
    end
  end

  defp scan do
    default = Task.async(&default_editor/0)
    manager = Task.async(&file_manager/0)

    installed =
      for {id, commands, _, style} <- @editors, find_command(id, commands, style), do: id

    if(Task.await(default, :infinity), do: ["default"], else: []) ++
      installed ++ if(Task.await(manager, :infinity), do: ["file-manager"], else: [])
  end

  # An editor's command: on a Mac its application bundle first (a `zed` on the PATH may be
  # another program), on Windows a stable Zed before a prerelease one that is earlier on
  # the PATH. Then the PATH, then where installers put it when that is not on the PATH (an
  # MC run as a service has a short one): `~/.local/bin`, the system folders and, for
  # JetBrains IDEs, the Toolbox's scripts, numbered ones (`idea1`) included. Nil when none
  # is found. Zed is `zeditor` on Linux distributions where `zed` is taken, so that name is
  # looked for everywhere before `zed` is.
  defp find_command(id, commands, style) do
    os = os_type()

    preferred(os, id) ||
      commands
      |> Enum.sort_by(&(&1 != "zeditor"))
      |> Enum.find_value(fn command ->
        on_path(os, command) ||
          Enum.find_value(install_dirs(os, style), fn {dir, numbered?} ->
            installed(os, dir, command, numbered?)
          end)
      end)
  end

  # `executable_in/4`, less a `zed` that is OpenZFS's event daemon and not the editor.
  defp installed(os, dir, name, numbered?) do
    path = executable_in(os, dir, name, numbered?)

    if path && not (name == "zed" and match?({:unix, _}, os) and zfs_daemon?(path)),
      do: path
  end

  # Told by where the program really is, never by running it: the daemon sits in an `sbin`
  # folder or beside `zpool`. A link to the editor (`~/.local/bin/zed`) leads elsewhere.
  defp zfs_daemon?(path) do
    real = followed(path, 8)

    Enum.any?([path, real], &(Path.basename(Path.dirname(&1)) == "sbin")) or
      File.exists?(Path.join(Path.dirname(real), "zpool"))
  end

  # `path` is a program found on the PATH or an install folder; only its links are read.
  # sobelow_skip ["Traversal.FileModule"]
  defp followed(path, hops) do
    case File.read_link(path) do
      {:ok, to} when hops > 0 -> followed(Path.expand(to, Path.dirname(path)), hops - 1)
      _ -> path
    end
  end

  defp os_type, do: Application.get_env(:hal_c2, :os_type, :os.type())

  # Whether the MC runs inside WSL: a Linux with a distro name or a kernel that says
  # Microsoft. The one place that decides it; `config :hal_c2, wsl:` stands in for the probe
  # in tests, and a test that sets `os_type` is on the host it names, not the real one.
  defp wsl? do
    case Application.fetch_env(:hal_c2, :wsl) do
      {:ok, wsl} ->
        wsl == true and os_type() == {:unix, :linux}

      :error ->
        Application.fetch_env(:hal_c2, :os_type) == :error and os_type() == {:unix, :linux} and
          (System.get_env("WSL_DISTRO_NAME", "") != "" or proc_version() =~ ~r/microsoft/i)
    end
  end

  defp proc_version do
    case File.read("/proc/version") do
      {:ok, version} -> version
      _ -> ""
    end
  end

  defp preferred({:unix, :darwin}, id) do
    with {name, launcher} <- @apps[id] do
      dirs =
        Application.get_env(:hal_c2, :editor_app_dirs, [
          "/Applications",
          Path.join(home(), "Applications")
        ])

      app = ~r/\A#{Regex.escape(name)}( \d[\d.]*)?\.app\z/

      Enum.find_value(dirs, fn dir ->
        case File.ls(dir) do
          {:ok, entries} ->
            entries
            |> Enum.filter(&Regex.match?(app, &1))
            |> Enum.sort_by(&bundle_version(app, &1), :desc)
            |> Enum.find_value(
              &executable_in(
                :unix,
                Path.join([dir, &1, Path.dirname(launcher)]),
                Path.basename(launcher),
                false
              )
            )

          _ ->
            nil
        end
      end)
    end
  end

  # Stable Zed lives in its own folder, which a Zed Preview on the PATH does not share.
  defp preferred({:win32, _} = os, "zed") do
    case env("LOCALAPPDATA") do
      local when local not in [nil, ""] ->
        executable_in(os, Path.join(local, "Programs/Zed/bin"), "zed", false)

      _ ->
        nil
    end
  end

  defp preferred(_os, _id), do: nil

  # An app bundle's place among its siblings: the plain name first, then by version
  # number (2026.1.10 after 2026.1.9), newest first.
  defp bundle_version(app, entry) do
    case Regex.run(app, entry, capture: :all_but_first) do
      [version] when version != "" ->
        {0,
         version
         |> String.trim()
         |> String.split(".", trim: true)
         |> Enum.map(&(&1 |> Integer.parse() |> elem(0)))}

      _ ->
        {1, []}
    end
  end

  # Windows looks a command up by PATHEXT, whatever the case of that variable's name; the
  # lookup is never kept, so a changed PATHEXT is read at once.
  defp on_path({:win32, _} = os, command) do
    Enum.find_value(path_dirs(), &executable_in(os, &1, command, false))
  end

  # Every `zed` on the PATH is looked at: the first may be the daemon.
  defp on_path(os, "zed"), do: Enum.find_value(path_dirs(), &installed(os, &1, "zed", false))
  defp on_path(_os, command), do: HalC2.Executable.find(command)

  defp path_dirs do
    separator = if match?({:win32, _}, :os.type()), do: ";", else: ":"
    (env("PATH") || "") |> String.split(separator, trim: true)
  end

  # An environment variable by name, found whatever the case of its key: Windows has
  # `Path` and `PathExt` where others have `PATH` and `PATHEXT`.
  defp env(name) do
    System.get_env(name) ||
      Enum.find_value(System.get_env(), fn {key, value} ->
        if String.upcase(key) == name, do: value
      end)
  end

  defp pathext do
    (env("PATHEXT") || ".COM;.EXE;.BAT;.CMD")
    |> String.split(";", trim: true)
    |> Enum.flat_map(&[&1, String.downcase(&1)])
    |> Enum.uniq()
  end

  # `{folder, numbered scripts too}`.
  defp install_dirs({:unix, :linux}, style) do
    home = home()
    data = xdg_dirs("XDG_DATA_HOME", Path.join(home, ".local/share")) |> hd()
    toolbox = if style == :line_column, do: [{Path.join(data, "JetBrains/Toolbox/scripts"), true}]

    (Enum.map(
       [Path.join(home, ".local/bin")] ++
         Application.get_env(:hal_c2, :editor_system_dirs, ~w(/usr/local/bin /usr/bin /snap/bin)),
       &{&1, false}
     ) ++ (toolbox || []))
    |> Enum.filter(fn {dir, _} -> absolute?(dir) end)
  end

  defp install_dirs({:unix, :darwin}, :line_column),
    do: [{Path.join(home(), "Library/Application Support/JetBrains/Toolbox/scripts"), true}]

  defp install_dirs(_os, _style), do: []

  # The program `name` in `dir`; on Windows with one of PATHEXT's extensions, and with
  # `numbered?` also `name1`, `name2` (a JetBrains Toolbox that has several installs).
  defp executable_in({:win32, _}, dir, name, _numbered?) do
    names = if Path.extname(name) == "", do: Enum.map(pathext(), &(name <> &1)), else: [name]
    Enum.find_value(names, &regular_in(dir, &1, false))
  end

  defp executable_in(_os, dir, name, numbered?) do
    regular_in(dir, name, true) || (numbered? && numbered_in(dir, name)) || nil
  end

  defp regular_in(dir, name, check_mode?) do
    path = Path.join(dir, name)

    case HalC2.Executable.stat(path) do
      {:ok, %{type: :regular} = stat} -> if !check_mode? or executable?(stat), do: path
      _ -> nil
    end
  end

  defp numbered_in(dir, name) do
    with {:ok, entries} <- File.ls(dir) do
      entries
      |> Enum.filter(&Regex.match?(~r/\A#{Regex.escape(name)}\d+\z/, &1))
      |> Enum.sort()
      |> Enum.find_value(&regular_in(dir, &1, true))
    end
  end

  # Whether the MC's own user may run the file: an execute bit that belongs to another
  # owner or group (mode 0641) does not make it runnable, and a launch of it would fail
  # silently after the editor was offered.
  defp executable?(%{mode: mode, uid: uid, gid: gid}) do
    import Bitwise
    {me, groups} = identity()

    cond do
      me == nil -> (mode &&& 0o111) != 0
      me == 0 -> (mode &&& 0o111) != 0
      uid == me -> (mode &&& 0o100) != 0
      gid in groups -> (mode &&& 0o010) != 0
      true -> (mode &&& 0o001) != 0
    end
  end

  # The MC's user and groups, asked of `id` once per node (nil when it cannot say).
  # `id` is found on the PATH and given fixed arguments.
  # sobelow_skip ["CI.System"]
  defp identity do
    case :persistent_term.get({__MODULE__, :identity}, :unset) do
      :unset ->
        found =
          with id when id != nil <- HalC2.Executable.find("id"),
               {uid, 0} <- System.cmd(id, ["-u"]),
               {gids, 0} <- System.cmd(id, ["-G"]) do
            {String.to_integer(String.trim(uid)),
             gids |> String.split() |> Enum.map(&String.to_integer/1)}
          else
            _ -> {nil, []}
          end

        HalC2.PersistentTerm.put({__MODULE__, :identity}, found)
        found

      found ->
        found
    end
  rescue
    _ -> {nil, []}
  end

  @doc "Opens `cwd` (optionally `path:line[:column]`) in an editor, without waiting for it."
  def open(%{"cwd" => target, "editor" => "file-manager"} = input) do
    reveal = input["reveal"] == true

    case wsl_show(target, reveal) || windows_folder_handler(target, reveal) do
      {command, args} ->
        launch(command, args, input)

      nil ->
        case system_file_manager() do
          nil ->
            {:error,
             %{"_tag" => "ExternalLauncherUnsupportedEditorError", "editor" => "file-manager"}}

          command ->
            if command == "xdg-open" and selected_on_linux?(target, reveal),
              do: {:ok, nil},
              else: launch(command, show(command, target, reveal), input)
        end
    end
  end

  # The default editor is handed a path alone: there is no common way to say a line.
  def open(%{"cwd" => target, "editor" => "default"} = input) do
    case default_editor() do
      nil ->
        {:error, %{"_tag" => "ExternalLauncherUnsupportedEditorError", "editor" => "default"}}

      {command, args} ->
        file =
          if File.dir?(expand(target)),
            do: target,
            else: Regex.replace(~r/:\d+(?::\d+)?$/, target, "")

        launch(command, with_file(args, tilde(file)), input)
    end
  end

  def open(%{"cwd" => target, "editor" => id} = input) do
    case List.keyfind(@editors, id, 0) do
      nil ->
        {:error, %{"_tag" => "ExternalLauncherUnknownEditorError", "editor" => id}}

      {_, commands, base, style} ->
        case find_command(id, commands, style) do
          nil ->
            {:error,
             %{
               "_tag" => "ExternalLauncherCommandNotFoundError",
               "editor" => id,
               "command" => hd(commands)
             }}

          command ->
            with :ok <- shim_safe(command, target) do
              args = base ++ own_window(id, target) ++ args(style, target, input["projectRoot"])
              launch(command, args, input)
            end
        end
    end
  end

  # The default editor's arguments with `file` in them: where the registered command line
  # puts it (`{:file, "--open=%1"}`, from Windows), else last. Only the placeholders that
  # stand for the file (`%1`, `%L`, `%l`, `%*`) decide that: an argument holding only
  # other parameters (`%S`, `%2`) is no place for the file, so it still goes last. An
  # argument that is left empty (a bare `%2`, which the shell fills with the extra
  # parameter there is none of) is dropped, as the shell's command line parsing drops it.
  # A quoted bare placeholder (`"%2"`) drops too, where the shell would pass one empty
  # argument instead: quoting is already lost by the split, so this is a deliberate
  # small divergence from the shell.
  defp with_file(args, file) do
    substituted =
      Enum.flat_map(args, fn
        {:file, template} ->
          case String.replace(template, file_placeholder(), &placeholder_value(&1, file)) do
            "" -> []
            arg -> [arg]
          end

        arg ->
          [arg]
      end)

    if Enum.any?(args, &file_argument?/1), do: substituted, else: substituted ++ [file]
  end

  # Whether the argument names the file, which is what decides against appending it last.
  defp file_argument?({:file, template}), do: String.match?(template, ~r/%[1lL*]/)
  defp file_argument?(_), do: false

  # The shell parameters of a registered command line. `%1`, `%L` and `%l` stand for the
  # file, and so does `%*` (all arguments), as the file is the only one given. The others
  # get what the shell gives a program started without them: `%S` the show command
  # (normal), `%H` and `%I` no window or DDE handle, `%W` the file's directory (the
  # working directory Explorer would start the editor in) and `%2` to `%9` the extra
  # parameters (there are none). The values are
  # put in by a function because a replacement string would read the backslashes of a
  # Windows path (`\\2`) as group references.
  defp file_placeholder, do: ~r/%[1lL*SHIW2-9]/

  defp placeholder_value("%S", _file), do: "1"
  defp placeholder_value("%" <> parameter, _file) when parameter in ["H", "I"], do: "0"

  defp placeholder_value("%W", file), do: Path.dirname(file)

  defp placeholder_value("%" <> parameter, _file) when parameter in ~w(2 3 4 5 6 7 8 9),
    do: ""

  defp placeholder_value(_file_parameter, file), do: file

  # Only a whole folder asks for a window of its own: a file goes to the window that has
  # its project. A folder already open keeps its window, which VS Code brings forward.
  defp own_window(id, target),
    do: if(id in @own_window and File.dir?(expand(target)), do: ["--new-window"], else: [])

  # The target is expanded to an absolute path first: a relative name that
  # starts with `-` would otherwise reach the editor as one of its own flags. A
  # JetBrains IDE is also given the project's root (when the client says it) ahead of the
  # file, so it opens the file in that project's window, not the one used last. An existing
  # folder is opened whole even when its name ends like a position (`build:2026`); a file
  # that only exists under such a name is still read as `path:line`, which clients send.
  defp args(style, target, project_root) do
    position =
      if not File.dir?(expand(target)), do: Regex.run(~r/^(.*?):(\d+)(?::(\d+))?$/, target)

    case {style, position} do
      {:goto, [_, path, line]} ->
        ["--goto", "#{expand(path)}:#{line}"]

      {:goto, [_, path, line, column]} ->
        ["--goto", "#{expand(path)}:#{line}:#{column}"]

      {:line_column, [_, path, line]} ->
        project(project_root) ++ ["--line", line, expand(path)]

      {:line_column, [_, path, line, column]} ->
        # JetBrains IDEs (the `:line_column` family) count columns from zero.
        project(project_root) ++
          [
            "--line",
            line,
            "--column",
            to_string(max(String.to_integer(column) - 1, 0)),
            expand(path)
          ]

      _ ->
        [expand(target)]
    end
  end

  defp project(root) when is_binary(root) and root != "", do: [expand(root)]
  defp project(_), do: []

  defp home, do: env("HOME") || env("USERPROFILE") || System.user_home!()

  # A leading `~` is the user's home folder, which the editor or file manager would
  # otherwise take for a folder of that name inside the project.
  defp tilde("~"), do: home()
  defp tilde("~/" <> rest), do: Path.join(home(), rest)
  defp tilde(path), do: path

  # A Windows path on a Windows host stays as written, whatever its slashes: the host's
  # own path rules apply to it (a stand-in host on another OS would resolve it against a
  # folder). Under WSL a drive path or `file:///C:/...` link is the path of its mount.
  defp expand(path) do
    path = path |> tilde() |> wsl_mount()

    if windows_path?(path) and os_type() == {:win32, :nt} and
         not match?({:win32, _}, :os.type()),
       do: path,
       else: Path.expand(path)
  end

  defp windows_path?(path), do: String.match?(path, ~r/\A([A-Za-z]:[\\\/]|\\\\)/)

  # `C:\work\app`, `C:/work/app` and `file:///C:/work/app` as `/mnt/c/work/app` under WSL.
  defp wsl_mount(path) do
    with true <- wsl?(),
         [_, drive, rest] <-
           Regex.run(~r{\A(?:file:///)?([A-Za-z]):[\\/](.*)\z}s, path) do
      Path.join(["/mnt", String.downcase(drive), String.replace(rest, "\\", "/")])
    else
      _ -> path
    end
  end

  # A command shim (`code.cmd`) has cmd.exe read its arguments again, and a line break or
  # a double quote in them ends or splits the command line there. Neither can be in a
  # Windows file name, so a path holding one is refused. Not run on a real Windows host;
  # whether `&`, `|` or `%` in an unquoted argument reach cmd.exe as syntax is #3238.
  defp shim_safe(command, target) do
    if os_type() == {:win32, :nt} and String.downcase(Path.extname(command)) in [".cmd", ".bat"] and
         String.match?(target, ~r/[\r\n"]/) do
      {:error,
       %{
         "_tag" => "ExternalLauncherEditorSpawnError",
         "command" => command,
         "args" => [],
         "cause" => "the path holds a line break or a double quote a command shim would mangle"
       }}
    else
      :ok
    end
  end

  # How to launch the user's default text editor, or nil without one. On Linux that is the
  # desktop entry `xdg-mime` names for text/plain, run through `gio launch`, which also
  # opens a terminal for terminal editors such as Neovim. On macOS it is `open -t`, on
  # Windows the program registered for `.txt`.
  defp default_editor do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:unix, :darwin} ->
        {"open", ["-t"]}

      {:win32, _} ->
        windows_text_editor()

      _ ->
        with true <- display?(),
             xdg_mime when xdg_mime != nil <- HalC2.Executable.find("xdg-mime"),
             gio when gio != nil <- HalC2.Executable.find("gio"),
             entry when entry != nil <- desktop_entry(text_plain_handler(xdg_mime)) do
          {gio, ["launch", entry]}
        else
          _ -> nil
        end
    end
  end

  # The program Windows opens `.txt` files with, from the registry through `reg query`: the
  # user's choice, else the class registered for the extension, and that class's
  # `shell\open\command`. Nil without one. A Store app's class names no command line (it
  # activates through `DelegateExecute`), and `reg` then prints the localized text
  # "(value not set)" as the data, so the program must resolve to an executable: that also
  # drops an association to an uninstalled editor, and a command line whose program is an
  # unquoted path with spaces (`C:\Program Files\Editor\e.exe %1` splits to program
  # `C:\Program`, which counts as no editor: a rooted, drive-relative or UNC program word
  # without an extension is refused before the lookup, as on Windows the lookup would try
  # executable extensions on it and run a planted `C:\Program.exe`, #409). Prefix matching
  # stays out on purpose: if it is ever added it must try the longest join of leading words first,
  # never CreateProcess's shortest-first order, which runs a planted `C:\Program.exe`.
  # Two more divergences from Explorer: the `UserChoice`
  # `Hash` is not validated (Windows ignores a choice whose hash does not match) and
  # `UserChoiceLatest` is not read, so the MC can name an editor Explorer would not use.
  # Like xdg-mime, it runs while a client waits for the server config, so the queries
  # share one 2 s deadline (`lookup/2`). On timeout the task is killed, which closes its
  # port but may leave a hung `reg.exe` to exit on its own: the deadline protects the
  # client, not the process table.
  #
  # `available/0` runs on every server config build (and so on unrelated requests such
  # as the auth session), and each lookup spawns up to three `reg.exe` processes, so the
  # answer, nil included, is kept for `:windows_editor_cache_ms` (a minute by default;
  # tests set 0). An association changed in the meantime shows up within that minute.
  defp windows_text_editor do
    ttl = Application.get_env(:hal_c2, :windows_editor_cache_ms, 60_000)
    now = System.monotonic_time(:millisecond)

    case ttl > 0 && :persistent_term.get({__MODULE__, :windows_editor}, nil) do
      {expires, editor} when expires > now ->
        editor

      _ ->
        editor = lookup(&registered_text_editor/0, nil)

        if ttl > 0,
          do: HalC2.PersistentTerm.put({__MODULE__, :windows_editor}, {now + ttl, editor})

        editor
    end
  end

  # Runs `fun` in a task for at most 2 s (`:editor_lookup_ms`): a lookup that hangs, raises
  # (a program path that is not valid UTF-8, a vanished executable) or exits counts as
  # `default`, and never takes the caller down with it.
  defp lookup(fun, default) do
    task =
      Task.async(fn ->
        try do
          fun.()
        rescue
          _ -> default
        catch
          _, _ -> default
        end
      end)

    deadline = Application.get_env(:hal_c2, :editor_lookup_ms, 2_000)

    case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, value} -> value
      _ -> default
    end
  end

  defp registered_text_editor do
    explorer = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts"

    # The `UserChoice` ProgId is taken as it stands (see `windows_text_editor/0`).
    with reg when reg != nil <- HalC2.Executable.find("reg"),
         editor when editor != nil <- windows_editor(reg, explorer) do
      editor
    else
      _ -> nil
    end
  end

  # The editor that opens `.txt` files: the `shell\open\command` of the class the
  # user's choice names, else the class registered for the extension. A choice naming
  # a class with no usable command falls through to the extension's class. That is a
  # deliberate divergence from Explorer for a Store app's `DelegateExecute` class:
  # the choice is valid and Explorer would open it, but no command line can launch
  # it, so the MC offers the extension's editor rather than none. A genuinely broken
  # choice (an uninstalled editor) falls through the same way. Nil without either.
  defp windows_editor(reg, explorer) do
    with nil <-
           editor_of_class(
             reg,
             reg_class(reg, [explorer <> "\\.txt\\UserChoice", "/v", "ProgId"])
           ) do
      editor_of_class(reg, reg_class(reg, ["HKCR\\.txt", "/ve"]))
    end
  end

  # The class a registry value names, or nil.
  defp reg_class(reg, args) do
    case reg_value(reg, args) do
      {_, class} -> class
      nil -> nil
    end
  end

  # The editor a registry class opens text files in, or nil. Only `REG_EXPAND_SZ`
  # command data holds `%VAR%` for the shell to expand; a `REG_SZ` command line keeps
  # its percent signs literally, as the shell leaves them.
  defp editor_of_class(_reg, nil), do: nil

  defp editor_of_class(reg, class) do
    # A ProgId is a single key name, or `Applications\<exe>` when the user picked
    # an executable in the Open With dialog. Anything else with a path separator
    # in it would walk the lookup to an unrelated key, so it names no editor (and
    # the extension's class gets its chance, as with any unusable choice).
    if class =~ ~r/\A[^\\\/]+\z/ or class =~ ~r/\AApplications\\[^\\\/]+\z/,
      do: editor_of_named_class(reg, class),
      else: nil
  end

  defp editor_of_named_class(reg, class) do
    case reg_value(reg, ["HKCR\\#{class}\\shell\\open\\command", "/ve"]) do
      nil ->
        nil

      {type, line} ->
        line = if type == "REG_EXPAND_SZ", do: expand_variables(line), else: line

        with [program | args] <- command_words(line),
             false <- extensionless_windows_path?(program),
             command when command != nil <- HalC2.Executable.find(program) do
          {command,
           for arg <- args do
             if String.match?(arg, file_placeholder()), do: {:file, arg}, else: arg
           end}
        else
          _ -> nil
        end
    end
  end

  # An unquoted program path with spaces splits to its first word (`C:\Program`),
  # and on Windows `find_executable` would try PATHEXT extensions on it, so a
  # planted `C:\Program.exe` would be offered and run (#409). An extensionless
  # program word that names a Windows place (a drive, rooted or not: `C:\`, `C:/`,
  # `C:Program`; a root: `\Program` or `/Program`, both rooted on the current drive;
  # or a UNC share) therefore counts as no editor, on every host. A bare name such as
  # `notepad` is looked up on PATH.
  defp extensionless_windows_path?(program) do
    String.match?(program, ~r/\A([A-Za-z]:|[\\\/])/) and Path.extname(program) == ""
  end

  # The `{type, data}` of the value `reg query` prints for `args`, or nil. `reg` writes
  # in the console's code page, so a path with characters outside ASCII can come back
  # as invalid UTF-8, which counts as no value (no editor offered); a PowerShell query
  # or `chcp 65001` would read it.
  defp reg_value(reg, args) do
    with {out, 0} <- System.cmd(reg, ["query" | args], stderr_to_stdout: true),
         [_, type, data] <- Regex.run(~r/^\s+\S.*?\s+(REG_[A-Z_]+)\s+(\S.*?)\s*$/m, out),
         true <- String.valid?(data) do
      {type, data}
    else
      _ -> nil
    end
  end

  # `%SystemRoot%` and the like, as REG_EXPAND_SZ data holds them; `%1` is not one.
  defp expand_variables(line) do
    Regex.replace(~r/%([A-Za-z_][A-Za-z0-9_()]*)%/, line, fn all, name ->
      System.get_env(name) || all
    end)
  end

  # A Windows command line split into arguments by the MSVC CRT rules (not
  # `CommandLineToArgvW`, which toggles quoting on a doubled quote instead): white space
  # separates arguments outside quotes, and a quote starts or ends quoted text inside an
  # argument (`--dir="C:\My Data"` is one argument). The CRT reading is the useful one
  # here because the editor's own runtime re-parses the final command line. Backslashes
  # only count before a quote: 2n of them give n backslashes and the quote opens or
  # closes quoted text, 2n+1 give n backslashes and a literal quote. Inside quoted text
  # a doubled quote is one literal quote and the text stays quoted (`"a""b"` is `a"b`).
  @doc false
  def command_words(line), do: split_words(line, nil, false, [])

  defp split_words("", nil, _quoted, words), do: Enum.reverse(words)
  defp split_words("", word, _quoted, words), do: Enum.reverse([word | words])

  defp split_words(<<c, rest::binary>>, word, false, words) when c in [?\s, ?\t],
    do: split_words(rest, nil, false, if(word, do: [word | words], else: words))

  defp split_words(<<?\\, _::binary>> = line, word, quoted, words) do
    [slashes] = Regex.run(~r/^\\+/, line)
    count = byte_size(slashes)
    rest = binary_part(line, count, byte_size(line) - count)

    case rest do
      <<?", after_quote::binary>> ->
        word = (word || "") <> String.duplicate("\\", div(count, 2))

        if rem(count, 2) == 1,
          do: split_words(after_quote, word <> ~s("), quoted, words),
          else: split_words(after_quote, word, not quoted, words)

      _ ->
        split_words(rest, (word || "") <> slashes, quoted, words)
    end
  end

  defp split_words(<<?", ?", rest::binary>>, word, true, words),
    do: split_words(rest, (word || "") <> ~s("), true, words)

  defp split_words(<<?", rest::binary>>, word, quoted, words),
    do: split_words(rest, word || "", not quoted, words)

  defp split_words(<<c, rest::binary>>, word, quoted, words),
    do: split_words(rest, (word || "") <> <<c>>, quoted, words)

  # The desktop entry id xdg-mime names for text/plain, or "". It runs while a client
  # waits for the server config, so a hung xdg-mime (a broken D-Bus or desktop session)
  # counts as no default after 2 s; killing the task takes xdg-mime with it.
  defp text_plain_handler(xdg_mime) do
    lookup(
      fn ->
        Exile.stream!([xdg_mime, "query", "default", "text/plain"], stderr: :disable)
        |> Enum.join()
      end,
      ""
    )
    |> String.trim()
  end

  # The file of desktop entry `id`, searched for as the XDG base directory spec says: a
  # variable that is unset, empty or relative falls back to its default. An entry in a
  # subfolder has the folders in its id (`vendor/editor.desktop` is `vendor-editor.desktop`),
  # so a folder without the file by name is searched for one with that id.
  defp desktop_entry(""), do: nil

  defp desktop_entry(id) do
    home = xdg_dirs("XDG_DATA_HOME", Path.join(System.user_home!(), ".local/share"))
    dirs = xdg_dirs("XDG_DATA_DIRS", "/usr/local/share:/usr/share")

    Enum.find_value(home ++ dirs, fn dir ->
      applications = Path.join(dir, "applications")
      direct = Path.join(applications, id)

      if File.regular?(direct) do
        direct
      else
        applications
        |> Path.join("*/**/*.desktop")
        |> Path.wildcard()
        |> Enum.find(&(Path.relative_to(&1, applications) |> String.replace("/", "-") == id))
      end
    end)
  end

  defp xdg_dirs(name, default) do
    case (System.get_env(name) || "") |> String.split(":") |> Enum.filter(&absolute?/1) do
      [] -> String.split(default, ":")
      dirs -> dirs
    end
  end

  defp absolute?(path), do: Path.type(path) == :absolute

  defp display?, do: own_display?() or desktop?(session_display())

  defp own_display?,
    do: Enum.any?(["DISPLAY", "WAYLAND_DISPLAY"], &(System.get_env(&1, "") != ""))

  defp desktop?(session),
    do: session != nil and Enum.any?(["DISPLAY", "WAYLAND_DISPLAY"], &Map.has_key?(session, &1))

  # An MC started before the user logged in to the desktop has no display of its own, but
  # the login hands its display to systemd's user manager, with the session bus a file
  # manager is reached over. Those it keeps, or nil when there is nothing to ask: the MC
  # has a display, the host is not a Linux desktop, or systemd cannot say in time.
  defp session_display do
    if own_display?(), do: nil, else: session_variables(@display ++ @session_bus)
  end

  # Those of `names` the systemd user manager keeps, or nil when there is nothing to ask:
  # the host is not a Linux desktop, or systemd cannot say in time.
  # `config :hal_c2, editor_systemctl:` names the command in tests, false for none.
  defp session_variables(names) do
    with {:unix, :linux} <- os_type(),
         false <- wsl?(),
         name when is_binary(name) <-
           Application.get_env(:hal_c2, :editor_systemctl, "systemctl"),
         systemctl when systemctl != nil <- HalC2.Executable.find(name) do
      lookup(
        fn ->
          Exile.stream!([systemctl, "--user", "show-environment"], stderr: :disable)
          |> Enum.join()
          |> variables(names)
        end,
        nil
      )
    else
      _ -> nil
    end
  end

  # `NAME=value` lines; systemd writes a value with unusual characters as `$'...'`.
  defp variables(environment, names) do
    for line <- String.split(environment, "\n"),
        [name, value] <- [String.split(line, "=", parts: 2)],
        name in names,
        value = unquoted(value),
        value != "",
        into: %{},
        do: {name, value}
  end

  defp unquoted("$'" <> quoted),
    do: Regex.replace(~r/\\(.)/, String.trim_trailing(quoted, "'"), "\\1")

  defp unquoted(value), do: value

  # What a launch adds to the MC's environment: the desktop session's variables the MC
  # does not have. An error when systemd answers and nobody is logged in to a desktop,
  # unless the MC was started in a terminal of VS Code's remote window: `code` there
  # opens in the window on the user's own computer and needs no display here.
  defp desktop_env do
    session = session_display()

    cond do
      session == nil ->
        {:ok, []}

      desktop?(session) ->
        {:ok, for({name, value} <- session, System.get_env(name, "") == "", do: {name, value})}

      System.get_env("VSCODE_IPC_HOOK_CLI", "") != "" ->
        {:ok, []}

      true ->
        :no_desktop
    end
  end

  # The file manager only ever shows folders: a folder opens, anything else is shown
  # selected in the folder that holds it. Handing a file to `open`, `explorer` or
  # `xdg-open` runs whatever the desktop maps its type to, and the target is a workspace
  # path an agent or a cloned repository controls (a planted shortcut, script or app).
  # On macOS and Windows a folder opens only when it is a plain one: not a link, and with
  # no extension, since `open` launches a `.app` bundle and Explorer runs a shell folder
  # named `x.{CLSID}`. xdg-open has no way to select a file, so on Linux it shows the
  # file's folder when `selected_on_linux?/2` could not. Explorer's `/select,` goes in an
  # argument of its own so a path with a space is quoted on its own (written to Microsoft's
  # documented form; unverified on a real Windows host, like #397).
  defp show("xdg-open", target, _reveal) do
    path = expand(target)
    [if(File.dir?(path), do: path, else: Path.dirname(path))]
  end

  # The path is expanded first so what is checked is what is opened: no trailing slash
  # that makes `lstat` follow a link, no `..` that a link would take somewhere else.
  defp show("open", target, reveal) do
    path = expand(target)
    if reveal or not plain_folder?(path), do: ["-R", path], else: [path]
  end

  defp show("explorer", target, reveal) do
    path = expand(target)
    windows = String.replace(path, "/", "\\")
    if reveal or not plain_folder?(path), do: ["/select,", windows], else: [windows]
  end

  # Whether the desktop's file manager showed the target selected in its folder, asked over
  # D-Bus as freedesktop.org's file manager interface has it. False for a folder that is
  # only to be opened, and when there is no `gdbus`, no file manager answers to the
  # interface, or it does not answer in time. `config :hal_c2, editor_gdbus:` names the
  # command in tests, false for none.
  defp selected_on_linux?(target, reveal) do
    path = expand(target)

    with true <- reveal or not File.dir?(path),
         name when is_binary(name) <- Application.get_env(:hal_c2, :editor_gdbus, "gdbus"),
         gdbus when gdbus != nil <- HalC2.Executable.find(name) do
      # Everything GVariant's text form gives a meaning to is percent-encoded.
      uri = "file://" <> URI.encode(path, &(URI.char_unreserved?(&1) or &1 == ?/))

      call =
        ~w(call --session --dest org.freedesktop.FileManager1
           --object-path /org/freedesktop/FileManager1
           --method org.freedesktop.FileManager1.ShowItems) ++ [~s(["#{uri}"]), ""]

      env = bus_env()

      lookup(
        fn ->
          # Raises when gdbus fails.
          Exile.stream!([gdbus | call], env: env, stderr: :disable) |> Stream.run()
          true
        end,
        false
      )
    else
      _ -> false
    end
  end

  # What the probe is given, rather than whatever the MC happens to hold: the MC's own
  # environment less what a release put there (`HalC2.Subprocess.Env.overlay/1`), plus the
  # session bus variables the MC has none of. An MC started as a service, before the user
  # logged in, has no `DBUS_SESSION_BUS_ADDRESS`, and the login hands that to systemd's
  # user manager, which is where the display comes from too (`session_display/0`). Nothing
  # is added when the MC already has them or systemd cannot say; gdbus then reaches no bus
  # and the caller opens the folder instead, inside `lookup/2`'s deadline either way.
  defp bus_env do
    session =
      with [_ | _] = missing <- Enum.reject(@session_bus, &(System.get_env(&1, "") != "")),
           kept when is_map(kept) <- session_variables(missing) do
        Map.to_list(kept)
      else
        _ -> []
      end

    HalC2.Subprocess.Env.overlay(session)
  end

  # `config :hal_c2, host_root:` puts a stand-in host's folders (a drive that exists only
  # on the host the test fakes) under a folder of the real one.
  defp plain_folder?(path) do
    path = Path.join(Application.get_env(:hal_c2, :host_root, "/"), path)
    match?({:ok, %{type: :directory}}, File.lstat(path)) and Path.extname(path) == ""
  end

  # Under WSL a folder opens in Windows Explorer by its Windows path, and a file is shown
  # selected through PowerShell (which starts Explorer without it giving up with exit code
  # 1 as the bridge does). Nil, so the Linux file manager is used, when the bridge, PowerShell
  # or a Windows path for the file is missing. Unverified on a real WSL host.
  defp wsl_show(target, reveal) do
    path = expand(target)

    with true <- wsl?(),
         explorer when explorer != nil <- HalC2.Executable.find("explorer.exe"),
         win when win != nil <- wsl_windows_path(path) do
      cond do
        not (reveal or not plain_folder?(path)) ->
          {"explorer.exe", [win]}

        HalC2.Executable.find("powershell.exe") != nil and not String.match?(win, ~r/['"\r\n]/) ->
          {"powershell.exe",
           [
             "-NoProfile",
             "-NonInteractive",
             "-Command",
             ~s(Start-Process explorer.exe -ArgumentList '/select,"#{win}"')
           ]}

        true ->
          nil
      end
    else
      _ -> nil
    end
  end

  # `/mnt/c/projects/app` is `C:\projects\app` on its drive; anything else is as `wslpath`
  # names it (`\\wsl.localhost\<distro>\...`), when it names a drive or a network share.
  # `wslpath` is found on the PATH and given a fixed flag and the path as one argument.
  # sobelow_skip ["CI.System"]
  defp wsl_windows_path(path) do
    case Regex.run(~r{\A/mnt/([a-z])(?:/(.*))?\z}s, path) do
      [_, drive, rest] ->
        String.upcase(drive) <> ":\\" <> String.replace(rest, "/", "\\")

      [_, drive] ->
        String.upcase(drive) <> ":\\"

      nil ->
        with wslpath when wslpath != nil <- HalC2.Executable.find("wslpath"),
             {out, 0} <- System.cmd(wslpath, ["-w", path]),
             win = String.trim_trailing(out, "\n"),
             true <- windows_path?(win) do
          win
        else
          _ -> nil
        end
    end
  end

  # A Windows folder opens with the program set as the default of `Directory`'s shell
  # (Directory Opus and the like), else in Explorer. Only a plain folder is handed over:
  # revealing a file selected in its folder is Explorer's. Nil for Explorer.
  defp windows_folder_handler(target, false) do
    with {:win32, _} <- os_type(),
         reg when reg != nil <- HalC2.Executable.find("reg"),
         verb when verb != nil <- lookup(fn -> directory_verb(reg) end, nil),
         path = expand(target),
         true <- plain_folder?(path),
         [program | args] <- verb,
         command when command != nil <- HalC2.Executable.find(program) do
      {command, with_file(for(arg <- args, do: {:file, arg}), String.replace(path, "/", "\\"))}
    else
      _ -> nil
    end
  end

  defp windows_folder_handler(_target, true), do: nil

  # The command line of the verb `HKCR\Directory\shell` names as its default; none when it
  # names no verb, or `none`, or the stock `open`, which is Explorer's.
  defp directory_verb(reg) do
    with {_, verb} when verb not in ["", "none", "open"] <-
           reg_value(reg, ["HKCR\\Directory\\shell", "/ve"]),
         {type, line} <- reg_value(reg, ["HKCR\\Directory\\shell\\#{verb}\\command", "/ve"]) do
      line = if type == "REG_EXPAND_SZ", do: expand_variables(line), else: line
      command_words(line)
    else
      _ -> nil
    end
  end

  # The file manager the MC offers: under WSL Windows Explorer when its bridge is there.
  defp file_manager do
    if wsl?() and HalC2.Executable.find("explorer.exe"),
      do: "explorer.exe",
      else: system_file_manager()
  end

  # `config :hal_c2, os_type:` stands in for `:os.type()` in tests.
  defp system_file_manager do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:unix, :darwin} ->
        "open"

      {:win32, _} ->
        "explorer"

      _ ->
        if display?() && HalC2.Executable.find("xdg-open") && folder_handler?(), do: "xdg-open"
    end
  end

  # Whether anything opens folders: without an `inode/directory` handler xdg-open fails
  # after it has detached, and the client would see nothing happen. A missing xdg-mime,
  # a query that fails and one that stalls past its deadline count as none, which costs
  # only the file manager.
  defp folder_handler? do
    case HalC2.Executable.find("xdg-mime") do
      nil ->
        false

      xdg_mime ->
        lookup(
          fn ->
            Exile.stream!([xdg_mime, "query", "default", "inode/directory"], stderr: :disable)
            |> Enum.join()
            |> String.trim() != ""
          end,
          false
        )
    end
  end

  # Editor CLIs hand off to the app and return; nothing waits on them. On Unix the app is
  # started detached: in a session of its own and with its standard streams on /dev/null,
  # so it outlives the MC and shares no pipe with it. Without that, a program that does
  # not exit on its own (`xdg-open` starting a terminal editor with no terminal) kept the
  # MC's end of the pipe open, and the process and its port stayed until the MC stopped.
  # The shell returns as soon as it has started the program, so this does not wait on it.
  defp launch(command, args, %{"cwd" => target, "editor" => editor}) do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} ->
        launch_detached(command, args)
        {:ok, nil}

      _ ->
        case desktop_env() do
          {:ok, session} ->
            script = ~s("$@" </dev/null >/dev/null 2>&1 &)
            argv = ["-c", script, "sh" | new_session() ++ [command | args]]
            System.cmd("/bin/sh", argv, env: HalC2.Subprocess.Env.overlay() ++ session)
            {:ok, nil}

          :no_desktop ->
            cause =
              "nobody is logged in to a desktop on this host, so there is nowhere to show it"

            {:error,
             %{
               "_tag" => "ExternalLauncherEditorSpawnError",
               "editor" => editor,
               "target" => target,
               "command" => command,
               "args" => args,
               "cause" => cause,
               "message" => "Cannot open the editor: " <> cause <> "."
             }}
        end
    end
  end

  # On Windows the editor is spawned detached: no standard streams, and the port is
  # closed as soon as the program starts, so nothing waits on it and nothing it writes
  # is buffered. A default editor can be a GUI program that stays open until the user
  # closes it; `System.cmd` in a task pinned a task and a port for that whole lifetime.
  # A program that cannot be found or started still counts as launched, as it did in
  # the task, but both cases log a warning, since the caller has no channel for the
  # failure. The close is isolated from that rescue: a program that exits before the
  # close runs still counts as started, never as failed.
  # Accepted divergences from Explorer, unverified on a real Windows host (tracked in
  # #397): these apply to every Windows launch through `launch/3`, not just the
  # default editor — named editors and the file manager go through here too.
  # Whether `.cmd`/`.bat` shims run is unverified: `:spawn_executable` is
  # CreateProcess-backed, but Elixir's `System.cmd` docs warn batch files run
  # implicitly through `cmd.exe` on the path that shares this primitive, and
  # named editors (VS Code, Cursor and friends) typically resolve through
  # PATHEXT to a `.cmd` shim. If they do run, untrusted arguments must not
  # reach a batch file (the BatBadBut risk); if they do not, such editors
  # start nothing. A real Windows host must settle which (#397);
  # `:hide` with `:nouse_stdio` suits a GUI program, while a registered console editor
  # gets no console and no standard streams; and `:spawn_executable` builds the
  # CreateProcess command line from `args`, so a spaced target path or an embedded
  # quote round-trips only as far as OTP's Windows quoting is correct.
  defp launch_detached(command, args) do
    with path when path != nil <- HalC2.Executable.find(command) do
      env =
        for {name, value} <- HalC2.Subprocess.Env.overlay(),
            do: {to_charlist(name), to_charlist(value)}

      port =
        Port.open(
          {:spawn_executable, path},
          [:binary, :nouse_stdio, :hide, args: args, env: env]
        )

      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    else
      _ ->
        Logger.warning("program failed to start: #{inspect(command)}: not found")
        nil
    end
  rescue
    error ->
      Logger.warning("program failed to start: #{inspect(command)}: #{inspect(error)}")
      nil
  end

  # The program that puts what it runs in a session of its own, so the desktop stopping
  # the MC's process group does not take the editor with it. Linux has `setsid`; stock
  # macOS does not, but ships perl. With neither, the program only loses the MC's pipes.
  defp new_session do
    cond do
      setsid = HalC2.Executable.find("setsid") ->
        [setsid]

      perl = HalC2.Executable.find("perl") ->
        [perl, "-MPOSIX", "-e", "POSIX::setsid(); exec @ARGV or die"]

      true ->
        []
    end
  end
end

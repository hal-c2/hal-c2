defmodule HalC2.Steps.Platform.HostIntegration do
  import HalC2.Test.Shell, only: [sh: 1]
  @moduledoc "Steps for features/mc/platform/host-integration.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @editors %{
    "VS Code" => {"code", "vscode"},
    "Cursor" => {"cursor", "cursor"},
    "Zed" => {"zed", "zed"},
    "IntelliJ" => {"idea", "idea"},
    "Antigravity IDE" => {"antigravity", "antigravity"}
  }

  # --- fake host programs --------------------------------------------------------------

  # A directory at the front of PATH for this scenario's fake programs.
  defp bin(context) do
    case context[:bin] do
      nil ->
        dir = Mc.tmp_dir(context.mc, "bin")
        World.put_os_env("PATH", dir <> ":" <> System.get_env("PATH"))
        Map.put(context, :bin, dir)

      _ ->
        context
    end
  end

  # Installs `name` as a program that reports its arguments to this test over TCP and
  # then stays running until the test hangs up. `file` is the name it is stored under
  # when that differs from the name it reports (a Windows editor path needs an extension).
  defp install(context, name, file \\ nil) do
    context = bin(context) |> listen()
    path = Path.join(context.bin, file || name)

    File.write!(path, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
    printf '%s\\x1f' #{sh(name)} "$@" >&3
    printf '\\n' >&3
    read -r -u 3 _
    """)

    File.chmod!(path, 0o755)
    context
  end

  # Like `install/2`, but also reports whether the program's standard streams lead to
  # /dev/null, then its process id and process group: `name`, the arguments, then
  # `in out err pid pgid`. Only POSIX tools, so it runs on macOS as well as Linux.
  defp install_probe(context, name) do
    context = install(context, name)

    File.write!(Path.join(context.bin, name), """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
    printf '%s\\x1f' #{sh(name)} "$@" >&3
    for fd in 0 1 2; do
      if [ /dev/fd/$fd -ef /dev/null ]; then printf 'null ' >&3; else printf 'other ' >&3; fi
    done
    printf '%s %s\\n' "$$" "$(ps -o pgid= -p $$ | tr -d ' ')" >&3
    read -r -u 3 _
    """)

    context
  end

  # Takes setsid off PATH, leaving what the fake programs and the perl fallback need.
  defp without_setsid(context) do
    context = bin(context)
    tools = Mc.tmp_dir(context.mc, "tools")

    for tool <- ~w(env bash ps tr perl), path = System.find_executable(tool) do
      File.ln_s!(path, Path.join(tools, tool))
    end

    World.put_os_env("PATH", context.bin <> ":" <> tools)
    context
  end

  # A PATH of this scenario's fake programs and the few real tools they and the MC need,
  # so an editor the host has installed cannot show up in a scan that must not find it.
  defp isolated(context) do
    # Its own $HOME too: the scan also looks in `~/.local/bin`.
    Mc.Host.home(context)
    context = bin(context)
    tools = Mc.tmp_dir(context.mc, "tools")

    for tool <- ~w(env bash ps tr perl setsid id wc cat sed grep sleep dirname mkdir),
        path = System.find_executable(tool) do
      File.ln_s(path, Path.join(tools, tool))
    end

    World.put_os_env("PATH", context.bin <> ":" <> tools)
    context
  end

  # The ports the MC has open to the shell or the program it starts for a client; other
  # ports to external programs (the MC's own helpers) come and go on their own.
  defp program_ports do
    for p <- Port.list(),
        {:name, name} <- [Port.info(p, :name)],
        List.to_string(name) in ["/bin/sh", "/usr/bin/sh", "xdg-open"] or
          String.ends_with?(List.to_string(name), "/xdg-open"),
        do: p
  end

  defp listen(%{launches: _} = context), do: context

  defp listen(context) do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)
    World.put_os_env("HAL_C2_TEST_LAUNCH_PORT", Integer.to_string(port))
    Map.put(context, :launches, socket)
  end

  # The next launched program: `{connection, [name | args]}`.
  defp launched(context) do
    {:ok, conn} = :gen_tcp.accept(context.launches, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    argv = line |> String.trim_trailing("\n") |> String.split("\x1f", trim: true)
    {conn, argv}
  end

  # Installs `name` as a program that runs `body` and exits.
  defp install_script(context, name, body) do
    context = bin(context)
    path = Path.join(context.bin, name)
    File.write!(path, "#!/usr/bin/env bash\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    context
  end

  defp with_display(context) do
    World.put_app_env(:os_type, {:unix, :linux})
    World.put_os_env("DISPLAY", ":0")
    context |> install("xdg-open") |> xdg_mime() |> Map.put(:host, :linux)
  end

  # An xdg-mime that names `text_plain` as the default text editor (none when nil) and
  # `folders` as what opens folders.
  defp xdg_mime(context, text_plain \\ nil, folders \\ "echo org.gnome.Nautilus.desktop") do
    install_script(context, "xdg-mime", """
    case "$*" in
      "query default text/plain") #{if text_plain, do: "echo #{text_plain}", else: "true"} ;;
      "query default inode/directory") #{folders} ;;
      *) exit 1 ;;
    esac
    """)
  end

  defp headless(context) do
    World.put_app_env(:os_type, {:unix, :linux})
    World.put_os_env("DISPLAY", nil)
    World.put_os_env("WAYLAND_DISPLAY", nil)
    context
  end

  defp open(context, input) do
    {reply, context} = World.call(context, "shell.openInEditor", input)
    Map.put(context, :reply, reply)
  end

  defp refused(context, tag) do
    assert {:error, error, detail} = context.reply
    assert inspect({error, detail}) =~ tag
    context
  end

  defp server_config(context) do
    Mc.ensure(HalC2.Settings)

    read_config(context, 9)
  end

  defp read_config(context, id) do
    client =
      World.client(context)
      |> Mc.sub(id, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await_config(client, id)
    context |> World.put_client(client) |> Map.put(:server_config, frame["config"])
  end

  # --- editors -------------------------------------------------------------------------

  step "Cursor and Zed are installed on the host", context do
    context |> install("cursor") |> install("zed") |> with_display()
  end

  step "the available editors include Cursor and Zed", context do
    editors = context.server_config["availableEditors"]
    assert "cursor" in editors and "zed" in editors
    context
  end

  step "the file manager is listed last", context do
    assert List.last(context.server_config["availableEditors"]) == "file-manager"
    context
  end

  step ~r/^a client opens the path "(?<file>[^"]+)" in the default editor$/,
       %{args: [file]} = context do
    context |> Map.put(:target, file) |> open(%{"cwd" => file, "editor" => "default"})
  end

  step ~r/^the MC runs on Windows and Notepad is registered through the variable in '(?<line>[^']+)'$/,
       %{args: [line]} = context do
    windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}], line)
  end

  step ~r/^a client opens "(?<file>[^"]+)" at line (?<line>\d+) column (?<column>\d+) in (?!the default editor)(?<editor>.+)$/,
       %{args: [file, line, column, editor]} = context do
    {command, id} = Map.fetch!(@editors, editor)
    context = install(context, command)
    target = Path.join(Mc.tmp_dir(context.mc, "project"), file) <> ":#{line}:#{column}"
    context |> Map.put(:target, target) |> open(%{"cwd" => target, "editor" => id})
  end

  step ~r/^the MC launches (?<editor>.+) the way it takes a line and column$/,
       %{args: [editor]} = context do
    {command, _id} = Map.fetch!(@editors, editor)
    [path, _line, _column] = String.split(context.target, ":")

    expected =
      case editor do
        "VS Code" -> ["--goto", context.target]
        "Cursor" -> ["--classic", "--goto", context.target]
        "Zed" -> [context.target]
        "IntelliJ" -> ["--line", "12", "--column", "3", path]
      end

    {conn, argv} = launched(context)
    assert argv == [command | expected]
    Map.put(context, :editor_conn, conn)
  end

  step "IntelliJ is launched with line {int} and column {int}",
       %{args: [line, column]} = context do
    {command, _id} = Map.fetch!(@editors, "IntelliJ")
    [path, _line, _column] = String.split(context.target, ":")
    {conn, argv} = launched(context)
    assert argv == [command, "--line", "#{line}", "--column", "#{column}", path]
    assert :ok = :gen_tcp.send(conn, "exit\n")
    :gen_tcp.close(conn)
    context
  end

  step "it does not wait for the editor to exit", context do
    # The reply came back while the editor is still running, waiting on this socket.
    assert {:ok, nil} = context.reply
    assert :ok = :gen_tcp.send(context.editor_conn, "exit\n")
    :gen_tcp.close(context.editor_conn)
    context
  end

  step "the host's default text editor is Neovim", context do
    data = Mc.tmp_dir(context.mc, "xdg-data")
    entry = Path.join([data, "applications", "nvim.desktop"])
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "[Desktop Entry]\nName=Neovim\nExec=nvim %F\nTerminal=true\n")
    World.put_os_env("XDG_DATA_HOME", data)

    context
    |> with_display()
    |> xdg_mime("nvim.desktop")
    |> install("gio")
    |> Map.put(:entry, entry)
  end

  step ~r/^the host's default text editor is "(?<id>[^"]+)", installed as "(?<file>[^"]+)"$/,
       %{args: [id, file]} = context do
    data = Mc.tmp_dir(context.mc, "xdg-data")
    entry = Path.join([data, "applications", file])
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "[Desktop Entry]\nName=Editor\nExec=editor %F\n")
    World.put_os_env("XDG_DATA_HOME", data)

    context
    |> with_display()
    |> xdg_mime(id)
    |> install("gio")
  end

  # A Windows host whose `reg` answers for the .txt association: the user's choice
  # (the ProgId in the answers, else the class registered for .txt) names `txtfile`, whose open
  # command is the `notepad` that reports to this test.
  defp windows_host(context, answers, line \\ ~s("NOTEPAD" %1), type \\ "REG_EXPAND_SZ") do
    World.put_app_env(:os_type, {:win32, :nt})
    # Stored as notepad.exe: the MC refuses an extensionless Windows path word, so the
    # fake editor needs an extension to resolve, which Linux runs fine.
    context = install(context, "notepad", "notepad.exe")
    # What a registered line can name with %...%, as %SystemRoot% is on a real host.
    World.put_os_env("HAL_C2_TEST_EDITORS", context.bin)

    command =
      "    (Default)    #{type}    " <>
        String.replace(line, "NOTEPAD", Path.join(context.bin, "notepad.exe"))

    progid =
      Enum.find_value(answers, fn {_key, value} ->
        case String.split(value) do
          ["ProgId", "REG_SZ", class] -> class
          _ -> nil
        end
      end)

    # A class the choice names has the command only when it is an application the user
    # picked: any other ProgId (`brokenfile`) names no command, so the lookup has to fall
    # through to the class registered for .txt.
    command_keys =
      if progid && String.starts_with?(progid, "Applications\\"),
        do: ["txtfile", progid],
        else: ["txtfile"]

    body =
      ~s|case "$2" in\n| <>
        Enum.map_join(answers, fn {key, value} ->
          # printf reads backslash escapes in its format, so a value holding
          # one (a ProgId like Applications\notepad.exe) doubles it.
          escaped = String.replace(value, "\\", "\\\\")
          ~s|  *'#{key}'*) printf '\\r\\nHKEY\\r\\n#{escaped}\\r\\n' ;;\n|
        end) <>
        Enum.map_join(command_keys, fn class ->
          ~s|  *'HKCR\\#{class}\\shell\\open\\command'*) printf '\\r\\nHKEY\\r\\n%s\\r\\n' '#{command}' ;;\n|
        end) <>
        ~s|  *) exit 1 ;;\nesac|

    install_script(context, "reg", body)
  end

  # The first word of an unquoted program path with spaces (`C:\Program` of
  # `C:\Program Files\...`) is a real executable here, named literally (legal on
  # Linux), so only the MC's refusal of such a word, not a failed lookup, leaves the
  # default editor unoffered. A word rooted at `/` (`/Program`) cannot be created, so it
  # is rebased into this scenario's bin directory, which keeps the leading `/`.
  step ~r/^the MC runs on Windows and Notepad is registered with the unquoted command line '(?<line>[^']+)'$/,
       %{args: [line]} = context do
    context = bin(context)
    [word | rest] = String.split(line, " ", parts: 2)
    file = word
    word = if String.starts_with?(word, "/"), do: context.bin <> word, else: word
    line = Enum.join([word | rest], " ")

    context
    |> windows_host([{"UserChoice", "    ProgId    REG_SZ    txtfile"}], line)
    |> install(file)
  end

  step "the MC runs on Windows and opens text files in Notepad", context do
    windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}])
  end

  step "the MC runs on Windows and the user's chosen program is the application notepad.exe",
       context do
    windows_host(context, [
      {"UserChoice", "    ProgId    REG_SZ    Applications\\notepad.exe"}
    ])
  end

  step ~r/^the MC runs on Windows and Notepad is registered with the command line '(?<line>[^']+)'$/,
       %{args: [line]} = context do
    windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}], line)
  end

  step "the MC runs on Windows and the class registered for .txt opens text files in Notepad",
       context do
    windows_host(context, [{"HKCR\\.txt", "    (Default)    REG_SZ    txtfile"}])
  end

  # The user's choice names a class with no usable command (a Store app's
  # `DelegateExecute` class answers nothing here), but the class registered for
  # .txt opens text files in Notepad.
  step "the MC runs on Windows and the chosen program names no command line but the class registered for .txt opens text files in Notepad",
       context do
    windows_host(context, [
      {"UserChoice", "    ProgId    REG_SZ    brokenfile"},
      {"HKCR\\.txt", "    (Default)    REG_SZ    txtfile"}
    ])
  end

  step ~r/^the MC runs on Windows and Notepad is registered with the (?<type>REG_SZ|REG_EXPAND_SZ) command line '(?<line>[^']+)'$/,
       %{args: [type, line]} = context do
    windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}], line, type)
  end

  # A Store app registers no command line, so `reg query /ve` prints a placeholder as data.
  step "the MC runs on Windows and the text association names no command line", context do
    windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}], "(value not set)")
  end

  # `path` is printf escapes: bytes that are not UTF-8 (`\377`) or a NUL (`\000`) in
  # the program of the registered command line.
  step ~r/^the MC runs on Windows and reg prints the program path "(?<path>[^"]+)"$/,
       %{args: [path]} = context do
    World.put_app_env(:os_type, {:win32, :nt})

    body =
      """
      case "$2" in
        *UserChoice*) printf '\\r\\nHKEY\\r\\n    ProgId    REG_SZ    txtfile\\r\\n' ;;
        *'HKCR\\txtfile\\shell\\open\\command'*) printf '\\r\\nHKEY\\r\\n    (Default)    REG_SZ    "#{path}" %%1\\r\\n' ;;
        *) exit 1 ;;
      esac
      """

    install_script(bin(context), "reg", body)
  end

  # The registry's answers are kept for a minute, and `reg` logs each query it gets.
  step "the MC runs on Windows and keeps the registry's answer for a minute", context do
    World.put_app_env(:windows_editor_cache_ms, 60_000)
    :persistent_term.erase({HalC2.Editors, :windows_editor})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Editors, :windows_editor}) end)

    context =
      windows_host(context, [{"UserChoice", "    ProgId    REG_SZ    txtfile"}])

    log = Path.join(context.bin, "reg.log")
    script = Path.join(context.bin, "reg")
    [shebang, body] = script |> File.read!() |> String.split("\n", parts: 2)
    File.write!(script, shebang <> "\necho query >> '#{log}'\n" <> body)
    Map.put(context, :reg_log, log)
  end

  step "a client reads the MC's server config a second time", context do
    context
    |> Map.put(:queries_after_first, registry_queries(context))
    |> read_config(10)
  end

  step "the registry was not queried again", context do
    assert context.queries_after_first > 0
    assert registry_queries(context) == context.queries_after_first
    context
  end

  defp registry_queries(context) do
    case File.read(context.reg_log) do
      {:ok, log} -> log |> String.split("\n", trim: true) |> length()
      {:error, _} -> 0
    end
  end

  step "the MC runs on Windows and reg never answers", context do
    World.put_app_env(:os_type, {:win32, :nt})
    install_script(bin(context), "reg", "exec sleep 30")
  end

  step "the MC runs on Windows with no program for text files", context do
    World.put_app_env(:os_type, {:win32, :nt})
    install_script(bin(context), "reg", "exit 1")
  end

  step ~r/^Windows opens "[^"]+" in Notepad$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["notepad", context.target]
    :gen_tcp.close(conn)
    context
  end

  # The fake editor is still running (it waits for the hangup): a launch that
  # waits on it, or buffers what it writes, would still hold its port here.
  step ~r/^Windows opens "[^"]+" in Notepad and the MC holds no port for it$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["notepad", context.target]

    names =
      for port <- Port.list(),
          {:name, name} <- [Port.info(port, :name)],
          do: List.to_string(name)

    refute Enum.any?(names, &String.ends_with?(&1, "/notepad")),
           "the MC still holds a port for the running editor: #{inspect(names)}"

    :gen_tcp.close(conn)
    context
  end

  step ~r/^Windows opens "[^"]+" in Notepad with the file where the command line puts it$/,
       context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)

    assert argv == [
             "notepad",
             "--visit",
             context.target,
             "--funcall",
             "whitespace-mode",
             "--file=" <> context.target,
             "--user-data-dir=C:\\Editor Data",
             "--name=a\"b",
             "C:\\Dir\\"
           ]

    :gen_tcp.close(conn)
    context
  end

  step ~r/^Windows opens "[^"]+" in Notepad with the other parameters filled in$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    # %S is "1", a bare %2 is dropped, %W is the file's directory, %H and %I are "0".
    assert argv == [
             "notepad",
             context.target,
             "1",
             "--dir=#{Path.dirname(context.target)}",
             "0",
             "0"
           ]

    :gen_tcp.close(conn)
    context
  end

  step ~r/^Windows opens "[^"]+" in Notepad with the file appended after the other parameters$/,
       context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    # %S names no file, so the file goes last even though the line holds a placeholder.
    assert argv == ["notepad", "1", context.target]
    :gen_tcp.close(conn)
    context
  end

  step ~r/^Windows opens "[^"]+" in Notepad with the quoted empty parameter dropped$/,
       context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    # A quoted "%2" drops like the bare one, where the shell would pass one empty argument.
    assert argv == ["notepad", context.target]
    :gen_tcp.close(conn)
    context
  end

  step ~r/^Windows opens "[^"]+" in Notepad with the doubled quotes read as quotes$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["notepad", context.target, "say \"hi\" there"]
    :gen_tcp.close(conn)
    context
  end

  step "DISPLAY is set but empty and there is no Wayland display", context do
    World.put_os_env("DISPLAY", "")
    World.put_os_env("WAYLAND_DISPLAY", nil)
    context
  end

  step "the host's xdg-mime never answers", context do
    context |> with_display() |> install_script("xdg-mime", "exec sleep 30") |> install("gio")
  end

  step "the host's codex never answers", context do
    World.put_app_env(:codex_version_retry_ms, 0)
    hung_codex(context)
  end

  step "the host's codex never answers, and a minute has not passed since it was asked",
       context do
    hung_codex(context)
  end

  step "codex was asked for its version once", context do
    assert File.read!(context.codex_log) |> String.split("\n", trim: true) == ["--version"]
    context
  end

  # A codex that notes each run in `codex_log`, then hangs.
  defp hung_codex(context) do
    World.put_app_env(:codex_version_timeout_ms, 300)
    # Tests run no Codex by default; this one runs the host's, the fake on the PATH.
    World.put_app_env(:codex_command, ["codex", "app-server"])
    context = bin(context)
    log = Path.join(context.bin, "codex.log")
    install_script(context, "codex", ~s(echo "$*" >> #{sh(log)}\nexec sleep 30))
    Map.put(context, :codex_log, log)
  end

  step "Codex is listed with an unknown version", context do
    assert codex_entry(context)["version"] == "unknown"
    context
  end

  step "the host's codex answers with version {string}", %{args: [version]} = context do
    install_script(context, "codex", "echo codex-cli #{version}")
  end

  step "a client reads the MC's server config again", context do
    read_config(context, 11)
  end

  step "Codex is listed with version {string}", %{args: [version]} = context do
    assert codex_entry(context)["version"] == version
    context
  end

  defp codex_entry(context) do
    providers = context.server_config["providers"]

    Enum.find(providers, &(&1["instanceId"] == "codex")) ||
      flunk("Codex is not listed: #{inspect(Enum.map(providers, & &1["instanceId"]))}")
  end

  step "the default editor is listed first", context do
    assert hd(context.server_config["availableEditors"]) == "default"
    context
  end

  step "the default editor is not offered", context do
    refute "default" in context.server_config["availableEditors"]
    context
  end

  step ~r/^a client opens "(?<file>[^"]+)" at line (?<line>\d+) column (?<column>\d+) in the default editor$/,
       %{args: [file, line, column]} = context do
    path = Path.join(Mc.tmp_dir(context.mc, "project"), file)

    context
    |> Map.put(:target, path)
    |> open(%{"cwd" => "#{path}:#{line}:#{column}", "editor" => "default"})
  end

  step ~r/^the MC launches Neovim's desktop entry on "[^"]+"$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["gio", "launch", context.entry, context.target]
    :gen_tcp.close(conn)
    context
  end

  step ~r/^macOS opens "[^"]+" in its default text editor$/, context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["open", "-t", context.target]
    :gen_tcp.close(conn)
    context
  end

  step "a client opens a project folder in the file manager", context do
    context = if context[:host], do: context, else: with_display(context)
    folder = Mc.tmp_dir(context.mc, "project")
    context |> Map.put(:target, folder) |> open(%{"cwd" => folder, "editor" => "file-manager"})
  end

  step "the host's file manager shows that folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["xdg-open", context.target]
    :gen_tcp.close(conn)
    context
  end

  step "a Linux host with a display and xdg-open installed", context do
    with_display(context)
  end

  step "the host's file manager shows the folder that holds the file", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["xdg-open", Path.dirname(context.target)]
    :gen_tcp.close(conn)
    context
  end

  step "a client opens a file in the file manager", context do
    context = install_probe(context, "xdg-open")
    file = Path.join(Mc.tmp_dir(context.mc, "project"), "README.md")
    File.write!(file, "# hi\n")
    before = program_ports()
    context = context |> Map.put(:target, file) |> Map.put(:ports_before, before)
    open(context, %{"cwd" => file, "editor" => "file-manager"})
  end

  step "the program runs in a session of its own with no input or output shared with the MC",
       context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    [_name, _file, report] = argv
    [fd0, fd1, fd2, pid, pgid] = String.split(report)
    assert [fd0, fd1, fd2] == ["null", "null", "null"]

    {mc_pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", to_string(:os.getpid())])
    refute pgid == String.trim(mc_pgid)
    # A new session's leader is the only member of its process group.
    assert pgid == pid
    Map.put(context, :editor_conn, conn)
  end

  step "the MC holds no process or port for it", context do
    # The program is still running, waiting on this socket.
    assert program_ports() -- context.ports_before == []
    assert :ok = :gen_tcp.send(context.editor_conn, "exit\n")
    :gen_tcp.close(context.editor_conn)
    context
  end

  step "the host has no setsid program", context do
    without_setsid(context)
  end

  step "a Linux host with no display", context do
    headless(context)
  end

  step "a client opens a folder in the file manager", context do
    open(context, %{"cwd" => Mc.tmp_dir(context.mc, "project"), "editor" => "file-manager"})
  end

  step "the MC fails saying the file manager is unsupported", context do
    refused(context, "ExternalLauncherUnsupportedEditorError")
  end

  step "the MC runs on macOS", context do
    World.put_app_env(:os_type, {:unix, :darwin})
    context |> install("open") |> Map.put(:host, :darwin)
  end

  step "the MC runs on Windows", context do
    World.put_app_env(:os_type, {:win32, :nt})
    context |> install("explorer") |> Map.put(:host, :windows)
  end

  # A name ending in "/" is made a folder. The client sends the path as written, the
  # trailing slash included; the target is that path without it.
  step ~r/^a client opens "(?<item>[^"]+)" in the file manager$/, %{args: [item]} = context do
    cwd =
      Path.join(Mc.tmp_dir(context.mc, "project"), item) <> if(item =~ ~r{/$}, do: "/", else: "")

    target = String.trim_trailing(cwd, "/")

    if String.ends_with?(cwd, "/"), do: File.mkdir_p!(target), else: File.write!(target, "x\n")

    context
    |> Map.put(:target, target)
    |> open(%{"cwd" => cwd, "editor" => "file-manager"})
  end

  step ~r/^a client opens the file "(?<file>[^"]+)" addressed with a trailing slash in the file manager$/,
       %{args: [file]} = context do
    target = Path.join(Mc.tmp_dir(context.mc, "project"), file)
    File.write!(target, "x\n")

    context
    |> Map.put(:target, target)
    |> open(%{"cwd" => target <> "/", "editor" => "file-manager"})
  end

  step "Finder opens that folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["open", context.target]
    :gen_tcp.close(conn)
    context
  end

  step "Explorer shows the file selected in its folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["explorer", "/select,", String.replace(context.target, "/", "\\")]
    :gen_tcp.close(conn)
    context
  end

  step "Explorer opens that folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["explorer", String.replace(context.target, "/", "\\")]
    :gen_tcp.close(conn)
    context
  end

  step "a client reveals a file in the file manager", context do
    file = Path.join(Mc.tmp_dir(context.mc, "project"), "README.md")
    File.write!(file, "# hi\n")

    context
    |> Map.put(:target, file)
    |> open(%{"cwd" => file, "editor" => "file-manager", "reveal" => true})
  end

  step "a Linux host with a display whose file manager can select files", context do
    World.put_app_env(:editor_gdbus, "gdbus")
    context |> with_display() |> install_script("gdbus", report("gdbus"))
  end

  step "the Linux file manager shows the file selected in its folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    :gen_tcp.close(conn)
    assert ["gdbus", "call", "--session" | call] = argv
    assert "org.freedesktop.FileManager1.ShowItems" in call
    assert [~s(["file://) <> uri] = Enum.take(call, -1)
    assert uri |> String.trim_trailing(~s("])) |> URI.decode() == context.target
    # Nothing opened its folder as well.
    assert :gen_tcp.accept(context.launches, 0) == {:error, :timeout}
    context
  end

  step "a file manager that cannot select files shows the folder that holds the file", context do
    context =
      context
      |> install_script("gdbus", "exit 1")
      |> open(%{"cwd" => context.target, "editor" => "file-manager", "reveal" => true})

    assert {:ok, nil} = context.reply
    assert launched_and_released(context) == ["xdg-open", Path.dirname(context.target)]
    context
  end

  # A script that tells this test its arguments, as `install/2`'s program does, and exits.
  defp report(name) do
    """
    exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
    printf '%s\\x1f' #{sh(name)} "$@" >&3
    printf '\\n' >&3
    """
  end

  step "Finder shows the file selected in its folder", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert argv == ["open", "-R", context.target]
    :gen_tcp.close(conn)
    context
  end

  # --- Windows and WSL hosts -------------------------------------------------------------

  step ~s(the MC runs on Windows and the chosen editor is the command shim "code.cmd"), context do
    World.put_app_env(:os_type, {:win32, :nt})
    install(context, "code", "code.cmd")
  end

  # The row's path as the client sends it: a description of one a shim would mangle, or the
  # Windows path itself with its position.
  step ~r/^a client opens (?<path>.+) in that editor$/, %{args: [path]} = context do
    target =
      case path do
        "a path holding a line break" -> "C:\\work\\a\nb.ts:12:4"
        "a path holding a double quote" -> ~s(C:\\work\\a"b.ts:12:4)
        quoted -> String.replace(quoted, ~r/^"(.+)" at (\d+):(\d+)$/, "\\1:\\2:\\3")
      end

    context |> Map.put(:target, target) |> open(%{"cwd" => target, "editor" => "vscode"})
  end

  step "the editor is not started and the client is told it could not be opened", context do
    refused(context, "ExternalLauncherEditorSpawnError")
    assert {:error, :timeout} = :gen_tcp.accept(context.launches, 0)
    context
  end

  step "the editor opens that file at line 12 column 4", context do
    assert {:ok, nil} = context.reply
    assert launched_and_released(context) == ["code", "--goto", context.target]
    context
  end

  # A WSL distro with its Windows bridge: `explorer.exe` and `powershell.exe` on the PATH
  # as programs that report their arguments, and a `wslpath` that names the distro's
  # network share. `left_out` leaves one of them away. The Linux file manager is there too.
  defp wsl_host(context, left_out \\ nil) do
    context = isolated(context)
    context = with_display(context)
    World.put_app_env(:wsl, true)

    context =
      for program <- ["explorer.exe", "powershell.exe"], program != left_out, reduce: context do
        context -> install(context, program)
      end

    if left_out != "wslpath" do
      install_script(context, "wslpath", ~S"""
      [ "$1" = "-w" ] || exit 1
      p=$(printf '%s' "$2" | tr '/' '\\')
      printf '%s\n' "\\\\wsl.localhost\\Ubuntu$p"
      """)
    else
      install_script(context, "wslpath", "exit 1")
    end
  end

  step "the MC runs inside WSL with Explorer and PowerShell reachable from it", context do
    wsl_host(context)
  end

  step ~r/^the MC runs inside WSL and (?<situation>.+)$/, %{args: [situation]} = context do
    case situation do
      "PowerShell is not reachable from the distro" -> wsl_host(context, "powershell.exe")
      "the Explorer bridge is not installed" -> wsl_host(context, "explorer.exe")
      "Explorer cannot select the path the file lives under" -> wsl_host(context, "wslpath")
    end
  end

  step "Windows Explorer shows that file selected under the distro's network path", context do
    assert {:ok, nil} = context.reply
    win = "\\\\wsl.localhost\\Ubuntu" <> String.replace(context.target, "/", "\\")

    assert launched_and_released(context) == [
             "powershell.exe",
             "-NoProfile",
             "-NonInteractive",
             "-Command",
             ~s(Start-Process explorer.exe -ArgumentList '/select,"#{win}"')
           ]

    context
  end

  step "the Linux file manager opens the folder that holds the file", context do
    assert {:ok, nil} = context.reply
    assert launched_and_released(context) == ["xdg-open", Path.dirname(context.target)]
    context
  end

  # Folders of a stand-in host's drives, which exist only there: the MC looks them up under
  # a folder of this one.
  defp host_folder(context, folder) do
    root = Mc.tmp_dir(context.mc, "host-root")
    File.mkdir_p!(Path.join(root, folder))
    World.put_app_env(:host_root, root)
    context
  end

  step ~r{^the user opens "C:/work/shop" in the file manager$}, context do
    context
    |> host_folder("C:/work/shop")
    |> open(%{"cwd" => "C:/work/shop", "editor" => "file-manager"})
  end

  step ~r/^File Explorer opens the folder "C:\\work\\shop"$/, context do
    assert {:ok, nil} = context.reply
    assert launched_and_released(context) == ["explorer", "C:\\work\\shop"]
    context
  end

  step ~r{^the project is at "/mnt/c/projects/app" in WSL$}, context do
    context |> wsl_host() |> host_folder("mnt/c/projects/app")
  end

  step "the user opens the project folder in Explorer", context do
    open(context, %{"cwd" => "/mnt/c/projects/app", "editor" => "file-manager"})
  end

  step ~r/^Explorer opens "C:\\projects\\app" directly on the drive$/, context do
    assert {:ok, nil} = context.reply
    assert launched_and_released(context) == ["explorer.exe", "C:\\projects\\app"]
    context
  end

  step "the MC runs inside a WSL distribution with Windows drives mounted", context do
    context |> wsl_host() |> install("code")
  end

  step ~r/^a client opens a Windows drive path such as "(?<plain>[^"]+)" or "(?<url>[^"]+)"$/,
       %{args: paths} = context do
    opened =
      for path <- paths do
        context = open(context, %{"cwd" => path, "editor" => "vscode"})
        assert {:ok, nil} = context.reply
        launched_and_released(context)
      end

    Map.put(context, :opened, opened)
  end

  step "the MC translates the path to its WSL mount path and opens the file", context do
    assert context.opened == List.duplicate(["code", "/mnt/c/work/app/README.md"], 2)
    context
  end

  # A Windows host whose `Directory` shell verb is Directory Opus' own, as `reg` answers it.
  step "Windows is configured with a non-Explorer default folder handler such as Directory Opus",
       context do
    World.put_app_env(:os_type, {:win32, :nt})
    context = install(context, "dopusrt", "dopusrt.exe")
    program = Path.join(context.bin, "dopusrt.exe")

    install_script(context, "reg", ~s"""
    case "$2" in
      *'HKCR\\Directory\\shell\\dopus\\command'*) printf '\\r\\nHKEY\\r\\n%s\\r\\n' '    (Default)    REG_SZ    "#{program}" /cmd Go "%1"' ;;
      *'HKCR\\Directory\\shell'*) printf '\\r\\nHKEY\\r\\n    (Default)    REG_SZ    dopus\\r\\n' ;;
      *) exit 1 ;;
    esac
    """)
  end

  step "the user opens a project folder in the system file manager", context do
    folder = Mc.tmp_dir(context.mc, "project")
    context |> Map.put(:target, folder) |> open(%{"cwd" => folder, "editor" => "file-manager"})
  end

  step "HAL-C2 delegates to the configured default file manager instead of forcing Explorer",
       context do
    assert {:ok, nil} = context.reply

    assert launched_and_released(context) ==
             ["dopusrt", "/cmd", "Go", String.replace(context.target, "/", "\\")]

    context
  end

  step "a client opens a folder in an editor id the MC does not know", context do
    open(context, %{"cwd" => Mc.tmp_dir(context.mc, "project"), "editor" => "notepad"})
  end

  step "the MC fails saying the editor is unknown", context do
    refused(context, "ExternalLauncherUnknownEditorError")
  end

  step "Zed is not installed on the host", context do
    # Nor in the folders an editor is looked for off the PATH.
    Mc.Host.home(context)
    World.put_os_env("PATH", Mc.tmp_dir(context.mc, "empty-bin"))
    context
  end

  step "a client opens a folder in Zed", context do
    open(context, %{"cwd" => Mc.tmp_dir(context.mc, "project"), "editor" => "zed"})
  end

  step "the MC fails naming the command it could not find", context do
    context = refused(context, "ExternalLauncherCommandNotFoundError")
    assert inspect(context.reply) =~ ~s("command" => "zed")
    context
  end

  step "a client reads the available editors", context do
    server_config(context)
  end

  step "the file manager is not offered", context do
    refute "file-manager" in context.server_config["availableEditors"]
    context
  end

  # --- browsing folders --------------------------------------------------------------

  defp browse(context, partial) do
    {reply, context} = World.call(context, "filesystem.browse", %{"partialPath" => partial})
    Map.put(context, :reply, reply)
  end

  defp entries(context) do
    assert {:ok, %{"entries" => entries, "parentPath" => parent}} = context.reply
    assert parent == Path.join(context.user_home, "dev")
    for entry <- entries, do: assert(entry["fullPath"] == Path.join(parent, entry["name"]))
    Enum.map(entries, & &1["name"])
  end

  # Under the scenario's `$HOME` (`HalC2.Test.Mc.Host`); `context.user_home` names it.
  step "the home folder has a dev folder holding api, tests, tools, .tmp, .trash and a file todo.txt",
       context do
    dev = HalC2.Test.Mc.Host.path(context, "~/dev")

    for dir <- ~w(tools tests api .tmp .trash), do: File.mkdir_p!(Path.join(dev, dir))
    File.write!(Path.join(dev, "todo.txt"), "")
    Map.put(context, :user_home, HalC2.Test.Mc.Host.home(context))
  end

  step "the MC lists folders in {string} whose names start with {string}",
       %{args: ["~/dev", "t"]} = context do
    assert entries(context) == ["tests", "tools"]
    context
  end

  step "hidden folders are left out", context do
    assert File.dir?(Path.join(context.user_home, "dev/.tmp"))
    refute Enum.any?(entries(context), &String.starts_with?(&1, "."))
    context
  end

  step "the MC lists every folder in {string}, hidden ones included",
       %{args: ["~/dev"]} = context do
    # Every folder, and only folders: `todo.txt` is not one.
    assert entries(context) == [".tmp", ".trash", "api", "tests", "tools"]
    context
  end

  step "a client browses a path whose parent does not exist", context do
    browse(context, Path.join(Mc.tmp_dir(context.mc, "user-home"), "missing/t"))
  end

  step "the MC fails without listing anything", context do
    assert {:error, error, _} = context.reply
    assert error =~ "missing"
    context
  end

  # --- local servers -----------------------------------------------------------------

  defmodule Page do
    @moduledoc false
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts),
      do: conn |> put_resp_content_type("text/html") |> send_resp(200, "<h1>dev</h1>")
  end

  # Servers listen on a free port; the scenario's port number names that one.
  step "a development server is serving HTML on port {int}", %{args: [named]} = context do
    {:ok, server} =
      Bandit.start_link(plug: Page, port: 0, ip: :loopback, startup_log: false)

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    context |> put_in([Access.key(:ports, %{}), named], port) |> Map.put(:dev_server, server)
  end

  step "a database is listening on port {int}", %{args: [named]} = context do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    put_in(context, [Access.key(:ports, %{}), named], port)
  end

  defp follow_local_servers(context) do
    Mc.ensure(HalC2.LocalServers)
    shape = %{"type" => "localServers", "mc" => Atom.to_string(node())}
    client = World.client(context) |> Mc.sub(11, shape)
    {frame, client} = Mc.await_local_servers(client, 11)
    context |> World.put_client(client) |> Map.put(:servers, ports(frame))
  end

  defp ports(frame), do: Enum.map(frame["list"]["servers"], & &1["port"])

  step "a client follows the host's local servers", context do
    follow_local_servers(context)
  end

  step "port {int} is listed", %{args: [named]} = context do
    assert context.ports[named] in context.servers
    context
  end

  step "port {int} is not listed", %{args: [named]} = context do
    refute context.ports[named] in context.servers
    context
  end

  step "a client follows the host's local servers with port {int} listed",
       %{args: [named]} = context do
    {:ok, server} = Bandit.start_link(plug: Page, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    context = context |> Map.put(:ports, %{named => port}) |> Map.put(:dev_server, server)
    context = follow_local_servers(context)
    assert port in context.servers
    Map.put(context, :stopped, named)
  end

  step "port {int} is removed from the list", %{args: [named]} = context do
    port = context.ports[named]

    # The next scan (every three seconds while someone watches) pushes the new list.
    {frame, client} =
      Mc.await(
        World.client(context),
        &(&1["t"] == "localServers" and &1["id"] == 11 and port not in ports(&1)),
        10_000
      )

    refute port in ports(frame)
    World.put_client(context, client)
  end

  step "nobody follows the host's local servers", context do
    Mc.ensure(HalC2.LocalServers)
    context
  end

  step "the MC does not scan the host's ports", context do
    state = :sys.get_state(HalC2.LocalServers)
    assert state.watchers == %{}
    assert state.timer == nil
    assert state.base == nil
    context
  end

  # --- paths and pipes ---------------------------------------------------------------

  step "a project path that loops through symlinks", context do
    dir = Mc.tmp_dir(context.mc, "loop")
    File.ln_s!(Path.join(dir, "b"), Path.join(dir, "a"))
    File.ln_s!(Path.join(dir, "a"), Path.join(dir, "b"))
    Map.put(context, :path, Path.join(dir, "a/project"))
  end

  step "the MC resolves it", context do
    Map.put(context, :resolved, HalC2.Paths.real(context.path))
  end

  step "it fails as a symlink loop", context do
    assert context.resolved == {:error, :eloop}
    context
  end

  step "a provider process writing output faster than the MC reads it", context do
    {:ok, sub} = HalC2.Subprocess.start(["yes", "a line of provider output"])
    assert_receive {:subprocess_lines, reader, lines}, 5_000
    Map.merge(context, %{sub: sub, reader: reader, first: lines})
  end

  step "the MC applies backpressure through the process's pipe", context do
    # Until the owner acknowledges a batch, the reader does not read again ...
    refute_receive {:subprocess_lines, _, _}, 300
    # ... so the writer blocks on the full pipe.
    wchan = File.read!("/proc/#{HalC2.Subprocess.os_pid(context.sub)}/wchan")
    assert wchan =~ "pipe", "the writer is in #{inspect(wchan)}"
    context
  end

  step "its memory stays bounded", context do
    assert IO.iodata_length(context.first) <= 65_535
    {:memory, memory} = Process.info(context.reader, :memory)
    assert memory < 1_000_000
    # Acknowledging lets exactly the next batch through.
    HalC2.Subprocess.ack(context.sub)
    assert_receive {:subprocess_lines, _, _}, 5_000
    refute_receive {:subprocess_lines, _, _}, 100
    HalC2.Subprocess.ack(context.sub)
    HalC2.Subprocess.stop(context.sub, 1_000)
    context
  end

  # --- GitHub over the GitHub CLI ----------------------------------------------------

  step ~r/^the GitHub CLI on the host is (?<state>signed in to github.com|not signed in)$/,
       %{args: [state]} = context do
    # gh in a directory with a space, as under a home or install path that has one.
    dir = Mc.tmp_dir(context.mc, "gh cli")
    World.put_os_env("PATH", dir <> ":" <> System.get_env("PATH"))
    # The host has no SSH agent unless a step gives it one (the developer's has), and
    # git none of the developer's own config.
    World.put_os_env("SSH_AUTH_SOCK", nil)
    user_config = Path.join(Mc.tmp_dir(context.mc, "user-git"), "config")
    File.write!(user_config, "")
    World.put_os_env("GIT_CONFIG_GLOBAL", user_config)
    World.put_os_env("GIT_CONFIG_NOSYSTEM", "1")
    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/usr/bin/env bash
    [ "$*" = "auth git-credential get" ] && printf 'username=x-access-token\\npassword=from-gh\\n'
    """)

    File.chmod!(gh, 0o755)
    config = Mc.tmp_dir(context.mc, "gh")

    if state == "signed in to github.com",
      do: File.write!(Path.join(config, "hosts.yml"), "github.com:\n    user: acme\n")

    World.put_os_env("GH_CONFIG_DIR", config)
    Map.put(context, :gh_config, config)
  end

  # A stand-in for ssh: what `ssh -T git@github.com` gets from GitHub, as the row names.
  step ~r/^an SSH agent runs on the host and SSH to GitHub (?<outcome>is answered|is refused|cannot reach it|hangs)$/,
       %{args: [outcome]} = context do
    dir = Mc.tmp_dir(context.mc, "ssh")
    World.put_os_env("PATH", dir <> ":" <> System.get_env("PATH"))
    World.put_os_env("SSH_AUTH_SOCK", Path.join(dir, "agent.sock"))
    pid_file = Path.join(dir, "ssh.pid")

    # GitHub greets a key it knows and exits 1; ssh exits 255 when it fails.
    script =
      case outcome do
        "is answered" ->
          "echo \"Hi acme! You've successfully authenticated, but GitHub does not provide shell access.\" >&2\nexit 1"

        "is refused" ->
          "echo 'git@github.com: Permission denied (publickey).' >&2\nexit 255"

        "cannot reach it" ->
          "echo 'ssh: Could not resolve hostname github.com: Name or service not known' >&2\nexit 255"

        "hangs" ->
          "echo $$ > #{sh(pid_file)}\nexec sleep 600"
      end

    File.write!(Path.join(dir, "ssh"), "#!/bin/sh\n#{script}\n")
    File.chmod!(Path.join(dir, "ssh"), 0o755)
    Map.put(context, :ssh_pid_file, pid_file)
  end

  step ~r/^SSH is given (?<ms>\d+) ms to answer$/, %{args: [ms]} = context do
    World.put_app_env(:github_ssh_timeout, String.to_integer(ms))
    context
  end

  step "the user's own git config sends \"https://github.com/\" to SSH", context do
    config = Path.join(Mc.tmp_dir(context.mc, "user-git"), "config")

    File.write!(config, """
    [url "git@github.com:"]
    \tinsteadOf = https://github.com/
    \tpushInsteadOf = https://github.com/
    """)

    World.put_os_env("GIT_CONFIG_GLOBAL", config)
    context
  end

  step ~r/^the user's own git config has an? (?<rule>insteadOf|pushInsteadOf) rule sending "(?<from>[^"]+)" to "(?<to>[^"]+)"$/,
       %{args: [rule, from, to]} = context do
    config = Path.join(Mc.tmp_dir(context.mc, "user-git"), "config")
    File.write!(config, "[url \"#{to}\"]\n\t#{rule} = #{from}\n")
    World.put_os_env("GIT_CONFIG_GLOBAL", config)
    context
  end

  # As an MC started from a shell that lost GIT_CONFIG_VALUE_0 but kept the rest (#1814).
  step "the MC was started with a git config key in its environment but not its value",
       context do
    World.put_os_env("GIT_CONFIG_COUNT", "1")
    World.put_os_env("GIT_CONFIG_KEY_0", "include.path")
    World.put_os_env("GIT_CONFIG_VALUE_0", nil)
    context
  end

  # Without waiting for SSH, as the upgrader at boot.
  step "the MC begins setting up the git it starts", context do
    set_up_git(context)
  end

  step "the MC sets up the git it starts", context do
    context = set_up_git(context)

    if pid = context[:asking] do
      ref = Process.monitor(pid)
      # Asking ends once git has the answer, or at the time SSH is given.
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 30_000
    end

    context
  end

  step "the MC is still asking whether SSH answers for GitHub", context do
    assert Process.alive?(context.asking)
    context
  end

  step "the ssh the MC started has stopped", context do
    os_pid = context.ssh_pid_file |> File.read!() |> String.trim()
    # Exile's watcher stops the program after its owner dies, and says nothing when it
    # has: this waits for that, never longer than its signals take with room to spare.
    assert stopped_within?(os_pid, 250)
    context
  end

  # What it was started with stays in an agent's git; the MC only changes its own.
  step "an agent's git is already running", context do
    Map.put(context, :agent_env, for({"GIT_CONFIG_" <> _ = n, v} <- System.get_env(), do: {n, v}))
  end

  step ~r/^the GitHub CLI (?<change>signs in to github.com|signs out)$/,
       %{args: [change]} = context do
    sign_in_or_out(context, change)
    context
  end

  step ~r/^the GitHub CLI (?<change>signs in to github.com|signs out) and the MC upgrades in place$/,
       %{args: [change]} = context do
    sign_in_or_out(context, change)

    # As an MC that runs as one: a test MC leaves its host alone otherwise.
    World.put_app_env(:start_mc, true)
    # The reload moves the MC's code path into the scenario's home.
    HalC2.Test.Mc.put_back_on_exit()
    assert {:ok, _report} = HalC2.Upgrade.reload_checkout()
    context
  end

  step ~r/^(?<who>git|the agent's git) fetches "(?<url>[^"]+)" over (?<transport>HTTPS|SSH)$/,
       %{args: [who, url, transport]} = context do
    env =
      if who == "git",
        do: [],
        # Variables the MC set after the agent started are not in the agent's.
        else:
          for({"GIT_CONFIG_" <> _ = n, _} <- System.get_env(), into: %{}, do: {n, nil})
          |> Map.merge(Map.new(context.agent_env))
          |> Map.to_list()

    {fetched, 0} =
      System.cmd("git", ["ls-remote", "--get-url", url], cd: context.mc.home, env: env)

    expected =
      if transport == "HTTPS",
        do: String.replace(url, "git@github.com:", "https://github.com/"),
        else: url

    assert String.trim(fetched) == expected
    context
  end

  step ~r/^git fetches "(?<url>[^"]+)" from "(?<expected>[^"]+)"$/,
       %{args: [url, expected]} = context do
    {fetched, 0} = System.cmd("git", ["ls-remote", "--get-url", url], cd: context.mc.home)
    assert String.trim(fetched) == expected
    context
  end

  step ~r/^git pushes to "(?<url>[^"]+)" over HTTPS$/, %{args: [url]} = context do
    assert pushes_to(context, url) == url
    context
  end

  step ~r/^git pushes "(?<url>[^"]+)" to "(?<expected>[^"]+)"$/,
       %{args: [url, expected]} = context do
    assert pushes_to(context, url) == expected
    context
  end

  step "the GitHub CLI answers git's request for a GitHub credential", context do
    {answer, 0} =
      System.cmd(
        "sh",
        ["-c", "printf 'protocol=https\\nhost=github.com\\n\\n' | git credential fill"],
        cd: context.mc.home,
        env: [{"GIT_TERMINAL_PROMPT", "0"}]
      )

    assert answer =~ "password=from-gh"
    context
  end

  defp sign_in_or_out(context, change) do
    hosts = Path.join(context.gh_config, "hosts.yml")

    if change == "signs out",
      do: File.rm!(hosts),
      else: File.write!(hosts, "github.com:\n    user: acme\n")
  end

  defp pushes_to(context, url) do
    repo = Mc.tmp_dir(context.mc, "push")
    {_, 0} = System.cmd("git", ["init", "-q"], cd: repo)
    {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: repo)
    {pushed, 0} = System.cmd("git", ["remote", "get-url", "--push", "origin"], cd: repo)
    String.trim(pushed)
  end

  # Gone, or a zombie no one has reaped yet: either way it runs no more.
  # `ps` rather than /proc, so it holds on macOS too.
  defp stopped?(os_pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", to_string(os_pid)], stderr_to_stdout: true) do
      {stat, 0} -> String.trim(stat) |> String.starts_with?("Z")
      {_, _} -> true
    end
  end

  defp set_up_git(context) do
    before = for {"GIT_CONFIG_" <> _ = name, value} <- System.get_env(), do: {name, value}

    ExUnit.Callbacks.on_exit(fn ->
      for {"GIT_CONFIG_" <> _ = name, _} <- System.get_env(), do: System.delete_env(name)
      System.put_env(before)
    end)

    case HalC2.Git.use_gh_for_github() do
      :ok ->
        context

      {:asking, pid} ->
        # Stopped with the scenario, and its ssh with it, so none outlives the run.
        ExUnit.Callbacks.on_exit(fn ->
          ref = Process.monitor(pid)
          Process.exit(pid, :kill)
          receive do: ({:DOWN, ^ref, _, _, _} -> :ok)

          with {:ok, os_pid} <- File.read(context[:ssh_pid_file] || ""),
               do: stopped_within?(String.trim(os_pid), 250)
        end)

        Map.put(context, :asking, pid)
    end
  end

  defp stopped_within?(_os_pid, 0), do: false

  defp stopped_within?(os_pid, tries) do
    stopped?(os_pid) || (Process.sleep(20) == :ok and stopped_within?(os_pid, tries - 1))
  end

  step "the host's PATH has more than seventy folders and Cursor is installed in the last one",
       context do
    base = Mc.tmp_dir(context.mc, "long-path")

    folders =
      for i <- 1..75 do
        dir = Path.join(base, "dir-#{i}")
        File.mkdir_p!(dir)
        dir
      end

    last = List.last(folders)
    cursor = Path.join(last, "cursor")
    File.write!(cursor, "#!/bin/sh\nexit 0\n")
    File.chmod!(cursor, 0o755)

    World.put_os_env("PATH", Enum.join(folders, ":"))
    context
  end

  step "the available editors include Cursor", context do
    assert "cursor" in context.server_config["availableEditors"]
    context
  end

  # --- editor discovery: bundles, Toolbox, Windows ---------------------------------------

  # A fake program at `path` that reports `name` and its arguments, as `install/2` does.
  defp fake_program(context, path, name) do
    context = listen(context)
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
    printf '%s\\x1f' #{sh(name)} "$@" >&3
    printf '\\n' >&3
    read -r -u 3 _
    """)

    File.chmod!(path, 0o755)
    context
  end

  # The launched program's name and arguments, then it is let go.
  defp launched_and_released(context) do
    {conn, argv} = launched(context)
    :ok = :gen_tcp.send(conn, "exit\n")
    :gen_tcp.close(conn)
    argv
  end

  defp applications(context) do
    dir = Mc.tmp_dir(context.mc, "Applications")
    World.put_app_env(:os_type, {:unix, :darwin})
    World.put_app_env(:editor_app_dirs, [dir])
    dir
  end

  step ~r/^the Antigravity CLI "agy" is installed on the host and the Antigravity IDE is not$/,
       context do
    context = context |> headless() |> isolated() |> listen()
    fake_program(context, Path.join(context.bin, "agy"), "agy")
  end

  step "the available editors do not include Antigravity", context do
    refute "antigravity" in context.server_config["availableEditors"]
    context
  end

  step "the Antigravity IDE is installed on the host", context do
    context |> headless() |> install("antigravity")
  end

  step "the MC launches the Antigravity IDE at that line", context do
    assert launched_and_released(context) == ["antigravity", "--goto", context.target]
    context
  end

  step "a Mac host with the Zed app installed and another program named \"zed\" earlier on its PATH",
       context do
    context = context |> install("zed")
    apps = applications(context)
    cli = Path.join(apps, "Zed.app/Contents/MacOS/cli")
    fake_program(context, cli, "zed-app")
  end

  step ~r/^a client opens "(?<file>[^"]+)" in Zed$/, %{args: [file]} = context do
    target = Path.join(Mc.tmp_dir(context.mc, "project"), file)
    context |> Map.put(:target, target) |> open(%{"cwd" => target, "editor" => "zed"})
  end

  step "the Zed app opens it", context do
    assert launched_and_released(context) == ["zed-app", context.target]
    context
  end

  step ~r/^the editor "(?<bundle>[^"]+)" is installed in Applications on macOS$/,
       %{args: [bundle]} = context do
    context = isolated(context)
    apps = applications(context)
    name = bundle |> String.replace_suffix(".app", "") |> String.replace(~r/ \d[\d.]*$/, "")
    launcher = if name == "IntelliJ IDEA", do: "idea", else: String.downcase(name)

    fake_program(context, Path.join(apps, "#{bundle}/Contents/MacOS/#{launcher}"), launcher)
    |> Map.put(:applications, apps)
  end

  step "the MC looks for installed editors", context do
    server_config(context)
  end

  step "IntelliJ IDEA is available", context do
    assert "idea" in context.server_config["availableEditors"]
    context
  end

  step ~r/^"Visual Studio Code - Insiders.app" is not taken for "Visual Studio Code"$/, context do
    code = Path.join(context.applications, "Visual Studio Code - Insiders.app")
    context = fake_program(context, Path.join(code, "Contents/Resources/app/bin/code"), "code")
    context = server_config(context)
    editors = context.server_config["availableEditors"]
    assert "vscode-insiders" in editors
    refute "vscode" in editors
    context
  end

  step "a thread is working in project checkout B while checkout A is open in a JetBrains IDE",
       context do
    context = context |> headless() |> install("idea")
    Map.put(context, :project, Mc.tmp_dir(context.mc, "checkout-b"))
  end

  step "the user opens a positioned file link from the thread in that JetBrains IDE", context do
    target = Path.join(context.project, "src/app.ts") <> ":12:4"

    context
    |> Map.put(:target, target)
    |> open(%{"cwd" => target, "editor" => "idea", "projectRoot" => context.project})
  end

  step "the IDE is launched with the thread's project root alongside the file, line and column so it opens in checkout B's project window",
       context do
    file = Path.join(context.project, "src/app.ts")

    assert launched_and_released(context) ==
             ["idea", context.project, "--line", "12", "--column", "3", file]

    context
  end

  step ~r/^JetBrains Toolbox installed IntelliJ IDEA with a numbered launcher script such as "(?<script>[^"]+)"$/,
       %{args: [script]} = context do
    context = context |> headless() |> isolated() |> listen()
    home = Mc.Host.home(context)
    World.put_os_env("XDG_DATA_HOME", nil)
    toolbox = Path.join(home, ".local/share/JetBrains/Toolbox/scripts")
    fake_program(context, Path.join(toolbox, script), script)
  end

  step "the MC discovers installed editors and opens a workspace in IntelliJ IDEA", context do
    context = server_config(context)
    folder = Mc.tmp_dir(context.mc, "project")

    context
    |> Map.put(:target, folder)
    |> open(%{"cwd" => folder, "editor" => "idea"})
  end

  step "IntelliJ IDEA is detected and launches through that Toolbox script", context do
    assert "idea" in context.server_config["availableEditors"]
    assert launched_and_released(context) == ["idea1", context.target]
    context
  end

  step "both a prerelease Zed binary and stable Zed are installed on Windows with the prerelease earlier on PATH",
       context do
    World.put_app_env(:os_type, {:win32, :nt})
    context = bin(context)
    local = Mc.tmp_dir(context.mc, "local-app-data")
    World.put_os_env("LOCALAPPDATA", local)
    context = fake_program(context, Path.join(context.bin, "zed.exe"), "zed-preview")
    fake_program(context, Path.join(local, "Programs/Zed/bin/zed.exe"), "zed-stable")
  end

  step "the user opens a workspace with generic \"Zed\"", context do
    folder = Mc.tmp_dir(context.mc, "project")
    context |> Map.put(:target, folder) |> open(%{"cwd" => folder, "editor" => "zed"})
  end

  step "stable Zed is launched rather than the prerelease install", context do
    assert launched_and_released(context) == ["zed-stable", context.target]
    context
  end

  step ~r/^a project is located outside the user's home directory \(for example under "\/Volumes" or "\/tmp"\)$/,
       context do
    Mc.Host.home(context)
    Map.put(context, :project, Mc.tmp_dir(context.mc, "project"))
  end

  step ~r/^an agent message links a home-relative file such as "~\/notes.md"$/, context do
    home = Mc.Host.home(context)
    File.write!(Path.join(home, "notes.md"), "")
    context = context |> install("code") |> with_display()
    Map.put(context, :notes, Path.join(home, "notes.md"))
  end

  step "the user clicks Open in preferred editor or Reveal in file manager on that link",
       context do
    context = open(context, %{"cwd" => "~/notes.md", "editor" => "vscode"})
    assert {:ok, nil} = context.reply
    editor = launched_and_released(context)

    context =
      open(context, %{"cwd" => "~/notes.md", "editor" => "file-manager", "reveal" => true})

    assert {:ok, nil} = context.reply
    Map.put(context, :launches_seen, {editor, launched_and_released(context)})
  end

  step ~r/^the MC expands "~\/" to the user's home directory before launching the editor or file manager$/,
       context do
    {editor, manager} = context.launches_seen
    assert editor == ["code", context.notes]
    assert manager == ["xdg-open", Path.dirname(context.notes)]
    context
  end

  step "the MC resolves a bare command on Windows with a mixed-case \"PathExt\" or lowercase \"pathext\" restricted to \".CMD\"",
       context do
    World.put_app_env(:os_type, {:win32, :nt})
    World.put_os_env("PATHEXT", nil)
    World.put_os_env("PathExt", ".CMD")
    bin(context)
  end

  step "both \".exe\" and \".cmd\" shims exist for that command", context do
    context = fake_program(context, Path.join(context.bin, "code.exe"), "code-exe")
    fake_program(context, Path.join(context.bin, "code.cmd"), "code-cmd")
  end

  step "executable discovery resolves the command and caches the result", context do
    target = Mc.tmp_dir(context.mc, "project")
    context = open(context, %{"cwd" => target, "editor" => "vscode"})
    assert {:ok, nil} = context.reply
    first = launched_and_released(context)

    # The same host with the variable now spelled in lowercase and allowing only ".EXE".
    World.put_os_env("PathExt", nil)
    World.put_os_env("pathext", ".EXE")
    context = open(context, %{"cwd" => target, "editor" => "vscode"})
    assert {:ok, nil} = context.reply
    Map.put(context, :resolved, {first, launched_and_released(context)})
  end

  step "it selects the \".cmd\" shim and does not reuse a cached entry from a different PATHEXT casing",
       context do
    {first, second} = context.resolved
    assert hd(first) == "code-cmd"
    assert hd(second) == "code-exe"
    context
  end

  # --- folder handlers -----------------------------------------------------------------

  step "no application is registered to open folders", context do
    xdg_mime(context, nil, "true")
  end

  step "xdg-mime is not installed", context do
    # Only the scenario's own programs, none of them xdg-mime.
    File.rm!(Path.join(context.bin, "xdg-mime"))
    World.put_os_env("PATH", context.bin)
    context
  end

  step "the query for the folder handler fails", context do
    xdg_mime(context, nil, "echo org.gnome.Nautilus.desktop; exit 1")
  end

  step "a Linux host with a display whose folder handler lookup never answers", context do
    data = Mc.tmp_dir(context.mc, "xdg-data")
    entry = Path.join([data, "applications", "nvim.desktop"])
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "[Desktop Entry]\nName=Neovim\nExec=nvim %F\nTerminal=true\n")
    World.put_os_env("XDG_DATA_HOME", data)

    context
    |> install("cursor")
    |> with_display()
    |> xdg_mime("nvim.desktop", "exec sleep 30")
    |> install("gio")
  end

  step "the server config arrives with the editors that were found", context do
    editors = context.server_config["availableEditors"]
    assert hd(editors) == "default"
    assert "cursor" in editors
    context
  end

  # --- editors off the PATH ------------------------------------------------------------

  # Installs `name` at `path` as a program that reports the path it was started as.
  defp install_at(context, path) do
    context = listen(context)
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
    printf '%s\\x1f' "$0" "$@" >&3
    printf '\\n' >&3
    read -r -u 3 _
    """)

    File.chmod!(path, 0o755)
    context
  end

  step "Cursor is installed in an application folder that is not on the PATH", context do
    home = Mc.Host.home(context)
    World.put_app_env(:os_type, {:unix, :linux})
    cursor = Path.join(home, ".local/bin/cursor")
    context = isolated(context)
    refute System.find_executable("cursor")
    context |> install_at(cursor) |> Map.put(:installed, cursor)
  end

  step "a client opens a folder in Cursor", context do
    folder = Mc.tmp_dir(context.mc, "project")
    context |> Map.put(:target, folder) |> open(%{"cwd" => folder, "editor" => "cursor"})
  end

  step "the MC launches Cursor from its installed location", context do
    assert {:ok, nil} = context.reply
    {conn, argv} = launched(context)
    assert hd(argv) == context.installed
    assert List.last(argv) == context.target
    :gen_tcp.close(conn)
    context
  end

  step "an editor application folder exists but contains no usable launcher", context do
    home = Mc.Host.home(context)
    World.put_app_env(:os_type, {:unix, :linux})
    apps = Mc.tmp_dir(context.mc, "opt-cursor")
    # A launcher that cannot be run, as an unpacked but broken install leaves.
    File.write!(Path.join(apps, "cursor"), "not a program\n")
    File.mkdir_p!(Path.join(home, ".local/bin/cursor"))
    World.put_app_env(:editor_system_dirs, [apps])
    context
  end

  step "the editor's command is on the PATH", context do
    context = bin(context)
    on_path = Path.join(context.bin, "cursor")
    context |> install_at(on_path) |> with_display() |> Map.put(:installed, on_path)
  end

  step "the editor is offered launched through the PATH command", context do
    assert "cursor" in context.server_config["availableEditors"]

    context
    |> open(%{"cwd" => Mc.tmp_dir(context.mc, "project"), "editor" => "cursor"})
    |> then(fn context ->
      assert {:ok, nil} = context.reply
      {conn, [started | _]} = launched(context)
      assert started == context.installed
      :gen_tcp.close(conn)
      context
    end)
  end

  # --- the editor scan -----------------------------------------------------------------

  defp keep_scans(ms) do
    World.put_app_env(:editor_scan_cache_ms, ms)
    :persistent_term.erase({HalC2.Editors, :available})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Editors, :available}) end)
  end

  step "a client read the server config a moment ago", context do
    keep_scans(60_000)
    context |> isolated() |> with_display() |> server_config()
  end

  step "an editor is installed on the host", context do
    refute "zed" in context.server_config["availableEditors"]
    install(context, "zed")
  end

  step "the next read within a minute may still omit it", context do
    context = read_config(context, 10)
    refute "zed" in context.server_config["availableEditors"]
    context
  end

  step "a read after a minute offers the new editor", context do
    # The kept scan is made a minute old rather than waiting one out.
    {scanned, editors} = :persistent_term.get({HalC2.Editors, :available})
    :persistent_term.put({HalC2.Editors, :available}, {scanned - 60_000, editors})
    context = read_config(context, 11)
    assert "zed" in context.server_config["availableEditors"]
    context
  end

  step "a client disconnects while the MC is scanning for editors", context do
    # The cache is on, so a scan the departed client interrupted would be kept and the
    # next request would not ask again.
    keep_scans(60_000)
    context = context |> isolated() |> install("cursor") |> with_display()
    asked = Path.join(Mc.tmp_dir(context.mc, "xdg-mime"), "asked")

    # The first folder handler query reports to this test and waits for it; later ones
    # answer at once. Each one is counted.
    context =
      xdg_mime(context, nil, """
      echo >> #{asked}
      if [ "$(wc -l < #{asked})" = 1 ]; then
        exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
        printf 'xdg-mime\\n' >&3
        read -r -u 3 _
      fi
      echo org.gnome.Nautilus.desktop
      """)

    Mc.ensure(HalC2.Settings)

    World.client(context)
    |> Mc.sub(9, %{"type" => "config", "environment" => context.mc.environment})
    |> then(&World.put_client(context, &1))
    |> then(fn context ->
      # The scan is under way: the folder handler query is waiting on this test.
      {conn, ["xdg-mime"]} = launched(context)
      context = World.disconnect(context)
      # The client is gone before the query answers: the process serving it is stopped
      # mid-scan (the scan would otherwise end at the lookup's own 2 s deadline, and a
      # finished scan is rightly kept).
      scanning = scanners()
      assert scanning != []
      for pid <- scanning, do: Process.exit(pid, :kill)
      wait_gone(scanning)
      :gen_tcp.close(conn)
      Map.put(context, :asked, asked)
    end)
  end

  # The processes that are in the middle of a scan for editors.
  defp scanners do
    for pid <- Process.list(),
        {:current_stacktrace, trace} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(trace, fn {mod, _, _, _} -> mod == HalC2.Editors end),
        do: pid
  end

  defp wait_gone(pids, tries \\ 250) do
    cond do
      Enum.all?(pids, &(not Process.alive?(&1))) -> :ok
      tries == 0 -> flunk("the scan outlived the client that asked for it")
      true -> Process.sleep(20) && wait_gone(pids, tries - 1)
    end
  end

  step "another client reads the server config", context do
    read_config(context, 12)
  end

  step "the MC scans again and the server config lists the available editors", context do
    # The disconnected client's query and this one's.
    assert File.read!(context.asked) =~ ~r/\A\n{2,}\z/
    editors = context.server_config["availableEditors"]
    assert "cursor" in editors and List.last(editors) == "file-manager"
    context
  end

  # --- the command runner --------------------------------------------------------------

  # A script in the scenario's bin that records its process id in `pid` first; whatever
  # it is still running at the end of the scenario is killed by that id.
  defp command_script(context, name, body) do
    context = bin(context)
    pid_file = Path.join(Mc.tmp_dir(context.mc, "pids"), name)

    ExUnit.Callbacks.on_exit(fn ->
      with {:ok, pid} <- File.read(pid_file),
           pid = String.trim(pid),
           false <- stopped?(pid),
           do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
    end)

    context
    |> install_script(name, "echo $$ > #{sh(pid_file)}\n" <> body)
    |> Map.put(:pid_file, pid_file)
  end

  defp run_command(context, command, args \\ [], opts \\ []),
    do: Map.put(context, :result, HalC2.Command.run(command, args, opts))

  step "a client asks the MC to run a command that never exits", context do
    World.put_app_env(:command_timeout_ms, 300)
    context = listen(context)

    context =
      command_script(context, "never-exits", """
      exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
      printf 'never-exits\\n' >&3
      read -r -u 3 _
      """)

    Map.put(context, :running, Task.async(fn -> HalC2.Command.run("never-exits", []) end))
  end

  step "the command has run for a minute", context do
    # It started; the MC's time for it (300 ms here) runs out while it waits on this test.
    {conn, ["never-exits"]} = launched(context)
    result = Task.await(context.running, 10_000)
    context |> Map.put(:result, result) |> Map.put(:conn, conn)
  end

  step "the MC stops it", context do
    # Its end closes the connection it held open.
    assert {:error, :closed} = :gen_tcp.recv(context.conn, 0, 5_000)
    context
  end

  step "the client is told the command timed out after the time it was given", context do
    assert {:error, {:timed_out, message}} = context.result
    assert message =~ "'never-exits'"
    assert message =~ "timed out after 300 ms"
    context
  end

  step "a client asks the MC to run a command that prints more than 8 MiB", context do
    command_script(context, "floods", "exec yes 'more output than the MC holds'")
  end

  step "the output passes the limit", context do
    run_command(context, "floods")
  end

  step "the MC stops the command without waiting for it to finish", context do
    assert {:error, {:output_limit, _}} = context.result
    assert stopped?(String.trim(File.read!(context.pid_file)))
    context
  end

  step "the client is told which stream went over the limit and what the limit is", context do
    assert {:error, {:output_limit, message}} = context.result
    assert message =~ "'floods' wrote more than #{8 * 1024 * 1024} bytes to stdout"
    context
  end

  step "the MC runs a command for a view that can show a partial result", context do
    install_script(context, "long-output", "head -c 5000 /dev/zero | tr '\\0' x\nexit 3")
  end

  step "the command prints more than the view's limit", context do
    run_command(context, "long-output", [],
      output: :truncate,
      max_bytes: 1024,
      marker: "\n[output cut at 1024 bytes]"
    )
  end

  step "the view receives the output up to the limit followed by a marker that it was cut",
       context do
    assert {:ok, result} = context.result
    assert result.stdout == String.duplicate("x", 1024) <> "\n[output cut at 1024 bytes]"
    assert result.stdout_truncated
    refute result.stderr_truncated
    context
  end

  step "the command is reported as having succeeded or failed by its own exit code", context do
    assert {:ok, %{code: 3}} = context.result
    context
  end

  step "a client asks the MC to run a command that exits with status 1 and prints a message",
       context do
    # It runs to its end here; "the command finishes" (a Codex step too) has nothing left to do.
    context
    |> install_script("fails", "echo 'what it did'\necho 'what went wrong' >&2\nexit 1")
    |> run_command("fails")
  end

  step "the client receives the exit status, the output and the error output", context do
    assert {:ok, %{code: 1, stdout: "what it did\n", stderr: "what went wrong\n"}} =
             context.result

    context
  end

  step "a client asks the MC to run a command that is not installed", context do
    folder = Mc.tmp_dir(context.mc, "project")
    World.put_os_env("PATH", Mc.tmp_dir(context.mc, "empty-bin"))
    context |> Map.put(:folder, folder) |> run_command("not-installed", [], cd: folder)
  end

  step "the client is told the command could not be started and in which folder it was tried",
       context do
    assert {:error, {:not_started, message}} = context.result
    assert message =~ "'not-installed' in '#{context.folder}' could not start"
    context
  end

  step "a PATH entry is a file, not a folder", context do
    file = Path.join(Mc.tmp_dir(context.mc, "path"), "not-a-folder")
    File.write!(file, "")
    World.put_os_env("PATH", file)
    Map.put(context, :path_file, file)
  end

  step "the MC runs a command found through that PATH", context do
    run_command(context, "git", ["status"])
  end

  step "the user is told the command could not start and why", context do
    assert {:error, {:not_started, message}} = context.result
    assert message =~ "'git' could not start"
    assert message =~ "names files as folders: #{context.path_file}"
    context
  end

  step "the client stays connected", context do
    # The MC answers its clients as before.
    server_config(context)
  end

  step "a command prints bytes that are not valid UTF-8", context do
    context
    |> install_script("prints-bytes", "printf 'ok\\377\\n'")
    |> run_command("prints-bytes")
  end

  step "the output is returned with the bad bytes replaced", context do
    assert {:ok, %{code: 0, stdout: "ok�\n"}} = context.result
    context
  end

  step "the result says the output was not valid UTF-8", context do
    assert {:ok, %{stdout_invalid_utf8: true, stderr_invalid_utf8: false}} = context.result
    context
  end

  # --- slow host discovery and the server config (upstream #14519, #28566) -----------

  @tailnet ~s({"Self":{"DNSName":"box.tail.ts.net."}})

  # An SSH server for `HalC2.RemoteOpenTargets` to find, so it asks Tailscale.
  defp ssh_listening(context) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    World.put_app_env(:remote_open_ssh_port, port)
    Map.put(context, :ssh_listener, socket)
  end

  defp tailscale(context, body) do
    context = install_script(context, "tailscale", body)
    World.put_app_env(:tailscale_command, [Path.join(context.bin, "tailscale")])
    context
  end

  defp discovery(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.HostDiscovery)
    context
  end

  # Makes `name` (a program on the scenario's PATH) a discovery held until the step
  # answers it (`held/2`, `answer/2`): it tells the test it started, then prints the
  # answer and exits.
  defp hold(context, name) do
    context =
      case context[:holds] do
        nil ->
          {:ok, socket} =
            :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

          Map.put(context, :holds, socket)

        _ ->
          context
      end

    {:ok, port} = :inet.port(context.holds)

    install_script(context, name, """
    exec 3<>/dev/tcp/127.0.0.1/#{port}
    printf '%s\\n' #{sh(name)} >&3
    IFS= read -r -u 3 reply
    printf '%s\\n' "$reply"
    """)
  end

  # The held discoveries that have started, `count` of them, by program name.
  defp held(context, count) do
    started =
      for _ <- 1..count, into: %{} do
        {:ok, conn} = :gen_tcp.accept(context.holds, 10_000)
        {:ok, line} = :gen_tcp.recv(conn, 0, 10_000)
        {String.trim_trailing(line, "\n"), conn}
      end

    Map.update(context, :held, started, &Map.merge(&1, started))
  end

  defp answer(context, name, reply) do
    conn = Map.fetch!(context.held, name)
    :ok = :gen_tcp.send(conn, reply <> "\n")
    :gen_tcp.close(conn)
    Map.update!(context, :held, &Map.delete(&1, name))
  end

  step "the MC has read the host's editors and addresses before", context do
    context =
      context
      |> isolated()
      |> install("cursor")
      |> with_display()
      |> ssh_listening()
      |> tailscale("echo '#{@tailnet}'")
      |> discovery()
      |> read_config(31)

    found = HalC2.HostDiscovery.settled()
    assert "cursor" in found["availableEditors"] and "file-manager" in found["availableEditors"]
    assert %{"kind" => "tailscale", "host" => "box.tail.ts.net"} in found["remoteOpenTargets"]
    Map.put(context, :found_before, found)
  end

  step "each discovery now takes 5 seconds", context do
    # Held until answered, with every deadline that would end them sooner out of the way.
    World.put_app_env(:editor_lookup_ms, 60_000)
    World.put_app_env(:remote_open_budget_ms, 60_000)
    World.put_app_env(:tailscale_timeout_ms, 60_000)
    context |> hold("xdg-mime") |> hold("tailscale")
  end

  step "a client connects and reads the MC's server config", context do
    read_config(context, 32)
  end

  step "the server config is answered at once with what the MC found before", context do
    # Neither held discovery has answered, so a config that waited on them would not be here.
    assert Map.take(context.server_config, ["availableEditors", "remoteOpenTargets"]) ==
             context.found_before

    context
  end

  step "the discoveries run again together in the background", context do
    # Both started while neither has answered.
    context = held(context, 2)
    assert Map.keys(context.held) |> Enum.sort() == ["tailscale", "xdg-mime"]

    context =
      context
      |> answer("xdg-mime", "org.gnome.Nautilus.desktop")
      |> answer("tailscale", @tailnet)

    assert HalC2.HostDiscovery.settled() == context.found_before
    context
  end

  step "a first read with nothing found before waits for the discoveries together, not one after another",
       context do
    # Nothing found: the discovery server starts afresh.
    ExUnit.Callbacks.stop_supervised!(HalC2.HostDiscovery)
    Mc.ensure(HalC2.HostDiscovery)

    client =
      World.client(context)
      |> Mc.sub(33, %{"type" => "config", "environment" => context.mc.environment})

    # Both started before either answered.
    context = held(context, 2)
    assert Map.keys(context.held) |> Enum.sort() == ["tailscale", "xdg-mime"]

    # The file manager is in the config only from the answer the read waited for.
    context = answer(context, "xdg-mime", "org.gnome.Nautilus.desktop")
    {frame, client} = Mc.await_config(client, 33)
    assert "cursor" in frame["config"]["availableEditors"]
    assert "file-manager" in frame["config"]["availableEditors"]

    context = answer(context, "tailscale", @tailnet)
    HalC2.HostDiscovery.settled()
    World.put_client(context, client)
  end

  step "the host's Tailscale never answers", context do
    World.put_app_env(:remote_open_budget_ms, 60_000)
    World.put_app_env(:tailscale_timeout_ms, 60_000)
    context = context |> ssh_listening() |> hold("tailscale")
    World.put_app_env(:tailscale_command, [Path.join(context.bin, "tailscale")])
    discovery(context)
  end

  step "a client subscribes to the MC's server config", context do
    read_config(context, 41)
  end

  step "the client gets the config at once", context do
    # Tailscale was asked and has not answered.
    context = held(context, 1)
    assert Map.has_key?(context.held, "tailscale")
    refute Enum.any?(context.server_config["remoteOpenTargets"], &(&1["kind"] == "tailscale"))
    context
  end

  step "the remote machines are found later", context do
    # Meanwhile the user changes a setting and a keybinding, and the client has both.
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "pullRequestWakesEnabled", false), version)
    rule = %{"key" => "mod+shift+y", "command" => "diff.toggle"}
    {:ok, _} = HalC2.Keybindings.upsert(rule)

    {_, client} =
      Mc.await_all(World.client(context), [
        &(&1["t"] == "config.settings" and &1["id"] == 41 and
            &1["settings"]["pullRequestWakesEnabled"] == false),
        &(&1["t"] == "config.keybindings" and &1["id"] == 41 and rule in &1["rules"])
      ])

    # And the MC has an update behind it, which every config tells a client.
    outcome = %{"id" => "update-1", "status" => "committed", "version" => "0.0.2"}
    HalC2.PersistentTerm.put({HalC2.Upgrade, :outcome}, outcome)
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Upgrade, :outcome}) end)

    context
    |> World.put_client(client)
    |> answer("tailscale", @tailnet)
    |> Map.merge(%{rule: rule, outcome: outcome})
  end

  step "the client receives them without losing settings or keybindings changed meanwhile",
       context do
    tailnet = %{"kind" => "tailscale", "host" => "box.tail.ts.net"}

    {frame, client} =
      Mc.await(
        World.client(context),
        &(&1["t"] == "config" and &1["id"] == 41 and tailnet in &1["config"]["remoteOpenTargets"])
      )

    assert frame["config"]["settings"]["pullRequestWakesEnabled"] == false
    assert context.rule in frame["config"]["keybindingRules"]
    assert frame["updateOutcome"] == context.outcome
    World.put_client(context, client)
  end

  # --- a network mount that stopped answering (upstream #36327) ----------------------

  # `config :hal_c2, executable_hook:`: a look at a file under `mount` waits until the
  # step says the mount answered.
  def held_by_mount(test, mount, file) do
    if String.starts_with?(file, mount) do
      watch = Process.monitor(test)
      send(test, {:waits_for_mount, self()})

      receive do
        :mount_answered -> Process.demonitor(watch, [:flush])
        {:DOWN, ^watch, _, _, _} -> :ok
      end
    end
  end

  step "a tool launch waits for a network directory on the executable search path",
       context do
    Mc.ensure(HalC2.Executable)

    context =
      context
      |> World.create_project("Shop")
      |> World.create_thread("Checkout bug", "Shop")
      |> install("cursor")
      |> with_display()

    mount = Mc.tmp_dir(context.mc, "mount")
    World.put_os_env("PATH", mount <> ":" <> System.get_env("PATH"))
    World.put_app_env(:executable_hook, {__MODULE__, :held_by_mount, [self(), mount]})

    client =
      context
      |> World.client()
      |> Mc.rpc(context.mc.environment, 37, "shell.openInEditor", %{
        "cwd" => World.project(context).root,
        "editor" => "cursor"
      })

    assert_receive {:waits_for_mount, looker}, 10_000
    context |> World.put_client(client) |> Map.put(:looker, looker)
  end

  # On the socket the launch was asked on, as an app has one: the conversation, and a
  # file of its project.
  step "the user opens a different thread", context do
    client =
      context
      |> World.client()
      |> Mc.sub(36, %{
        "type" => "stream",
        "mc" => Atom.to_string(node()),
        "stream" => World.thread_id(context, "Checkout bug")
      })
      |> Mc.rpc(context.mc.environment, 38, "projects.readFile", %{
        "cwd" => World.project(context).root,
        "relativePath" => "README.md"
      })

    World.put_client(context, client)
  end

  step "the MC serves the thread while the launch is still waiting", context do
    launch = &(&1["t"] in ["rpc.result", "rpc.error"] and &1["id"] == 37)
    id = World.thread_id(context, "Checkout bug")

    # Nothing lets the launch go until both have come, so neither can have waited for it.
    {[snapshot, file], client} =
      Mc.await_all(World.client(context), [
        &(&1["t"] == "snapshot" and &1["id"] == 36),
        &(&1["id"] == 38)
      ])

    assert [%{"title" => "Checkout bug"}] =
             for(["thread", ^id, thread] <- snapshot["rows"], do: thread)

    assert %{"t" => "rpc.result", "result" => %{"contents" => "# shop\n"}} = file

    # And once the mount answers the launch goes on, to the program behind it.
    World.put_app_env(:executable_hook, nil)
    send(context.looker, :mount_answered)
    {reply, client} = Mc.await(client, launch)
    assert reply["t"] == "rpc.result"
    assert ["cursor" | _] = launched_and_released(context)
    World.put_client(context, client)
  end

  # --- an MC that was up before anyone logged in to the desktop (upstream #33107) -----

  @session_bus "unix:path=/run/user/7/bus"

  # What the user's service manager says when the MC asks it for the session: a login
  # hands it the display and the bus.
  defp service_manager(context, session) do
    install_script(context, "session-systemctl", """
    [ "$*" = "--user show-environment" ] || exit 1
    printf '%s\\n' #{Enum.map_join(["HOME=/home/sam" | session], " ", &sh/1)}
    """)
  end

  step "the MC started before a graphical session existed", context do
    for name <- ~w(XAUTHORITY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR),
        do: World.put_os_env(name, nil)

    World.put_app_env(:editor_systemctl, "session-systemctl")
    World.put_app_env(:editor_gdbus, "gdbus")

    context =
      context
      |> headless()
      |> install("xdg-open")
      |> xdg_mime()
      |> service_manager([])
      |> install_script("gdbus", """
      exec 3<>/dev/tcp/127.0.0.1/$HAL_C2_TEST_LAUNCH_PORT
      printf '%s\\x1f' "$DBUS_SESSION_BUS_ADDRESS" "$@" >&3
      printf '\\n' >&3
      """)
      |> server_config()

    refute "file-manager" in context.server_config["availableEditors"]
    context
  end

  step "the user signs in to the desktop and chooses to reveal a file", context do
    file = Path.join(Mc.tmp_dir(context.mc, "project"), "README.md")
    File.write!(file, "# hi\n")

    context =
      context
      |> service_manager(["DISPLAY=:7", "DBUS_SESSION_BUS_ADDRESS=" <> @session_bus])
      |> read_config(10)

    # On the socket it had before: a restarted MC would have hung up.
    context
    |> Map.put(:target, file)
    |> open(%{"cwd" => file, "editor" => "file-manager", "reveal" => true})
  end

  step "the file manager is available and opens at that file without an MC restart",
       context do
    assert "file-manager" in context.server_config["availableEditors"]
    assert {:ok, nil} = context.reply
    assert [@session_bus, "call", "--session" | call] = launched_and_released(context)
    assert "org.freedesktop.FileManager1.ShowItems" in call
    assert [~s(["file://) <> uri] = Enum.take(call, -1)
    assert uri |> String.trim_trailing(~s("])) |> URI.decode() == context.target
    # Nothing opened its folder as well.
    assert :gen_tcp.accept(context.launches, 0) == {:error, :timeout}
    context
  end
end

defmodule HalC2.Service do
  @moduledoc """
  The MC as a background service for the operator's user (`mix hal_c2.service`):
  a systemd user unit on Linux, a LaunchAgent on macOS, and on Windows a Task Scheduler
  task that starts at the user's logon (its definition is kept beside the user's other
  HAL-C2 files, `unit_path/1`). The unit runs the release's `bin/hal-c2-service` (on
  Windows `bin\\hal-c2-service.cmd`, in a console no one sees) or
  `mix hal_c2.server` from a checkout. It names a home only when the user chose one:
  with the `--home-dir` or `--base-dir` the command was given (`HalC2.Paths.home_flags/1`),
  which the unit passes on to the MC, else with `HAL_C2_MC_HOME`, or a `HAL_C2_HOME` that is
  not an old home; otherwise the service uses the XDG directories (`HalC2.Paths`). A unit written before, by
  T3 Code or before the rename (`t3code.service`, `com.t3tools.t3code.service`,
  `io.github.halc2.halc2.service`) and with `T3CODE_HOME` or an old home in it, is
  still found by its path; `status` and `uninstall` see it, `restart` leaves it alone and
  says so, and installing again replaces it.

  `systemctl`, `loginctl`, `launchctl` and `schtasks` are looked up as `:<exe>_command` in the
  app env first, so tests can stand in for the service manager; `:service_user_home`
  replaces the user's home directory the unit is written under.

  On Linux, `status` also asks systemd whether the user manager answers, whether the
  user may linger after logout, and whether the unit is enabled and running, and
  names each problem with its fix (`problem_message/1`, the codes
  `docs/user/background-service.md` lists). `install` switches lingering on itself
  when it is only switched off, and refuses before changing anything when systemd
  cannot run user services at all. A version installed without restarting the
  service leaves a `restart-pending` marker in the state directory
  (`mark_restart_pending/1`) until the service starts on it or a later version
  (`started/1`), or `restart` runs. The state directory also keeps the version the
  service last ran (`.service-version`), so `install` can refuse to put an older one over it.

  `install` rewrites the unit, so the variables a user adds for the service's MC go in a
  file of their own (`HalC2.Service.Env`).

  A release reaches it as `bin/hal-c2-service install|status|restart|uninstall`
  (`main/1`), a checkout as `mix hal_c2.service`.
  """

  require Logger

  @unit "hal-c2.service"
  @label "io.github.halc2.service"
  # The Task Scheduler task's name, at the library's root.
  @task "HAL-C2"
  # Units written before the rename (T3 Code's, and HAL-C2's first launchd label).
  @old_units ["t3code.service"]
  @old_labels ["com.t3tools.t3code.service", "io.github.halc2.halc2.service"]
  # Seconds systemd and launchd give a stop before killing the wrapper. Longer than the
  # wrapper's deadline for the MC (135 s, `bin/hal-c2-service`), which is longer than the
  # MC's own (two minutes of shutdown and five seconds of halt, `rel/env.sh.eex`).
  @stop_timeout 150

  # Set by the release's wrapper (`HAL_C2_SERVICE`) and a unit run from a checkout
  # (`HAL_C2_WAIT_FOR_HOME`) for the MC they start, and for nothing that MC starts.
  @launch_vars ~w(HAL_C2_SERVICE HAL_C2_WAIT_FOR_HOME)

  @doc """
  Reads at boot whether the service started this MC, then takes its launch variables
  out of the MC's environment: an MC started from one of this MC's terminals is one
  started by hand, not the service's.
  """
  def claim_launch do
    launch = launch_from_env()
    HalC2.PersistentTerm.put({__MODULE__, :launch}, launch)
    Enum.each(@launch_vars, &System.delete_env/1)
    launch
  end

  @doc "Whether the release's service wrapper runs this MC, restarting it on exit 75."
  def wrapped?, do: launch().wrapped

  @doc "Whether a background service, the release's or a checkout's unit, runs this MC."
  def managed?, do: launch().managed

  defp launch, do: :persistent_term.get({__MODULE__, :launch}, nil) || launch_from_env()

  defp launch_from_env do
    wrapped = System.get_env("HAL_C2_SERVICE") == "1"
    %{wrapped: wrapped, managed: wrapped or System.get_env("HAL_C2_WAIT_FOR_HOME") == "1"}
  end

  @doc "Runs a `bin/hal-c2-service` subcommand and prints its outcome; exits 1 on failure."
  def main(args) do
    case command(args) do
      {:ok, text} ->
        IO.puts(text)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc """
  `install`, `status`, `restart` or `uninstall`, each with an optional `--home-dir` or
  `--base-dir` naming the service's home, as `{:ok, text}` or `{:error, message}`.
  `install` also takes `--lan`, which lets other devices reach the MC over the local
  network (it answers on this machine only otherwise), `--no-start`, which rewrites
  the unit without starting it, and `--allow-downgrade`, the user's consent to put an
  older version over a newer one (`install/2`).
  """
  def command(args) do
    {flags, args} = Enum.split_with(args, &(&1 in ~w(--lan --no-start --allow-downgrade)))

    case HalC2.Paths.home_flags(args) do
      {:ok, home, [name]}
      when name in ~w(install status restart uninstall) and
             (flags == [] or name == "install") ->
        # A home the user names, with a flag or else the home variables, is the one a
        # restart or uninstall must find the service on (`other_home/1`).
        named = home != nil or chosen_home() != []
        # Without a flag, all but `install` act on the home the installed unit passes on,
        # unless the home variables name another one for `restart` and `uninstall`.
        home =
          home ||
            if(name == "status" or (name != "install" and chosen_home() == []),
              do: installed_home()
            )

        # The flag's home is the one every path below resolves in.
        if home, do: Application.put_env(:hal_c2, :home, home)

        if name in ~w(restart uninstall) and named,
          do: with(:ok <- other_home(name), do: run_command(name, home, flags)),
          else: run_command(name, home, flags)

      {:error, message} ->
        {:error, message <> "\n" <> usage()}

      _ ->
        {:error, usage()}
    end
  end

  @doc """
  The home the installed unit starts the MC with, `{:mc, dir}` or `{:root, dir}`, read
  from its `ExecStart=` (systemd) or `ProgramArguments` (launchd); nil when it passes
  no flag, there is no unit or this platform has no service manager. It is the one
  `install` was given, so `status`, `restart` and `uninstall` with no flag of their
  own still act on that service's home.
  """
  # The unit path is one `installed/1` built under the user's home, never a caller's.
  # sobelow_skip ["Traversal.FileModule"]
  def installed_home do
    with manager when manager != nil <- manager(),
         path = unit_path(manager),
         {:ok, text} <- File.read(path) do
      text |> unit_text() |> unit_argv(manager) |> argv_home()
    else
      _ -> nil
    end
  end

  # The words the unit runs, as `render/2` wrote them.
  defp unit_argv(text, :systemd) do
    case Regex.run(~r/^ExecStart=(.*)$/m, text) do
      [_, line] ->
        for [word] <- Regex.scan(~r/"(?:[^"\\]|\\.)*"|\S+/, line) do
          word
          |> unquote_word()
          |> String.replace("$$", "$")
          |> String.replace("%%", "%")
        end

      nil ->
        []
    end
  end

  defp unit_argv(text, :launchd) do
    with [_, block] <- Regex.run(~r{<key>ProgramArguments</key>\s*<array>(.*?)</array>}s, text) do
      for [_, word] <- Regex.scan(~r{<string>(.*?)</string>}s, block) do
        word
        |> String.replace("&lt;", "<")
        |> String.replace("&gt;", ">")
        |> String.replace("&amp;", "&")
      end
    else
      _ -> []
    end
  end

  # Every word of the task's command is quoted (`render/2`); only the home's flag and
  # directory are wanted from it.
  defp unit_argv(text, :schtasks) do
    for [_, flag, dir] <- Regex.scan(~r/"(--home-dir|--base-dir)" "([^"]*)"/, xml_text(text)),
        word <- [flag, String.replace(dir, "\\", "/")],
        do: word
  end

  defp unquote_word(~s(") <> _ = word) do
    word
    |> String.slice(1..-2//1)
    |> String.replace("\\\"", "\"")
    |> String.replace("\\\\", "\\")
  end

  defp unquote_word(word), do: word

  defp argv_home(argv) do
    argv
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn
      ["--home-dir", dir] -> {:mc, dir}
      ["--base-dir", dir] -> {:root, dir}
      _ -> nil
    end)
  end

  defp usage,
    do:
      "usage: hal-c2-service install [--lan] [--no-start] [--allow-downgrade] | status | restart | uninstall [--home-dir <dir> | --base-dir <dir>]"

  defp run_command("install", home, flags) do
    opts = [
      lan: "--lan" in flags,
      start: "--no-start" not in flags,
      allow_downgrade: "--allow-downgrade" in flags
    ]

    case install(home, opts) do
      {:ok, result} ->
        verb = if result["previouslyInstalled"], do: "updated", else: "installed"
        under_way = if result["underWay"], do: "\n" <> under_way(), else: ""

        {:ok,
         "Background service #{verb}. Logs: #{result["logPath"]}#{waiting(result, home)}#{under_way}"}

      {:error, message} ->
        {:error, message <> foreground(message, home, opts[:lan])}
    end
  end

  defp run_command("status", home, _flags), do: {:ok, format_status(status(home), home)}

  defp run_command("restart", home, _flags) do
    inside = inside?()

    case restart(home, inside) do
      {:ok, true} -> {:ok, if(inside, do: under_way(), else: "Background service restarted.")}
      {:ok, false} -> {:ok, "Background service: not installed"}
      error -> error
    end
  end

  defp run_command("uninstall", _home, _flags) do
    with :ok <- uninstall(), do: {:ok, "Background service removed."}
  end

  # The restart ends the terminal this was run in, so it cannot be waited for there.
  defp under_way do
    "The restart is under way. This terminal belongs to the service, so it closes when the service stops; `hal-c2-mc status` says how the service is doing."
  end

  # How an install that left the service running ends (upstream #29901).
  defp waiting(%{"stillRunning" => nil}, _home), do: ""

  defp waiting(%{"stillRunning" => still}, home) do
    restart = Enum.join(["hal-c2-mc restart" | home_words(home)], " ")
    "\nThe service is still running #{still}. Run `#{restart}` to switch."
  end

  # A `restart` or `uninstall` from a home other than the one the installed service
  # runs leaves that service alone (upstream #29872), and says how to name its home. A
  # unit whose home cannot be read, or that names none (T3 Code's), is this home's.
  defp other_home(verb) do
    state = Path.expand(HalC2.Paths.state_dir())

    with manager when manager != nil <- manager(),
         {_name, path} <-
           Enum.find(installed(manager), fn {_, path} ->
             (unit_state(manager, path) || state) |> Path.expand() != state
           end) do
      dir = unit_state(manager, path)

      how =
        case installed_home() do
          nil -> "Run it with the HAL_C2_MC_HOME or HAL_C2_HOME the service was installed with."
          home -> "Run `#{Enum.join(["hal-c2-mc", verb | home_words(home)], " ")}`."
        end

      {:error,
       "The background service serves another HAL-C2 home (its state is in #{dir}), so it was left alone. #{how}"}
    else
      _ -> :ok
    end
  end

  # Where no service can run (no service manager, or a systemd without a user manager), an
  # install names the command that runs the MC in a terminal instead, with the home and
  # network it was given (upstream #27996).
  defp foreground(message, home, lan) do
    if manager() == nil or String.starts_with?(message, "[user-manager-unavailable]") do
      host = if lan, do: ["HAL_C2_MC_HOST=0.0.0.0"], else: []
      command = Enum.join(host ++ ["hal-c2-mc" | home_words(home)], " ")
      "\nTo run the MC without a service, keep a terminal open running `#{command}`."
    else
      ""
    end
  end

  defp home_words(home), do: Enum.map(HalC2.Paths.home_args(home), &shell_word/1)

  @doc """
  What `mix hal_c2.service status` prints for a `status/1`. Its repair commands carry
  `home`'s `--home-dir` or `--base-dir`, so following them keeps the service's home.
  """
  def format_status(status, home \\ nil) do
    cond do
      not status["supported"] ->
        "Background service: not supported on this platform"

      not status["installed"] ->
        "Background service: not installed\n" <>
          with_home("  Next: Run `hal-c2-mc install` to install it.", home, false)

      true ->
        headline =
          if status["current"],
            do: "Background service: installed",
            else: "Background service: installed, needs an update or repair"

        # A repair keeps the service on the local network when it is.
        lan = status["localNetwork"] == true

        problems =
          for problem <- status["problems"],
              do: "  [#{problem}] #{with_home(shown_problem(problem, status), home, lan)}"

        next =
          if status["current"],
            do: [],
            else: [with_home("  Next: Run `hal-c2-mc install` to repair it.", home, lan)]

        Enum.join(
          [
            headline,
            "  Version: #{HalC2.Upgrade.version()}",
            "  Unit: #{status["unitPath"]}",
            "  Logs: #{status["logPath"]}",
            "  Network: #{network(status["localNetwork"], home)}"
          ] ++ problems ++ next,
          "\n"
        )
    end
  end

  # Who can reach the service's MC (upstream #27996): this machine alone, or anyone who
  # reaches its port, with the pairing code the only thing keeping them out.
  defp network(true, _home) do
    port = service_port()

    "local network on, with a pairing code as its lock. Anyone on the local network or tailnet can reach port #{port}."
  end

  defp network(false, home) do
    "this machine only. " <>
      with_home(
        "Run `hal-c2-mc install` to let other devices on the local network pair with it.",
        home,
        true
      )
  end

  defp network(nil, home) do
    with_home(
      "unknown, as the service's definition does not say. Run `hal-c2-mc install` to keep it to this machine, or ",
      home,
      false
    ) <> with_home("`hal-c2-mc install` for the local network too.", home, true)
  end

  # The port the service's MC takes: `service.env`'s, when it sets one.
  defp service_port do
    with {:ok, %{"HAL_C2_MC_PORT" => port}} <-
           HalC2.Service.Env.vars(Application.get_env(:hal_c2, :home)) do
      port
    else
      _ -> Application.get_env(:hal_c2, :port, 3790)
    end
  end

  defp with_home(text, home, lan) do
    args = home_words(home) ++ if(lan, do: ["--lan"], else: [])

    String.replace(
      text,
      "`hal-c2-mc install`",
      "`#{Enum.join(["hal-c2-mc install" | args], " ")}`"
    )
  end

  # `word` as one shell word: as written when it is safe bare, else single-quoted.
  defp shell_word(word) do
    if word =~ ~r{\A[A-Za-z0-9_./:@%+=,-]+\z},
      do: word,
      else: "'" <> String.replace(word, "'", ~S('\'')) <> "'"
  end

  # systemd is asked about the unit the status found, which may be one from before the rename.
  defp shown_problem("service-stopped" = problem, %{"unitPath" => path}),
    do: String.replace(problem_message(problem), @unit, Path.basename(path))

  defp shown_problem(problem, _status), do: problem_message(problem)

  @doc "How to fix a status problem; `docs/user/background-service.md` lists the codes."
  def problem_message("user-manager-unavailable"),
    do:
      "Cannot reach the systemd user manager. Run `systemctl --user status` in a login session for the service user. Install your distribution's systemd user-session support if it is missing; do not run HAL-C2 with sudo."

  def problem_message("linger-unavailable"),
    do:
      ~S|Cannot check whether this user can run services after logout. Run `loginctl show-user "$(id -un)" --property=Linger` and check that systemd-logind is available.|

  def problem_message("linger-disabled"),
    do:
      ~S|Lingering is disabled. HAL-C2 will stop when your last login session ends and will not start at boot. Run `sudo loginctl enable-linger "$(id -un)"` on this machine, then retry the service command as your normal user.|

  def problem_message("service-disabled"),
    do: "The service is not enabled to start automatically. Run `hal-c2-mc install` to repair it."

  def problem_message("service-stopped"),
    do:
      "The service is not running. Check the service log and `systemctl --user status hal-c2.service`, then run `hal-c2-mc install`."

  def problem_message("restart-pending"),
    do:
      "A newer version is installed but the service is still running the previous one. Run `hal-c2-mc restart` to switch."

  @doc """
  `%{"supported", "installed", "current", "problems", "unitPath", "logPath",
  "localNetwork"}`: whether this platform has a service manager, whether the unit
  exists, what keeps it from running (`problem_message/1`), whether it is the one this
  MC would write with nothing in its way, and whether it lets other devices reach the
  MC over the local network (`install/2`'s `:lan`; nil when this MC did not write the
  unit, which then does not say). `home` is the `--home-dir` or
  `--base-dir` home the unit would pass on (`install/2`).
  """
  def status(home \\ nil) do
    case manager() do
      nil ->
        %{
          "supported" => false,
          "installed" => false,
          "current" => false,
          "problems" => [],
          "logPath" => log_path(),
          "localNetwork" => false
        }

      manager ->
        path = unit_path(manager)
        installed = installed(manager)
        problems = if installed == [], do: [], else: problems(manager, elem(hd(installed), 0))
        shown = if(installed == [], do: path, else: installed |> hd() |> elem(1))
        lan = installed != [] and lan?(shown)

        %{
          "supported" => true,
          "installed" => installed != [],
          "current" =>
            problems == [] and installed == [{name(manager), path}] and
              File.read(path) == {:ok, render(manager, home, lan)},
          "problems" => problems,
          "unitPath" => shown,
          "logPath" => log_path(),
          "localNetwork" => lan
        }
    end
  end

  @doc """
  Writes the unit and starts it now and at every boot (Linux) or login (macOS). A
  `home` from `--home-dir` or `--base-dir` (`HalC2.Paths.home_flags/1`) is passed on
  as that flag. `{:ok, %{"previouslyInstalled" => boolean, ...status}}` or
  `{:error, message}`.

  The MC answers on this machine only, unless `lan: true` lets other devices reach it
  over the local network (`HAL_C2_MC_HOST=0.0.0.0`), where a pairing code is all that
  keeps them out. Installing again without it takes the MC off the network.
  `start: false` writes and enables the unit without starting it: a service still
  running is marked as waiting for a restart (`mark_restart_pending/1`), and the result's
  `"stillRunning"` says what it runs until then (nil when nothing was left running).
  `"underWay"` says that it was run from inside the service, whose restart follows.

  An install that fails puts back the definition of a service that was running, and
  starts that service again when it had stopped it. One the user had stopped stays stopped.

  Refused before anything changes while an update restarts this home's service, and,
  unless `allow_downgrade: true`, when that service last ran a newer version than this one.
  Refused too when the release could not be made to start on this version
  (`HalC2.Upgrade.take_start/0`), which is what the service would then run.
  """
  def install(home \\ nil, opts \\ []) do
    lan = Keyword.get(opts, :lan, false)
    start = Keyword.get(opts, :start, true)

    with {:ok, manager} <- manager_or_unsupported(),
         :ok <- no_update_pending(),
         :ok <- no_downgrade(manager, home, opts),
         # A service systemd could not keep running is refused before anything changes.
         :ok <- prerequisites(manager),
         :ok <- take_start() do
      before = status(home)
      path = unit_path(manager)
      running = start == false and running?(manager, name(manager))
      still = if running, do: still_running(manager)
      inside = start and inside?()
      units = units(manager)

      {unload, activate} =
        cond do
          not start -> {[], register(manager, path)}
          inside -> restart_steps(manager, path, true)
          true -> {unload(manager), activate(manager, path)}
        end

      # A unit from before the rename is replaced by this one.
      result =
        with :ok <- remove(manager, Enum.reject(installed(manager), &(elem(&1, 1) == path))),
             :ok <- run_all(unload),
             :ok <- write_unit(path, render(manager, home, lan)) do
          run_all(activate)
        end

      case result do
        :ok ->
          cond do
            start -> runs(HalC2.Upgrade.version())
            running -> mark_restart_pending(HalC2.Upgrade.version())
            # Nothing runs the version before, so nothing waits to leave it.
            true -> clear_restart_pending()
          end

          {:ok,
           Map.merge(status(home), %{
             "previouslyInstalled" => before["installed"],
             "stillRunning" => still,
             "underWay" => inside
           })}

        {:error, message} ->
          {:error, message <> put_back(manager, units)}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_unit(path, text) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.mkdir_p(Path.dirname(log_path())),
         :ok <- File.write(path, text) do
      :ok
    else
      {:error, reason} -> {:error, "Could not write #{path}: #{:file.format_error(reason)}"}
    end
  end

  # The installed units with their text, and whether each is running and starts by itself.
  # The paths are ones `installed/1` built under the user's home, never a caller's.
  # sobelow_skip ["Traversal.FileModule"]
  defp units(manager) do
    for {name, path} <- installed(manager) do
      %{
        name: name,
        path: path,
        text: File.read(path),
        running: running?(manager, name),
        enabled: manager == :systemd and enabled?(name)
      }
    end
  end

  # After an install that failed: `units/1` from before it, as they were, the ones that
  # were running started again if they stopped. What the error then adds.
  defp put_back(manager, units) do
    path = unit_path(manager)

    case Enum.filter(units, & &1.running) do
      [] ->
        ""

      running ->
        # The definition written beside an older one that is put back would run a second MC.
        if not Enum.any?(units, &(&1.path == path)) and File.exists?(path),
          do: remove(manager, [{name(manager), path}])

        Enum.map_join(running, &put_back_unit(manager, &1))
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp put_back_unit(manager, %{name: name, path: path, text: text} = unit) do
    if File.read(path) != text do
      with {:ok, text} <- text, do: write_unit(path, text)
      run_all(read_again(manager, unit))
    end

    # A task that ended still counts as running, and one that runs ignores a second start.
    if manager != :schtasks and running?(manager, name) do
      ""
    else
      case run_all(resume(manager, name, path)) do
        :ok ->
          "\nThe service that was running before was started again."

        {:error, message} ->
          "\nThe service that was running before did not start again: #{message}"
      end
    end
  end

  # What the service manager is told of a definition that is back as it was.
  defp read_again(:systemd, unit) do
    [{"systemctl", ["--user", "daemon-reload"], :ignore}] ++
      if unit.enabled, do: [{"systemctl", ["--user", "enable", unit.name], :ignore}], else: []
  end

  defp read_again(:launchd, _unit), do: []

  defp read_again(:schtasks, unit),
    do: [{"schtasks", ["/Create", "/F", "/TN", unit.name, "/XML", unit.path], :ignore}]

  defp take_start do
    with {:error, reason} <- HalC2.Upgrade.take_start(),
         do: {:error, "#{HalC2.Upgrade.version()} was not installed: #{reason}"}
  end

  # What a service that an install leaves running runs until its restart.
  defp still_running(manager) do
    version = HalC2.Upgrade.version()

    case {installed_here(manager), last_run()} do
      # Another home's service, or this one's on this version, written anew.
      {nil, _} -> "as it was before"
      {_, ^version} -> "as it was before"
      # A service from before it kept its version is older than this one.
      {_, nil} -> "the version before #{version}"
      {_, ran} -> ran
    end
  end

  # An update that is restarting the service has said which version starts next, and an
  # install would start another in the middle of it. A service that is not running has no
  # update to wait for: installing is how it is repaired.
  defp no_update_pending do
    with target when target != nil <- HalC2.Upgrade.restarting_into(),
         {_manager, _name, _path} <- running_here() do
      {:error,
       "A remote update to #{target} is still pending, so the service was left alone. Wait for it to finish, then retry."}
    else
      _ -> :ok
    end
  end

  # An older version may not read what a newer one wrote, so moving back is the user's call.
  defp no_downgrade(manager, home, opts) do
    version = HalC2.Upgrade.version()

    with false <- Keyword.get(opts, :allow_downgrade, false),
         {_name, _path} <- installed_here(manager),
         ran when ran != nil <- last_run(),
         {:ok, new} <- Version.parse(version),
         :lt <- Version.compare(new, ran) do
      flags =
        if(opts[:lan], do: ["--lan"], else: []) ++
          if(opts[:start] == false, do: ["--no-start"], else: [])

      command =
        Enum.join(
          ["hal-c2-mc install" | home_words(home)] ++ flags ++ ["--allow-downgrade"],
          " "
        )

      {:error,
       "The background service runs #{ran}, and this is the older #{version}, so it was left alone. Run `#{command}` to move it back to #{version}."}
    else
      _ -> :ok
    end
  end

  @doc """
  Starts the installed service again, on whatever version is installed now.
  `{:ok, true}`, `{:ok, false}` when no service is installed, or `{:error, message}`. A
  service from before the rename, T3 Code's say, runs a program that is not this MC, so it
  is left alone and the message says how to replace it, for `home` as `install/2` takes it.
  """
  def restart(home \\ nil), do: restart(home, inside?())

  defp restart(home, inside) do
    with {:ok, manager} <- manager_or_unsupported() do
      path = unit_path(manager)

      case installed(manager) do
        [] ->
          {:ok, false}

        [{_name, ^path} | _] ->
          {unload, activate} = restart_steps(manager, path, inside)

          with :ok <- run_all(unload ++ activate) do
            clear_restart_pending()
            {:ok, true}
          end

        [{name, older} | _] ->
          {:error,
           "The background service installed here, #{name} (#{older}), is from T3 Code or an earlier HAL-C2, so it was left alone. " <>
             with_home("Run `hal-c2-mc install` to replace it.", home, false)}
      end
    end
  end

  # What stops the service and starts it from the unit at `path`. systemd does both by
  # itself once asked. launchd is asked twice, and a caller `inside?/0` the service is gone
  # after the first, so there a job of launchd's own asks (upstream #14361). The agent may
  # still be on its way down, so the job asks again until launchd takes it.
  defp restart_steps(:launchd, path, true) do
    script = """
    "$1" bootout "gui/$2/$3"
    tries=0
    until "$1" bootstrap "gui/$2" "$4" || [ "$tries" -ge #{@stop_timeout + 30} ]; do
      tries=$((tries + 1))
      sleep 1
    done
    "$1" remove "$5"
    """

    job = @label <> ".restart"
    launchctl = executable("launchctl") || "launchctl"
    argv = ["/bin/sh", "-c", script, "restart", launchctl, uid(), @label, path, job]
    {[], [{"launchctl", ["submit", "-l", job, "--" | argv]}]}
  end

  defp restart_steps(manager, path, _inside), do: {unload(manager), activate(manager, path)}

  # Whether this command runs in something the service started and ends with it, one of its
  # terminals say. A program that left it, tmux's server or a kept agent, has another parent.
  # `ps` runs with fixed arguments, never through a shell.
  # sobelow_skip ["CI.System"]
  defp inside? do
    with manager when manager != nil <- manager(),
         pid when pid != nil <- service_pid(manager),
         ps when ps != nil <- HalC2.Executable.find("ps"),
         {out, 0} <- System.cmd(ps, ["-eo", "pid=,ppid="]) do
      parents =
        for line <- String.split(out, "\n", trim: true),
            [child, parent] <- [String.split(line)],
            into: %{},
            do: {child, parent}

      System.pid() |> Stream.iterate(&parents[&1]) |> Enum.find(&(&1 in [nil, "0", "1", pid])) ==
        pid
    else
      _ -> false
    end
  end

  # The process the service manager runs the service as; nil when it runs none, or does not say.
  defp service_pid(:systemd) do
    case probe("systemctl", ["--user", "show", "--property=MainPID", "--value", @unit]) do
      {:ok, pid} when pid not in ["", "0"] -> pid
      _ -> nil
    end
  end

  defp service_pid(:launchd) do
    with {:ok, out} <- probe("launchctl", ["print", "gui/#{uid()}/#{@label}"]),
         [_, pid] <- Regex.run(~r/^\s*pid = (\d+)$/m, out) do
      pid
    else
      _ -> nil
    end
  end

  defp service_pid(:schtasks), do: nil

  @doc """
  Runs `fun` with this home's service stopped, when it is running, and starts it
  again afterwards, whether `fun` returns or raises. It is only started: a unit that
  was disabled stays disabled. A unit that runs another home is left alone.
  `{:error, message}` without running `fun` when the service would not stop, or
  instead of `fun`'s result when it would not start again.
  """
  def paused(fun) do
    case running_here() do
      nil ->
        fun.()

      {manager, name, path} ->
        with :ok <- run_all(pause(manager, name)) do
          result =
            try do
              fun.()
            rescue
              error ->
                # The raise is what the caller sees, so a failed restart is only logged.
                with {:error, message} <- run_all(resume(manager, name, path)) do
                  Logger.warning("The service did not start again: #{message}")
                end

                reraise error, __STACKTRACE__
            end

          with :ok <- run_all(resume(manager, name, path)), do: result
        end
    end
  end

  # This home's unit, `{manager, name, path}`, when it is running.
  defp running_here do
    with manager when manager != nil <- manager(),
         {name, path} <- installed_here(manager),
         true <- running?(manager, name) do
      {manager, name, path}
    else
      _ -> nil
    end
  end

  # This home's unit, `{name, path}`, running or not.
  defp installed_here(manager) do
    state = Path.expand(HalC2.Paths.state_dir())

    Enum.find(installed(manager), fn {_, path} ->
      (unit_state(manager, path) || "") |> Path.expand() == state
    end)
  end

  defp running?(:systemd, unit), do: active?(unit)

  defp running?(:launchd, label),
    do: probe("launchctl", ["print", "gui/#{uid()}/#{label}"]) != :error

  # Task Scheduler says whether the task runs only in words of the system's language, so
  # a task it has counts as running, as a loaded agent does.
  defp running?(:schtasks, task), do: probe("schtasks", ["/Query", "/TN", task]) != :error

  defp pause(:systemd, unit), do: [{"systemctl", ["--user", "stop", unit]}]
  defp pause(:launchd, label), do: [{"launchctl", ["bootout", "gui/#{uid()}/#{label}"]}]
  defp pause(:schtasks, task), do: [{"schtasks", ["/End", "/TN", task]}]

  defp resume(:systemd, unit, _path), do: [{"systemctl", ["--user", "start", "--no-block", unit]}]
  defp resume(:launchd, _label, path), do: [{"launchctl", ["bootstrap", "gui/#{uid()}", path]}]
  defp resume(:schtasks, task, _path), do: [{"schtasks", ["/Run", "/TN", task]}]

  @doc """
  Marks the running service as behind `version`, which was installed without
  restarting it. `status` reports `restart-pending` until the service starts again
  (`clear_restart_pending/0`), or `restart/0` or `install/0` runs.
  """
  def mark_restart_pending(version) do
    File.mkdir_p!(Path.dirname(restart_pending_path()))
    File.write!(restart_pending_path(), version <> "\n")
  end

  @doc "The service runs the installed version now."
  def clear_restart_pending do
    File.rm(restart_pending_path())
    :ok
  end

  @doc """
  The service runs `running` now, started on it or upgraded to it in place: keeps that
  as the version it last ran, and clears `restart-pending` when that is the
  version it names or a later one. A service that started on an older version (the
  install it names was rolled back, or another older version came up) still waits
  for it.
  """
  # sobelow_skip ["Traversal.FileModule"]
  def started(running) do
    write_last_run(running)

    with wanted when wanted != nil <- version_in(restart_pending_path()),
         {:ok, running} <- Version.parse(running),
         :lt <- Version.compare(running, wanted) do
      :ok
    else
      # Nothing pending, or a marker no version can be compared with: what the service
      # starts is what is installed, which is all the marker stood for.
      _ -> clear_restart_pending()
    end
  end

  defp restart_pending_path, do: Path.join(HalC2.Paths.state_dir(), ".restart-pending")

  defp runs(version) do
    write_last_run(version)
    clear_restart_pending()
  end

  # A boot goes on without it: all it costs is the next install's downgrade check.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_last_run(version) do
    with :ok <- File.mkdir_p(Path.dirname(last_run_path())),
         :ok <- File.write(last_run_path(), version <> "\n") do
      :ok
    else
      {:error, reason} ->
        Logger.warning("The service's version was not kept: #{:file.format_error(reason)}")
    end
  end

  # The version this home's service last ran; nil when it kept none.
  defp last_run, do: version_in(last_run_path())

  # The version a file of the state directory holds; nil without one, or when it is none a
  # version can be compared with.
  # sobelow_skip ["Traversal.FileModule"]
  defp version_in(path) do
    with {:ok, text} <- File.read(path),
         version = String.trim(text),
         {:ok, _} <- Version.parse(version) do
      version
    else
      _ -> nil
    end
  end

  defp last_run_path, do: Path.join(HalC2.Paths.state_dir(), ".service-version")

  @doc """
  Stops the service and removes it from startup, and the provider programs it kept
  through its restarts with it. Projects and settings stay.
  """
  def uninstall do
    with {:ok, manager} <- manager_or_unsupported(),
         units = installed(manager),
         homes = Enum.map(units, fn {_name, path} -> unit_state(manager, path) end),
         :ok <- remove(manager, units) do
      # Only a removed service's programs: an MC in the foreground keeps its own.
      for state when is_binary(state) <- homes,
          do: HalC2.Subprocess.Durable.stop_all(Path.join(state, "durable"))

      :ok
    end
  end

  # The state dir the MC a unit runs keeps its files in, which its log names
  # (`log_path/0`). Nil for a unit that does not log there: one T3 Code or the Node
  # server wrote, neither of which kept programs through a restart, so it has none to
  # stop. The path is one `installed/1` built under the user's home, never a caller's.
  # sobelow_skip ["Traversal.FileModule"]
  defp unit_state(:schtasks, path) do
    case Regex.run(
           ~r/>> "([^"]+)\\logs\\boot-service\.log"/,
           xml_text(unit_text(read(path)))
         ) do
      [_, dir] -> String.replace(dir, "\\", "/")
      nil -> nil
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp unit_state(manager, path) do
    case Regex.run(
           ~r{(?:StandardOutput=append:|<key>StandardOutPath</key>\s*<string>)([^\n<]+)/logs/boot-service\.log},
           read(path)
         ) do
      [_, dir] when manager == :systemd ->
        String.replace(dir, "%%", "%")

      [_, dir] ->
        dir
        |> String.replace("&lt;", "<")
        |> String.replace("&gt;", ">")
        |> String.replace("&amp;", "&")

      nil ->
        nil
    end
  end

  # A unit's text, or none when it cannot be read.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:ok, text} -> text
      {:error, _} -> ""
    end
  end

  # Whether the unit at `path` lets other devices reach the MC (`install/2`'s `:lan`).
  # Nil for one no MC wrote, or that cannot be read: T3 Code's network choice is in a
  # file of its own. Every unit `render/3` writes sets HAL_C2_WAIT_FOR_HOME.
  defp lan?(path) do
    text = path |> read() |> unit_text()

    if String.contains?(text, "HAL_C2_WAIT_FOR_HOME"),
      do: String.contains?(text, "HAL_C2_MC_HOST")
  end

  defp remove(_manager, []), do: :ok

  # The paths are ones `installed/1` or `unit_path/1` built, never a caller's.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(manager, units) do
    result =
      Enum.reduce_while(units, :ok, fn {name, path}, :ok ->
        with :ok <- run_all(deactivate(manager, name)),
             :ok <- File.rm(path) do
          {:cont, :ok}
        else
          {:error, reason} when is_atom(reason) ->
            {:halt, {:error, "Could not remove #{path}: #{:file.format_error(reason)}"}}

          error ->
            {:halt, error}
        end
      end)

    if result == :ok and manager == :systemd,
      do: run_all([{"systemctl", ["--user", "daemon-reload"]}]),
      else: result
  end

  # The units on disk as `{name, path}`, this MC's first, then any from before the rename.
  defp installed(manager) do
    for name <- [name(manager) | old_names(manager)],
        path = unit_path(manager, name),
        File.exists?(path),
        do: {name, path}
  end

  # --- problems ----------------------------------------------------------------------

  # What keeps the installed service from running.
  defp problems(:systemd, unit), do: systemd_problems(unit) ++ restart_pending()
  defp problems(_manager, _name), do: restart_pending()

  defp restart_pending,
    do: if(File.exists?(restart_pending_path()), do: ["restart-pending"], else: [])

  # What keeps systemd from running user services, and `unit`, when there is one, from running.
  defp systemd_problems(unit) do
    manager_up = probe("systemctl", ["--user", "show-environment"]) != :error

    linger =
      case probe("loginctl", ["show-user", uid(), "--property=Linger", "--value"]) do
        {:ok, "yes"} -> []
        {:ok, "no"} -> ["linger-disabled"]
        _ -> ["linger-unavailable"]
      end

    service =
      if unit != nil and manager_up do
        if(enabled?(unit), do: [], else: ["service-disabled"]) ++
          if(active?(unit), do: [], else: ["service-stopped"])
      else
        []
      end

    if(manager_up, do: [], else: ["user-manager-unavailable"]) ++ linger ++ service
  end

  defp enabled?(unit), do: probe("systemctl", ["--user", "is-enabled", unit]) == {:ok, "enabled"}

  # A systemd that cannot run user services is refused. Lingering that is switched off is
  # switched on, and so is that of a user logind does not know, who has no login session
  # (upstream #29923); one it still cannot answer for is refused. The
  # OpenShell gateway's unit (`HalC2.OpenShell.Service`) needs the same.
  @doc false
  def prerequisites(manager) when manager in [:launchd, :schtasks], do: :ok

  def prerequisites(:systemd) do
    problems = systemd_problems(nil)

    cond do
      problems == [] ->
        :ok

      "user-manager-unavailable" in problems ->
        refuse(problems)

      run("loginctl", ["enable-linger", "--no-ask-password", uid()]) == :ok ->
        refuse(systemd_problems(nil))

      true ->
        refuse(problems)
    end
  end

  defp refuse([]), do: :ok
  defp refuse([problem | _]), do: {:error, "[#{problem}] #{problem_message(problem)}"}

  # Whether systemd runs `unit`, counting one still starting: an MC waits there for the
  # MC holding its home before it calls itself up (`Type=notify`, `HalC2.Service.Notify`).
  # `is-active` fails for that state, so it is read from what it prints. systemctl is
  # found on PATH and asked about a unit this module names, with no shell.
  # sobelow_skip ["CI.System"]
  defp active?(unit) do
    with path when is_binary(path) <- executable("systemctl"),
         {out, _status} <- System.cmd(path, ["--user", "is-active", unit], env: manager_env()) do
      String.trim(out) in ~w(active activating reloading)
    end
  end

  # `{:ok, trimmed output}` when a read-only question to the service manager
  # succeeded, `:error` otherwise.
  @doc false
  def probe(exe, args) do
    with path when is_binary(path) <- executable(exe),
         {out, 0} <- System.cmd(path, args, env: manager_env()) do
      {:ok, String.trim(out)}
    else
      _ -> :error
    end
  end

  # --- platform ----------------------------------------------------------------------

  @doc false
  def manager do
    case Application.get_env(:hal_c2, :service_platform) || :os.type() do
      {:unix, :linux} -> :systemd
      {:unix, :darwin} -> :launchd
      {:win32, _} -> :schtasks
      _ -> nil
    end
  end

  defp unsupported,
    do: "Background services are supported on Linux (systemd), macOS and Windows only."

  defp manager_or_unsupported do
    case manager() do
      nil -> {:error, unsupported()}
      manager -> {:ok, manager}
    end
  end

  @doc false
  def user_home, do: Application.get_env(:hal_c2, :service_user_home) || System.user_home!()

  defp name(:systemd), do: @unit
  defp name(:launchd), do: @label
  defp name(:schtasks), do: @task

  defp old_names(:systemd), do: @old_units
  defp old_names(:launchd), do: @old_labels
  defp old_names(:schtasks), do: []

  defp unit_path(manager), do: unit_path(manager, name(manager))

  defp unit_path(:systemd, unit), do: Path.join([user_home(), ".config", "systemd", "user", unit])

  defp unit_path(:launchd, label),
    do: Path.join([user_home(), "Library", "LaunchAgents", label <> ".plist"])

  # Task Scheduler keeps its own copy, which it does not give back as written.
  defp unit_path(:schtasks, task),
    do: Path.join([user_home(), "AppData", "Local", "hal-c2", "service", task <> ".xml"])

  defp log_path, do: Path.join([HalC2.Paths.state_dir(), "logs", "boot-service.log"])

  # The home variables the user set for this process that the unit should keep:
  # `HAL_C2_MC_HOME`, or a `HAL_C2_HOME` root. An old home is never written back.
  @doc false
  def chosen_home do
    for {name, kind} <- [{"HAL_C2_MC_HOME", :mc}, {"HAL_C2_HOME", :root}],
        dir = System.get_env(name),
        dir not in [nil, ""],
        HalC2.Paths.root?(dir, kind, HalC2.Paths.user_home()),
        do: {name, dir}
  end

  # Lingering, which keeps the user manager and so the service running after
  # logout, is a prerequisite (`prerequisites/1`).
  defp activate(:systemd, path) do
    register(:systemd, path) ++
      [
        # A unit systemd stopped restarting after too many failed starts (its start
        # limit) starts again once the cause is repaired, not only once the limit
        # expires (upstream #36359).
        {"systemctl", ["--user", "reset-failed", @unit], :ignore},
        # Not waiting for the MC to be up: it may wait on the MC holding its home.
        {"systemctl", ["--user", "restart", "--no-block", @unit]}
      ]
  end

  # A running task is ended first: `/Run` does nothing while it runs. The MC it ended may
  # still be on its way down, which the next one waits for (`HalC2.HomeLock`).
  defp activate(:schtasks, path) do
    [
      {"schtasks", ["/Create", "/F", "/TN", @task, "/XML", path]},
      {"schtasks", ["/End", "/TN", @task], :ignore},
      {"schtasks", ["/Run", "/TN", @task]}
    ]
  end

  defp activate(:launchd, path),
    do: [{"launchctl", ["bootstrap", "gui/#{uid()}", path]}]

  # What has to have stopped before a unit is written over and activated: launchd starts no
  # agent it still has, and one that would not stop goes on with the plist it runs.
  defp unload(:launchd), do: [{:bootout, @label}]
  defp unload(_manager), do: []

  # The unit, written, as the service manager's to start at boot or login, without
  # starting it now. A LaunchAgent reads its plist when it is next loaded.
  defp register(:systemd, _path),
    do: [
      {"systemctl", ["--user", "daemon-reload"]},
      {"systemctl", ["--user", "enable", @unit]}
    ]

  defp register(:schtasks, path),
    do: [{"schtasks", ["/Create", "/F", "/TN", @task, "/XML", path]}]

  defp register(:launchd, _path), do: []

  defp deactivate(:systemd, unit), do: [{:disable, unit}]
  defp deactivate(:launchd, label), do: [{:bootout, label}]

  defp deactivate(:schtasks, task),
    do: [
      {"schtasks", ["/End", "/TN", task], :ignore},
      {"schtasks", ["/Delete", "/F", "/TN", task]}
    ]

  @doc false
  def uid do
    {out, 0} = HalC2.Executable.cmd("id", ["-u"])
    String.trim(out)
  end

  # The command the service runs; units cannot rely on the user's shell or PATH. A
  # flag's home goes on it as that flag.
  defp program(home) do
    {argv, cwd} =
      case System.get_env("RELEASE_ROOT") do
        nil -> {[HalC2.Executable.find("mix") || "mix", "hal_c2.server"], File.cwd!()}
        root -> {[Path.join([root, "bin", launcher()])], user_home()}
      end

    {argv ++ HalC2.Paths.home_args(home), cwd}
  end

  defp launcher, do: if(manager() == :schtasks, do: "hal-c2-service.cmd", else: "hal-c2-service")

  # The home variables the unit sets: none when a flag names the home, since the flag
  # wins over them.
  defp unit_home(nil), do: chosen_home()
  defp unit_home(_home), do: []

  # The variables a unit sets for the MC beyond PATH: its home's, and the address it
  # listens on when other devices may reach it.
  defp unit_vars(home, lan),
    do: unit_home(home) ++ if(lan, do: [{"HAL_C2_MC_HOST", "0.0.0.0"}], else: [])

  # The installer's own search path, then the folders providers' installers use, for a tool
  # installed later or one only the user's shell profile adds.
  defp search_path do
    HalC2.LoginShell.merge_path(
      System.get_env("PATH", ""),
      user_home() |> HalC2.LoginShell.provider_folders() |> Enum.join(":")
    )
  end

  defp render(:systemd, home, lan) do
    {argv, cwd} = program(home)
    log = unit_value(log_path(), :path)

    Enum.join(
      List.flatten([
        "[Unit]",
        "Description=HAL-C2 server",
        "StartLimitIntervalSec=300",
        "StartLimitBurst=5",
        "",
        "[Service]",
        # The MC says it is up once it holds its home and listens (`HalC2.Service.Notify`).
        # Until then it may wait for the MC holding that home, as long as that one runs.
        "Type=notify",
        "NotifyAccess=all",
        "TimeoutStartSec=infinity",
        "WorkingDirectory=#{unit_value(cwd, :path)}",
        for(
          {name, value} <- unit_vars(home, lan),
          do: "Environment=#{name}=#{unit_value(value, :env)}"
        ),
        "Environment=PATH=#{unit_value(search_path(), :env)}",
        "Environment=HAL_C2_WAIT_FOR_HOME=1",
        "ExecStart=#{Enum.map_join(argv, " ", &unit_value(&1, :exec))}",
        # The provider programs outlive a restart (`HalC2.Subprocess.Durable`), so a stop
        # signals the wrapper alone, and a timeout kills only it. Past the wrapper's own
        # deadline for the MC (`@stop_timeout`), so the MC ends before the next one starts.
        "KillMode=process",
        "TimeoutStopSec=#{@stop_timeout}",
        "OOMPolicy=continue",
        # Memory the kernel reclaims from the agents' slice (`HalC2.Subprocess.Scopes`)
        # before the MC's, under pressure (upstream #27176).
        "MemoryLow=1536M",
        "Restart=always",
        "RestartSec=5",
        "StandardOutput=append:#{log}",
        "StandardError=append:#{log}",
        "",
        "[Install]",
        "WantedBy=default.target",
        ""
      ]),
      "\n"
    )
  end

  # A task for the user's own logon, which runs while they are logged on. Its command
  # runs in a console no one sees (`conhost --headless`), whose `cmd` sets the unit's
  # variables, appends the output to the log and runs the program, every word quoted.
  # Task Scheduler starts no second copy of a running task (`IgnoreNew`); a second MC
  # on the same home, the task's own after an `/End`, waits for the first's to exit
  # (`HalC2.HomeLock`). Task Scheduler reads the definition as UTF-16.
  defp render(:schtasks, home, lan) do
    {argv, cwd} = program(home)
    user = xml(System.get_env("USERNAME") || System.get_env("USER") || "")

    set =
      for {name, value} <- [{"HAL_C2_WAIT_FOR_HOME", "1"} | unit_vars(home, lan)],
          do: ~s(set "#{name}=#{windows_path(value)}" &&)

    words = Enum.map(argv, &~s("#{windows_path(&1)}"))
    log = ~s("#{windows_path(log_path())}")
    command = Enum.join(set ++ words ++ [">>", log, "2>&1"], " ")

    """
    <?xml version="1.0" encoding="UTF-16"?>
    <Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
      <RegistrationInfo>
        <Description>HAL-C2 server</Description>
      </RegistrationInfo>
      <Triggers>
        <LogonTrigger>
          <Enabled>true</Enabled>
          <UserId>#{user}</UserId>
        </LogonTrigger>
      </Triggers>
      <Principals>
        <Principal id="Author">
          <UserId>#{user}</UserId>
          <LogonType>InteractiveToken</LogonType>
          <RunLevel>LeastPrivilege</RunLevel>
        </Principal>
      </Principals>
      <Settings>
        <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
        <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
        <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
        <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
        <RestartOnFailure>
          <Interval>PT1M</Interval>
          <Count>999</Count>
        </RestartOnFailure>
      </Settings>
      <Actions Context="Author">
        <Exec>
          <Command>conhost.exe</Command>
          <Arguments>#{xml(~s(--headless cmd.exe /d /s /c "#{command}"))}</Arguments>
          <WorkingDirectory>#{xml(windows_path(cwd))}</WorkingDirectory>
        </Exec>
      </Actions>
    </Task>
    """
    |> String.replace("\n", "\r\n")
    |> then(&(<<0xFF, 0xFE>> <> :unicode.characters_to_binary(&1, :utf8, {:utf16, :little})))
  end

  defp render(:launchd, home, lan) do
    {argv, cwd} = program(home)

    x =
      &(&1
        |> String.replace("&", "&amp;")
        |> String.replace("<", "&lt;")
        |> String.replace(">", "&gt;"))

    log = x.(log_path())

    env =
      [{"PATH", search_path()}, {"HAL_C2_WAIT_FOR_HOME", "1"} | unit_vars(home, lan)]
      |> Enum.map_join("\n", fn {k, v} ->
        "    <key>#{k}</key>\n    <string>#{x.(v)}</string>"
      end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>#{@label}</string>
      <key>ProgramArguments</key>
      <array>
    #{Enum.map_join(argv, "\n", &"    <string>#{x.(&1)}</string>")}
      </array>
      <key>EnvironmentVariables</key>
      <dict>
    #{env}
      </dict>
      <key>WorkingDirectory</key>
      <string>#{x.(cwd)}</string>
      <key>RunAtLoad</key>
      <true/>
      <key>AbandonProcessGroup</key>
      <true/>
      <key>KeepAlive</key>
      <true/>
      <key>ExitTimeOut</key>
      <integer>#{@stop_timeout}</integer>
      <key>ThrottleInterval</key>
      <integer>5</integer>
      <key>StandardOutPath</key>
      <string>#{log}</string>
      <key>StandardErrorPath</key>
      <string>#{log}</string>
    </dict>
    </plist>
    """
  end

  defp windows_path(path), do: String.replace(path, "/", "\\")

  defp xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp xml_text(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  # A unit's text: a task's definition is UTF-16 (`render/2`).
  defp unit_text(<<0xFF, 0xFE, utf16::binary>>),
    do: :unicode.characters_to_binary(utf16, {:utf16, :little}, :utf8)

  defp unit_text(text), do: text

  @doc """
  `value` as a systemd unit setting reads it. systemd expands `%` specifiers in
  every setting a unit writes here, and `$` variables in `ExecStart=`, so each is
  doubled where systemd would expand it:

  - `:path`: a path setting (`WorkingDirectory=`, `StandardOutput=append:`), which
    systemd takes as written, quotes included.
  - `:env`: an `Environment=` value, quoted when it has a space, a quote of either
    kind or a backslash.
  - `:exec`: one word of `ExecStart=`, quoted likewise.
  """
  def unit_value(value, :path), do: String.replace(value, "%", "%%")
  def unit_value(value, :env), do: value |> unit_value(:path) |> quoted()

  def unit_value(value, :exec),
    do: value |> unit_value(:path) |> String.replace("$", "$$") |> quoted()

  defp quoted(value) do
    if String.match?(value, ~r/[\s"'\\]/),
      do: ~s("#{value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")}"),
      else: value
  end

  # Runs each step in order, stopping at the first failure (`:ignore` steps may fail).
  # `{:bootout, label}` and `{:disable, unit}` stop what the manager may not have.
  @doc false
  def run_all(steps) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      case run_step(step) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp run_step({:bootout, label}), do: bootout(label)
  defp run_step({:disable, unit}), do: disable(unit)
  defp run_step({exe, args}), do: run(exe, args)

  defp run_step({exe, args, :ignore}) do
    run(exe, args)
    :ok
  end

  # Stops the launchd agent `label`: `:ok` once launchd does not have it, also when it had
  # none.
  @doc false
  def bootout(label) do
    target = "gui/#{uid()}/#{label}"
    args = ["bootout", target]

    case command("launchctl", args) do
      {:exit, 0, _} ->
        :ok

      # launchctl exits with the errno it failed on: ESRCH (3, "No such process") for
      # an agent the domain does not have; some releases answer 113 ("Could not find
      # service"). Any other status (EIO, EINPROGRESS for one still exiting, a domain
      # it cannot reach) is an agent that may still run. `print` has to agree.
      {:exit, code, out} when code in [3, 113] ->
        if probe("launchctl", ["print", target]) != :error,
          do: {:error, failure("launchctl", args, out)},
          else: :ok

      {:exit, _, out} ->
        {:error, failure("launchctl", args, out)}

      error ->
        error
    end
  end

  # Stops `unit` and takes it from startup. `disable` fails for a unit systemd does not
  # have, one it looks for in another folder say: there is nothing of it to stop then.
  defp disable(unit) do
    with {:error, _} = error <- run("systemctl", ["--user", "disable", "--now", unit]) do
      load = probe("systemctl", ["--user", "show", "--property=LoadState", "--value", unit])
      if load == {:ok, "not-found"} and not active?(unit), do: :ok, else: error
    end
  end

  # `systemctl --user` finds the user's manager under XDG_RUNTIME_DIR, which only a login
  # session sets (upstream #29923). Root under sudo is not who the service is for, so its
  # manager is not looked for.
  defp manager_env do
    if manager() == :systemd and not (System.get_env("SUDO_USER") != nil and uid() == "0"),
      do: runtime_env(),
      else: []
  end

  @doc """
  XDG_RUNTIME_DIR for a Linux program when this MC has none, as `[{name, value}]`: the
  user's own /run/user/<uid>. Its root is `config :hal_c2, :runtime_dir_root` in tests.
  """
  def runtime_env do
    root = Application.get_env(:hal_c2, :runtime_dir_root, "/run/user")

    with nil <- System.get_env("XDG_RUNTIME_DIR"),
         uid = uid(),
         dir = Path.join(root, uid),
         {:ok, %File.Stat{type: :directory, uid: owner}} <- File.stat(dir),
         true <- Integer.to_string(owner) == uid do
      [{"XDG_RUNTIME_DIR", dir}]
    else
      _ -> []
    end
  end

  defp executable(exe),
    do: HalC2.Executable.find(Application.get_env(:hal_c2, :"#{exe}_command", exe))

  defp run(exe, args) do
    case command(exe, args) do
      {:exit, 0, _} -> :ok
      {:exit, _, out} -> {:error, failure(exe, args, out)}
      error -> error
    end
  end

  # `{:exit, status, output}` of one call to a service manager tool, for a caller
  # that tells its failures apart; `{:error, message}` when the tool is not installed.
  @doc false
  def command(exe, args) do
    case executable(exe) do
      nil ->
        {:error, "#{exe} is not available on this machine."}

      path ->
        {out, status} = System.cmd(path, args, stderr_to_stdout: true, env: manager_env())
        {:exit, status, out}
    end
  end

  @doc false
  def failure(exe, args, out), do: "`#{exe} #{Enum.join(args, " ")}` failed: #{String.trim(out)}"
end

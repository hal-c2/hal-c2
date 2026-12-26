defmodule HalC2.ServicePropTest do
  @moduledoc """
  The background service (`HalC2.Service`) under systemd and under launchd, as
  `hal-c2-mc install`, `restart`, `uninstall` and `status` run it from two HAL-C2 homes
  on one machine, while the unit stops on its own.

  The unit serves the home it was last installed for, on this machine only unless
  `--lan` chose the local network. `--no-start` only rewrites the unit: what ran keeps
  running and waits for a restart. A restart or uninstall from the other home leaves
  the service alone.

  The installing `hal-c2-mc` is one of several versions. Putting an older one over what a
  home's service last ran is refused unless the user allows it, and so is any install while
  an update restarts that home's running service; neither changes anything.

  systemd may throttle the unit's restarts, which an install or restart that starts it
  clears, and an install while it has no user manager changes nothing and names the
  command that runs the MC in a terminal instead. launchd has neither: an install while
  nobody is logged in at the Mac fails at its last step. The agent it wrote starts at the
  next login, unless one ran before it: then that one is put back. An agent launchd does
  not stop stops an install, a restart and an uninstall there: it runs on and its plist is
  as it was.

  Each home's `service.env` is the user's: no command changes it, and the MC of that home
  reads from it what they wrote, except what the service sets for itself, so no file moves
  the folders of a default home.

  A unit T3 Code left is any home's to remove or replace, but not to restart, and says
  nothing about who can reach it. The other home's name ends in a space, which every command keeps.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Test.Storage

  @moduletag timeout: :infinity

  @env [
    :service_platform,
    :service_user_home,
    :systemctl_command,
    :loginctl_command,
    :launchctl_command
  ]

  for platform <- [:linux, :darwin] do
    property "the service serves the home and network it was installed with on #{platform}",
      numtests: HalC2.Prop.numtests(60),
      max_size: 25 do
      serves_its_install(unquote(platform))
    end
  end

  defp serves_its_install(platform) do
    forall cmds <- commands(__MODULE__, initial_state(platform)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            root = HalC2.Prop.scratch_home("service")
            prepare_case(root, platform)

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                for key <- @env, do: Application.delete_env(:hal_c2, key)
                :persistent_term.erase({HalC2.Upgrade, :version})
                HalC2.Prop.restore_env()
                File.rm_rf!(root)
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp prepare_case(root, platform) do
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    Storage.fake_service_manager(bin)
    File.touch!(Path.join(bin, "linger"))
    Application.put_env(:hal_c2, :service_platform, {:unix, platform})
    Application.put_env(:hal_c2, :service_user_home, Path.join(root, "user"))
    Application.put_env(:hal_c2, :systemctl_command, Path.join(bin, "systemctl"))
    Application.put_env(:hal_c2, :loginctl_command, Path.join(bin, "loginctl"))
    Application.put_env(:hal_c2, :launchctl_command, Path.join(bin, "launchctl"))
    # A home named by the environment would stand in for the flags below.
    HalC2.Prop.put_system_env("HAL_C2_MC_HOME", nil)
    HalC2.Prop.put_system_env("HAL_C2_HOME", nil)
    # What the fake service manager keeps while it runs the unit.
    running = if platform == :darwin, do: "loaded", else: "active"
    Process.put(:service_case, %{root: root, bin: bin, running: running})
  end

  # --- model -------------------------------------------------------------------------

  # `unit` is the installed unit, `%{home:, lan:, version:}`, or nil; `active` whether the
  # service manager runs it; `throttled` whether systemd refuses starts until reset;
  # `pending` the homes marked as waiting for a restart, with the version they wait for;
  # `ran` the version each home's service last ran; `updating` the homes an update is
  # restarting; `env` the `service.env` the user wrote for a home, as `{name, quote, value}`
  # lines.
  def initial_state, do: initial_state(:linux)

  def initial_state(platform),
    do: %{
      platform: platform,
      unit: nil,
      active: false,
      throttled: false,
      pending: %{},
      ran: %{},
      updating: MapSet.new(),
      env: %{}
    }

  @stopping [["install", "--allow-downgrade"], ["restart"], ["uninstall"]]

  def command(state) do
    home = oneof([:this, :other])

    own =
      case state.platform do
        :linux ->
          [
            {1, {:call, __MODULE__, :install_without_user_manager, [home, boolean()]}},
            {1, {:call, __MODULE__, :boot, [unit_version(state)]}},
            {1, {:call, __MODULE__, :throttle, []}}
          ]

        :darwin ->
          [
            {1, {:call, __MODULE__, :install_logged_out, [home, boolean(), version()]}},
            {1, {:call, __MODULE__, :login, [unit_version(state)]}},
            {2, {:call, __MODULE__, :will_not_stop, [oneof(@stopping), home]}}
          ]
      end

    frequency([
      {5, {:call, __MODULE__, :install, [home, boolean(), boolean(), version(), boolean()]}},
      {1, {:call, __MODULE__, :update, [home, boolean()]}},
      {2, {:call, __MODULE__, :restart, [home]}},
      {2, {:call, __MODULE__, :uninstall, [home]}},
      {3, {:call, __MODULE__, :status, [home]}},
      {1, {:call, __MODULE__, :crash, []}},
      {2, {:call, __MODULE__, :t3_code, [state.platform]}},
      {2, {:call, __MODULE__, :write_env, [home, list(env_line())]}},
      {3, {:call, __MODULE__, :read_env, [home]}}
      | own
    ])
  end

  defp version, do: oneof(["1.3.0", "1.4.0", "1.10.0"])

  # Variables of the user's, and ones the service or `HalC2.Paths` would read.
  @users ~w(HTTPS_PROXY SIGNING_KEY)
  @services ~w(PATH HAL_C2_HOME HAL_C2_MC_HOST RELEASE_COOKIE HOME XDG_CONFIG_HOME
               XDG_DATA_HOME LOCALAPPDATA HAL_C2_TMPDIR)

  defp env_line do
    name = oneof(@users ++ @services)
    plain = oneof(["/nowhere", "http://proxy:3128/a#b", "two words"])
    key = oneof(["-----BEGIN-----\nPATH=/x\n-----END-----\n", "a \"b\" \\ c\n# d", ""])

    oneof([
      {name, "", plain},
      {name, "'", oneof([plain, key])},
      {name, "\"", oneof([plain, key])}
    ])
  end

  defp unit_version(%{unit: nil}), do: nil
  defp unit_version(%{unit: unit}), do: unit.version

  # An MC boots only from an installed unit systemd runs, on the version installed.
  def precondition(state, {:call, _, :boot, [version]}),
    do: state.active and version != nil and version == unit_version(state)

  def precondition(state, {:call, _, :login, [version]}), do: version == unit_version(state)
  def precondition(state, {:call, _, :t3_code, _}), do: state.unit == nil

  # Of a service that runs, by a command that stops it.
  def precondition(state, {:call, _, :will_not_stop, [[verb | _], home]}) do
    state.active and
      if(verb == "install",
        do: refused(state, home, "1.10.0", true) == nil,
        else: state.unit.home == home
      )
  end

  def precondition(_state, _call), do: true

  # Why an install is refused, or nil.
  defp refused(state, home, version, allow) do
    here = state.unit != nil and state.unit.home == home

    cond do
      here and state.active and MapSet.member?(state.updating, home) -> :update_pending
      here and not allow and older?(version, state.ran[home]) -> :downgrade
      true -> nil
    end
  end

  defp older?(_version, nil), do: false
  defp older?(version, ran), do: Version.compare(version, ran) == :lt

  # The MC of the unit's home runs `version` from now on.
  defp runs(state, home, version) do
    pending = state.pending
    waits = older?(version, pending[home])

    %{
      state
      | active: true,
        ran: Map.put(state.ran, home, version),
        pending: if(waits, do: pending, else: Map.delete(pending, home))
    }
  end

  def next_state(state, _result, {:call, _, :install, [home, lan, start, version, allow]}) do
    installed = %{state | unit: %{home: home, lan: lan, version: version}}

    cond do
      refused(state, home, version, allow) ->
        state

      start ->
        runs(
          %{installed | throttled: false, pending: Map.delete(state.pending, home)},
          home,
          version
        )

      state.active ->
        %{installed | pending: Map.put(state.pending, home, version)}

      true ->
        %{installed | pending: Map.delete(state.pending, home)}
    end
  end

  # The agent that ran was booted out before the new one failed to load. Its plist is put
  # back, and launchd does not load that either. What waited for a restart still does.
  def next_state(state, _result, {:call, _, :install_logged_out, [home, lan, version]}) do
    cond do
      refused(state, home, version, false) -> state
      state.active -> %{state | active: false}
      true -> %{state | unit: %{home: home, lan: lan, version: version}}
    end
  end

  def next_state(state, _result, {:call, _, :t3_code, _}),
    do: %{state | unit: %{home: :t3_code, lan: nil, version: nil}}

  def next_state(%{unit: %{home: :t3_code}} = state, _result, {:call, _, :uninstall, _}),
    do: %{state | unit: nil, active: false}

  def next_state(state, _result, {:call, _, :login, [nil]}), do: state

  # The agent loads, if there is one, and its MC finds itself on the installed version.
  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, event, [version]})
      when event in [:login, :boot],
      do: runs(state, home, version)

  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, :restart, [home]}),
    do: %{state | active: true, throttled: false, pending: Map.delete(state.pending, home)}

  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, :uninstall, [home]}),
    do: %{state | unit: nil, active: false}

  def next_state(state, _result, {:call, _, :update, [home, true]}),
    do: %{state | updating: MapSet.put(state.updating, home)}

  def next_state(state, _result, {:call, _, :update, [home, false]}),
    do: %{state | updating: MapSet.delete(state.updating, home)}

  def next_state(state, _result, {:call, _, :write_env, [home, lines]}),
    do: %{state | env: Map.put(state.env, home, lines)}

  def next_state(state, _result, {:call, _, :crash, []}), do: %{state | active: false}
  def next_state(state, _result, {:call, _, :throttle, []}), do: %{state | throttled: true}
  def next_state(state, _result, _call), do: state

  # --- postconditions ----------------------------------------------------------------

  def postcondition(
        state,
        {:call, _, :install, [home, _lan, start, version, allow]},
        {result, calls}
      ) do
    verb = if state.unit, do: "updated", else: "installed"

    case refused(state, home, version, allow) do
      nil ->
        match?({:ok, "Background service " <> _}, result) and
          String.contains?(elem(result, 1), verb) and
          left_running?(state, home, start, version, elem(result, 1)) and
          (start or match?(%{home: :t3_code}, state.unit) or
             not Enum.any?(calls, &(&1 =~ ~r/ ((re)?start|bootstrap|bootout) /)))

      reason ->
        refusal?(reason, state, home, version, result) and calls == []
    end
  end

  def postcondition(
        state,
        {:call, _, :install_logged_out, [home, _lan, version]},
        {result, calls}
      ) do
    case refused(state, home, version, false) do
      nil ->
        match?({:error, "`launchctl bootstrap " <> _}, result) and
          String.contains?(elem(result, 1), "running before did not start again") ==
            state.active and
          Enum.count(calls, &(&1 =~ " bootstrap ")) == if(state.active, do: 2, else: 1)

      reason ->
        refusal?(reason, state, home, version, result) and calls == []
    end
  end

  def postcondition(_state, {:call, _, :will_not_stop, _}, {{result, calls}, before, now}) do
    match?({:error, "`launchctl bootout gui/" <> _}, result) and
      match?(["launchctl bootout " <> _], calls) and before != nil and before == now
  end

  def postcondition(
        _state,
        {:call, _, :install_without_user_manager, [home, lan]},
        {result, calls}
      ) do
    host = if lan, do: "HAL_C2_MC_HOST=0.0.0.0 ", else: ""

    match?({:error, "[user-manager-unavailable] " <> _}, result) and calls == [] and
      String.ends_with?(
        elem(result, 1),
        "keep a terminal open running `#{host}hal-c2-mc #{flag(home)}`."
      )
  end

  def postcondition(%{unit: nil}, {:call, _, :restart, _}, {result, _calls}),
    do: result == {:ok, "Background service: not installed"}

  # No command of this MC's starts T3 Code's service: a restart says which one it found, as
  # `status` does, and how to replace it.
  def postcondition(
        %{unit: %{home: :t3_code}} = state,
        {:call, _, :restart, [home]},
        {result, calls}
      ) do
    match?({:error, _}, result) and calls == [] and
      String.contains?(elem(result, 1), t3_code_unit(state.platform)) and
      String.contains?(elem(result, 1), "Run `hal-c2-mc install #{flag(home)}` to replace it.")
  end

  def postcondition(%{unit: %{home: :t3_code}}, {:call, _, :uninstall, _}, {result, _calls}),
    do: result == {:ok, "Background service removed."}

  def postcondition(%{unit: %{home: home}}, {:call, _, :restart, [home]}, {result, _calls}),
    do: result == {:ok, "Background service restarted."}

  def postcondition(%{unit: nil}, {:call, _, :uninstall, _}, {result, _calls}),
    do: result == {:ok, "Background service removed."}

  def postcondition(%{unit: %{home: home}}, {:call, _, :uninstall, [home]}, {result, _calls}),
    do: result == {:ok, "Background service removed."}

  # The other home's service: refused, nothing asked of the service manager, and told how to name it.
  def postcondition(%{unit: %{home: other}}, {:call, _, verb, [_home]}, {result, calls})
      when verb in [:restart, :uninstall] do
    match?({:error, _}, result) and calls == [] and
      String.contains?(elem(result, 1), "left alone") and
      String.contains?(elem(result, 1), flag(other))
  end

  def postcondition(state, {:call, _, :status, [home]}, {status, text}) do
    unit = state.unit
    lan = unit != nil and unit.lan
    foreign = unit != nil and unit.home == :t3_code
    pending = is_map_key(state.pending, home)

    problems =
      cond do
        unit == nil ->
          []

        # Only systemd is asked whether the unit runs.
        true ->
          if(foreign and state.platform == :linux, do: ["service-disabled"], else: []) ++
            if(state.active or state.platform == :darwin, do: [], else: ["service-stopped"]) ++
            if(pending, do: ["restart-pending"], else: [])
      end

    current = unit != nil and unit.home == home and problems == []

    says =
      case unit && lan do
        nil when unit == nil -> "Next: Run `hal-c2-mc install #{flag(home)}` to install it."
        nil -> "Network: unknown"
        true -> "Network: local network on, with a pairing code as its lock."
        false -> "Network: this machine only."
      end

    status["installed"] == (unit != nil) and status["localNetwork"] == lan and
      foreign == String.ends_with?(status["unitPath"], t3_code_unit(state.platform)) and
      status["problems"] == problems and status["current"] == current and
      String.contains?(text, says)
  end

  def postcondition(state, {:call, _, :read_env, [home]}, {vars, text, moved}) do
    lines = state.env[home]
    users = for {name, _quote, value} <- lines || [], name in @users, into: %{}, do: {name, value}

    vars == {:ok, users} and text == (lines && env_text(lines)) and moved == []
  end

  def postcondition(_state, {:call, _, event, _}, _result)
      when event in [:crash, :throttle, :login, :boot, :update, :t3_code, :write_env],
      do: true

  defp refusal?(:update_pending, _state, _home, _version, result),
    do: match?({:error, "A remote update to 1.11.0 is still pending" <> _}, result)

  defp refusal?(:downgrade, state, home, version, result) do
    match?({:error, _}, result) and
      String.contains?(
        elem(result, 1),
        "runs #{state.ran[home]}, and this is the older #{version}"
      ) and
      String.contains?(elem(result, 1), flag(home)) and
      String.contains?(elem(result, 1), "--allow-downgrade`")
  end

  # An install names a version still running only when it is not the one just installed.
  defp left_running?(state, _home, start, _version, text) when start or not state.active,
    do: not String.contains?(text, "still running")

  defp left_running?(state, home, _start, version, text) do
    ran = state.ran[home]

    still =
      cond do
        state.unit.home != home or ran == version -> "as it was before"
        ran == nil -> "the version before #{version}"
        true -> ran
      end

    String.contains?(
      text,
      "still running #{still}. Run `hal-c2-mc restart #{flag(home)}`"
    )
  end

  # --- commands ----------------------------------------------------------------------

  def install(home, lan, start, version, allow) do
    flags =
      for {flag, true} <- [
            {"--lan", lan},
            {"--no-start", not start},
            {"--allow-downgrade", allow}
          ],
          do: flag

    run(home, ["install" | flags], version)
  end

  # An update of `home`'s MC to 1.11.0 that asked for its restart, or the end of it.
  def update(home, true) do
    File.mkdir_p!(Path.dirname(outcome(home)))
    File.write!(outcome(home), ~s({"status":"restarting","targetVersion":"1.11.0"}))
  end

  def update(home, false), do: File.rm(outcome(home))

  defp outcome(home), do: Path.join([dir(home), "data", "upgrades", "outcome.json"])

  # The user edits the `service.env` of `home`.
  def write_env(home, lines) do
    path = HalC2.Service.Env.path({:mc, dir(home)})
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, env_text(lines))
  end

  # What `home`'s MC reads from its file, the file as it is, and the default homes whose
  # folders those variables would move.
  def read_env(home) do
    {:ok, vars} = read = HalC2.Service.Env.vars({:mc, dir(home)})

    text =
      case File.read(HalC2.Service.Env.path({:mc, dir(home)})) do
        {:ok, text} -> text
        {:error, :enoent} -> nil
      end

    folders = &HalC2.Paths.mc_dirs(&1, &2, "/home/sam")
    {read, text, for(at <- [nil, :dev], folders.(at, vars) != folders.(at, %{}), do: at)}
  end

  defp env_text(lines) do
    Enum.map_join(lines, "# the user's\n", fn
      {name, "\"", value} -> "#{name}=\"#{String.replace(value, ["\\", "\""], &"\\#{&1}")}\"\n"
      {name, quote, value} -> "export #{name}=#{quote}#{value}#{quote}\n"
    end)
  end

  # An install on a systemd without a user manager, which it then has again.
  def install_without_user_manager(home, lan) do
    log = Path.join(case_bin(), "calls.log")
    Storage.service_state(log, "no-user-manager", true)

    try do
      run(home, ["install" | if(lan, do: ["--lan"], else: [])])
    after
      Storage.service_state(log, "no-user-manager", false)
    end
  end

  # An install over SSH while nobody is logged in at the Mac: launchd loads no agent.
  def install_logged_out(home, lan, version) do
    log = Path.join(case_bin(), "calls.log")
    Storage.service_state(log, "start-fails", true)

    try do
      run(home, ["install" | if(lan, do: ["--lan"], else: [])], version)
    after
      Storage.service_state(log, "start-fails", false)
    end
  end

  # A command while the agent does not end when launchd is asked to boot it out, with the
  # agent's plist before and after it.
  def will_not_stop(args, home) do
    log = Path.join(case_bin(), "calls.log")
    Storage.service_state(log, "stop-fails", true)
    plist = HalC2.Service.status()["unitPath"]
    before = File.read!(plist)

    try do
      {run(home, args), before, File.read!(plist)}
    after
      Storage.service_state(log, "stop-fails", false)
    end
  end

  # The user logs in at the Mac: launchd loads the agent there is.
  def login(nil), do: :ok

  def login(version) do
    File.touch!(running_file())
    boot(version)
  end

  # The service's MC says at boot which version it runs.
  def boot(version) do
    Application.put_env(:hal_c2, :home, HalC2.Service.installed_home())
    HalC2.Service.started(version)
  end

  # T3 Code's unit, from before HAL-C2 came to this machine.
  def t3_code(platform) do
    path = Path.join([Process.get(:service_case).root, "user", t3_code_unit(platform)])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "ExecStart=/usr/bin/t3 serve\n")
  end

  defp t3_code_unit(:linux), do: ".config/systemd/user/t3code.service"
  defp t3_code_unit(:darwin), do: "Library/LaunchAgents/com.t3tools.t3code.service.plist"

  def restart(home), do: run(home, ["restart"])
  def uninstall(home), do: run(home, ["uninstall"])

  # What `hal-c2-mc status --home-dir <home>` reads and prints.
  def status(home) do
    at(home)
    status = HalC2.Service.status({:mc, dir(home)})
    {status, HalC2.Service.format_status(status, {:mc, dir(home)})}
  end

  # The unit stops on its own, as a crash that outran its restarts would leave it, or an
  # agent booted out by hand.
  def crash, do: File.rm(running_file())

  # systemd refuses starts until `reset-failed`, as after too many restarts in a row.
  def throttle, do: File.touch!(Path.join(case_bin(), "start-limit-hit"))

  # The command as `home`'s `hal-c2-mc` runs it, and what it asked the service manager to change.
  defp run(home, args, version \\ "1.10.0") do
    at(home)
    HalC2.PersistentTerm.put({HalC2.Upgrade, :version}, version)
    log = Path.join(case_bin(), "calls.log")
    seen = length(Storage.service_calls(log))
    result = HalC2.Service.command(args ++ ["--home-dir", dir(home)])
    {result, Enum.drop(Storage.service_calls(log), seen)}
  end

  # The command is run from this or the other home's MC, which is the one `:home` names.
  defp at(home), do: Application.put_env(:hal_c2, :home, {:mc, dir(home)})

  defp dir(:this), do: Path.join(Process.get(:service_case).root, "this")
  defp dir(:other), do: Path.join(Process.get(:service_case).root, "other ")

  # The flag that names `home`, as a shell reads it.
  defp flag(:this), do: "--home-dir #{dir(:this)}"
  defp flag(:other), do: "--home-dir '#{dir(:other)}'"
  defp running_file, do: Path.join(case_bin(), Process.get(:service_case).running)
  defp case_bin, do: Process.get(:service_case).bin
end

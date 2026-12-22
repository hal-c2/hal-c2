defmodule HalC2.ServicePropTest do
  @moduledoc """
  The background service (`HalC2.Service`) under systemd and under launchd, as
  `hal-c2-mc install`, `restart`, `uninstall` and `status` run it from two HAL-C2 homes
  on one machine, while the unit stops on its own.

  The unit serves the home it was last installed for, on this machine only unless
  `--lan` chose the local network. `--no-start` only rewrites the unit: what ran keeps
  running and waits for a restart. A restart or uninstall from the other home leaves
  the service alone.

  systemd may throttle the unit's restarts, which an install or restart that starts it
  clears, and an install while it has no user manager changes nothing and names the
  command that runs the MC in a terminal instead. launchd has neither: an install while
  nobody is logged in at the Mac fails at its last step, and the agent it wrote starts at
  the next login.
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

  # `unit` is the installed unit, `%{home:, lan:}`, or nil; `active` whether the
  # service manager runs it; `throttled` whether systemd refuses starts until reset;
  # `pending` the homes marked as waiting for a restart.
  def initial_state, do: initial_state(:linux)

  def initial_state(platform),
    do: %{platform: platform, unit: nil, active: false, throttled: false, pending: MapSet.new()}

  def command(state) do
    home = oneof([:this, :other])

    own =
      case state.platform do
        :linux ->
          [
            {1, {:call, __MODULE__, :install_without_user_manager, [home, boolean()]}},
            {1, {:call, __MODULE__, :throttle, []}}
          ]

        :darwin ->
          [
            {1, {:call, __MODULE__, :install_logged_out, [home, boolean()]}},
            {1, {:call, __MODULE__, :login, []}}
          ]
      end

    frequency([
      {4, {:call, __MODULE__, :install, [home, boolean(), boolean()]}},
      {2, {:call, __MODULE__, :restart, [home]}},
      {2, {:call, __MODULE__, :uninstall, [home]}},
      {3, {:call, __MODULE__, :status, [home]}},
      {1, {:call, __MODULE__, :crash, []}}
      | own
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :install, [home, lan, start]}) do
    state = %{state | unit: %{home: home, lan: lan}}

    cond do
      start ->
        %{state | active: true, throttled: false, pending: MapSet.delete(state.pending, home)}

      state.active ->
        %{state | pending: MapSet.put(state.pending, home)}

      true ->
        state
    end
  end

  # The agent that ran was booted out before the new one failed to load, and what waited
  # for a restart still does.
  def next_state(state, _result, {:call, _, :install_logged_out, [home, lan]}),
    do: %{state | unit: %{home: home, lan: lan}, active: false}

  # The agent loads, if there is one, and its MC finds itself on the installed version.
  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, :login, []}),
    do: %{state | active: true, pending: MapSet.delete(state.pending, home)}

  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, :restart, [home]}),
    do: %{state | active: true, throttled: false, pending: MapSet.delete(state.pending, home)}

  def next_state(%{unit: %{home: home}} = state, _result, {:call, _, :uninstall, [home]}),
    do: %{state | unit: nil, active: false}

  def next_state(state, _result, {:call, _, :crash, []}), do: %{state | active: false}
  def next_state(state, _result, {:call, _, :throttle, []}), do: %{state | throttled: true}
  def next_state(state, _result, _call), do: state

  # --- postconditions ----------------------------------------------------------------

  def postcondition(state, {:call, _, :install, [_home, _lan, start]}, {result, calls}) do
    verb = if state.unit, do: "updated", else: "installed"

    match?({:ok, "Background service " <> _}, result) and
      String.contains?(elem(result, 1), verb) and
      (start or not Enum.any?(calls, &(&1 =~ ~r/ ((re)?start|bootstrap|bootout) /)))
  end

  def postcondition(_state, {:call, _, :install_logged_out, _}, {result, _calls}),
    do: match?({:error, "`launchctl bootstrap " <> _}, result)

  def postcondition(
        _state,
        {:call, _, :install_without_user_manager, [home, lan]},
        {result, calls}
      ) do
    host = if lan, do: "HAL_C2_MC_HOST=0.0.0.0 ", else: ""

    match?({:error, "[user-manager-unavailable] " <> _}, result) and calls == [] and
      String.ends_with?(
        elem(result, 1),
        "keep a terminal open running `#{host}hal-c2-mc --home-dir #{dir(home)}`."
      )
  end

  def postcondition(%{unit: nil}, {:call, _, :restart, _}, {result, _calls}),
    do: result == {:ok, "Background service: not installed"}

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
      String.contains?(elem(result, 1), "--home-dir #{dir(other)}")
  end

  def postcondition(state, {:call, _, :status, [home]}, {status, text}) do
    unit = state.unit
    lan = unit != nil and unit.lan
    pending = MapSet.member?(state.pending, home)

    problems =
      cond do
        unit == nil ->
          []

        # Only systemd is asked whether the unit runs.
        true ->
          if(state.active or state.platform == :darwin, do: [], else: ["service-stopped"]) ++
            if(pending, do: ["restart-pending"], else: [])
      end

    current = unit != nil and unit.home == home and problems == []

    network =
      if lan,
        do: "Network: local network on, with a pairing code as its lock.",
        else: "Network: this machine only."

    status["installed"] == (unit != nil) and status["localNetwork"] == lan and
      status["problems"] == problems and status["current"] == current and
      (unit == nil or String.contains?(text, network))
  end

  def postcondition(_state, {:call, _, event, []}, _result)
      when event in [:crash, :throttle, :login],
      do: true

  # --- commands ----------------------------------------------------------------------

  def install(home, lan, start) do
    flags = if(lan, do: ["--lan"], else: []) ++ if(start, do: [], else: ["--no-start"])
    run(home, ["install" | flags])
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
  def install_logged_out(home, lan) do
    log = Path.join(case_bin(), "calls.log")
    Storage.service_state(log, "start-fails", true)

    try do
      run(home, ["install" | if(lan, do: ["--lan"], else: [])])
    after
      Storage.service_state(log, "start-fails", false)
    end
  end

  # The user logs in at the Mac: launchd loads the agent there is, whose MC says at boot
  # which version it runs.
  def login do
    if home = HalC2.Service.installed_home() do
      File.touch!(running_file())
      Application.put_env(:hal_c2, :home, home)
      HalC2.Service.started(HalC2.Upgrade.version())
    end
  end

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
  defp run(home, args) do
    at(home)
    log = Path.join(case_bin(), "calls.log")
    seen = length(Storage.service_calls(log))
    result = HalC2.Service.command(args ++ ["--home-dir", dir(home)])
    {result, Enum.drop(Storage.service_calls(log), seen)}
  end

  # The command is run from this or the other home's MC, which is the one `:home` names.
  defp at(home), do: Application.put_env(:hal_c2, :home, {:mc, dir(home)})

  defp dir(home), do: Path.join(Process.get(:service_case).root, Atom.to_string(home))
  defp running_file, do: Path.join(case_bin(), Process.get(:service_case).running)
  defp case_bin, do: Process.get(:service_case).bin
end

defmodule HalC2.ShellAgentSandboxPropTest do
  @moduledoc """
  The sandbox state on this MC's project rows (`agentSandbox`, `HalC2.Shell` with
  `HalC2.AgentSandbox.state/3`), which clients anywhere in the cluster show as the
  composer's Sandboxed chip: the environment's setting and each project's override
  pick a tier (`off`, `os` or `microvm`, the legacy `true` included), each tier's
  machine check answers (both are checked off the shell and cached there, so a row
  never runs a check itself), a project's row is written again, and an answer from
  a read the shell has since replaced arrives late, in any order.

  The invariant is that each project's row always says what its settings and the
  newest cached answer of its own tier say: off while the project resolves it off;
  on, with the driver or the reason this machine cannot make that tier, while it is
  on; only on (with its tier) before that tier has an answer. One tier's answer
  never stands in for the other's, and a late answer never changes a row.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Shell

  @moduletag timeout: :infinity

  @projects ~w(p1 p2)
  # What a setting may hold: the legacy booleans, the tier names, or unset.
  @settings [true, false, nil, "os", "microvm", "off"]
  @os_answers [
    nil,
    {:ok, HalC2.AgentSandbox.Bubblewrap},
    {:ok, HalC2.AgentSandbox.Seatbelt},
    {:error, "needs socat"},
    {:error, "needs bubblewrap"}
  ]
  @microvm_answers [
    nil,
    {:ok, HalC2.AgentSandbox.MicroVM},
    {:error, "needs /dev/kvm"},
    {:error, "has no cloud-hypervisor"}
  ]

  property "a project's row says what its settings and the newest machine check say",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("shell_agent_sandbox")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              Shell
            ])

            # The shell's own checks are no longer listened to (and any answer they
            # already gave is forgotten): the case gives every answer.
            :sys.replace_state(
              Shell,
              &(&1 |> Map.put(:providers_read, make_ref()) |> Map.delete(:sandbox_machines))
            )

            for id <- @projects, do: put_project(id)

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # environment: the environment-wide `agentSandbox` (nil unset); overrides: each
  # project's (absent unset); machines: the newest cached answer of each tier
  # (absent before that tier has one).
  def initial_state, do: %{environment: nil, overrides: %{}, machines: %{}}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :set_override, [oneof(@projects), oneof(@settings)]}},
      {2, {:call, __MODULE__, :set_environment, [oneof(@settings)]}},
      {3, {:call, __MODULE__, :answer, [oneof(@os_answers), oneof(@microvm_answers)]}},
      {2, {:call, __MODULE__, :late_answer, [oneof(@os_answers), oneof(@microvm_answers)]}},
      {2, {:call, __MODULE__, :put_project, [oneof(@projects)]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :set_override, [id, nil]}),
    do: %{state | overrides: Map.delete(state.overrides, id)}

  def next_state(state, _result, {:call, _, :set_override, [id, on]}),
    do: %{state | overrides: Map.put(state.overrides, id, on)}

  def next_state(state, _result, {:call, _, :set_environment, [on]}),
    do: %{state | environment: on}

  def next_state(state, _result, {:call, _, :answer, [os, microvm]}),
    do: %{state | machines: machines(os, microvm)}

  def next_state(state, _result, _call), do: state

  # The cached answers a check read reports: a tier it has no answer for (nil
  # here) is absent, which a row reads as not known yet.
  defp machines(os, microvm) do
    %{"os" => os, "microvm" => microvm}
    |> Enum.reject(fn {_tier, answer} -> answer == nil end)
    |> Map.new()
  end

  # Every command returns both rows' states once the shell has taken it in.
  def postcondition(state, call, rows) do
    state = next_state(state, rows, call)
    rows == Map.new(@projects, &{&1, expected(state, &1)})
  end

  defp expected(state, id) do
    tier = tier(Map.get(state.overrides, id, state.environment))

    if tier == "off" do
      %{"on" => false, "tier" => "off"}
    else
      case Map.get(state.machines, tier) do
        nil ->
          %{"on" => true, "tier" => tier}

        {:ok, HalC2.AgentSandbox.Bubblewrap} ->
          %{"on" => true, "tier" => tier, "driver" => "bubblewrap"}

        {:ok, HalC2.AgentSandbox.Seatbelt} ->
          %{"on" => true, "tier" => tier, "driver" => "seatbelt"}

        {:ok, HalC2.AgentSandbox.MicroVM} ->
          %{"on" => true, "tier" => tier, "driver" => "microvm"}

        {:error, reason} ->
          %{"on" => true, "tier" => tier, "reason" => reason}
      end
    end
  end

  # The tier a saved setting names (`HalC2.AgentSandbox.tier/1`).
  defp tier(true), do: "os"
  defp tier(value) when value in ["os", "microvm"], do: value
  defp tier(_other), do: "off"

  # --- the real thing -----------------------------------------------------------

  def set_override(id, on) do
    update(fn settings ->
      overrides = Map.get(settings, "projectSettingsOverrides") || %{}
      own = Map.get(overrides, id, %{})

      own =
        if on == nil, do: Map.delete(own, "agentSandbox"), else: Map.put(own, "agentSandbox", on)

      Map.put(settings, "projectSettingsOverrides", Map.put(overrides, id, own))
    end)
  end

  def set_environment(on) do
    update(fn settings ->
      if on == nil,
        do: Map.delete(settings, "agentSandbox"),
        else: Map.put(settings, "agentSandbox", on)
    end)
  end

  # The answers of the read the shell waits on.
  def answer(os, microvm) do
    ref = make_ref()
    :sys.replace_state(Shell, &%{&1 | providers_read: ref})
    send(Shell, {:agent_sandbox_machine, ref, machines(os, microvm)})
    rows()
  end

  # The answers of a read the shell no longer waits on.
  def late_answer(os, microvm) do
    send(Shell, {:agent_sandbox_machine, make_ref(), machines(os, microvm)})
    rows()
  end

  # The project's stream writes its row again.
  def put_project(id) do
    Shell.put_row(id, {"project", %{"id" => id, "title" => id, "workspaceRoot" => "/srv/#{id}"}})
    rows()
  end

  # Settings tell the shell before they reply, so a sync after it sees the change.
  defp update(fun) do
    {:ok, _} = HalC2.Settings.update(fun)
    rows()
  end

  defp rows do
    :ok = Shell.sync()

    Map.new(@projects, fn id ->
      case Shell.row(node(), id) do
        {"project", row} -> {id, row["agentSandbox"]}
        _ -> {id, nil}
      end
    end)
  end
end

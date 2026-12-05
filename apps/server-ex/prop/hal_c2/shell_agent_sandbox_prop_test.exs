defmodule HalC2.ShellAgentSandboxPropTest do
  @moduledoc """
  The sandbox state on this MC's project rows (`agentSandbox`, `HalC2.Shell` with
  `HalC2.AgentSandbox.state/3`), which clients anywhere in the cluster show as the
  composer's Sandboxed chip: the environment's setting and each project's override
  turn on and off, the machine check answers, a project's row is written again, and
  an answer from a read the shell has since replaced arrives late, in any order.

  The invariant is that each project's row always says what its settings and the
  newest machine answer say: off while the project resolves it off; on, with the
  driver or the reason this machine cannot sandbox, while it is on; only on before
  any answer. A late answer never changes a row.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Shell

  @moduletag timeout: :infinity

  @projects ~w(p1 p2)
  @answers [
    {:ok, HalC2.AgentSandbox.Bubblewrap},
    {:ok, HalC2.AgentSandbox.Seatbelt},
    {:error, "needs socat"},
    {:error, "needs bubblewrap"}
  ]

  property "a project's row says what its settings and the newest machine check say",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        home = HalC2.Prop.scratch_home("shell_agent_sandbox")

        HalC2.Prop.start_services([
          {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
          HalC2.Settings,
          Shell
        ])

        # The shell's own check is no longer listened to (and an answer it already gave
        # is forgotten: on a machine that lacks socat it answers before this runs): the
        # case gives every answer.
        :sys.replace_state(
          Shell,
          &(&1 |> Map.put(:providers_read, make_ref()) |> Map.delete(:sandbox))
        )

        for id <- @projects, do: put_project(id)

        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # environment: the environment-wide `agentSandbox` (nil unset); overrides: each
  # project's (absent unset); machine: the newest answer, nil before one.
  def initial_state, do: %{environment: nil, overrides: %{}, machine: nil}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :set_override, [oneof(@projects), oneof([true, false, nil])]}},
      {2, {:call, __MODULE__, :set_environment, [oneof([true, false, nil])]}},
      {3, {:call, __MODULE__, :answer, [oneof(@answers)]}},
      {2, {:call, __MODULE__, :late_answer, [oneof(@answers)]}},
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

  def next_state(state, _result, {:call, _, :answer, [answer]}), do: %{state | machine: answer}
  def next_state(state, _result, _call), do: state

  # Every command returns both rows' states once the shell has taken it in.
  def postcondition(state, call, rows) do
    state = next_state(state, rows, call)
    rows == Map.new(@projects, &{&1, expected(state, &1)})
  end

  defp expected(state, id) do
    if Map.get(state.overrides, id, state.environment) == true do
      case state.machine do
        nil -> %{"on" => true}
        {:ok, HalC2.AgentSandbox.Bubblewrap} -> %{"on" => true, "driver" => "bubblewrap"}
        {:ok, HalC2.AgentSandbox.Seatbelt} -> %{"on" => true, "driver" => "seatbelt"}
        {:error, reason} -> %{"on" => true, "reason" => reason}
      end
    else
      %{"on" => false}
    end
  end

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

  # The answer of the read the shell waits on.
  def answer(answer) do
    ref = make_ref()
    :sys.replace_state(Shell, &%{&1 | providers_read: ref})
    send(Shell, {:agent_sandbox_machine, ref, answer})
    rows()
  end

  # The answer of a read the shell no longer waits on.
  def late_answer(answer) do
    send(Shell, {:agent_sandbox_machine, make_ref(), answer})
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

defmodule HalC2.ProjectTrustPropTest do
  @moduledoc """
  A project's workspace trust (`HalC2.Projects`) under reads, reversals and
  stream restarts. A new project begins untrusted; every explicit value is what
  clients read back, and a restart cannot change it. An id naming no project is
  never trusted, whatever the real project's trust is (the gate fails closed).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  property "workspace trust follows every change and survives a restart",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project_trust")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell
            ])

            root = Path.join(home, "checkout")
            File.mkdir_p!(root)

            {:ok, %{"trusted" => false}} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "p1",
                "workspaceRoot" => root
              })

            HalC2.Streams.flush_shell("p1")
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

  def initial_state, do: %{trusted: false}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :set_trust, [boolean()]}},
      {2, {:call, __MODULE__, :read_trust, []}},
      {1, {:call, __MODULE__, :read_missing, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :set_trust, [trusted]}),
    do: %{state | trusted: trusted}

  def next_state(state, _result, _call), do: state

  def postcondition(_state, {:call, _, :set_trust, [trusted]}, {reply, actual}) do
    match?({:ok, %{"trusted" => ^trusted}}, reply) and actual == trusted
  end

  def postcondition(state, {:call, _, :read_trust, []}, actual),
    do: actual == state.trusted

  def postcondition(_state, {:call, _, :read_missing, []}, actual), do: actual == false

  def postcondition(state, {:call, _, :restart, []}, {result, actual}),
    do: result == :ok and actual == state.trusted

  def set_trust(trusted) do
    reply =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "trusted" => trusted
      })

    HalC2.Streams.flush_shell("p1")
    {reply, read_trust()}
  end

  def read_trust, do: HalC2.Projects.trusted?("p1")

  def read_missing, do: HalC2.Projects.trusted?("p-missing")

  def restart do
    result = HalC2.Prop.restart_service(HalC2.Streams)
    HalC2.Streams.flush_shell("p1")
    {result, read_trust()}
  end
end

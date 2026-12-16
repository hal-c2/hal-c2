defmodule HalC2.BackgroundPolicyCameBackPropTest do
  @moduledoc """
  When `HalC2.BackgroundPolicy` has a watched checkout's local status read again
  (`HalC2.Vcs.Watch.came_back/1`), under the activity reports of two clients showing it
  and restarts. A client's report asks for one read when the client comes to the
  front: its last report (since the MC started) was not in front, or it has none. A
  report that leaves it in front, or behind, asks for nothing. The case's own process
  stands in for the checkout's watcher, so it receives the reads the policy asks for.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.BackgroundPolicy

  @moduletag timeout: :infinity

  @cwd "/repo"

  property "a client coming to the front has the checkouts it shows read once",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("background_policy_came_back")

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: HalC2.Vcs.Registry},
              HalC2.Settings,
              BackgroundPolicy
            ])

            {:ok, _} = Registry.register(HalC2.Vcs.Registry, @cwd, nil)
            {history, state, result} = run_commands(__MODULE__, cmds)
            # Registering links this process to the registry: unregister before it stops.
            :ok = Registry.unregister(HalC2.Vcs.Registry, @cwd)
            HalC2.Prop.stop_services()
            flush()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # Whether each client's last report since the MC started was in front.
  def initial_state, do: %{front: %{}}

  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :report, [oneof(["a", "b"]), boolean(), boolean(), boolean()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :report, [client, visible, focused, interacted]}),
    do: put_in(state, [:front, client], visible and (focused or interacted))

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | front: %{}}

  def postcondition(state, {:call, _, :report, [client, _, _, _]} = call, reads) do
    came_back = next_state(state, nil, call).front[client] and state.front[client] != true
    reads == if(came_back, do: 1, else: 0)
  end

  def postcondition(_state, {:call, _, :restart, []}, reads), do: reads == 0

  def report(client, visible, focused, interacted) do
    BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => client,
      "clientKind" => "desktop",
      "visible" => visible,
      "focused" => focused,
      "recentlyInteracted" => interacted,
      "scopes" => [
        %{"type" => "vcs-status", "cwd" => @cwd},
        %{"type" => "vcs-status", "cwd" => "/not-watched"}
      ]
    })

    reads()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(BackgroundPolicy)
    reads()
  end

  # The policy asks for a read while it handles the report, so it is in the mailbox
  # once a call behind the report is answered.
  defp reads do
    _ = BackgroundPolicy.snapshot()
    flush()
  end

  defp flush(count \\ 0) do
    receive do
      {:"$gen_cast", :refresh} -> flush(count + 1)
    after
      0 -> count
    end
  end
end

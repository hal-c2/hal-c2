defmodule HalC2.Steps.Providers.OpencodeBackground do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: work OpenCode leaves running after its
  turn. The scripted fake (`test/support/fake_acp_scripted.py`) stands in for `opencode acp`,
  and its commands are real programs of its own, which a step ends (`end_shell/2`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"
  @command "npm run build"
  @shell "sh_build"

  step "an OpenCode thread has a background shell command running", context do
    World.put_app_env(:opencode_shells_ms, 50)

    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{
          "version" => "2.2.0",
          "turns" => [
            %{
              "match" => "build it",
              "steps" => [
                %{"shell" => %{"id" => "call-1", "command" => @command, "shell" => @shell}},
                %{"text" => "It builds."}
              ]
            },
            %{"match" => "Background work", "steps" => [%{"text" => "It is built."}]}
          ]
        },
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("build it")

    FakeAcp.await_runs(context, 1)
    :ok = HalC2.Shell.subscribe(self())

    # Until the agent marks it, it runs without holding the thread.
    row = World.await_row(World.thread_id(context, @thread), &(listed(&1, "running") != []))
    assert listed(row, "pending") == []
    context
  end

  step "the agent calls {string} for that background process", %{args: [tool]} = context do
    arguments = %{"taskIds" => [@shell]}

    assert {:ok, %{"matched" => [@shell], "unmatched" => []}} =
             World.mcp_tool(context, @thread, tool, arguments, "opencode")

    context
  end

  step "the MC records the wait marker and wakes the OpenCode thread when the watched condition fires",
       context do
    id = World.thread_id(context, @thread)
    row = World.await_row(id, &(listed(&1, "pending") != []))
    assert [%{"description" => @command}] = listed(row, "pending")
    assert %{"awaited" => true, "status" => "running"} = command(World.state(context, @thread))
    assert length(FakeAcp.received(context, "session/prompt")) == 1

    end_shell(context, @shell)

    state = FakeAcp.await_runs(context, 2)
    assert %{"status" => "completed"} = command(state)
    assert [_, woken] = FakeAcp.received(context, "session/prompt")
    assert Enum.map_join(woken["params"]["prompt"], & &1["text"]) =~ @command
    World.await_row(id, &(listed(&1, "pending") == [] and listed(&1, "running") == []))
    context
  end

  # The programs of the fake's `shell` step read a fifo, which ends with its writer.
  defp end_shell(context, shell) do
    fifo = Path.join(FakeAcp.fake(context).dir, shell)
    {_, 0} = System.cmd("sh", ["-c", ~S(: > "$1"), "sh", fifo])
  end

  defp command(state),
    do: state |> StreamState.list("turn-item") |> Enum.find(&(&1["type"] == "command_execution"))

  defp listed(row, which), do: row[which <> "BackgroundTasks"] || []
end

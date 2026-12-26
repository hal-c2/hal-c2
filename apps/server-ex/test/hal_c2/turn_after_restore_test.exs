defmodule HalC2.TurnAfterRestoreTest do
  # A turn waits for a restore in its checkout before it starts (upstream #23671), so
  # what it checks before starting must hold for after the wait, not before it.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))

    File.mkdir_p!(Path.join(context.mc.home, "gate"))
    context = context |> World.agents() |> World.providers() |> World.create_thread("t")
    {:ok, context: context}
  end

  test "a provider turned off while the turn waited on a restore starts no turn",
       %{context: context} do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :restore_wait],
        fn _event, _measurements, %{path: path}, _ -> send(test, {:restore_wait, path}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    root = World.project(context).root

    holder =
      spawn(fn ->
        HalC2.Checkpoint.Restores.hold(root, fn ->
          send(test, :held)

          receive do
            :go -> :ok
          end
        end)
      end)

    assert_receive :held
    turns = length(World.codex_requests(context, "turn/start"))
    # The message's turn starts as it is accepted, so its dispatch waits with it.
    command = World.message_command(context, "t", "hello")
    task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    assert_receive {:restore_wait, _path}, 15_000

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{
          World.project(context).id => %{
            "providerInstances" => %{"codex" => %{"enabled" => false}}
          }
        }
      })

    send(holder, :go)
    assert {:ok, _} = Task.await(task, 15_000)
    World.await_runs(context, "t", ["failed"], 15_000)

    assert Enum.any?(
             World.state(context, "t") |> HalC2.StreamState.list("turn-item"),
             &(&1["type"] == "error" and &1["failure"]["code"] == "provider_turned_off")
           )

    # The next run is handed its message, as nobody was asked (hal-c2#4185).
    assert [%{"unsent" => true}] = World.runs(context, "t")
    assert length(World.codex_requests(context, "turn/start")) == turns
  end
end

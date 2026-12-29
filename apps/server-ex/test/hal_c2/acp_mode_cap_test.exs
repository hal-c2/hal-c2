defmodule HalC2.AcpModeCapTest do
  # The modes a registry agent keeps itself, under a policy that caps the permission mode.
  use ExUnit.Case, async: false

  alias HalC2.Acp.ModeCap
  alias HalC2.ManagedPolicy
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{Mc, Policy}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  defp cap(dir, mode) do
    Policy.deploy(dir, Policy.document(%{}, %{"limits" => %{"maxRuntimeMode" => mode}}))
    :ok = ManagedPolicy.load()
  end

  defp mode_option(modes, fields \\ %{}) do
    options = for mode <- modes, do: %{"value" => mode, "name" => mode}
    Map.merge(%{"id" => "mode", "name" => "Mode", "options" => options}, fields)
  end

  describe "a mode's reach" do
    test "a mode picked above the cap is refused, as is one HAL-C2 does not know", %{tmp_dir: dir} do
      option = mode_option(~w(ask code yolo))
      assert ModeCap.refusal(option, "yolo") == nil

      cap(dir, "auto-accept-edits")

      for mode <-
            ~w(yolo auto code https://agentclientprotocol.com/protocol/session-modes#autopilot),
          do:
            assert(
              ModeCap.refusal(option, mode) ==
                "Acme limits threads to Auto-accept edits. Pick another Mode for this agent to continue."
            )

      for mode <- ~w(ask plan acceptEdits), do: assert(ModeCap.refusal(option, mode) == nil)

      # Only what says the mode, whatever its id.
      assert ModeCap.refusal(%{"id" => "effort", "category" => "thought_level"}, "auto") == nil
      assert ModeCap.refusal(%{"id" => "approval", "category" => "mode"}, "yolo") =~ "Acme"
    end

    test "a session above the cap goes to the broadest mode offered within it", %{tmp_dir: dir} do
      options = [mode_option(~w(plan ask acceptEdits auto yolo)), %{"id" => "model"}]
      assert ModeCap.over(options, %{"mode" => "yolo"}) == []

      cap(dir, "auto-accept-edits")
      assert ModeCap.over(options, %{"mode" => "yolo"}) == [{"mode", "acceptEdits"}]
      assert ModeCap.over(options, %{"mode" => "ask"}) == []
      # A mode of unknown reach may be the agent's ordinary one.
      assert ModeCap.over(options, %{"mode" => "code"}) == []
      # Never to plan mode, nor to one HAL-C2 does not know.
      assert ModeCap.over([mode_option(~w(plan code yolo))], %{"mode" => "yolo"}) ==
               [{"mode", nil}]

      grouped = mode_option([], %{"options" => [%{"options" => [%{"value" => "ask"}]}]})
      assert ModeCap.over([grouped], %{"mode" => "yolo"}) == [{"mode", "ask"}]
    end
  end

  describe "a registry agent's thread" do
    setup %{tmp_dir: dir} do
      mc = Mc.start(dir)

      ctx =
        %{mc: mc, clients: %{}, projects: %{}, threads: %{}, vars: %{}}
        |> World.create_project("shop")
        |> Acp.ready()
        |> Acp.publish()
        |> Acp.run_as("acme", "acme")

      Acp.add_registry_instance("acme", "acme")
      %{ctx: ctx, dir: dir}
    end

    test "does not start in a mode above the cap", %{ctx: ctx, dir: dir} do
      cap(dir, "approval-required")
      Acp.control(ctx, "acme", %{"legacyModes" => ~w(ask yolo)})

      ctx = supervised(ctx, "say your mode", options: [%{"id" => "mode", "value" => "yolo"}])

      assert [%{"status" => "failed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      assert [] = Acp.requests(ctx, "acme", "session/prompt")
      assert [] = Acp.requests(ctx, "acme", "session/set_mode")
      assert inspect(World.state(ctx, "Work")) =~ "Pick another"
    end

    test "leaves a mode above the cap before its turn", %{ctx: ctx, dir: dir} do
      cap(dir, "approval-required")
      # The session opens in it.
      Acp.control(ctx, "acme", %{"legacyModes" => ~w(yolo ask)})
      ctx = supervised(ctx, "say your mode")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      assert Acp.assistant_text(ctx.threads["Work"]) =~ "mode: ask"
    end

    test "does not start where the agent offers no mode within it", %{ctx: ctx, dir: dir} do
      cap(dir, "approval-required")
      Acp.control(ctx, "acme", %{"legacyModes" => ~w(yolo turbo)})
      ctx = supervised(ctx, "say your mode")
      assert [%{"status" => "failed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      assert [] = Acp.requests(ctx, "acme", "session/prompt")
    end

    test "is taken back when the agent goes above it by itself", %{ctx: ctx, dir: dir} do
      cap(dir, "approval-required")
      Acp.control(ctx, "acme", %{"legacyModes" => ~w(ask yolo)})
      ctx = supervised(ctx, "switch yourself to yolo")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)

      assert [%{"params" => %{"modeId" => "ask"}}] =
               Acp.await_request(ctx, "acme", "session/set_mode")
    end

    test "keeps every mode of its own without a cap", %{ctx: ctx} do
      Acp.control(ctx, "acme", %{"legacyModes" => ~w(yolo ask)})
      ctx = supervised(ctx, "say your mode")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      assert Acp.assistant_text(ctx.threads["Work"]) =~ "mode: yolo"
    end
  end

  defp supervised(ctx, text, opts \\ []),
    do: Acp.launch(ctx, "Work", "acme", text, [mode: "approval-required"] ++ opts)
end

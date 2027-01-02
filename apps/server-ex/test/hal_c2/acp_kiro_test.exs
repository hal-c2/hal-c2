defmodule HalC2.Acp.KiroTest do
  # How Kiro compacts (upstream #35866). The scenario of
  # `features/providers/acp-registry.feature` has the Kiro that cannot.
  use ExUnit.Case, async: false

  import HalC2.Test.AcpScript

  alias HalC2.Acp.Kiro
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @able %{"extensionMethods" => ["_kiro/session/compact"]}

  test "Kiro is known by its extensions, or by its id" do
    kiro = %{"_meta" => %{"kiro" => %{}}}
    assert Kiro.agent?("acme", kiro)
    assert Kiro.agent?("kiro", %{}) and Kiro.agent?("kiro-cli", nil)
    refute Kiro.agent?("acme", %{}) or Kiro.agent?("kirov", %{}) or Kiro.agent?(nil, nil)

    assert Kiro.compacts?(%{"_meta" => %{"kiro" => @able}})

    for caps <- [kiro, %{}, nil, %{"_meta" => %{"kiro" => %{"extensionMethods" => "all"}}}],
        do: refute(Kiro.compacts?(caps))
  end

  describe "a Kiro that can compact" do
    setup %{tmp_dir: dir} do
      ctx =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> Acp.ready()
        |> registry_agent("kiro")

      {:ok, ctx: ctx}
    end

    test "is asked to, by its own request", %{ctx: ctx} do
      ctx = compact(ctx, %{"kiro" => @able})
      assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(ctx), 2)

      assert [%{"params" => %{"sessionId" => session}}] =
               Acp.requests(ctx, "acme", "session/prompt")

      assert [%{"params" => %{"sessionId" => ^session}}] =
               Acp.requests(ctx, "acme", "_kiro/session/compact")

      assert [%{"title" => "Context compacted", "status" => "completed"}] =
               Enum.filter(items(ctx), &(&1["type"] == "compaction"))
    end

    test "is asked to however the command is written", %{ctx: ctx} do
      ctx = compact(ctx, %{"kiro" => @able}, " /COMPACT ")
      assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(ctx), 2)
      assert [_] = Acp.requests(ctx, "acme", "_kiro/session/compact")

      assert [%{"title" => "Context compacted"}] =
               Enum.filter(items(ctx), &(&1["type"] == "compaction"))
    end

    test "and does not, fails the turn", %{ctx: ctx} do
      ctx = compact(ctx, %{"kiro" => @able, "kiroAnswer" => %{"success" => false}})
      assert [_, %{"status" => "failed"}] = Acp.await_runs(thread(ctx), 2)
      assert [error] = Enum.filter(items(ctx), &(&1["type"] == "error"))
      assert error["failure"]["message"] =~ "Kiro could not compact the conversation."
    end
  end

  defp compact(ctx, control, text \\ "/compact") do
    Acp.control(ctx, "acme", control)
    ctx |> run([]) |> Acp.follow_up("Acme", text)
  end
end

defmodule HalC2.ThreadCommandTest do
  # Regressions for the thread command's project lookup (upstream #30802) and the branch a
  # launch in the project folder records (upstream #34812).
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    ctx = %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
    {:ok, ctx: ctx |> World.providers() |> World.create_project("shop")}
  end

  defp worktree(ctx) do
    folder = Path.join(Mc.tmp_dir(ctx.mc, "worktrees"), "feature")

    World.git!(World.project(ctx, "shop").root, ["worktree", "add", "-q", "-b", "feature", folder])

    folder
  end

  defp sign_in(folder),
    do: HalC2.ThreadCommand.outside(%{"folder" => folder, "access" => "full-access"})

  test "a folder behind a symlink loop gets an answer", %{tmp_dir: dir} do
    loop = Path.join(dir, "loop")
    File.ln_s!("loop", loop)

    assert {:error, _} = sign_in(Path.join(loop, "inner"))
  end

  test "a worktree outside its project's folder signs in as the project", %{ctx: ctx} do
    assert {:ok, %{"projectId" => id}} = sign_in(worktree(ctx))
    assert id == World.project(ctx, "shop").id
  end

  test "a worktree that is a project of its own beside its project is asked about", %{ctx: ctx} do
    folder = worktree(ctx)
    World.create_project(ctx, "shop worktree", %{"workspaceRoot" => folder})

    assert {:error, message} = sign_in(folder)
    assert message =~ "belongs to several projects"
    assert message =~ "shop" and message =~ "shop worktree"
  end

  # Upstream #29563.
  test "a thread started without a title is named from its message's first line", %{ctx: ctx} do
    {:ok, _} = Application.ensure_all_started(:inets)
    root = World.project(ctx, "shop").root

    title = fn message ->
      assert {:ok, [id], 0} = HalC2.ThreadCommand.run(["start", message], root)
      World.await_row(id, & &1["title"])["title"]
    end

    eighty = String.duplicate("a", 80)
    assert title.("\n  Fix the parser  \nIt drops commas.") == "Fix the parser"
    assert title.(eighty) == eighty
    assert title.(eighty <> "b") == String.duplicate("a", 79) <> "…"
    assert title.(String.duplicate("a", 78) <> "😀 more") == String.duplicate("a", 78) <> "…"
  end

  # Upstream #30721.
  test "a thread starts in the project `--project` names, in the home folder with a ~", %{
    ctx: ctx
  } do
    {:ok, _} = Application.ensure_all_started(:inets)
    home = Host.home(ctx)
    notes = Path.join(home, "My Notes")
    File.mkdir_p!(notes)
    ctx = World.create_project(ctx, "notes", %{"workspaceRoot" => notes})
    shop = World.project(ctx, "shop")

    started = fn folder, cwd ->
      assert {:ok, [id], 0} =
               HalC2.ThreadCommand.run(["start", "Tidy up", "--project", folder], cwd)

      World.await_row(id, & &1["projectId"])["projectId"]
    end

    assert started.("~/My Notes", shop.root) == "notes"
    assert started.(shop.root, notes) == shop.id
    assert started.("../My Notes", Path.join(home, "elsewhere")) == "notes"
  end

  test "the listing for a folder holds the threads of the project there", %{ctx: ctx} do
    home = Host.home(ctx)
    link = Path.join(home, "My Shop")
    # An earlier run of this test leaves its home folder, link and all.
    File.rm(link)
    File.ln_s!(World.project(ctx, "shop").root, link)
    ctx = World.create_project(ctx, "notes")
    ctx = ctx |> World.create_thread("sell", "shop") |> World.create_thread("write", "notes")

    listed = fn args ->
      for line <- Mc.run_task(Mix.Tasks.HalC2.Thread.List, args),
          do: line |> String.split("\t") |> List.last()
    end

    assert Enum.sort(listed.([])) == ["sell", "write"]
    assert listed.(["~/My Shop"]) == ["sell"]
    assert listed.([World.project(ctx, "notes").root]) == ["write"]
    assert listed.([home]) == ["No threads found."]
  end

  test "a launch in the project folder records the branch checked out there", %{ctx: ctx} do
    root = World.project(ctx, "shop").root
    World.git!(root, ["checkout", "-q", "-b", "feature/payments"])
    assert {:ok, %{"authorization" => token}} = sign_in(root)

    call = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "hal_c2_thread_launch", "arguments" => %{"title" => "Pay"}}
    }

    assert {200, %{"result" => %{"structuredContent" => %{"threadId" => id}}}} =
             HalC2.Mcp.handle(token, JSON.encode!(call))

    assert World.await_row(id, &(&1["branch"] == "feature/payments"))
  end
end

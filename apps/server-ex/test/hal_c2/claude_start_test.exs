defmodule HalC2.ClaudeStartTest do
  # What a thread's Claude is started with, and a mod that holds its turn on a terminal pane.
  use ExUnit.Case, async: false

  alias HalC2.Test.{Jsonl, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = tags do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop", %{"trusted" => Map.get(tags, :trusted, true)})
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    {:ok, context: context}
  end

  # Upstream #28910.
  test "a session is named after its thread, and Claude names one for a thread without a title",
       %{context: context, tmp_dir: dir} do
    names = Path.join(dir, "names.jsonl")
    World.put_os_env("FAKE_CLAUDE_NAMES", names)

    for title <- ["Fix the login form", "New thread"] do
      context = World.launch_on(context, title, "claudeAgent", "hello")
      World.await_runs(context, title, ["completed"])
    end

    assert [
             %{"title" => "Fix the login form", "asked" => false},
             %{"title" => "Named by Claude", "asked" => true}
           ] = names |> File.read!() |> Jsonl.decode()
  end

  # Upstream #18706: an administrator's file already keeps every other server out, and Claude
  # Code refuses the flag beside it.
  @tag trusted: false
  test "an untrusted project's session starts next to managed MCP servers",
       %{context: context, tmp_dir: dir} do
    argv = fn title ->
      before = length(World.provider_log(context, "claude"))
      context = World.launch_on(context, title, "claudeAgent", "hello")
      World.await_runs(context, title, ["completed"])

      [argv] =
        for %{"argv" => argv} <- Enum.drop(World.provider_log(context, "claude"), before),
            "--include-partial-messages" in argv,
            do: argv

      assert ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1)
      argv
    end

    World.put_app_env(:claude_managed_settings_path, Path.join(dir, "managed-settings.json"))
    assert "--strict-mcp-config" in argv.("Alone")

    managed = Path.join(dir, "managed-mcp.json")
    File.write!(managed, JSON.encode!(%{"mcpServers" => %{"company" => %{"command" => "true"}}}))
    World.put_os_env("FAKE_CLAUDE_MANAGED_MCP", managed)
    refute "--strict-mcp-config" in argv.("Managed")
    assert [%{"servers" => ["company"]}] = Jsonl.decode(File.read!(managed <> ".log"))
  end

  # Upstream #24320.
  describe "a mod's terminal pane" do
    test "that waits for input fails the turn and stops its process", %{context: context} do
      context = World.launch_on(context, "Held", "claudeAgent", "mod pane run: rm -r build")
      World.await_runs(context, "Held", ["failed"])
      assert :sys.get_state(runtime(context, "Held")).session == nil

      assert [%{"code" => "claude_mod_ui_unsupported", "message" => message}] =
               for(
                 %{"failure" => %{} = failure} <- World.entities(context, "Held", "turn-item"),
                 do: failure
               )

      assert message =~ ~s(mod "blast-radius")
    end

    test "that only shows something leaves the turn alone", %{context: context} do
      context = World.launch_on(context, "Shown", "claudeAgent", "mod pane shown")
      World.await_runs(context, "Shown", ["completed"])
      assert :sys.get_state(runtime(context, "Shown")).session != nil
    end

    test "that waits between turns stops nothing", %{context: context} do
      context = World.launch_on(context, "Idle", "claudeAgent", "hello")
      World.await_runs(context, "Idle", ["completed"])
      pid = runtime(context, "Idle")
      session = :sys.get_state(pid).session

      pane = %{
        "type" => "system",
        "subtype" => "ui_panes",
        "panes" => [%{"id" => "pane-1", "plugin" => "blast-radius"}],
        "focus_requested_id" => "pane-1"
      }

      send(pid, {:claude, session, {:message, pane}})
      assert :sys.get_state(pid).session == session

      context = World.post_message(context, "Idle", "hello again")
      World.await_runs(context, "Idle", ["completed", "completed"])
    end
  end

  defp runtime(context, title) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    pid
  end
end

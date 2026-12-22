defmodule HalC2.ClaudeCliFailoverTest do
  # A thread on Claude with two copies of `claude` on the PATH: which copy each start,
  # opening and end is counted for (`HalC2.ProviderCli`).
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.ProviderCli
  alias HalC2.StreamState
  alias HalC2.Test.Env
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"
  @gone "echo 'Error: Cannot find module' >&2; exit 1"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    [fake] = Application.get_env(:hal_c2, :claude_command)
    Env.put_app(:claude_command, ["claude"])
    [one, two] = dirs = for name <- ["one", "two"], do: Path.join(dir, name)
    Env.put_system("PATH", Enum.join(dirs ++ [System.get_env("PATH")], ":"))
    ProviderCli.forget()

    {:ok,
     context: context, fake: fake, one: Path.join(one, "claude"), two: Path.join(two, "claude")}
  end

  # The first message to Claude is more than a pipe holds, so a copy that never reads it
  # ends while it is written to, and the session's start is what fails.
  describe "a copy that ends while its session starts" do
    setup do
      Mc.ensure(HalC2.Settings)
      {settings, version} = HalC2.Settings.get()

      connector = %{
        "id" => "conn-big",
        "name" => "big",
        "transport" => "stdio",
        "command" => "big",
        "args" => [],
        "env" => [
          %{"name" => "BIG", "value" => String.duplicate("x", 300_000), "sensitive" => false}
        ]
      }

      {:ok, _} = HalC2.Settings.put(Map.put(settings, "mcpConnectors", [connector]), version)
      :ok
    end

    test "gives way to the next copy", %{context: context, fake: fake, one: one, two: two} do
      cli(one, @gone)
      cli(two, "exec '#{fake}' \"$@\"")

      context = World.launch_on(context, @thread, "claudeAgent", "hello")
      World.await_runs(context, @thread, ["completed"], 20_000)
      assert ProviderCli.failure(one) =~ "Cannot find module"
      assert ProviderCli.failure(two) == nil
    end

    test "gives way to the next copy, which resumes the conversation",
         %{context: context, fake: fake, one: one, two: two, tmp_dir: dir} do
      broken = Path.join(dir, "broken")
      cli(one, "[ -f '#{broken}' ] && { #{@gone}; }\nexec '#{fake}' \"$@\"")
      cli(two, "exec '#{fake}' \"$@\"")

      context = World.launch_on(context, @thread, "claudeAgent", "hello")
      World.await_runs(context, @thread, ["completed"], 20_000)
      release_claude(context)

      File.write!(broken, "")
      World.post_message(context, @thread, "go on")
      World.await_runs(context, @thread, ["completed", "completed"], 20_000)
      assert ProviderCli.failure(one) =~ "Cannot find module"
      assert "--resume" in last_argv(context)
    end
  end

  test "the end of a copy replaced while it ran is not held against the new file",
       %{context: context, fake: fake, one: one, two: two, tmp_dir: dir} do
    replace = Path.join(dir, "replace")

    cli(one, """
    if [ -f '#{replace}' ]; then
      rm '#{replace}'
      cp "$0" "$0.new" && mv "$0.new" "$0"
      export FAKE_CLAUDE_EXIT_ON_PROMPT=1
    fi
    exec '#{fake}' "$@"
    """)

    cli(two, "exec '#{fake}' \"$@\"")
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"], 20_000)

    # The copy has opened a session, so a new conversation does not wait for it to.
    File.write!(replace, "")
    context = World.launch_on(context, "Second", "claudeAgent", "hello")
    World.await_runs(context, "Second", ["failed"], 20_000)
    refute File.exists?(replace)
    assert ProviderCli.failure(one) == nil
  end

  test "a copy that has not opened in time has not shown that it works",
       %{context: context, fake: fake, one: one, two: two, tmp_dir: dir} do
    Env.put_app(:claude_opening_ms, 1)
    gate = Path.join(dir, "go")
    {_, 0} = System.cmd("mkfifo", [gate])
    # Opening the fifo waits for the test to open its other end.
    cli(one, "read _ < '#{gate}'\nexec '#{fake}' \"$@\"")
    cli(two, "exec '#{fake}' \"$@\"")

    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    # The turn has gone on without Claude's answer once its prompt is sent.
    World.await_runs(context, @thread, ["running"], 20_000)
    {_, 0} = System.cmd("sh", ["-c", "echo go > \"$1\"", "sh", gate])
    World.await_runs(context, @thread, ["completed"], 20_000)

    assert ProviderCli.unproven?(ProviderCli.starting("claudeAgent", [one]))
  end

  test "a carried session is waited for once, by a copy that has yet to show it works",
       %{context: context, fake: fake, one: one, two: two, tmp_dir: dir} do
    # Longer than the test: a second wait for the same answer would never end in it.
    Env.put_app(:claude_opening_ms, 600_000)
    for path <- [one, two], do: cli(path, "exec '#{fake}' \"$@\"")
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"], 20_000)
    release_claude(context)

    thread_id = World.thread_id(context, @thread)
    state = HalC2.Streams.state(thread_id)
    [provider_thread] = StreamState.list(state, "provider-thread")

    session = %{
      "driver" => "claudeAgent",
      "path" => Path.join(dir, "carried.jsonl"),
      "from" => "elsewhere"
    }

    carried =
      Orchestration.upsert(
        state,
        "provider-thread",
        provider_thread["id"],
        &Map.merge(&1, %{"nativeThreadRef" => nil, "carriedSession" => session})
      )

    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [carried])

    # An update of the copy, which has opened nothing yet.
    cli(one, "exec '#{fake}' \"$@\" # updated")
    World.post_message(context, @thread, "go on")
    World.await_runs(context, @thread, ["completed", "completed"], 20_000)
    assert session["path"] in last_argv(context)
  end

  # A `claude` that answers `--version`, then runs `body`.
  defp cli(path, body) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    [ "$1" = --version ] && { echo "2.1.0 (Claude Code)"; exit 0; }
    #{body}
    """)

    File.chmod!(path, 0o755)
  end

  # Lets go of the thread's Claude process, as the idle sweep does.
  defp release_claude(context) do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(runtime)
    assert :ok = GenServer.call(runtime, :release)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  defp last_argv(context) do
    for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv) |> List.last()
  end
end

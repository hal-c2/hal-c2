defmodule HalC2.Acp.OpencodeVersionTest do
  # OpenCode 1 is started with a server, which OpenCode 2 refuses to start with (#3914).
  # Whatever the MC knows of the program a thread starts, right or wrong, the thread
  # starts, and a program it knows starts once.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, ProviderCli, StreamState}
  alias HalC2.Test.{Dispatcher, Env}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @tid "opencode-version-thread"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    File.write!(Path.join(dir, "config.json"), "{}")
    Env.put_app(:home, dir)
    Env.put_app(:settings_check_ms, nil)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!(HalC2.Mcp)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, work: work}
  end

  test "an OpenCode 2 never seen before starts again without a server, and once from then on",
       %{tmp_dir: dir} do
    fake = install(dir, "2.4.5")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:server, :plain]
    refute runtime().server

    release()
    assert prompt("m2") == "completed"
    assert starts(fake) == [:server, :plain, :plain]
  end

  test "an OpenCode the provider check has seen starts once", %{tmp_dir: dir, work: work} do
    fake = install(dir, "2.4.5")
    assert check(work) == "2.4.5"

    assert prompt("m1") == "completed"
    # The check, which asks for no server, and the thread.
    assert starts(fake) == [:plain, :plain]
  end

  test "an OpenCode 1 starts once, with its server, seen before or not", %{
    tmp_dir: dir,
    work: work
  } do
    fake = install(dir, "1.14.19")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:server]
    assert %{url: "http://127.0.0.1:" <> _, password: _} = runtime().server

    release()
    assert check(work) == "1.14.19"
    assert prompt("m2") == "completed"
    assert starts(fake) == [:server, :plain, :server]
    assert runtime().server
  end

  test "an OpenCode updated to 2 since it was seen still starts", %{tmp_dir: dir, work: work} do
    fake = install(dir, "1.18.0")
    assert check(work) == "1.18.0"
    configure(fake, "2.0.0")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:plain, :server, :plain]
    refute runtime().server
  end

  test "an OpenCode put back to 1 since it was seen gets its server", %{
    tmp_dir: dir,
    work: work
  } do
    fake = install(dir, "2.4.5")
    assert check(work) == "2.4.5"
    configure(fake, "1.18.0")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:plain, :plain, :server]
    assert runtime().server
  end

  test "a wrapper that hides why OpenCode 2 stopped still starts it", %{tmp_dir: dir} do
    fake = install(dir, "2.4.5", ~s(python3 -u #{sh(@script)} "$@" 2>/dev/null || exit 3))

    assert prompt("m1") == "completed"
    assert starts(fake) == [:server, :plain]
  end

  test "a wrapper that drops what it is given leaves an OpenCode 2 without a server", %{
    tmp_dir: dir
  } do
    fake = install(dir, "2.4.5", "exec python3 -u #{sh(@script)} acp")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:plain]
    refute runtime().server
  end

  test "an OpenCode that says no release's version keeps the server it started with", %{
    tmp_dir: dir
  } do
    fake = install(dir, "0.0.0-dev")

    assert prompt("m1") == "completed"
    assert starts(fake) == [:server]
    assert runtime().server
  end

  test "an OpenCode 2 that takes over from a broken copy starts", %{tmp_dir: dir} do
    broken = Path.join(dir, "broken")
    script(Path.join(broken, "opencode"), "echo 'opencode: gone' >&2; exit 127")
    fake = fake(dir, "2.4.5")
    script(Path.join([fake, "bin", "opencode"]), program(fake))
    Env.put_system("PATH", Dispatcher.path([broken, Path.join(fake, "bin")]))
    ProviderCli.forget()
    on_exit(&ProviderCli.forget/0)
    settings(%{"enabled" => true})

    assert prompt("m1") == "completed"
    assert starts(fake) == [:server, :plain]
  end

  test "an OpenCode that cannot start at all says why", %{tmp_dir: dir} do
    fake = install(dir, "2.4.5", "echo started >> #{sh(Path.join(dir, "count"))}; exit 5")

    assert prompt("m1") == "failed"
    refute File.exists?(Path.join(fake, "log.jsonl"))
    # Asked for a server, then without one, and no more.
    assert File.read!(Path.join(dir, "count")) == "started\nstarted\n"
  end

  # --- what it goes on from ------------------------------------------------------

  test "a fork that OpenCode 2 refuses starts from the thread's history, and shows it", %{
    tmp_dir: dir
  } do
    fake = install(dir, "2.4.5")
    assert prompt("m1", "first") == "completed"

    configure(fake, %{"version" => "2.4.5", "forkError" => %{"code" => -32602, "message" => "no"}})

    fork = fork("m1")
    assert prompt("m2", "go on", fork) == "completed"

    assert [_] = received(fake, "session/fork")
    assert from_history?(fork, fake)
  end

  # The turn a version 1 ran is named, and those version 2 ran after it are not. Neither
  # version can cut between them: 2 copies a session whole, and 1, put back since, cuts at
  # a turn that is named.
  for version <- ["2.4.5", "1.18.0"] do
    test "a fork on #{version} before turns OpenCode never named starts from the thread's history",
         %{tmp_dir: dir} do
      fake = install(dir, "2.4.5")
      assert prompt("m1", "first") == "completed"
      name_turn("m1", "msg_1")
      assert prompt("m2", "second") == "completed"
      configure(fake, unquote(version))

      fork = fork("m1")
      assert prompt("m3", "go on", fork) == "completed"

      assert received(fake, "session/fork") == []
      assert from_history?(fork, fake)
      refute last_prompt(fake) =~ "User: second"
    end
  end

  # OpenCode 1 named every turn, so it could cut here; 2 would copy the turns after it too.
  test "a fork from an earlier turn of OpenCode 1 starts from the history on OpenCode 2", %{
    tmp_dir: dir
  } do
    fake = install(dir, "2.4.5")
    assert prompt("m1", "first") == "completed"
    assert prompt("m2", "second") == "completed"
    name_turn("m1", "msg_1")
    name_turn("m2", "msg_2")

    fork = fork("m1")
    assert prompt("m3", "go on", fork) == "completed"

    assert received(fake, "session/fork") == []
    assert from_history?(fork, fake)
    refute last_prompt(fake) =~ "User: second"
  end

  # OpenCode 2 forks a session in the folder it was started in, whichever it is told.
  test "a fork that works in another folder starts there, from the thread's history", %{
    tmp_dir: dir
  } do
    fake = install(dir, "2.4.5")
    assert prompt("m1", "first") == "completed"

    fork = fork("m1")
    moved = move(fork, dir)
    assert prompt("m2", "go on", fork) == "completed"

    assert received(fake, "session/fork") == []
    assert from_history?(fork, fake)
    assert %{"cwd" => ^moved} = fake |> received("session/new") |> List.last()
  end

  # OpenCode 2 goes on in the folder a session was started in, whichever it is told.
  test "a thread moved to another folder does not go on in the old one", %{tmp_dir: dir} do
    fake = install(dir, "2.4.5")
    assert prompt("m1", "first") == "completed"

    moved = move(@tid, dir)
    assert prompt("m2", "second") == "completed"
    assert received(fake, "session/resume") == []
    assert %{"cwd" => ^moved} = fake |> received("session/new") |> List.last()
    assert last_prompt(fake) =~ "User: first"
  end

  # --- the fake ------------------------------------------------------------------

  # An `opencode` the provider names, a script running `body`, saying `version`.
  defp install(dir, version, body \\ nil) do
    fake = fake(dir, version)
    bin = Path.join([fake, "bin", "opencode"])
    script(bin, if(body, do: "export FAKE_DIR=#{sh(fake)}\n#{body}", else: program(fake)))
    settings(%{"enabled" => true, "binaryPath" => bin})
    fake
  end

  defp fake(dir, version) do
    fake = Path.join(dir, "fake-opencode")
    File.mkdir_p!(fake)
    configure(fake, version)
    fake
  end

  defp configure(fake, version) when is_binary(version),
    do: configure(fake, %{"version" => version})

  defp configure(fake, config),
    do: File.write!(Path.join(fake, "config.json"), JSON.encode!(config))

  defp program(fake),
    do: "export FAKE_DIR=#{sh(fake)}\nexec python3 -u #{sh(@script)} \"$@\""

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  # The MC's own check of the program, which reads its version too, is held off (before the
  # settings change, whose watchers may begin it): a test that wants the program seen
  # before asks for it (`check/1`).
  defp settings(opencode) do
    HalC2.PersistentTerm.put({HalC2.Acp, "opencode", :loading}, true)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => opencode}},
        elem(HalC2.Settings.get(), 1)
      )
  end

  # How the fake was started each time, in order: asked for a server or not.
  defp starts(fake) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{"start" => %{"argv" => [_, "acp" | args]}} <- [JSON.decode!(line)] do
      case args do
        [] -> :plain
        ["--port", _, "--hostname", "127.0.0.1"] -> :server
      end
    end
  end

  # What the fake was asked by `method`, in order.
  defp received(fake, method) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{"recv" => %{"method" => ^method, "params" => params}} <- [JSON.decode!(line)],
        do: params
  end

  defp last_prompt(fake) do
    %{"prompt" => blocks} = fake |> received("session/prompt") |> List.last()
    Enum.map_join(blocks, "\n", &(&1["text"] || ""))
  end

  # What the provider check does: starts the program on its own, and reads its version.
  defp check(work),
    do: HalC2.Acp.with_agent("opencode", work, fn _conn, init -> init["agentInfo"]["version"] end)

  # --- the thread ----------------------------------------------------------------

  # Sends a message to `thread`, and returns how its run ended.
  defp prompt(id, text \\ "go", thread \\ @tid) do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => thread,
      "messageId" => id,
      "text" => text,
      "attachments" => [],
      "modelSelection" => @model,
      "dispatchMode" => %{"type" => "start_immediately"}
    })

    await(fn ->
      run = run_of(id, thread)
      if run["status"] in ~w(completed interrupted failed), do: run["status"]
    end)
  end

  defp run_of(id, thread \\ @tid),
    do: Enum.find(StreamState.list(stream(thread), "run"), &(&1["userMessageId"] == id))

  # Forks the thread at the run of message `id`.
  defp fork(id) do
    fork = "opencode-version-fork"
    :ok = HalC2.Streams.subscribe(fork, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "fork-1",
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => @tid,
        "targetThreadId" => fork,
        "sourcePoint" => %{"type" => "run", "runId" => run_of(id)["id"]}
      })

    fork
  end

  # Has `thread` work in another folder from now on, and returns it.
  defp move(thread, dir) do
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: moved)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "move-1",
        "threadId" => thread,
        "worktreePath" => moved
      })

    moved
  end

  # Whether the fork went on in a session of its own, handed the thread's history, which
  # its timeline shows.
  defp from_history?(fork, fake) do
    [transfer] = StreamState.list(stream(fork), "context-transfer")
    [handoff] = StreamState.list(stream(fork), "context-handoff")

    length(received(fake, "session/new")) == 2 and last_prompt(fake) =~ "User: first" and
      transfer["resolution"] == %{
        "strategy" => "portable_context",
        "contextHandoffId" => handoff["id"]
      }
  end

  # Records OpenCode's message `native` as the one the turn of message `id` began with.
  defp name_turn(id, native) do
    run = run_of(id)["id"]
    [attempt] = Enum.filter(StreamState.list(stream(), "run-attempt"), &(&1["runId"] == run))

    [turn] =
      Enum.filter(
        StreamState.list(stream(), "provider-turn"),
        &(&1["runAttemptId"] == attempt["id"])
      )

    ref = %{"driver" => "opencode", "nativeId" => native, "strength" => "strong"}

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [
        {"provider-turn", turn["id"], %{"s" => %{"nativeTurnRef" => ref}}}
      ])
  end

  # Ends the thread's program, as an idle one is, so the next message starts another.
  defp release do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    :ok = GenServer.call(pid, :release)
  end

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    :sys.get_state(pid)
  end

  defp stream(thread \\ @tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread))

  # What the thread's runtime is doing, for a turn that does not end.
  defp where do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         {:current_stacktrace, stack} <- Process.info(pid, :current_stacktrace),
         do: "\n" <> Exception.format_stacktrace(stack),
         else: (_ -> "its end")
  end

  # What `fun` returns once it returns something, waiting on the threads' own events.
  defp await(fun) do
    fun.() ||
      receive do
        {:hal_c2_stream, _, _} -> await(fun)
      after
        10_000 -> flunk("timed out, with the runtime at #{where()}")
      end
  end
end

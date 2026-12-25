defmodule HalC2.OpenCodeCarryTest do
  # OpenCode's own session carried between two machines (`HalC2.PortableSessions`), each
  # with an OpenCode 1 or 2 of its own (`fake_opencode_cli.py`) and a store of its own.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{PortableSessions, StreamState}
  alias HalC2.Test.{Env, FakeBwrap}

  @moduletag :tmp_dir
  @fake Path.expand("../support/fake_acp.py", __DIR__)
  @id "ses_4afffffffffeABCDEFGHIJKLMN"
  @messages for {role, text, n} <- [{"user", "first", 1}, {"assistant", "answer", 2}],
                do: %{
                  "info" => %{"id" => "msg_#{n}", "role" => role, "sessionID" => @id},
                  "parts" => [%{"type" => "text", "text" => text}]
                }

  @said_here %{
    "info" => %{"id" => "msg_3", "role" => "user", "sessionID" => @id},
    "parts" => [%{"type" => "text", "text" => "said here"}]
  }

  setup %{tmp_dir: dir} do
    before = Application.get_env(:hal_c2, :acp_commands)
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    scratch = System.get_env("HAL_C2_TMPDIR")
    System.put_env("HAL_C2_TMPDIR", Path.join(dir, "scratch"))

    on_exit(fn ->
      if before,
        do: Application.put_env(:hal_c2, :acp_commands, before),
        else: Application.delete_env(:hal_c2, :acp_commands)

      if home,
        do: Application.put_env(:hal_c2, :home, home),
        else: Application.delete_env(:hal_c2, :home)

      Application.delete_env(:hal_c2, :opencode_limit_ms)

      if scratch,
        do: System.put_env("HAL_C2_TMPDIR", scratch),
        else: System.delete_env("HAL_C2_TMPDIR")
    end)

    :ok
  end

  # A machine with an OpenCode of `version`. `fault:` breaks a command of it
  # (`FAKE_OPENCODE_FAULT`); `wrapper:` is a shell script that runs it as "$@".
  defp machine(dir, name, version, opts \\ []) do
    root = Path.join([dir, name, "shop"])
    store = Path.join([dir, name, "store"])
    File.mkdir_p!(root)
    File.mkdir_p!(store)

    env =
      ["FAKE_ACP_SESSIONS=#{store}", "FAKE_ACP_VERSION=#{version}"] ++
        if(opts[:fault], do: ["FAKE_OPENCODE_FAULT=#{opts[:fault]}"], else: [])

    wrapper = if opts[:wrapper], do: ["sh", "-c", opts[:wrapper], "sh"], else: []
    %{root: root, store: store, command: wrapper ++ ["env"] ++ env ++ ["python3", @fake]}
  end

  defp keep(machine, messages \\ @messages, root \\ nil) do
    File.write!(Path.join(machine.store, "#{@id}.json"), JSON.encode!(messages))
    File.write!(Path.join(machine.store, "#{@id}.dir"), root || machine.root)
    machine
  end

  # The session `machine` holds: `{messages, folder}`, or nil.
  defp held(machine) do
    with {:ok, text} <- File.read(Path.join(machine.store, "#{@id}.json")),
         do: {JSON.decode!(text), File.read!(Path.join(machine.store, "#{@id}.dir"))},
         else: (_ -> nil)
  end

  defp log(machine, name) do
    case File.read(Path.join(machine.store, name)) do
      {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: JSON.decode!(line)
      _ -> []
    end
  end

  defp commands(machine), do: for(%{"argv" => argv} <- log(machine, "commands.jsonl"), do: argv)

  defp use_opencode(machine),
    do: Application.put_env(:hal_c2, :acp_commands, %{"opencode" => machine.command})

  # What `machine` exports from the thread in its project, as the archive hands it to the
  # destination.
  defp export(machine) do
    use_opencode(machine)

    provider_thread = %{
      "id" => "pt",
      "appThreadId" => "t1",
      "driver" => "opencode",
      "nativeThreadRef" => %{"nativeId" => @id}
    }

    state = %{StreamState.new() | entities: %{"provider-thread" => %{"pt" => provider_thread}}}

    with %{"files" => files} = session <-
           PortableSessions.export(
             state,
             %{
               "id" => "t1",
               "projectId" => project_id(machine),
               "activeProviderThreadId" => "pt"
             },
             machine.root
           ) do
      files = for {name, {:data, data}} <- files, do: %{"fileName" => name, "data" => data}
      %{session | "files" => files}
    end
  end

  # As a thread import does, `bring/2` answers with what `PortableSessions.unplace/1`
  # needs if a later step fails, and `place/2` with what the import keeps.
  defp bring(session, machine) do
    use_opencode(machine)
    archive = %{"thread" => %{"machine" => "laptop"}}
    PortableSessions.place(session, machine.root, archive, project_id(machine))
  end

  # Each machine has one project, named after it.
  defp project_id(machine), do: machine.store |> Path.dirname() |> Path.basename()

  defp place(session, machine) do
    {placed, notes} = bring(session, machine)
    {placed && Map.delete(placed, "placed"), notes}
  end

  defp carry(from, to), do: from |> export() |> place(to)

  defp carried,
    do:
      {%{
         "providerThreadId" => "pt",
         "carriedSession" => %{
           "driver" => "opencode",
           "instanceId" => "opencode",
           "nativeId" => @id,
           "path" => nil,
           "from" => "laptop"
         }
       }, []}

  # Two moves bring `session` to one machine at once, `first` and `second` (its `fault:`
  # is "held" and what then breaks in the first): the second begins and ends while the
  # first is at its import. What each answers.
  defp overlap(session, first, second) do
    [at_import, go] = for name <- ["at-import", "go"], do: Path.join(first.store, name)
    {_, 0} = System.cmd("mkfifo", [at_import, go])
    move = Task.async(fn -> place(session, first) end)
    assert {"held\n", 0} = System.cmd("timeout", ["30", "cat", at_import])
    answer = place(session, second)
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo > "$1"), "sh", go])
    {Task.await(move, 60_000), answer}
  end

  # The conversation is left nowhere in the MC's scratch folder.
  defp assert_no_scratch(dir) do
    for path <- Path.wildcard(Path.join(dir, "scratch/**"), match_dot: true),
        do: refute(File.regular?(path), "left behind: #{path}")
  end

  test "OpenCode 2 to OpenCode 2: the session goes on in the destination's folder", %{
    tmp_dir: dir
  } do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    to = machine(dir, "desktop", "2.4.5")

    assert carry(from, to) == carried()
    assert held(to) == {@messages, to.root}
    assert held(from) == {@messages, from.root}
    assert [%{"directory" => directory, "cwd" => directory}] = log(to, "imports.jsonl")
    assert directory == to.root
    # Asked again once imported: what it said then is what is believed.
    assert List.last(commands(to)) == ["session", "export", @id]
    refute Enum.any?(commands(from) ++ commands(to), &("--sanitize" in &1))
    assert_no_scratch(dir)
  end

  test "OpenCode 1 to OpenCode 1: it is asked twice whether it has the session", %{
    tmp_dir: dir
  } do
    from = dir |> machine("laptop", "1.19.0") |> keep()
    to = machine(dir, "desktop", "1.19.0")

    assert carry(from, to) == carried()
    assert held(to) == {@messages, to.root}
    assert held(from) == {@messages, from.root}
    assert commands(from) == [["export", @id]]
    assert [["export", @id], ["db", _query, "--format", "json"], ["import", _file]] = commands(to)
    assert_no_scratch(dir)
  end

  for {here, there} <- [{"1.19.0", "2.4.5"}, {"2.4.5", "1.19.0"}] do
    test "OpenCode #{here} to #{there}, which cannot read it: the handoff, and nothing left",
         %{tmp_dir: dir} do
      from = dir |> machine("laptop", unquote(here)) |> keep()
      to = machine(dir, "desktop", unquote(there))

      session = export(from)
      assert %{"nativeId" => @id} = session
      assert place(session, to) == {nil, []}
      # It was offered, and refused.
      assert [_] = log(to, "imports.jsonl")
      assert held(to) == nil
      assert held(from) == {@messages, from.root}
      assert_no_scratch(dir)
    end
  end

  for version <- ["1.19.0", "2.4.5"] do
    describe "OpenCode #{version}" do
      @describetag version: version

      test "a session the destination already has is left as it is", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        elsewhere = Path.join(ctx.tmp_dir, "elsewhere")
        older = Enum.take(@messages, 1)
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> keep(older, elsewhere)

        session = export(from)
        assert %{"nativeId" => @id} = session
        assert place(session, to) == {nil, []}
        assert held(to) == {older, elsewhere}
        assert log(to, "imports.jsonl") == []
        assert_no_scratch(ctx.tmp_dir)
      end

      test "an import that stops part way leaves no half of the session", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version, fault: "half")

        assert carry(from, to) == {nil, []}
        assert [_] = log(to, "imports.jsonl")
        assert held(to) == nil
        assert_no_scratch(ctx.tmp_dir)
      end

      test "a destination that cannot say whether it has the session is given none", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        older = Enum.take(@messages, 1)
        to = ctx.tmp_dir |> machine("desktop", ctx.version, fault: "locked") |> keep(older)

        session = export(from)
        assert %{"nativeId" => @id} = session
        assert place(session, to) == {nil, []}
        assert held(to) == {older, to.root}
        assert log(to, "imports.jsonl") == []
      end

      # A thread moved back finds the older part of its conversation: every message the
      # machine has is then in the carried copy too, as if the import had put it there.
      for {what, own} <- [
            {"the messages that were carried", @messages},
            {"fewer messages than were carried", Enum.take(@messages, 1)},
            {"a message that was not carried", @messages ++ [@said_here]}
          ] do
        @tag own: own
        test "a machine that wrongly says it has no session keeps its own, with #{what}", ctx do
          from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
          elsewhere = Path.join(ctx.tmp_dir, "elsewhere")

          to =
            ctx.tmp_dir
            |> machine("desktop", ctx.version, fault: "forgets,half")
            |> keep(ctx.own, elsewhere)

          capture_log(fn -> assert carry(from, to) == {nil, []} end)
          assert held(to) == {ctx.own, elsewhere}
          assert_no_scratch(ctx.tmp_dir)
        end
      end

      test "an import that works never writes over a session the machine missed", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        elsewhere = Path.join(ctx.tmp_dir, "elsewhere")
        older = Enum.take(@messages, 1)

        to =
          ctx.tmp_dir
          |> machine("desktop", ctx.version, fault: "forgets")
          |> keep(older, elsewhere)

        assert carry(from, to) == {nil, []}
        assert held(to) == {older, elsewhere}
      end

      test "a long conversation is carried whole", ctx do
        long = put_in(@messages, [Access.at(0), "parts", Access.at(0), "text"], long_text())
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep(long)
        to = machine(ctx.tmp_dir, "desktop", ctx.version)

        assert carry(from, to) == carried()
        assert held(to) == {long, to.root}
      end

      test "a long session the destination already has is left as it is", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        long = put_in(@messages, [Access.at(0), "parts", Access.at(0), "text"], long_text())
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> keep(long)

        session = export(from)
        assert %{"nativeId" => @id} = session
        assert place(session, to) == {nil, []}
        assert held(to) == {long, to.root}
        assert log(to, "imports.jsonl") == []
      end

      test "a wrapper that warns on stderr changes nothing", ctx do
        warns = ~s(echo 'Session not found: a warning' >&2; exec "$@")
        from = ctx.tmp_dir |> machine("laptop", ctx.version, wrapper: warns) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version, wrapper: warns)

        assert carry(from, to) == carried()
        assert held(to) == {@messages, to.root}
      end

      test "the conversation is only ever in files its owner alone can read", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version)

        assert carry(from, to) == carried()
        assert [%{"file" => file, "mode" => 0o600}] = log(to, "imports.jsonl")
        assert String.starts_with?(file, Path.join(ctx.tmp_dir, "scratch") <> "/")

        for %{"out" => out} <- log(from, "commands.jsonl") ++ log(to, "commands.jsonl"),
            do: assert(out == 0o600)

        assert_no_scratch(ctx.tmp_dir)
      end

      test "a move killed during the import leaves no file of the conversation", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        ready = Path.join(ctx.tmp_dir, "ready")
        {_, 0} = System.cmd("mkfifo", [ready])

        hangs = """
        case "$*" in *" import "*) for f; do :; done; echo "$f" > #{ready}; exec sleep 60;; esac
        exec "$@"
        """

        to = machine(ctx.tmp_dir, "desktop", ctx.version, wrapper: hangs)
        session = export(from)
        test = self()

        mover =
          spawn(fn ->
            Process.put(:scratch_notify, test)
            place(session, to)
          end)

        # The import's file, once the import runs.
        assert {file, 0} = System.cmd("timeout", ["30", "cat", ready])
        file = String.trim(file)
        assert File.read!(file) =~ "first"

        Process.exit(mover, :kill)
        folder = Path.dirname(file)
        assert_receive {:scratch_removed, ^folder}, 5_000
        assert_no_scratch(ctx.tmp_dir)
      end

      # A later step of the thread's import failed (#1123).
      test "a session a failed thread import placed is taken back", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version)

        assert {%{"carriedSession" => %{"nativeId" => @id}} = placed, []} =
                 from |> export() |> bring(to)

        assert held(to) == {@messages, to.root}
        refute capture_log(fn -> assert PortableSessions.unplace(placed) == :ok end) =~ @id
        assert held(to) == nil
        assert held(from) == {@messages, from.root}
        assert_no_scratch(ctx.tmp_dir)
      end

      for {what, now} <- [
            {"gone on", @messages ++ [@said_here]},
            {"been rewound", Enum.take(@messages, 1)},
            {"been edited",
             put_in(@messages, [Access.at(1), "parts", Access.at(0), "text"], "edited")}
          ] do
        @tag now: now
        test "a session that has #{what} since the import is not taken back", ctx do
          from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
          to = machine(ctx.tmp_dir, "desktop", ctx.version)
          assert {placed, []} = from |> export() |> bring(to)
          keep(to, ctx.now)

          log = capture_log(fn -> assert PortableSessions.unplace(placed) == :ok end)
          assert log =~ "OpenCode session #{@id} may be left over"
          assert held(to) == {ctx.now, to.root}
          refute Enum.any?(commands(to), &("delete" in &1))
        end
      end

      # OpenCode deletes the sessions that came from one with it.
      test "a session another one came from since the import is not taken back", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version)
        assert {placed, []} = from |> export() |> bring(to)

        for {extension, text} <- [{"json", "[]"}, {"dir", to.root}, {"parent", @id}],
            do: File.write!(Path.join(to.store, "ses_child.#{extension}"), text)

        log = capture_log(fn -> assert PortableSessions.unplace(placed) == :ok end)
        assert log =~ "OpenCode session #{@id} may be left over"
        assert held(to) == {@messages, to.root}
        assert File.read!(Path.join(to.store, "ses_child.json")) == "[]"
      end

      for {what, breaks} <- [{"fails", "exit 1"}, {"hangs", "exec sleep 60"}] do
        @tag breaks: breaks
        test "a clean-up that #{what} is logged and holds nothing up", ctx do
          breaks = ~s(case "$*" in *" session delete "*\) #{ctx.breaks};; esac; exec "$@")
          from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
          to = machine(ctx.tmp_dir, "desktop", ctx.version, wrapper: breaks)
          assert {placed, []} = from |> export() |> bring(to)
          Application.put_env(:hal_c2, :opencode_limit_ms, 3_000)

          log =
            capture_log(fn ->
              {took, answer} = :timer.tc(fn -> PortableSessions.unplace(placed) end)
              assert answer == :ok
              assert took < 20_000_000
            end)

          assert log =~ "OpenCode session #{@id} may be left over"
          assert held(to) == {@messages, to.root}
        end
      end

      # Both asked for the session before either brought it (#4000).
      for {what, fault} <- [{"works", "held"}, {"stops part way", "held,half"}] do
        @tag fault: fault
        test "of two moves at once one brings the session, also when it #{what}", ctx do
          from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
          first = machine(ctx.tmp_dir, "desktop", ctx.version, fault: ctx.fault)
          second = %{first | root: Path.join([ctx.tmp_dir, "desktop", "other"])}
          File.mkdir_p!(second.root)

          answers = from |> export() |> overlap(first, second)

          # The second hands its conversation over instead of waiting.
          if ctx.fault == "held" do
            assert answers == {carried(), {nil, []}}
            assert held(first) == {@messages, first.root}
          else
            assert answers == {{nil, []}, {nil, []}}
            assert held(first) == nil
          end

          assert_no_scratch(ctx.tmp_dir)
        end
      end
    end
  end

  test "OpenCode 2 saying a session exists that does not is not taken for carrying it",
       %{tmp_dir: dir} do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    to = machine(dir, "desktop", "2.4.5", fault: "taken")

    assert carry(from, to) == {nil, []}
    assert [_] = log(to, "imports.jsonl")
    assert held(to) == nil
  end

  test "OpenCode 1 that cannot say for certain that it lacks the session is given none",
       %{tmp_dir: dir} do
    no_query = ~S|case "$*" in *" db "*) exit 1;; esac; exec "$@"|
    from = dir |> machine("laptop", "1.19.0") |> keep()
    older = Enum.take(@messages, 1)
    to = dir |> machine("desktop", "1.19.0", fault: "forgets", wrapper: no_query) |> keep(older)

    assert carry(from, to) == {nil, []}
    assert log(to, "imports.jsonl") == []
    assert held(to) == {older, to.root}
  end

  test "OpenCode 1 is never asked about an id that would change the question", %{tmp_dir: dir} do
    from = dir |> machine("laptop", "1.19.0") |> keep()
    to = machine(dir, "desktop", "1.19.0")
    id = "ses_x' OR 'a' = 'a"
    session = %{"files" => [file]} = export(from)
    data = String.replace(file["data"], @id, id)

    assert place(%{session | "nativeId" => id, "files" => [%{file | "data" => data}]}, to) ==
             {nil, []}

    assert commands(to) == [["export", id]]
  end

  test "an import OpenCode 1 stored without saying so is taken back", %{tmp_dir: dir} do
    from = dir |> machine("laptop", "1.19.0") |> keep()
    to = machine(dir, "desktop", "1.19.0", fault: "late")

    # Another test's leftovers can log meanwhile.
    refute capture_log(fn -> assert carry(from, to) == {nil, []} end) =~ @id
    assert held(to) == nil
  end

  test "a session OpenCode 2 may have had before is left, and logged as maybe left over",
       %{tmp_dir: dir} do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    to = machine(dir, "desktop", "2.4.5", fault: "late")

    log = capture_log(fn -> assert carry(from, to) == {nil, []} end)
    assert log =~ "may be left over"
    assert log =~ @id
    assert held(to) == {@messages, to.root}
  end

  for {version, fault} <- [{"1.19.0", "half"}, {"2.4.5", "short"}] do
    test "a failed import OpenCode #{version} does not take back is logged with its session",
         %{tmp_dir: dir} do
      keeps = ~S|case "$*" in *" session delete "*) exit 1;; esac; exec "$@"|
      from = dir |> machine("laptop", unquote(version)) |> keep()
      to = machine(dir, "desktop", unquote(version), fault: unquote(fault), wrapper: keeps)

      log = capture_log(fn -> assert carry(from, to) == {nil, []} end)
      assert log =~ "could not import session #{@id}"
      assert log =~ "may be left over"
      assert held(to) == {Enum.take(@messages, 1), to.root}
    end
  end

  # The machine has the session, says it does not, and another move is bringing it.
  test "a clean-up that another move of the session keeps waiting leaves it", %{tmp_dir: dir} do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    to = machine(dir, "desktop", "2.4.5")
    session = export(from)
    assert {placed, []} = bring(session, to)
    File.rm!(Path.join(to.store, "imports.jsonl"))
    first = machine(dir, "desktop", "2.4.5", fault: "forgets,held")
    [at_import, go] = for name <- ["at-import", "go"], do: Path.join(to.store, name)
    {_, 0} = System.cmd("mkfifo", [at_import, go])
    move = Task.async(fn -> place(session, first) end)
    assert {"held\n", 0} = System.cmd("timeout", ["30", "cat", at_import])
    Application.put_env(:hal_c2, :opencode_limit_ms, 3_000)

    log = capture_log(fn -> assert PortableSessions.unplace(placed) == :ok end)
    assert log =~ "OpenCode session #{@id} may be left over"
    assert held(to) == {@messages, to.root}
    Application.delete_env(:hal_c2, :opencode_limit_ms)
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo > "$1"), "sh", go])
    assert Task.await(move, 60_000) == {nil, []}
  end

  for {fault, what} <- [{"elsewhere", "put in another folder"}, {"short", "kept only part of"}] do
    test "a session OpenCode 2 #{what} is not carried, and is taken back", %{tmp_dir: dir} do
      from = dir |> machine("laptop", "2.4.5") |> keep()
      to = machine(dir, "desktop", "2.4.5", fault: unquote(fault))

      assert carry(from, to) == {nil, []}
      assert [_] = log(to, "imports.jsonl")
      assert held(to) == nil
    end
  end

  test "a project reached through a link is the folder OpenCode 2 names", %{tmp_dir: dir} do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    to = machine(dir, "desktop", "2.4.5")
    link = Path.join(dir, "link")
    File.ln_s!(to.root, link)

    assert carry(from, %{to | root: link}) == carried()
    assert held(to) == {@messages, to.root}
  end

  test "an OpenCode that is not there carries nothing", %{tmp_dir: dir} do
    from = dir |> machine("laptop", "2.4.5") |> keep()
    session = export(from)
    gone = %{machine(dir, "desktop", "2.4.5") | command: [Path.join(dir, "no-opencode")]}

    assert place(session, gone) == {nil, []}
    assert export(%{from | command: gone.command}) == nil
  end

  # hal-c2#3993: OpenCode runs in the project's folder, whose configuration it reads.
  describe "in a project" do
    setup %{tmp_dir: dir} do
      Env.put_app(:home, dir)
      start_supervised!(HalC2.Settings)
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Shell)
      :ok = HalC2.Shell.subscribe(self())
      :ok
    end

    for version <- ["1.19.0", "2.4.5"] do
      @tag version: version
      test "with a sandbox, OpenCode #{version} exports and imports contained", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep() |> logged()
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> logged()
        for machine <- [from, to], do: project(machine)
        FakeBwrap.sandbox(ctx.tmp_dir, ["laptop", "desktop"])

        assert carry(from, to) == carried()
        assert held(to) == {@messages, to.root}

        for machine <- [from, to] do
          assert [_ | _] = starts = FakeBwrap.starts(machine.log, machine.root)
          assert Enum.all?(starts, & &1.contained)
        end
      end

      @tag version: version
      test "with a sandbox that cannot be made, OpenCode #{version} is not started", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep() |> logged()
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> logged()
        for machine <- [from, to], do: project(machine)
        session = export(from)
        File.rm!(from.log)
        FakeBwrap.sandbox(ctx.tmp_dir, ["laptop", "desktop"])
        reason = FakeBwrap.missing()

        # The thread moves with the handoff, and the user reads why.
        assert {nil, [note]} = place(session, to)
        assert note =~ reason
        assert {:refused, note} = export(from)
        assert note =~ "could not be read on #{HalC2.ThreadArchive.label()}. #{reason}"
        assert FakeBwrap.starts(from.log, from.root) ++ FakeBwrap.starts(to.log, to.root) == []
      end

      @tag version: version
      test "an untrusted one's configuration is left out by OpenCode #{version}", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep() |> logged()
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> logged()
        project(from, %{"trusted" => true})
        project(to, %{"trusted" => false})

        assert carry(from, to) == carried()
        assert [_ | _] = starts = FakeBwrap.starts(from.log, from.root)
        assert Enum.all?(starts, & &1.project_config)
        assert [_ | _] = starts = FakeBwrap.starts(to.log, to.root)
        refute Enum.any?(starts, & &1.project_config)
      end

      # Import, check and clean-up are one placement: settings that change meanwhile are
      # the next one's.
      @tag version: version
      test "a placement OpenCode #{version} began contained ends contained", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        [ready, go] = for name <- ~w(ready go), do: Path.join(ctx.tmp_dir, name)
        {_, 0} = System.cmd("mkfifo", [ready, go])

        # The first command waits.
        waits =
          "mkdir #{ready}.once 2>/dev/null && { echo > #{ready}; cat #{go} > /dev/null; }; " <>
            ~S(exec "$@")

        to = ctx.tmp_dir |> machine("desktop", ctx.version, wrapper: waits) |> logged()
        project(from)
        project(to, %{"trusted" => false})
        session = export(from)
        FakeBwrap.sandbox(ctx.tmp_dir, "desktop")
        placement = Task.async(fn -> place(session, to) end)

        assert {_, 0} = System.cmd("timeout", ["30", "cat", ready])
        tier("desktop", "off")
        trust = %{"type" => "project.update", "projectId" => "desktop", "trusted" => true}
        {:ok, _} = HalC2.Projects.mutate(trust)
        assert {_, 0} = System.cmd("timeout", ["30", "sh", "-c", "echo > #{go}"])

        assert Task.await(placement, 60_000) == carried()
        assert [_, _, _ | _] = starts = FakeBwrap.starts(to.log, to.root)
        assert Enum.all?(starts, & &1.contained)
        refute Enum.any?(starts, & &1.project_config)
      end

      # The microVM shows only what the plan of its mounts names, and the scratch folder is
      # outside the home folder on many machines.
      @tag version: version
      test "in a microVM, OpenCode #{version} is shown the session it imports", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version)
        for machine <- [from, to], do: project(machine)
        session = export(from)
        launches = microvm(ctx.tmp_dir, "desktop")

        assert place(session, to) == carried()
        assert held(to) == {@messages, to.root}
        assert [%{"file" => file}] = log(to, "imports.jsonl")

        for %{"argv" => argv, "mounts" => mounts} <- launches.() do
          mounted =
            for %{"guest" => path} = mount <- mounts,
                String.starts_with?(path, System.get_env("HAL_C2_TMPDIR")),
                do: mount

          if List.last(argv) == file,
            do: assert([%{"guest" => ^file, "mode" => "ro", "kind" => "file"}] = mounted),
            else: assert(mounted == [])
        end
      end

      @tag version: version
      test "a microVM that will not start for the import of OpenCode #{version} is told of",
           ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        # The image goes once OpenCode said it lacks the session.
        last = if ctx.version == "2.4.5", do: "session export", else: "db"

        gone =
          ~s(case "$*" in *" #{last} "*\) rm -f #{ctx.tmp_dir}/image/vmlinux;; esac; exec "$@")

        to = machine(ctx.tmp_dir, "desktop", ctx.version, wrapper: gone)
        for machine <- [from, to], do: project(machine)
        session = export(from)
        microvm(ctx.tmp_dir, "desktop")

        refute capture_log(fn ->
                 assert {nil, [note]} = place(session, to)
                 assert note =~ "has no vmlinux"
               end) =~ "left over"

        assert log(to, "imports.jsonl") == []
        refute Enum.any?(commands(to), &("delete" in &1))
        assert held(to) == nil
      end

      # A later step of the thread's import failed: what brought the session takes it back,
      # whatever the settings say by then.
      @tag version: version
      test "what OpenCode #{version} imported contained is taken back contained", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = ctx.tmp_dir |> machine("desktop", ctx.version) |> logged()
        project(from)
        project(to, %{"trusted" => false})
        session = export(from)
        FakeBwrap.sandbox(ctx.tmp_dir, "desktop")
        assert {placed, []} = bring(session, to)
        assert held(to) == {@messages, to.root}
        File.rm!(to.log)
        tier("desktop", "off")
        trust = %{"type" => "project.update", "projectId" => "desktop", "trusted" => true}
        {:ok, _} = HalC2.Projects.mutate(trust)

        assert PortableSessions.unplace(placed) == :ok
        assert held(to) == nil
        starts = FakeBwrap.starts(to.log, to.root)
        assert List.last(starts).command =~ "session delete #{@id}"
        assert Enum.all?(starts, & &1.contained)
        refute Enum.any?(starts, & &1.project_config)
      end

      @tag version: version
      test "a microVM that will not start leaves the session OpenCode #{version} has", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        to = machine(ctx.tmp_dir, "desktop", ctx.version)
        for machine <- [from, to], do: project(machine)
        session = export(from)
        microvm(ctx.tmp_dir, "desktop")
        assert {placed, []} = bring(session, to)
        File.rm!(Path.join(ctx.tmp_dir, "image/vmlinux"))
        asked = commands(to)

        log = capture_log(fn -> assert PortableSessions.unplace(placed) == :ok end)
        assert log =~ ~r/session #{@id} was not taken back\. .*has no vmlinux/
        assert log =~ "session #{@id} may be left over"
        assert commands(to) == asked
        assert held(to) == {@messages, to.root}
      end

      # The import failed, which is not the sandbox's doing.
      @tag version: version
      test "a failed import OpenCode #{version} cannot be started to take back is logged", ctx do
        from = ctx.tmp_dir |> machine("laptop", ctx.version) |> keep()
        gone = ~s(case "$*" in *" import "*\) rm #{ctx.tmp_dir}/image/vmlinux;; esac; exec "$@")
        fault = if ctx.version == "2.4.5", do: "short", else: "half"
        to = machine(ctx.tmp_dir, "desktop", ctx.version, wrapper: gone, fault: fault)
        for machine <- [from, to], do: project(machine)
        session = export(from)
        microvm(ctx.tmp_dir, "desktop")

        log = capture_log(fn -> assert place(session, to) == {nil, []} end)
        assert log =~ ~r/session #{@id} was not taken back\. .*has no vmlinux/
        assert log =~ "may be left over"
        assert held(to) == {Enum.take(@messages, 1), to.root}
      end
    end
  end

  defp tier(project, tier) do
    {settings, version} = HalC2.Settings.get()
    overrides = %{project => %{"agentSandbox" => tier}}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)
  end

  # Runs `project`'s agents in a microVM, on a machine whose launcher contains nothing, and
  # whose home folder does not hold the scratch folder. Returns a function that reads the
  # launches: the `argv` and `mounts` each asked for.
  defp microvm(dir, project) do
    FakeBwrap.sandbox(dir, project)
    tier(project, "microvm")
    [home, image, kvm, log] = for name <- ~w(user image kvm launches), do: Path.join(dir, name)
    for made <- [home, image], do: File.mkdir_p!(made)
    File.write!(kvm, "")

    script = Path.join(dir, "launch.py")

    File.write!(script, """
    import json, os, sys
    request = json.load(open(sys.argv[1]))
    argv = request["argv"][request["argv"].index("agent-start") + 1:]
    with open(#{inspect(log)}, "a") as log:
        log.write(json.dumps({"argv": argv, "mounts": request["mounts"]}) + "\\n")
    os.chdir(request["cwd"])
    os.execvpe(argv[0], argv, {**os.environ, **request["env"]})
    """)

    # A python3 that is a version manager's needs the real home folder.
    launcher = "#!/bin/sh\nHOME='#{System.get_env("HOME")}' exec python3 '#{script}' \"$@\"\n"

    for name <- ~w(cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz) do
      path = Path.join(image, name)
      File.write!(path, if(name == "hal-c2-agent-microvm", do: launcher, else: ""))
      File.chmod!(path, 0o755)
    end

    # Outside the checkout too, which a sandbox shows.
    [run, scratch] =
      for name <- ~w(v s),
          do: Path.join(System.tmp_dir!(), "#{name}#{System.unique_integer([:positive])}")

    on_exit(fn -> for made <- [run, scratch], do: File.rm_rf!(made) end)
    Env.put_system("HAL_C2_TMPDIR", scratch)
    Env.put_app(:agent_microvm, image_dir: image, kvm: kvm, run_dir: run)
    Env.put_app(:system_architecture, "x86_64-pc-linux-gnu")
    Env.put_system("HOME", home)
    for name <- ~w(CONFIG DATA CACHE STATE), do: Env.delete_system("XDG_#{name}_HOME")

    fn -> for line <- File.stream!(log), do: JSON.decode!(line) end
  end

  defp logged(machine) do
    log = Path.join(machine.store, "starts")
    Map.merge(machine, %{command: FakeBwrap.logged(machine.command, log), log: log})
  end

  # `machine`'s folder as its project.
  defp project(machine, more \\ %{}) do
    id = project_id(machine)
    project = %{"type" => "project.create", "projectId" => id, "workspaceRoot" => machine.root}
    {:ok, _} = HalC2.Projects.mutate(project)
    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()

    if more != %{},
      do:
        {:ok, _} =
          HalC2.Projects.mutate(Map.merge(%{"type" => "project.update", "projectId" => id}, more))
  end

  defp long_text, do: String.duplicate("a long answer, ", 60_000) <> "to the end"
end

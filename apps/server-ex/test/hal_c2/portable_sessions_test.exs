defmodule HalC2.PortableSessionsTest do
  # Places carried sessions where each provider looks for them; every home is a temp dir.
  use ExUnit.Case, async: false

  alias HalC2.PortableSessions

  @moduletag :tmp_dir
  @variables ~w(CLAUDE_CONFIG_DIR CODEX_HOME PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR)

  setup %{tmp_dir: dir} do
    previous = for name <- @variables, do: {name, System.get_env(name)}
    System.put_env("CLAUDE_CONFIG_DIR", Path.join(dir, "claude"))
    System.put_env("CODEX_HOME", Path.join(dir, "codex"))
    System.put_env("PI_CODING_AGENT_DIR", Path.join(dir, "pi"))
    System.delete_env("PI_CODING_AGENT_SESSION_DIR")

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    %{from: "/home/a/code/shop", to: Path.join(dir, "src/shop")}
  end

  defp session(driver, native, files, from) do
    %{
      "driver" => driver,
      "providerThreadId" => "provider-thread:#{driver}:t1",
      "nativeId" => native,
      "cwd" => from,
      "files" => for({name, lines} <- files, do: %{"fileName" => name, "data" => jsonl(lines)})
    }
  end

  defp jsonl(lines), do: Enum.map_join(lines, "\n", &JSON.encode!/1) <> "\n"

  defp read(path),
    do: for(l <- String.split(File.read!(path), "\n", trim: true), do: JSON.decode!(l))

  test "a Codex rollout keeps its date folder and moves the session's and each turn's cwd",
       %{tmp_dir: dir, from: from, to: to} do
    name = "sessions/2026/09/26/rollout-2026-09-26T10-00-00-abc.jsonl"

    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => "abc", "cwd" => from}},
      %{"type" => "turn_context", "payload" => %{"cwd" => from <> "/web"}},
      %{"type" => "response_item", "payload" => %{"text" => from}}
    ]

    assert {%{"carriedSession" => carried}, []} =
             PortableSessions.place(
               session("codex", "abc", [{name, lines}], from),
               to,
               %{"thread" => %{"machine" => "laptop"}},
               "shop"
             )

    path = Path.join([dir, "codex", name])

    assert carried == %{
             "from" => "laptop",
             "driver" => "codex",
             "instanceId" => "codex",
             "nativeId" => "abc",
             "path" => path
           }

    assert [%{"payload" => %{"cwd" => ^to}}, %{"payload" => %{"cwd" => web}}, untouched] =
             read(path)

    assert web == to <> "/web"
    assert untouched == List.last(lines)
  end

  test "a session file that is on this machine's disk is placed as one held in memory is",
       %{tmp_dir: dir, from: from, to: to} do
    name = "sessions/2026/09/26/rollout-2026-09-26T10-00-00-abc.jsonl"

    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => "abc", "cwd" => from}},
      %{"type" => "response_item", "payload" => %{"text" => from}}
    ]

    in_memory = session("codex", "abc", [{name, lines}], from)
    PortableSessions.place(in_memory, to, %{"thread" => %{"machine" => "laptop"}}, "shop")
    placed = Path.join([dir, "codex", name])
    expected = File.read!(placed)
    File.rm!(placed)

    # As it arrives in a move: no newline after its last line.
    arrived = Path.join(dir, "arrived")
    File.write!(arrived, String.trim_trailing(jsonl(lines)))
    on_disk = %{in_memory | "files" => [%{"fileName" => name, "path" => arrived}]}
    PortableSessions.place(on_disk, to, %{"thread" => %{"machine" => "laptop"}}, "shop")

    assert File.read!(placed) == String.trim_trailing(expected)
    assert [%{"payload" => %{"cwd" => ^to}}, untouched] = read(placed)
    assert untouched == List.last(lines)
  end

  test "a Claude transcript goes under the destination's project folder with its sub-agents",
       %{tmp_dir: dir, from: from, to: to} do
    files = [
      {"s1.jsonl", [%{"sessionId" => "s1", "cwd" => from}, %{"type" => "summary"}]},
      {"s1/subagents/agent-1.jsonl", [%{"cwd" => from <> "/lib"}]}
    ]

    assert {%{"carriedSession" => %{"path" => path}}, []} =
             PortableSessions.place(session("claudeAgent", "s1", files, from), to, %{}, "shop")

    folder = Path.join([dir, "claude", "projects", String.replace(to, ~r/[^A-Za-z0-9]/, "-")])
    assert path == Path.join(folder, "s1.jsonl")
    assert [%{"cwd" => ^to}, %{"type" => "summary"}] = read(path)
    assert [%{"cwd" => lib}] = read(Path.join(folder, "s1/subagents/agent-1.jsonl"))
    assert lib == to <> "/lib"
  end

  # #1363 review: the lookup took neither, and a stale transcript where it did look hid
  # the lost one Claude itself would open.
  describe "a Claude transcript is found" do
    setup %{tmp_dir: dir} do
      previous = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :home, previous),
          else: Application.delete_env(:hal_c2, :home)
      end)

      start_supervised!(HalC2.Settings)
      :ok
    end

    test "in the instance's own home", %{tmp_dir: dir, to: cwd} do
      home = Path.join(dir, "claude-work")
      {_, version} = HalC2.Settings.get()

      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "claudeAgent" => %{"driver" => "claudeAgent", "config" => %{"homePath" => home}}
            }
          },
          version
        )

      stale = transcript(Path.join(dir, "claude"), cwd)
      own = transcript(home, cwd)

      assert PortableSessions.claude_transcript("claudeAgent", "s1", cwd) == own
      assert own != stale
    end

    test "in a relative config dir, from Claude's folder",
         %{tmp_dir: dir, to: cwd} do
      System.put_env("CLAUDE_CONFIG_DIR", "claude-here")
      transcript(Path.join(dir, "claude"), cwd)
      own = transcript(Path.join(cwd, "claude-here"), cwd)

      assert PortableSessions.claude_transcript("claudeAgent", "s1", cwd) == own
    end

    defp transcript(home, cwd) do
      path = Path.join([home, "projects", PortableSessions.claude_folder(cwd), "s1.jsonl"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, jsonl([%{"type" => "user", "sessionId" => "s1"}]))
      path
    end
  end

  # #3087: Claude names a session's folder after its working directory with links followed.
  describe "a project reached through a symlink" do
    setup do
      # Short: `tmp_dir` would make the folder names longer than a file name may be.
      root = Path.join(System.tmp_dir!(), "ps-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "real/shop"))
      File.ln_s!(Path.join(root, "real"), Path.join(root, "link"))
      on_exit(fn -> File.rm_rf!(root) end)
      # The temporary directory may itself be behind a link.
      {real, 0} = System.cmd("pwd", ["-P"], cd: Path.join(root, "real/shop"))
      %{link: Path.join(root, "link/shop"), real: String.trim_trailing(real)}
    end

    test "names the folder Claude writes to", %{link: link, real: real} do
      assert PortableSessions.claude_folder(link) == dashed(real)
    end

    test "resumes the session Claude wrote, not one under the link's name",
         %{tmp_dir: dir, link: link, real: real} do
      _stale = write(dir, dashed(link), [%{"type" => "user"}])
      own = write(dir, dashed(real), [%{"type" => "user"}])

      assert PortableSessions.claude_transcript("claudeAgent", "s1", link) == own
    end

    test "still resumes a session kept under the link's name",
         %{tmp_dir: dir, link: link} do
      own = write(dir, dashed(link), [%{"type" => "user"}])

      assert PortableSessions.claude_transcript("claudeAgent", "s1", link) == own
    end

    test "gets a moved session where Claude looks for it",
         %{tmp_dir: dir, from: from, link: link, real: real} do
      files = [{"s1.jsonl", [%{"cwd" => from <> "/lib"}]}]

      assert {%{"carriedSession" => %{"path" => path}}, []} =
               PortableSessions.place(
                 session("claudeAgent", "s1", files, from),
                 link,
                 %{},
                 "shop"
               )

      assert path == Path.join([dir, "claude", "projects", dashed(real), "s1.jsonl"])
      assert read(path) == [%{"cwd" => real <> "/lib"}]
    end

    test "sends a session away with both spellings of its folder rewritten",
         %{tmp_dir: dir, link: link, real: real} do
      # Claude records the real path; a copy carried here earlier can hold the link's.
      write(dir, dashed(real), [%{"cwd" => real <> "/lib"}, %{"cwd" => link}])

      provider_thread = %{
        "id" => "pt1",
        "driver" => "claudeAgent",
        "nativeThreadRef" => %{"nativeId" => "s1"}
      }

      state = %HalC2.StreamState{entities: %{"provider-thread" => %{"pt1" => provider_thread}}}
      thread = %{"id" => "t1", "activeProviderThreadId" => "pt1"}

      exported = PortableSessions.export(state, thread, link)

      files =
        for {name, path} <- exported["files"],
            do: %{"fileName" => name, "data" => File.read!(path)}

      to = Path.join(Path.dirname(real), "elsewhere")

      assert {%{"carriedSession" => %{"path" => placed}}, []} =
               PortableSessions.place(%{exported | "files" => files}, to, %{}, "shop")

      assert read(placed) == [%{"cwd" => to <> "/lib"}, %{"cwd" => to}]
    end

    test "moves a Pi session into the folder and directory Pi itself would use",
         %{tmp_dir: dir, link: link, real: real} do
      # Pi recorded the source's real path; the project there is spelled another way.
      name = "2026-09-26T10-00-00-000Z_p1.jsonl"
      lines = [%{"type" => "session", "id" => "p1", "cwd" => "/real/src"}]

      moved =
        "pi"
        |> session("p1", [{name, lines}], "/link/src")
        |> Map.put("realCwd", "/real/src")

      assert {%{"carriedSession" => %{"path" => path}}, []} =
               PortableSessions.place(moved, link, %{}, "shop")

      folder = "--" <> (real |> String.trim_leading("/") |> String.replace("/", "-")) <> "--"
      assert path == Path.join([dir, "pi", "sessions", folder, name])
      assert [%{"cwd" => ^real}] = read(path)
    end

    defp dashed(path), do: String.replace(path, ~r/[^A-Za-z0-9]/, "-")

    defp write(dir, folder, lines) do
      path = Path.join([dir, "claude", "projects", folder, "s1.jsonl"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, jsonl(lines))
      path
    end
  end

  # Claude dashes each character of the composed (NFC) path, not each byte of it.
  test "a folder name has one dash for each non-ASCII UTF-16 unit" do
    assert PortableSessions.claude_folder("/x/caf\u00E9") == "-x-caf-"
    assert PortableSessions.claude_folder("/x/cafe\u0301") == "-x-caf-"
    assert PortableSessions.claude_folder("/x/\u{1F600}") == "-x---"
  end

  test "a Pi session's header moves, and Pi finds the copy by its path",
       %{tmp_dir: dir, from: from, to: to} do
    name = "2026-09-26T10-00-00-000Z_p1.jsonl"
    lines = [%{"type" => "session", "id" => "p1", "cwd" => from}, %{"type" => "message"}]

    assert {%{"carriedSession" => %{"nativeId" => path, "path" => path}}, []} =
             PortableSessions.place(session("pi", "p1", [{name, lines}], from), to, %{}, "shop")

    folder = "--" <> (to |> String.trim_leading("/") |> String.replace("/", "-")) <> "--"
    assert path == Path.join([dir, "pi", "sessions", folder, name])
    assert [%{"cwd" => ^to}, %{"type" => "message"}] = read(path)
  end

  test "a copy the machine already has is kept, and names outside the home are skipped",
       %{tmp_dir: dir, from: from, to: to} do
    name = "sessions/2026/09/26/rollout-x-abc.jsonl"
    path = Path.join([dir, "codex", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "kept\n")

    files = [
      {name, [%{"type" => "session_meta", "payload" => %{"cwd" => from}}]},
      {"../out.jsonl", [%{}]}
    ]

    assert {%{"carriedSession" => _}, []} =
             PortableSessions.place(session("codex", "abc", files, from), to, %{}, "shop")

    assert File.read!(path) == "kept\n"
    refute File.exists?(Path.join(dir, "out.jsonl"))
  end

  # #4194: Codex compresses an old rollout beside it and then removes the plain one.
  describe "a Codex rollout" do
    @rollout "rollout-2026-09-26T10-00-00-abc.jsonl"

    for folder <- ["sessions/2026/09/26", "archived_sessions"], packed <- [false, true] do
      test "in #{folder} is found#{if packed, do: " compressed"}", %{tmp_dir: dir, from: from} do
        path = rollout(dir, unquote(folder), "own\n")
        if unquote(packed), do: compress(path)
        source = if unquote(packed), do: {:compressed, path <> ".zst"}, else: path

        assert %{"nativeId" => "abc", "files" => files} = export(native("abc"), from)
        assert files == [{"sessions/2026/09/26/" <> @rollout, source}]
      end
    end

    test "is the plain one while both are there, wherever each is", %{tmp_dir: dir, from: from} do
      plain = rollout(dir, "archived_sessions", "own\n")
      packed = rollout(dir, "sessions/2026/09/26", "half written")
      File.rename!(packed, packed <> ".zst")
      assert %{"files" => [{_name, ^plain}]} = export(native("abc"), from)
    end

    test "carried here and compressed before it ran is found again",
         %{tmp_dir: dir, from: from} do
      path = rollout(dir, "sessions/2026/09/26", "own\n")
      carried = %{"carriedSession" => %{"nativeId" => "abc", "path" => path}}
      assert %{"files" => [{_name, ^path}]} = export(carried, from)

      compress(path)
      packed = path <> ".zst"
      assert %{"files" => [{_name, {:compressed, ^packed}}]} = export(carried, from)
    end

    # Its first file alone would bring back the turns the user took out.
    test "that was rewound stays behind, saying so", %{tmp_dir: dir, from: from} do
      rollout(dir, "sessions/2026/09/26", "own\n")

      rewound =
        Path.join([dir, "codex", "sessions/2026/09/27/rollout-2026-09-27T10-00-00-abc_def.jsonl"])

      File.mkdir_p!(Path.dirname(rewound))
      File.write!(rewound, "own\n")

      assert {:refused, "Codex's session was rewound on " <> _} = export(native("abc"), from)
      compress(rewound)
      assert {:refused, _note} = export(native("abc"), from)
    end

    test "the machine has compressed is its own copy, with none put beside it",
         %{tmp_dir: dir, from: from, to: to} do
      path = rollout(dir, "sessions/2026/09/26", "own\n")
      compress(path)
      own = File.read!(path <> ".zst")
      files = [{"sessions/2026/09/26/" <> @rollout, [%{"type" => "session_meta"}]}]

      assert {%{"carriedSession" => %{"path" => ^path}, "placed" => placed}, []} =
               PortableSessions.place(session("codex", "abc", files, from), to, %{}, "shop")

      assert placed == %{"files" => [], "dirs" => []}
      refute File.exists?(path)
      assert File.read!(path <> ".zst") == own
    end

    defp rollout(dir, folder, text) do
      path = Path.join([dir, "codex", folder, @rollout])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      path
    end

    defp compress(path) do
      File.write!(path <> ".zst", :zstd.compress(File.read!(path)))
      File.rm!(path)
    end

    defp native(id), do: %{"nativeThreadRef" => %{"nativeId" => id}}

    defp export(fields, cwd) do
      provider_thread = Map.merge(%{"id" => "pt1", "driver" => "codex"}, fields)
      state = %HalC2.StreamState{entities: %{"provider-thread" => %{"pt1" => provider_thread}}}
      PortableSessions.export(state, %{"id" => "t1", "activeProviderThreadId" => "pt1"}, cwd)
    end
  end

  test "a provider that cannot carry its session places nothing", %{to: to} do
    assert {nil, []} =
             PortableSessions.place(%{"driver" => "cursor", "files" => []}, to, %{}, "shop")

    assert {nil, []} = PortableSessions.place(nil, to, %{}, "shop")
  end

  test "taking a placed session back removes only the files and folders it made",
       %{tmp_dir: dir, from: from, to: to} do
    folder = Path.join([dir, "claude", "projects", String.replace(to, ~r/[^A-Za-z0-9]/, "-")])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "s1.jsonl"), "mine\n")

    files = [
      {"s1.jsonl", [%{"sessionId" => "s1", "cwd" => from}]},
      {"s1/subagents/agent-1.jsonl", [%{"cwd" => from}]}
    ]

    {placed, []} =
      PortableSessions.place(session("claudeAgent", "s1", files, from), to, %{}, "shop")

    assert File.exists?(Path.join(folder, "s1/subagents/agent-1.jsonl"))

    PortableSessions.unplace(placed)
    assert File.ls!(folder) == ["s1.jsonl"]
    assert File.read!(Path.join(folder, "s1.jsonl")) == "mine\n"
  end

  # The names the session a Codex thread runs on is carried by.
  defp carried_names(cwd) do
    native = %{
      "id" => "native",
      "driver" => "codex",
      "appThreadId" => "t1",
      "nativeThreadRef" => %{"nativeId" => "abc"}
    }

    state =
      HalC2.StreamState.with_changes(HalC2.StreamState.new(), [
        {"provider-thread", "native", %{"s" => native}}
      ])

    session = PortableSessions.export(state, %{"activeProviderThreadId" => "native"}, cwd)
    for {name, _path} <- session["files"], do: name
  end

  # Codex keeps the sessions it archived in one folder, and resumes none from there.
  test "a rollout Codex archived is carried as one in use", %{tmp_dir: dir, from: from} do
    name = "rollout-2026-09-26T10-00-00-abc.jsonl"
    archived = Path.join([dir, "codex/archived_sessions", name])
    File.mkdir_p!(Path.dirname(archived))
    line = %{"type" => "session_meta", "payload" => %{"id" => "abc", "cwd" => from}}
    File.write!(archived, jsonl([line]))

    assert carried_names(from) == ["sessions/2026/09/26/" <> name]
    assert read(archived) == [line]

    # The one in use, where there are both.
    used = Path.join([dir, "codex/sessions/2026/09/27", name])
    File.mkdir_p!(Path.dirname(used))
    File.write!(used, jsonl([line]))
    assert carried_names(from) == ["sessions/2026/09/27/" <> name]
  end
end

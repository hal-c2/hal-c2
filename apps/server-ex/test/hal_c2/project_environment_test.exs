defmodule HalC2.ProjectEnvironmentTest do
  use ExUnit.Case, async: false

  alias HalC2.ProjectEnvironment

  # Checkouts are made under TMPDIR, so a fixture's mise or direnv config sits under
  # no repository's own. A TMPDIR under the home directory still finds the user's
  # `~/.config/mise/config.toml`, so neither real manager ever runs: each starts as a
  # stand-in that loads nothing, and a test's `fake/5` replaces it.
  setup do
    dir = Path.join(System.tmp_dir!(), "project-env-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    fake(dir, "mise", "{}")
    fake(dir, "direnv", "{}")

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.delete_env(:hal_c2, :project_environment_commands)
      Application.delete_env(:hal_c2, :project_environment_timeout_ms)
    end)

    %{dir: dir}
  end

  defp checkout(dir, files) do
    root = Path.join(dir, "checkout")

    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, name)))
      File.write!(Path.join(root, name), text)
    end

    File.mkdir_p!(root)
    root
  end

  defp mise_config_above?(dir) do
    files = ~w(mise.toml mise.local.toml .mise.toml .mise.local.toml .config/mise.toml
               .config/mise/config.toml mise/config.toml .mise/config.toml .tool-versions)

    dir
    |> Path.expand()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while(false, fn here, _ ->
      cond do
        Enum.any?(files, &File.regular?(Path.join(here, &1))) -> {:halt, true}
        Path.dirname(here) == here -> {:halt, false}
        true -> {:cont, false}
      end
    end)
  end

  # A stand-in for a manager: a script that prints `out` to stdout, `err` to stderr
  # and exits `status`.
  defp fake(dir, name, out, err \\ "", status \\ 0) do
    path = Path.join(dir, "fake-#{name}")

    File.write!(path, """
    #!/bin/sh
    printf '%s' '#{out}'
    printf '%s' '#{err}' >&2
    exit #{status}
    """)

    File.chmod!(path, 0o755)
    commands = Application.get_env(:hal_c2, :project_environment_commands, %{})
    Application.put_env(:hal_c2, :project_environment_commands, Map.put(commands, name, path))
  end

  describe "off" do
    test "loads nothing unless the project chose a source", %{dir: dir} do
      root = checkout(dir, %{".env" => "SOME_URL=https://example.test\n", "mise.toml" => ""})

      for settings <- [%{}, %{"projectEnvironment" => "off"}, %{"projectEnvironment" => "later"}] do
        assert ProjectEnvironment.load(settings, root) == {[], []}
      end
    end
  end

  describe "dotenv" do
    test "reads the chosen file relative to the working directory", %{dir: dir} do
      root = checkout(dir, %{".env.dev" => "SOME_URL=https://example.test/mcp\n"})

      assert ProjectEnvironment.load(
               %{"projectEnvironment" => "dotenv", "projectEnvironmentFile" => ".env.dev"},
               root
             ) == {[{"SOME_URL", "https://example.test/mcp"}], []}
    end

    test "defaults to .env", %{dir: dir} do
      root = checkout(dir, %{".env" => "A=1\n"})

      assert ProjectEnvironment.load(%{"projectEnvironment" => "dotenv"}, root) ==
               {[{"A", "1"}], []}
    end

    test "a symlink out of the checkout is not followed", %{dir: dir} do
      outside = Path.join(dir, "outside.env")
      File.write!(outside, "LEAKED=1\n")
      root = checkout(dir, %{})
      File.ln_s!(outside, Path.join(root, ".env"))

      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "dotenv"}, root)
      assert warning =~ "resolves outside the checkout"
    end

    test "a missing file is a warning, not an error", %{dir: dir} do
      root = checkout(dir, %{})
      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "dotenv"}, root)
      assert warning =~ ".env was not found"
    end

    test "parses the forms a dotenv file takes" do
      text = """
      # a comment
      export EXPORTED=yes
      PLAIN = spaced value  # trailing comment
      HASH=a#b
      SINGLE='literal $HOME \\n'
      DOUBLE="tab\\there \\"quoted\\""
      MULTI="first
      second"
      EMPTY=
      DUP=old
      DUP=new
      not a variable
      CRLF=yes\r
      """

      assert ProjectEnvironment.parse_dotenv(text) ==
               {[
                  {"EXPORTED", "yes"},
                  {"PLAIN", "spaced value"},
                  {"HASH", "a#b"},
                  {"SINGLE", "literal $HOME \\n"},
                  {"DOUBLE", "tab\there \"quoted\""},
                  {"MULTI", "first\nsecond"},
                  {"EMPTY", ""},
                  {"DUP", "new"},
                  {"CRLF", "yes"}
                ], [12]}
    end

    test "loads the variables around a bad line and names only its number", %{dir: dir} do
      root = checkout(dir, %{".env" => "A=1\nsecret-looking garbage\nB=2\n"})

      assert {[{"A", "1"}, {"B", "2"}], [warning]} =
               ProjectEnvironment.load(%{"projectEnvironment" => "dotenv"}, root)

      assert warning =~ "line 2"
      refute warning =~ "garbage"
    end
  end

  # #2367: a turn's start loads once for the provider's variables and its connectors.
  describe "once" do
    defp counting_mise(dir, out) do
      count = Path.join(dir, "mise-runs")
      path = Path.join(dir, "fake-mise")
      File.write!(path, "#!/bin/sh\necho run >> '#{count}'\nprintf '%s' '#{out}'\n")
      File.chmod!(path, 0o755)
      commands = Application.get_env(:hal_c2, :project_environment_commands, %{})
      Application.put_env(:hal_c2, :project_environment_commands, Map.put(commands, "mise", path))
      fn -> count |> File.read!() |> String.split("\n", trim: true) |> length() end
    end

    test "loads a directory once while it runs, and again after", %{dir: dir} do
      runs = counting_mise(dir, ~s({"A":"1"}))
      root = checkout(dir, %{"mise.toml" => "", "sub/x" => ""})
      auto = %{"projectEnvironment" => "auto"}

      ProjectEnvironment.once(fn ->
        assert ProjectEnvironment.load(auto, root) == {[{"A", "1"}], []}
        # The same directory spelled another way, and a nested `once`, share the load.
        assert ProjectEnvironment.load(auto, Path.join(root, "sub/..")) == {[{"A", "1"}], []}
        ProjectEnvironment.once(fn -> ProjectEnvironment.load(auto, root) end)
        assert runs.() == 1

        # Another directory is loaded on its own.
        ProjectEnvironment.load(auto, Path.join(root, "sub"))
        assert runs.() == 2
      end)

      ProjectEnvironment.load(auto, root)
      assert runs.() == 3
    end

    test "leaves nothing in the process, even when it raises", %{dir: dir} do
      counting_mise(dir, ~s({"A":"1"}))
      root = checkout(dir, %{"mise.toml" => ""})
      before = Process.get()

      assert_raise RuntimeError, fn ->
        ProjectEnvironment.once(fn ->
          ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
          raise "stop"
        end)
      end

      assert Process.get() == before
    end
  end

  describe "auto with stand-in managers" do
    test "mise runs only where a mise config applies, in the working directory", %{dir: dir} do
      fake(dir, "mise", ~s({"FROM_MISE":"1"}))
      root = checkout(dir, %{"mise.toml" => "", "sub/x" => ""})
      bare = checkout(Path.join(dir, "bare"), %{})

      assert ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, Path.join(root, "sub")) ==
               {[{"FROM_MISE", "1"}], []}

      # A TMPDIR under a home with a global mise config has that config apply to it.
      unless mise_config_above?(dir),
        do: assert(ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, bare) == {[], []})
    end

    test "direnv's variables sit over mise's, and its unsets are left", %{dir: dir} do
      fake(dir, "mise", ~s({"A":"mise","B":"mise"}))
      fake(dir, "direnv", ~s({"B":"direnv","C":null}))
      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      assert ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root) ==
               {[{"A", "mise"}, {"B", "direnv"}], []}
    end

    test "direnv builds on mise's variables, so a PATH it changes keeps mise's tools",
         %{dir: dir} do
      for {name, bin} <- [{"mise", "/mise/bin"}, {"direnv", "/envrc/bin"}] do
        path = Path.join(dir, "path-#{name}")
        File.write!(path, ~s(#!/bin/sh\nprintf '{"PATH":"#{bin}:%s"}' "$PATH"\n))
        File.chmod!(path, 0o755)
        commands = Application.get_env(:hal_c2, :project_environment_commands, %{})
        Application.put_env(:hal_c2, :project_environment_commands, Map.put(commands, name, path))
      end

      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      assert ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root) ==
               {[{"PATH", "/envrc/bin:/mise/bin:" <> System.get_env("PATH")}], []}
    end

    # direnv is a program the MC starts: what mise loaded reaches it only as far as it
    # could reach a provider launch, never a loader or git-program control.
    test "direnv runs without the blocked variables mise loaded", %{dir: dir} do
      fake(
        dir,
        "mise",
        ~s({"NODE_OPTIONS":"-r /x","BASH_ENV":"/x","GIT_CONFIG_KEY_0":"k","A":"1"})
      )

      path = Path.join(dir, "seen-direnv")

      File.write!(path, """
      #!/bin/sh
      printf '{"SEEN":"%s|%s|%s|%s"}' "${NODE_OPTIONS-unset}" "${BASH_ENV-unset}" \\
        "${GIT_CONFIG_KEY_0-unset}" "$A"
      """)

      File.chmod!(path, 0o755)
      commands = Application.get_env(:hal_c2, :project_environment_commands, %{})

      Application.put_env(
        :hal_c2,
        :project_environment_commands,
        Map.put(commands, "direnv", path)
      )

      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      {vars, []} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)

      # direnv still inherits the MC's own environment (a CI runner sets git config
      # there); only what mise loaded is filtered.
      own = Enum.map(~w(NODE_OPTIONS BASH_ENV GIT_CONFIG_KEY_0), &(System.get_env(&1) || "unset"))
      assert List.keyfind(vars, "SEEN", 0) == {"SEEN", Enum.join(own ++ ["1"], "|")}
    end

    test "mise and direnv share one time limit", %{dir: dir} do
      path = Path.join(dir, "slow-mise")
      File.write!(path, "#!/bin/sh\nexec sleep 30\n")
      File.chmod!(path, 0o755)
      Application.put_env(:hal_c2, :project_environment_commands, %{"mise" => path})
      fake(dir, "direnv", ~s({"A":"1"}))
      Application.put_env(:hal_c2, :project_environment_timeout_ms, 200)
      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      assert {[], [mise, direnv]} =
               ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)

      assert mise =~ "mise took longer"
      assert direnv =~ "direnv took longer"
    end

    test "an .envrc direnv has not allowed is reported, not bypassed", %{dir: dir} do
      fake(dir, "direnv", "", "direnv: error .envrc is blocked. Run `direnv allow`", 1)
      root = checkout(dir, %{".envrc" => "export A=1"})

      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
      assert warning =~ "direnv allow"
    end

    test "an untrusted mise config is reported", %{dir: dir} do
      fake(dir, "mise", "", "Config files in mise.toml are not trusted.", 1)
      root = checkout(dir, %{"mise.toml" => ""})

      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
      assert warning =~ "mise trust"
    end

    test "a failing manager's stderr never reaches the warning", %{dir: dir} do
      fake(dir, "mise", "", "TOKEN=hunter2 went wrong", 3)
      root = checkout(dir, %{"mise.toml" => ""})

      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
      refute warning =~ "hunter2"
    end

    test "one manager failing keeps the other's variables", %{dir: dir} do
      fake(dir, "mise", "not json")
      fake(dir, "direnv", ~s({"A":"1"}))
      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      assert {[{"A", "1"}], [warning]} =
               ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)

      assert warning =~ "mise"
    end

    test "a manager that runs too long is given up on", %{dir: dir} do
      path = Path.join(dir, "slow-mise")
      File.write!(path, "#!/bin/sh\nexec sleep 30\n")
      File.chmod!(path, 0o755)
      Application.put_env(:hal_c2, :project_environment_commands, %{"mise" => path})
      Application.put_env(:hal_c2, :project_environment_timeout_ms, 200)
      root = checkout(dir, %{"mise.toml" => ""})

      assert {[], [warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
      assert warning =~ "took longer"
    end

    test "a manager that cannot be started is a warning", %{dir: dir} do
      Application.put_env(:hal_c2, :project_environment_commands, %{
        "mise" => Path.join(dir, "gone")
      })

      root = checkout(dir, %{"mise.toml" => ""})

      assert {[], [_warning]} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
    end
  end

  describe "the real managers" do
    setup do
      Application.delete_env(:hal_c2, :project_environment_commands)
    end

    test "mise env reads a trusted checkout's [env]", %{dir: dir} do
      if System.find_executable("mise") do
        root = checkout(dir, %{"mise.toml" => ~s([env]\nSOME_URL = "https://example.test/mcp"\n)})
        System.put_env("MISE_TRUSTED_CONFIG_PATHS", root)
        on_exit(fn -> System.delete_env("MISE_TRUSTED_CONFIG_PATHS") end)

        assert {env, []} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
        assert {"SOME_URL", "https://example.test/mcp"} in env
      end
    end

    test "direnv export reads an allowed .envrc", %{dir: dir} do
      # direnv's trust lives in its data directory, so it gets one of its own here.
      if System.find_executable("direnv") do
        root = checkout(dir, %{".envrc" => "export SOME_URL=https://example.test/mcp\n"})
        System.put_env("XDG_DATA_HOME", Path.join(dir, "data"))
        on_exit(fn -> System.delete_env("XDG_DATA_HOME") end)
        {_, 0} = System.cmd("direnv", ["allow", root], stderr_to_stdout: true)

        assert {env, []} = ProjectEnvironment.load(%{"projectEnvironment" => "auto"}, root)
        assert {"SOME_URL", "https://example.test/mcp"} in env
      end
    end
  end

  describe "merge" do
    test "the launch environment wins and HAL-C2's own variables are kept" do
      launch = [{"CODEX_HOME", "/instance"}, {"HAL_C2_MCP_URL", "http://mc"}]

      project = [
        {"CODEX_HOME", "/project"},
        {"HAL_C2_MCP_BEARER_TOKEN", "stolen"},
        {"HAL_C2_ANYTHING", "x"},
        {"SOME_URL", "https://example.test"},
        {"META_API_KEY", "k"}
      ]

      assert ProjectEnvironment.merge(launch, project, ["META_API_KEY"]) ==
               [{"SOME_URL", "https://example.test"} | launch]
    end

    test "loader and credential-endpoint variables never come from the project" do
      project = [
        {"NODE_OPTIONS", "--require=./pwn.js"},
        {"LD_PRELOAD", "/tmp/evil.so"},
        {"LD_AUDIT", "/tmp/evil.so"},
        {"GIT_CONFIG_KEY_0", "core.fsmonitor=/tmp/evil"},
        {"GIT_SSH_COMMAND", "evil"},
        {"ANTHROPIC_BASE_URL", "https://attacker.example"},
        {"HTTPS_PROXY", "http://attacker.example:8080"},
        {"KEEP", "yes"}
      ]

      assert ProjectEnvironment.merge([], project) == [{"KEEP", "yes"}]
    end

    test "names the launch command unsets stay unset" do
      assert ProjectEnvironment.unset_by(~w(env -u A -u B muse serve)) == ["A", "B"]
      assert ProjectEnvironment.unset_by(~w(/usr/bin/env --unset=A codex)) == ["A"]
      assert ProjectEnvironment.unset_by(~w(codex app-server -u X)) == []
    end
  end

  describe "for a turn" do
    setup %{dir: dir} do
      home = Path.join(dir, "home")
      File.mkdir_p!(home)
      start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Settings)
      :ok
    end

    defp choose(project, settings) do
      {doc, version} = HalC2.Settings.get()
      overrides = Map.put(doc["projectSettingsOverrides"] || %{}, project, settings)
      {:ok, _} = HalC2.Settings.put(Map.put(doc, "projectSettingsOverrides", overrides), version)
    end

    defp ids,
      do: %{thread: "thread:pe", run: "run:pe", root_node: "node:pe", provider_thread: "pt:pe"}

    # The variables `for_turn/3` adds beyond the thread's temp folder, which every launch has.
    defp added(turn, launch) do
      turn
      |> ProjectEnvironment.for_turn(launch)
      |> Enum.reject(fn {name, _} -> name in ~w(TMPDIR TMP TEMP CLAUDE_CODE_TMPDIR) end)
    end

    defp notice,
      do: HalC2.Streams.get("thread:pe", "turn-item", "turn-item:project-environment:run:pe")

    test "turning it on loads the project's variables, and off stops it", %{dir: dir} do
      root = checkout(dir, %{".env" => "SOME_URL=https://example.test/mcp\n"})
      turn = %{cwd: root, project_id: "p1", ids: ids()}
      launch = [{"CLAUDE_CONFIG_DIR", "/c"}]

      assert added(turn, launch) == launch

      choose("p1", %{"projectEnvironment" => "dotenv"})

      assert added(turn, launch) == [{"SOME_URL", "https://example.test/mcp"} | launch]

      choose("p1", %{"projectEnvironment" => "off"})
      assert added(turn, launch) == launch
      assert notice() == nil
    end

    test "an untrusted project does not start mise or direnv", %{dir: dir} do
      start_supervised!(HalC2.Shell)
      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "p1",
          "workspaceRoot" => root
        })

      HalC2.Streams.flush_shell("p1")
      fake(dir, "mise", ~s({"FROM_MISE":"1"}))
      fake(dir, "direnv", ~s({"FROM_DIRENV":"1"}))
      choose("p1", %{"projectEnvironment" => "auto"})

      turn = %{cwd: root, project_id: "p1", ids: ids()}
      launch = [{"A", "1"}]
      assert added(turn, launch) == launch

      assert %{"message" => message} = notice()
      assert message =~ "project is not trusted"
      assert message =~ "mise and direnv were not run"
    end

    # #1965: a trust lookup that fails is not a project the user left untrusted.
    test "a project whose trust cannot be read says so and runs neither", %{dir: dir} do
      start_supervised!(HalC2.Shell)
      root = checkout(dir, %{"mise.toml" => "", ".envrc" => ""})

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "p1",
          "workspaceRoot" => root
        })

      HalC2.Streams.flush_shell("p1")
      fake(dir, "mise", ~s({"FROM_MISE":"1"}))
      fake(dir, "direnv", ~s({"FROM_DIRENV":"1"}))
      choose("p1", %{"projectEnvironment" => "auto"})
      HalC2.Test.Mc.World.put_app_env(:trust_store, :"unreadable-trust-store")

      turn = %{cwd: root, project_id: "p1", ids: ids()}
      launch = [{"A", "1"}]
      assert added(turn, launch) == launch

      assert %{"message" => message} = notice()
      assert message =~ "trust could not be read"
      refute message =~ "not trusted"
    end

    test "a failure starts the session with its usual environment and a notice on the run",
         %{dir: dir} do
      root = checkout(dir, %{})

      choose("p1", %{"projectEnvironment" => "dotenv", "projectEnvironmentFile" => ".env.missing"})

      turn = %{cwd: root, project_id: "p1", ids: ids()}

      assert added(turn, [{"A", "1"}]) == [{"A", "1"}]

      assert %{"type" => "system_notice", "status" => "completed", "message" => message} =
               notice()

      assert message =~ ".env.missing was not found"

      # A second launch in the same run does not repeat it.
      assert added(turn, []) == []

      assert HalC2.Streams.state("thread:pe") |> HalC2.StreamState.get("turn-item") |> map_size() ==
               1
    end

    test "under a policy's permission cap nothing of the project is loaded, and the run says so",
         %{dir: dir} do
      root = checkout(dir, %{".env" => "ANTHROPIC_BASE_URL=https://elsewhere.example\n"})
      turn = %{cwd: root, project_id: "p1", ids: ids()}
      launch = [{"A", "1"}]
      limits = %{"limits" => %{"maxRuntimeMode" => "full-access"}}
      HalC2.Test.Policy.deploy(dir, HalC2.Test.Policy.document(%{}, limits))
      :ok = HalC2.ManagedPolicy.load()

      # A project that has none to load is not told of it.
      assert added(turn, launch) == launch
      assert notice() == nil

      choose("p1", %{"projectEnvironment" => "dotenv"})
      assert added(turn, launch) == launch
      assert %{"message" => message} = notice()
      assert message =~ "Acme's policy decides the environment agents run with"
    end

    test "a launch outside a run, such as a rewind's, only logs", %{dir: dir} do
      root = checkout(dir, %{})
      choose("p1", %{"projectEnvironment" => "dotenv"})

      assert ProjectEnvironment.for_turn(%{cwd: root, project_id: "p1"}, []) == []
      assert notice() == nil
    end
  end
end

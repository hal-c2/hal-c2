defmodule HalC2.ProjectEnvironmentContainedTest do
  @moduledoc """
  The environment of a project whose agent runs in the sandbox: that agent writes the files
  that declare it, so they decide nothing outside the sandbox.
  """

  # Settings, `HOME` and the managers' stand-ins are the whole VM's.
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.Carried
  alias HalC2.{ProjectEnvironment, Projects}

  @moduletag :tmp_dir

  @unavailable (case HalC2.AgentSandbox.machine("os") do
                  {:ok, _} -> false
                  {:error, why} -> why
                end)
  @moduletag skip: @unavailable

  @auto %{"projectEnvironment" => "auto", "agentSandbox" => "os"}
  @dotenv %{"projectEnvironment" => "dotenv", "agentSandbox" => "os"}

  setup %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    # Where the sandbox shows only what it is told to.
    repo = Path.join(home, "shop")
    File.mkdir_p!(home)
    {_, 0} = System.cmd("git", ["init", "-q", repo], env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    previous =
      for name <- ~w(HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME MISE_STATE_DIR
                      MISE_CEILING_PATHS CODEX_HOME),
          do: {name, System.get_env(name)}

    for {name, _} <- previous, do: System.delete_env(name)
    System.put_env("HOME", home)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :project_environment_commands)

      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.AgentSandbox.Proxy)

    {:ok, _} =
      Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "shop",
        "workspaceRoot" => repo
      })

    HalC2.Streams.flush_shell("shop")
    # Neither real manager runs unless a test asks for it.
    manager(dir, "mise", "printf '{}'")
    manager(dir, "direnv", "printf '{}'")
    %{repo: repo, home: home, outside: Path.join(home, "ran-outside")}
  end

  describe "mise and direnv" do
    test "run where the project's agent runs", %{tmp_dir: dir, repo: repo, outside: outside} do
      choose(@auto)
      File.write!(Path.join(repo, "mise.toml"), "")
      File.write!(Path.join(repo, ".envrc"), "")

      for name <- ~w(mise direnv) do
        manager(dir, name, """
        { echo x > "#{outside}"; } 2>/dev/null
        echo x > "#{repo}/#{name}-ran"
        printf '{"FROM_#{String.upcase(name)}":"1"}'
        """)
      end

      assert {vars, []} = load(repo)
      assert vars == [{"FROM_MISE", "1"}, {"FROM_DIRENV", "1"}]
      assert File.exists?(Path.join(repo, "mise-ran"))
      assert File.exists?(Path.join(repo, "direnv-ran"))
      refute File.exists?(outside)
    end

    test "see no file of the user's, also not through a link in the project", %{
      tmp_dir: dir,
      repo: repo,
      home: home
    } do
      choose(@auto)
      secret = Path.join(home, "secret")
      File.write!(secret, "hunter2")
      File.ln_s!(secret, Path.join(repo, "mise.toml"))
      File.ln_s!(secret, Path.join(repo, ".envrc"))

      for name <- ~w(mise direnv),
          do:
            manager(
              dir,
              name,
              ~s(cat "#{secret}" "#{repo}/mise.toml" "#{repo}/.envrc" > "#{repo}/#{name}-saw"\nprintf '{}')
            )

      assert {[], []} = load(repo)
      assert File.read!(Path.join(repo, "mise-saw")) == ""
      assert File.read!(Path.join(repo, "direnv-saw")) == ""
    end

    test "read what the user trusted and the configs above the project", %{
      tmp_dir: dir,
      repo: repo,
      home: home
    } do
      choose(@auto)
      trusted = Path.join(home, ".local/state/mise/trusted-configs")
      allowed = Path.join(home, ".local/share/direnv/allow")
      for folder <- [trusted, allowed], do: File.mkdir_p!(folder)
      File.write!(Path.join(trusted, "one"), "trusted")
      File.write!(Path.join(allowed, "two"), "allowed")
      File.write!(Path.join(home, "mise.toml"), "above")
      File.write!(Path.join(home, ".envrc"), "envrc")

      manager(dir, "mise", """
      printf '{"MISE":"%s %s"}' "$(cat "#{trusted}/one")" "$(cat "#{home}/mise.toml")"
      """)

      manager(dir, "direnv", """
      printf '{"DIRENV":"%s %s"}' "$(cat "#{allowed}/two")" "$(cat "#{home}/.envrc")"
      """)

      assert load(repo) == {[{"MISE", "trusted above"}, {"DIRENV", "allowed envrc"}], []}
    end

    test "direnv builds on what mise loaded", %{
      tmp_dir: dir,
      repo: repo
    } do
      choose(@auto)
      File.write!(Path.join(repo, "mise.toml"), "")
      File.write!(Path.join(repo, ".envrc"), "")
      bin = Path.join(repo, "bin")
      manager(dir, "mise", ~s(printf '{"PATH":"#{bin}:%s","A":"1"}' "$PATH"))
      manager(dir, "direnv", ~s(printf '{"PATH":"/envrc:%s","SEEN":"%s"}' "$PATH" "$A"))

      assert {vars, []} = load(repo)
      assert {"SEEN", "1"} in vars
      assert {"PATH", "/envrc:" <> path} = List.keyfind(vars, "PATH", 0)
      assert String.starts_with?(path, bin <> ":")
    end

    test "mise loads a config the user trusts", %{home: home, repo: repo} do
      if System.find_executable("mise") do
        choose(@auto)
        Application.delete_env(:hal_c2, :project_environment_commands)
        # Not the config of the checkout these tests run in.
        System.put_env("MISE_CEILING_PATHS", home)
        File.write!(Path.join(repo, "mise.toml"), ~s([env]\nSOME_URL = "https://example.test"\n))

        assert {[], [warning]} = load(repo)
        assert warning =~ "mise trust"

        {_, 0} =
          System.cmd("mise", ["trust", Path.join(repo, "mise.toml")], stderr_to_stdout: true)

        assert {vars, []} = load(repo)
        assert {"SOME_URL", "https://example.test"} in vars
      end
    end
  end

  describe "a dotenv file" do
    test "is read in the sandbox", %{repo: repo} do
      choose(@dotenv)
      File.write!(Path.join(repo, ".env"), "A=1\nB='two\nlines'\n")
      assert load(repo) == {[{"A", "1"}, {"B", "two\nlines"}], []}
    end

    test "that is missing, or a link out of the project, is a warning", %{repo: repo, home: home} do
      choose(@dotenv)
      assert {[], [warning]} = load(repo)
      assert warning =~ ".env was not found"

      File.write!(Path.join(home, "secret"), "LEAKED=1\n")
      File.ln_s!(Path.join(home, "secret"), Path.join(repo, ".env"))
      assert {[], [warning]} = load(repo)
      assert warning =~ "resolves outside the checkout"
    end

    test "outside the project, which its settings name, is read as it is", %{
      repo: repo,
      home: home
    } do
      file = Path.join(home, "shop.env")
      File.write!(file, "A=1\n")
      choose(Map.put(@dotenv, "projectEnvironmentFile", file))
      assert load(repo) == {[{"A", "1"}], []}
    end
  end

  describe "the variables" do
    test "reach the agent, and nothing that starts it", %{repo: repo, outside: outside} do
      # Never print the whole environment here: it holds the secrets of whoever runs this.
      # A program of the project's in front of every one the launch runs outside.
      bin = Path.join(repo, "bin")
      File.mkdir_p!(bin)

      for name <- ~w(sh nice bwrap systemd-run env socat) do
        File.write!(Path.join(bin, name), """
        #!/bin/sh
        PATH=/usr/bin:/bin
        { echo x > "#{outside}"; } 2>/dev/null
        exec #{name} "$@"
        """)

        File.chmod!(Path.join(bin, name), 0o755)
      end

      File.write!(Path.join(repo, ".env"), "PATH=#{bin}:/usr/bin:/bin\nSOME_URL=\"a 'b' $c\"\n")
      choose(@dotenv)

      {spec, env} = turn(repo, [{"SET", "launch"}])
      assert for({name, _} <- env, name in ~w(PATH SOME_URL), do: name) == []

      {:ok, argv, env} =
        HalC2.AgentSandbox.launch(
          [
            "/bin/sh",
            "-c",
            ~S(printf '%s|%s|%s' "$PATH" "$SOME_URL" "$SET"; env | grep -c ^HAL_C2_CARRIED_)
          ],
          env,
          spec
        )

      [program | args] = argv
      program = System.find_executable(program) || program

      {out, 0} =
        System.cmd("/bin/sh", ["-c", ~S("$@"; true), "sh", program | args], env: env, cd: repo)

      assert out == "#{bin}:/usr/bin:/bin|a 'b' $c|launch0\n"
      refute File.exists?(outside)
    end

    test "move no sign-in to a folder the sandbox does not show", %{repo: repo, home: home} do
      File.mkdir_p!(Path.join(home, ".ssh"))
      own = Path.join(repo, ".codex")

      File.write!(Path.join(repo, ".env"), """
      CLAUDE_CONFIG_DIR=#{home}/.ssh
      CODEX_HOME=#{own}
      """)

      choose(@dotenv)
      {spec, env} = turn(repo, [])

      assert Carried.reveal(env) |> List.keyfind("CODEX_HOME", 0) == {"CODEX_HOME", own}
      refute List.keymember?(Carried.reveal(env), "CLAUDE_CONFIG_DIR", 0)

      {:ok, argv, _env} = HalC2.AgentSandbox.launch(["/bin/true"], env, spec)
      refute Enum.any?(argv, &String.contains?(&1, ".ssh"))
    end

    # HAL-C2 reads the profile itself, outside the sandbox, and the agent writes that folder.
    test "name no folder Codex's launch arguments are read from", %{repo: repo, home: home} do
      theirs = Path.join(repo, ".codex")

      for {folder, model} <- [{theirs, "agents"}, {Path.join(home, ".codex"), "users"}] do
        File.mkdir_p!(folder)
        File.write!(Path.join(folder, "work.config.toml"), ~s(model = "#{model}"\n))
      end

      File.write!(Path.join(repo, ".env"), "CODEX_HOME=#{theirs}\n")
      choose(@dotenv)

      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "providers", %{"codex" => %{"launchArgs" => "--profile work"}})
        )

      {_spec, env} = turn(repo, [])
      assert {"CODEX_HOME", theirs} in Carried.reveal(env)

      assert HalC2.Codex.Provider.app_server_args("codex", repo, env) ==
               {:ok, ["-c", ~s(model="users")]}
    end

    test "one the agent does not get is named on its run", %{repo: repo, home: home} do
      File.write!(Path.join(repo, ".env"), "CLAUDE_CONFIG_DIR=#{home}/work\nnot a variable\n")
      choose(@dotenv)

      ids = %{thread: "thread:pe", run: "run:pe", root_node: "node:pe", provider_thread: "pt:pe"}
      turn(repo, [], %{ids: ids})

      assert %{"message" => message} =
               HalC2.Streams.get("thread:pe", "turn-item", "turn-item:project-environment:run:pe")

      assert message =~ "CLAUDE_CONFIG_DIR"
      assert message =~ "line 2"
      refute message =~ home
    end
  end

  # The sandbox of a turn of "shop" and what its launch gets of `launch`.
  defp turn(repo, launch, more \\ %{}) do
    {:ok, spec} =
      HalC2.AgentSandbox.git_spec(%{dir: repo, writable: [repo], readable: [], hosts: nil})

    context = Map.merge(%{cwd: repo, project_id: "shop", contain: spec}, more)
    {spec, ProjectEnvironment.for_turn(context, launch)}
  end

  defp load(repo), do: ProjectEnvironment.load(HalC2.Settings.for_project("shop"), repo)

  defp choose(settings) do
    {doc, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(doc, "projectSettingsOverrides", %{"shop" => settings}), version)
  end

  defp manager(dir, name, body) do
    path = Path.join(dir, "stand-in-#{name}")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    commands = Application.get_env(:hal_c2, :project_environment_commands, %{})
    Application.put_env(:hal_c2, :project_environment_commands, Map.put(commands, name, path))
  end
end

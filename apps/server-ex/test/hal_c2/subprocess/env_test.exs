defmodule HalC2.Subprocess.EnvTest do
  use ExUnit.Case, async: false

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Env

  @root "/opt/hal-c2/release"

  # What `bin/hal_c2` and `erts-*/bin/erl` export, plus the user's own settings.
  @release_env %{
    "RELEASE_ROOT" => @root,
    "RELEASE_NAME" => "hal_c2",
    "RELEASE_COOKIE" => "secret-cookie",
    "ROOTDIR" => @root,
    "BINDIR" => "#{@root}/erts-17.1.1/bin",
    "EMU" => "beam",
    "PROGNAME" => "erl",
    "ERL_LIBS" => "#{@root}/lib",
    "MIX_HOME" => "#{@root}/.mix",
    "MIX_ARCHIVES" => "#{@root}/.mix/archives",
    "ERL_AFLAGS" => "-kernel shell_history enabled",
    "ERL_FLAGS" => "+sbwt none -boot #{@root}/releases/0.24.0/start",
    "MIX_ENV" => "test",
    "HOME" => "/home/me",
    "PATH" => "#{@root}/erts-17.1.1/bin:#{@root}/bin:/home/me/My Tools/bin:/usr/bin:/bin"
  }

  # What a git hook exports, and the user's own git settings, which are not about
  # any one repository.
  @repository_env Map.new(Env.repository_vars(), &{&1, "/elsewhere/#{&1}"})
  @git_settings %{
    "GIT_AUTHOR_NAME" => "Me",
    "GIT_COMMITTER_EMAIL" => "me@example.com",
    "GIT_SSH_COMMAND" => "ssh -i key",
    "GIT_CONFIG_COUNT" => "1",
    "GIT_CONFIG_KEY_0" => "credential.helper",
    "GIT_CONFIG_VALUE_0" => "store",
    "GIT_EDITOR" => "true",
    "GIT_TERMINAL_PROMPT" => "0"
  }

  describe "the variables that name a repository" do
    test "are the ones git reads to find a repository" do
      for name <- ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                     GIT_NAMESPACE GIT_PREFIX),
          do: assert(name in Env.repository_vars())
    end

    for {title, root} <- [{"without a release", nil}, {"under a release", @root}] do
      test "clean/2 drops them and keeps every other GIT_* setting, #{title}" do
        kept = Map.put(@git_settings, "HOME", "/home/me")
        assert Env.clean(Map.merge(kept, @repository_env), unquote(root)) == kept
      end

      test "overlay/3 unsets them, blank ones too, and only them, #{title}" do
        env = @git_settings |> Map.merge(@repository_env) |> Map.put("GIT_DIR", "")

        assert Env.overlay([], env, unquote(root)) |> Enum.sort() ==
                 Env.repository_vars() |> Enum.map(&{&1, ""}) |> Enum.sort()
      end

      test "overlay/3 passes on the one the caller gives, #{title}" do
        overlay = Env.overlay([{"GIT_DIR", "/given"}], @repository_env, unquote(root))

        assert hd(overlay) == {"GIT_DIR", "/given"}
        assert Enum.count(overlay, &match?({"GIT_DIR", _}, &1)) == 1
        assert {"GIT_WORK_TREE", ""} in overlay
      end
    end
  end

  describe "clean/2 under a release" do
    test "drops what the release exported and PATH entries inside it" do
      cleaned = Env.clean(@release_env, @root)

      for name <- ~w(RELEASE_ROOT RELEASE_NAME RELEASE_COOKIE ROOTDIR BINDIR EMU PROGNAME),
          do: refute(Map.has_key?(cleaned, name), "expected #{name} dropped")

      assert cleaned["PATH"] == "/home/me/My Tools/bin:/usr/bin:/bin"
      assert cleaned["HOME"] == "/home/me"
    end

    test "drops ERL_* and MIX_* that point into the release" do
      cleaned = Env.clean(@release_env, @root)

      for name <- ~w(ERL_LIBS MIX_HOME MIX_ARCHIVES ERL_FLAGS),
          do: refute(Map.has_key?(cleaned, name), "expected #{name} dropped")
    end

    test "keeps the user's own ERL_* and MIX_* settings" do
      env =
        Map.merge(@release_env, %{"MIX_HOME" => "/home/me/.mix", "ERL_LIBS" => "/home/me/erl"})

      cleaned = Env.clean(env, @root)

      assert cleaned["ERL_AFLAGS"] == "-kernel shell_history enabled"
      assert cleaned["MIX_HOME"] == "/home/me/.mix"
      assert cleaned["ERL_LIBS"] == "/home/me/erl"
      assert cleaned["MIX_ENV"] == "test"
    end

    test "takes the release's own flags out of ELIXIR_ERL_OPTIONS and keeps the user's" do
      ours = release_flags!("/home/me/.local/share/hal-c2/elixir")
      # Every flag the release's env script adds, not only the ones known here.
      assert ours =~ "-proto_dist inet_tls" and ours =~ "+zhft"

      clean = &Env.clean(%{"ELIXIR_ERL_OPTIONS" => &1}, @root)
      assert clean.(ours) == %{}
      assert clean.("+sbwt none " <> ours) == %{"ELIXIR_ERL_OPTIONS" => "+sbwt none"}

      theirs = "-shutdown_time 5 +zhft 50001 -proto_dist inet6_tls"
      assert clean.(theirs) == %{"ELIXIR_ERL_OPTIONS" => theirs}
      assert Env.clean(%{"ELIXIR_ERL_OPTIONS" => ours}, nil) == %{"ELIXIR_ERL_OPTIONS" => ours}
    end

    test "a sibling of the release root is not inside it" do
      env = %{"MIX_HOME" => "#{@root}-old/.mix", "PATH" => "#{@root}-old/bin:/usr/bin"}
      assert Env.clean(env, @root) == env
    end
  end

  describe "without a release" do
    test "clean/2 keeps what a release would have put there" do
      assert Env.clean(@release_env, nil) == @release_env
    end

    test "overlay/3 is the caller's entries" do
      assert Env.overlay([{"A", "1"}], @release_env, nil) == [{"A", "1"}]
    end

    test "a RELEASE_ROOT the user set does not make the MC a release" do
      prev = System.get_env("RELEASE_ROOT")
      System.put_env("RELEASE_ROOT", "/somewhere/else")

      on_exit(fn ->
        if prev, do: System.put_env("RELEASE_ROOT", prev), else: System.delete_env("RELEASE_ROOT")
      end)

      assert Env.release_root() == nil
    end
  end

  describe "overlay/3 under a release" do
    test "unsets what clean/2 drops, rewrites PATH, and lets the caller win" do
      overlay = Env.overlay([{"MIX_HOME", "/given"}], @release_env, @root)
      map = Map.new(overlay)

      assert hd(overlay) == {"MIX_HOME", "/given"}
      assert map["RELEASE_COOKIE"] == ""
      assert map["ROOTDIR"] == ""
      assert map["ERL_LIBS"] == ""
      assert map["PATH"] == "/home/me/My Tools/bin:/usr/bin:/bin"
      refute Map.has_key?(map, "HOME")
      refute Map.has_key?(map, "ERL_AFLAGS")
    end
  end

  describe "programs the MC spawns from a release" do
    @tag :tmp_dir
    test "Subprocess and Git children get neither the release's env nor its PATH",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "release")
      erts_bin = Path.join([root, "erts-17.1.1", "bin"])
      rel_bin = Path.join(root, "bin")
      user_bin = Path.join(tmp_dir, "user/bin")
      for dir <- [erts_bin, rel_bin, user_bin], do: File.mkdir_p!(dir)

      write_exe!(Path.join(erts_bin, "erl"), "#!/bin/sh\necho release-erl\n")
      write_exe!(Path.join(user_bin, "erl"), "#!/bin/sh\necho user-erl\n")

      put_release_root(root)

      put_env(%{
        "RELEASE_ROOT" => root,
        "RELEASE_COOKIE" => "super-secret",
        "ROOTDIR" => root,
        "BINDIR" => erts_bin,
        "EMU" => "beam",
        "PROGNAME" => "erl",
        "MIX_HOME" => Path.join(root, ".mix"),
        "ERL_AFLAGS" => "-kernel shell_history enabled",
        "PATH" =>
          Enum.join([erts_bin, rel_bin, user_bin, System.get_env("PATH", "/usr/bin:/bin")], ":")
      })

      # `${VAR+set}` so a variable set to "" fails too: it must be unset.
      probe = ~S"""
      for v in RELEASE_ROOT RELEASE_COOKIE ROOTDIR BINDIR EMU PROGNAME MIX_HOME; do
        eval "state=\${${v}+set}"
        if [ "$state" = "set" ]; then echo "LEAKED:$v"; fi
      done
      echo "GIVEN:${HAL_C2_ACP_MCP_URL:-missing}"
      echo "AFLAGS:$ERL_AFLAGS"
      echo "ERL:$(erl)"
      """

      {:ok, owned} =
        Subprocess.start(["sh", "-c", probe],
          scope: false,
          env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:4444"}]
        )

      assert_clean!(lines(owned), "http://127.0.0.1:4444")

      if HalC2.Subprocess.Durable.enabled?() do
        {:ok, durable} =
          Subprocess.start(["sh", "-c", probe],
            durable: "env-test-#{System.unique_integer([:positive])}",
            scope: false,
            env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:5555"}]
          )

        assert_clean!(lines(durable), "http://127.0.0.1:5555")
      end

      git = Path.join(tmp_dir, "git")
      write_exe!(git, "#!/bin/sh\n" <> probe)
      prev_git = Application.get_env(:hal_c2, :git_command)
      Application.put_env(:hal_c2, :git_command, git)

      on_exit(fn ->
        if prev_git,
          do: Application.put_env(:hal_c2, :git_command, prev_git),
          else: Application.delete_env(:hal_c2, :git_command)
      end)

      {:ok, %{status: 0, out: out}} =
        HalC2.Git.run(tmp_dir, ["status"], env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:7777"}])

      assert_clean!(String.split(out, "\n", trim: true), "http://127.0.0.1:7777")
    end
  end

  # An MC started from a git hook, or under a shell that exports them (#3101).
  describe "programs the MC spawns while its environment names another repository" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      [project, other] = for name <- ~w(project other), do: repository!(Path.join(dir, name))

      put_env(%{
        "GIT_DIR" => Path.join(other, ".git"),
        "GIT_WORK_TREE" => other,
        "GIT_INDEX_FILE" => Path.join(other, ".git/index")
      })

      %{project: project, other: other}
    end

    test "an agent's git finds the repository the agent runs in", %{project: project} do
      argv = ~w(git rev-parse --absolute-git-dir)
      own = [Path.join(project, ".git")]

      {:ok, owned} = Subprocess.start(argv, scope: false, cd: project)
      assert lines(owned) == own

      if Subprocess.Durable.enabled?() do
        {:ok, durable} =
          Subprocess.start(argv,
            durable: "env-git-test-#{System.unique_integer([:positive])}",
            scope: false,
            cd: project
          )

        assert lines(durable) == own
      end
    end

    test "a repository the caller names is the one git uses", %{project: project, other: other} do
      git_dir = Path.join(other, ".git")

      {:ok, sub} =
        Subprocess.start(~w(git rev-parse --absolute-git-dir),
          scope: false,
          cd: project,
          env: [{"GIT_DIR", git_dir}]
        )

      assert lines(sub) == [git_dir]
    end
  end

  # What `rel/env.sh.eex` leaves in ELIXIR_ERL_OPTIONS, for an MC with its data in `data`.
  defp release_flags!(data) do
    script = File.read!(Path.expand("../../../rel/env.sh.eex", __DIR__))

    ~r/ELIXIR_ERL_OPTIONS="\$\{ELIXIR_ERL_OPTIONS:-\}([^"]*)"/
    |> Regex.scan(script, capture: :all_but_first)
    |> Enum.join()
    |> String.replace("$hal_c2_data", data)
  end

  # A new repository at `path`, answered with its links resolved, as git prints it.
  defp repository!(path) do
    File.mkdir_p!(path)
    {_, 0} = System.cmd("git", ["init", "-q", path], stderr_to_stdout: true)
    {top, 0} = System.cmd("git", ["-C", path, "rev-parse", "--show-toplevel"])
    String.trim(top)
  end

  defp assert_clean!(lines, given) do
    assert Enum.filter(lines, &String.starts_with?(&1, "LEAKED:")) == []
    assert "GIVEN:#{given}" in lines
    assert "AFLAGS:-kernel shell_history enabled" in lines
    assert "ERL:user-erl" in lines
  end

  defp lines(sub, acc \\ []) do
    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        lines(sub, acc ++ lines)

      {:subprocess_offset, ^reader, _offset} ->
        lines(sub, acc)

      {:subprocess_eof, ^reader} ->
        Subprocess.stop(sub)
        acc
    after
      5_000 ->
        Subprocess.stop(sub)
        flunk("no end of output; got #{inspect(acc)}")
    end
  end

  defp write_exe!(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp put_release_root(root) do
    Application.put_env(:hal_c2, :release_root, root)
    on_exit(fn -> Application.delete_env(:hal_c2, :release_root) end)
  end

  defp put_env(vars) do
    saved = Map.new(vars, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(vars)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end
end

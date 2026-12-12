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

    test "a sibling of the release root is not inside it" do
      env = %{"MIX_HOME" => "#{@root}-old/.mix", "PATH" => "#{@root}-old/bin:/usr/bin"}
      assert Env.clean(env, @root) == env
    end
  end

  describe "without a release" do
    test "clean/2 changes nothing" do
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

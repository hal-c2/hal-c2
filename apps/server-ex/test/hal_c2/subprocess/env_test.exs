defmodule HalC2.Subprocess.EnvTest do
  use ExUnit.Case, async: false

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Env

  @release_env %{
    "RELEASE_ROOT" => "/opt/hal-c2/release",
    "RELEASE_NAME" => "hal_c2",
    "RELEASE_VSN" => "0.24.0",
    "RELEASE_NODE" => "hal_c2@127.0.0.1",
    "RELEASE_COOKIE" => "secret-cookie",
    "RELEASE_DISTRIBUTION" => "name",
    "RELEASE_BOOT_SCRIPT" => "start",
    "ROOTDIR" => "/opt/hal-c2/release",
    "BINDIR" => "/opt/hal-c2/release/erts-17.1.1/bin",
    "EMU" => "beam",
    "PROGNAME" => "erl",
    "ELIXIR_ERL_OPTIONS" => "-proto_dist inet_tls -ssl_dist_optfile /tmp/dist.conf",
    "ERL_FLAGS" => "+sbwt none",
    "ERL_AFLAGS" => "-kernel shell_history enabled",
    "HAL_C2_SERVICE" => "1",
    "HAL_C2_DATA_DIR" => "/home/me/.local/share/hal-c2",
    "HOME" => "/home/me",
    "USER" => "me",
    "PATH" =>
      "/opt/hal-c2/release/erts-17.1.1/bin:/opt/hal-c2/release/bin:/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"
  }

  describe "clean_map/2" do
    test "strips release, BEAM, ERL, and HAL_C2 variables and release PATH entries" do
      cleaned = Env.clean_map(@release_env)

      for key <- ~w(
            RELEASE_ROOT RELEASE_NAME RELEASE_VSN RELEASE_NODE RELEASE_COOKIE
            RELEASE_DISTRIBUTION RELEASE_BOOT_SCRIPT ROOTDIR BINDIR EMU PROGNAME
            ELIXIR_ERL_OPTIONS ERL_FLAGS ERL_AFLAGS HAL_C2_SERVICE HAL_C2_DATA_DIR
          ) do
        refute Map.has_key?(cleaned, key), "expected #{key} to be removed"
      end

      assert cleaned["HOME"] == "/home/me"
      assert cleaned["USER"] == "me"

      assert cleaned["PATH"] ==
               "/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"
    end

    test "strips symlinked ROOTDIR/BINDIR entries in release mode without touching system bins" do
      env =
        Map.merge(@release_env, %{
          "RELEASE_ROOT" => "/opt/hal-c2/current/",
          "ROOTDIR" => "/opt/hal-c2/versions/0.24.0",
          "BINDIR" => "/opt/hal-c2/versions/0.24.0/erts-17.1.1/bin/",
          "PATH" =>
            "/opt/hal-c2/versions/0.24.0/erts-17.1.1/bin:/opt/hal-c2/current/bin:/opt/hal-c2/versions/0.24.0/bin:/usr/bin:/bin"
        })

      assert Env.clean_map(env)["PATH"] == "/usr/bin:/bin"

      # Guard against ever stripping standard system bin directories.
      hostile = %{
        "RELEASE_ROOT" => "/opt/hal-c2/release",
        "ROOTDIR" => "/usr",
        "BINDIR" => "/usr/bin",
        "PATH" => "/opt/hal-c2/release/bin:/usr/bin:/bin"
      }

      assert Env.clean_map(hostile)["PATH"] == "/usr/bin:/bin"
    end

    test "in dev/CI mode (no RELEASE_ROOT), strips ERTS BINDIR but preserves OTP ROOTDIR/bin" do
      ci_env = %{
        "ROOTDIR" => "/opt/hostedtoolcache/OTP/29.0/x64",
        "BINDIR" => "/opt/hostedtoolcache/OTP/29.0/x64/erts-17.1.1/bin",
        "EMU" => "beam",
        "PROGNAME" => "erl",
        "ELIXIR_ERL_OPTIONS" => "+fnu",
        "PATH" =>
          "/opt/hostedtoolcache/OTP/29.0/x64/erts-17.1.1/bin:/opt/hostedtoolcache/OTP/29.0/x64/bin:/usr/local/bin:/usr/bin"
      }

      cleaned = Env.clean_map(ci_env)

      refute Map.has_key?(cleaned, "ROOTDIR")
      refute Map.has_key?(cleaned, "BINDIR")
      refute Map.has_key?(cleaned, "EMU")
      refute Map.has_key?(cleaned, "PROGNAME")
      refute Map.has_key?(cleaned, "ELIXIR_ERL_OPTIONS")

      assert cleaned["PATH"] ==
               "/opt/hostedtoolcache/OTP/29.0/x64/bin:/usr/local/bin:/usr/bin"
    end

    test "removes PATH when it held only release entries" do
      env = %{
        "RELEASE_ROOT" => "/opt/hal-c2",
        "PATH" => "/opt/hal-c2/erts-17.1.1/bin:/opt/hal-c2/bin"
      }

      refute Map.has_key?(Env.clean_map(env), "PATH")
    end

    test "strips AppImage markers and mount entries only when started from an AppImage" do
      appimage_env = %{
        "APPIMAGE" => "/home/me/HAL-C2.AppImage",
        "APPDIR" => "/tmp/.mount_hal-c2/",
        "ARGV0" => "HAL-C2.AppImage",
        "OWD" => "/home/me",
        "PATH" => "/tmp/.mount_hal-c2/usr/bin:/usr/bin",
        "LD_LIBRARY_PATH" => "/tmp/.mount_hal-c2/usr/lib",
        "XDG_DATA_DIRS" => "/tmp/.mount_hal-c2/usr/share:/usr/share"
      }

      cleaned = Env.clean_map(appimage_env)

      for key <- ~w(APPIMAGE APPDIR ARGV0 OWD LD_LIBRARY_PATH),
          do: refute(Map.has_key?(cleaned, key))

      assert cleaned["PATH"] == "/usr/bin"
      assert cleaned["XDG_DATA_DIRS"] == "/usr/share"

      non_appimage = %{"ARGV0" => "keep-me", "OWD" => "/kept"}
      assert Env.clean_map(non_appimage) == non_appimage
    end

    test "handles Windows PATH casing, semicolons, and backslashes" do
      win_env = %{
        "RELEASE_ROOT" => ~S(C:\Program Files\HAL-C2\release),
        "BINDIR" => ~S(C:\Program Files\HAL-C2\release\erts-17.1.1\bin),
        "Path" =>
          ~S(C:\Program Files\HAL-C2\release\erts-17.1.1\bin;C:\Program Files\HAL-C2\release\bin;C:\Users\me\scoop\shims;C:\Windows\System32)
      }

      cleaned = Env.clean_map(win_env, windows: true)
      refute Map.has_key?(cleaned, "RELEASE_ROOT")
      refute Map.has_key?(cleaned, "BINDIR")
      assert cleaned["Path"] == ~S(C:\Users\me\scoop\shims;C:\Windows\System32)
    end
  end

  describe "adapters (for_exile/2, for_port/2, for_system_cmd/2, clean_list/2)" do
    test "preserve explicit caller overrides and emit proper unset markers per primitive" do
      caller = [
        {"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:4444"},
        {"HAL_C2_PROJECT_ROOT", "/work/repo"}
      ]

      exile = Map.new(Env.for_exile(caller, @release_env))
      assert exile["HAL_C2_ACP_MCP_URL"] == "http://127.0.0.1:4444"
      assert exile["HAL_C2_PROJECT_ROOT"] == "/work/repo"
      assert exile["HAL_C2_SERVICE"] == ""
      assert exile["RELEASE_ROOT"] == ""
      assert exile["ROOTDIR"] == ""
      assert exile["BINDIR"] == ""
      assert exile["EMU"] == ""
      assert exile["PROGNAME"] == ""
      assert exile["ELIXIR_ERL_OPTIONS"] == ""
      assert exile["PATH"] == "/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"

      port = Map.new(Env.for_port(caller, @release_env))
      assert port[~c"HAL_C2_ACP_MCP_URL"] == ~c"http://127.0.0.1:4444"
      assert port[~c"RELEASE_ROOT"] == false
      assert port[~c"ROOTDIR"] == false
      assert port[~c"BINDIR"] == false
      assert port[~c"ELIXIR_ERL_OPTIONS"] == false
      assert port[~c"PATH"] == ~c"/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"

      cmd = Map.new(Env.for_system_cmd(caller, @release_env))
      assert cmd["HAL_C2_ACP_MCP_URL"] == "http://127.0.0.1:4444"
      assert cmd["RELEASE_ROOT"] == nil
      assert cmd["ROOTDIR"] == nil
      assert cmd["BINDIR"] == nil
      assert cmd["ELIXIR_ERL_OPTIONS"] == nil
      assert cmd["PATH"] == "/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"

      clean = Map.new(Env.clean_list(caller, @release_env))
      assert clean["HAL_C2_ACP_MCP_URL"] == "http://127.0.0.1:4444"
      refute Map.has_key?(clean, "RELEASE_ROOT")
      refute Map.has_key?(clean, "ELIXIR_ERL_OPTIONS")
      assert clean["PATH"] == "/home/me/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"
    end
  end

  describe "real spawned processes under a simulated OTP release environment" do
    @tag :tmp_dir
    test "owned and durable Subprocess, Git, and System.cmd truly unset release/BEAM vars and clean PATH",
         %{tmp_dir: tmp_dir} do
      release_root = Path.join(tmp_dir, "release")
      erts_bin = Path.join([release_root, "erts-17.1.1", "bin"])
      rel_bin = Path.join(release_root, "bin")
      user_bin = Path.join(tmp_dir, "user-toolchain/bin")

      for dir <- [erts_bin, rel_bin, user_bin], do: File.mkdir_p!(dir)

      write_exe!(Path.join(erts_bin, "fake_erl"), "#!/bin/sh\necho release-erts\n")
      write_exe!(Path.join(rel_bin, "fake_rel"), "#!/bin/sh\necho release-bin\n")
      write_exe!(Path.join(user_bin, "fake_erl"), "#!/bin/sh\necho user-toolchain\n")

      orig_path = System.get_env("PATH") || "/usr/bin:/bin"

      overrides = %{
        "RELEASE_ROOT" => release_root,
        "RELEASE_NAME" => "hal_c2",
        "RELEASE_VSN" => "0.24.0",
        "RELEASE_COOKIE" => "super-secret",
        "ROOTDIR" => release_root,
        "BINDIR" => erts_bin,
        "EMU" => "beam",
        "PROGNAME" => "erl",
        "ELIXIR_ERL_OPTIONS" => "-proto_dist inet_tls",
        "ERL_FLAGS" => "+sbwt none",
        "HAL_C2_TEST_SECRET" => "top-secret",
        "PATH" => Enum.join([erts_bin, rel_bin, user_bin, orig_path], ":")
      }

      restore_env_on_exit(Map.keys(overrides))
      Enum.each(overrides, fn {k, v} -> System.put_env(k, v) end)

      # Check `${VAR+set}` so an empty string `""` fails the test — vars must be UNSET.
      probe_script = ~S"""
      for v in RELEASE_ROOT RELEASE_NAME RELEASE_VSN RELEASE_COOKIE ROOTDIR BINDIR EMU PROGNAME ELIXIR_ERL_OPTIONS ERL_FLAGS HAL_C2_TEST_SECRET; do
        eval "state=\${${v}+set}"
        if [ "$state" = "set" ]; then echo "LEAKED:$v"; fi
      done
      echo "OVERRIDE:${HAL_C2_ACP_MCP_URL:-missing}"
      echo "ERL:$(fake_erl)"
      echo "PATH:$PATH"
      """

      # 1. Owned Subprocess (scope: false)
      {:ok, owned} =
        Subprocess.start(
          ["sh", "-c", probe_script],
          scope: false,
          env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:4444"}]
        )

      owned_lines = collect_subprocess_lines(owned)
      assert_clean_probe!(owned_lines, erts_bin, rel_bin, user_bin, "http://127.0.0.1:4444")

      # 2. Bare executable resolution through owned Subprocess (scope: false)
      {:ok, bare} = Subprocess.start(["fake_erl"], scope: false)
      assert collect_subprocess_lines(bare) == ["user-toolchain"]

      # 3. Durable Subprocess (if enabled on this host)
      if HalC2.Subprocess.Durable.enabled?() do
        {:ok, durable} =
          Subprocess.start(
            ["sh", "-c", probe_script],
            durable: "env-test-#{System.unique_integer([:positive])}",
            scope: false,
            env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:5555"}]
          )

        durable_lines = collect_subprocess_lines(durable)
        assert_clean_probe!(durable_lines, erts_bin, rel_bin, user_bin, "http://127.0.0.1:5555")
      end

      # 4. System.cmd with Env.for_system_cmd (as used by HalC2.Editors)
      {cmd_out, 0} =
        System.cmd("/bin/sh", ["-c", probe_script],
          env: Env.for_system_cmd([{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:6666"}])
        )

      assert_clean_probe!(
        String.split(cmd_out, "\n", trim: true),
        erts_bin,
        rel_bin,
        user_bin,
        "http://127.0.0.1:6666"
      )

      # 5. HalC2.Git (git hooks inherit this env)
      hook_git = Path.join(tmp_dir, "fake_git")
      write_exe!(hook_git, "#!/bin/sh\n" <> probe_script)
      prev_git = Application.get_env(:hal_c2, :git_command)
      Application.put_env(:hal_c2, :git_command, hook_git)

      on_exit(fn ->
        if prev_git,
          do: Application.put_env(:hal_c2, :git_command, prev_git),
          else: Application.delete_env(:hal_c2, :git_command)
      end)

      {:ok, %{status: 0, out: git_out}} =
        HalC2.Git.run(tmp_dir, ["status"], env: [{"HAL_C2_ACP_MCP_URL", "http://127.0.0.1:7777"}])

      assert_clean_probe!(
        String.split(git_out, "\n", trim: true),
        erts_bin,
        rel_bin,
        user_bin,
        "http://127.0.0.1:7777"
      )
    end
  end

  defp assert_clean_probe!(lines, erts_bin, rel_bin, user_bin, expected_override) do
    leaked = Enum.filter(lines, &String.starts_with?(&1, "LEAKED:"))
    assert leaked == [], "expected no leaked vars, got: #{inspect(leaked)}"
    assert "OVERRIDE:#{expected_override}" in lines
    assert "ERL:user-toolchain" in lines

    path_line = Enum.find(lines, &String.starts_with?(&1, "PATH:"))
    assert is_binary(path_line)

    path_entries =
      path_line |> String.replace_prefix("PATH:", "") |> String.split(":", trim: true)

    refute erts_bin in path_entries
    refute rel_bin in path_entries
    assert user_bin in path_entries
  end

  defp collect_subprocess_lines(sub, acc \\ []) do
    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        collect_subprocess_lines(sub, acc ++ lines)

      {:subprocess_offset, ^reader, _offset} ->
        collect_subprocess_lines(sub, acc)

      {:subprocess_eof, ^reader} ->
        Subprocess.stop(sub)
        acc
    after
      5_000 ->
        Subprocess.stop(sub)
        flunk("timed out waiting for subprocess output; got: #{inspect(acc)}")
    end
  end

  defp write_exe!(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp restore_env_on_exit(keys) do
    saved = Map.new(keys, fn key -> {key, System.get_env(key)} end)

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> System.delete_env(key)
        {key, val} -> System.put_env(key, val)
      end)
    end)
  end
end

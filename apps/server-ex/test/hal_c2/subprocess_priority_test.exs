defmodule HalC2.Subprocess.PriorityTest do
  # Changes app env the agent's exec chain reads.
  use ExUnit.Case, async: false

  alias HalC2.Subprocess.Priority
  alias HalC2.Test.Loaderless

  setup do
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_nice_probe) end)
  end

  # The nice a program started through `Priority.wrap/1` reports for itself, and the one a
  # program started without it inherits.
  defp nices do
    own = ["sh", "-c", "ps -o nice= -p $$"]
    {wrapped, 0} = run(Priority.wrap(own))
    {plain, 0} = run(own)
    {wrapped, plain}
  end

  defp run([cmd | args]) do
    {out, status} = System.cmd(cmd, args)
    {out |> String.trim() |> String.to_integer(), status}
  end

  test "an agent inheriting a raised nice starts at 10 above where it would be" do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo -4")
    {wrapped, plain} = nices()
    assert wrapped == min(plain + 14, 19)
  end

  test "an agent inheriting nice 10 or more keeps it" do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo 15")
    {wrapped, plain} = nices()
    assert wrapped == plain
  end

  test "an inherited nice that cannot be read counts as 0" do
    Application.put_env(:hal_c2, :agent_nice_probe, "false")
    {wrapped, plain} = nices()
    assert wrapped == min(plain + 10, 19)
  end

  @tag :tmp_dir
  test "an agent still starts when nice is not on PATH", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo -4")
    File.ln_s!(System.find_executable("sh"), Path.join(dir, "sh"))
    [cmd | args] = Priority.wrap(["sh", "-c", "echo started"])

    assert {"started\n", 0} = System.cmd(cmd, args, env: [{"PATH", dir}])
  end

  test "the program keeps the pid it was started with" do
    {out, 0} =
      System.cmd("sh", [
        "-c",
        ~S(echo $$; exec "$@"),
        "sh" | Priority.wrap(["sh", "-c", "echo $$"])
      ])

    [outer, inner] = String.split(out, "\n", trim: true)
    assert outer == inner
  end

  # A program the spawner could not exec fails the way Exile's spawner reports
  # one, so every caller reads the same "could not start".
  test "a program missing from PATH fails as one that could not be started" do
    [cmd | args] = Priority.wrap(["hal-c2-no-such-program"])

    assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
    assert out =~ "[spawner] execvp(): failed"
    assert out =~ "hal-c2-no-such-program"
  end

  @tag :tmp_dir
  test "a missing path, a non-executable file and a script whose interpreter is gone fail as one that could not be started",
       %{tmp_dir: dir} do
    missing = Path.join(dir, "no-such-program")

    plain = Path.join(dir, "plain-file")
    File.write!(plain, "not a program\n")
    File.chmod!(plain, 0o644)

    bad = Path.join(dir, "bad-interpreter")
    File.write!(bad, "#!/nonexistent/hal-c2-no-interpreter\n")
    File.chmod!(bad, 0o755)

    gone_env = Path.join(dir, "gone-env")
    File.write!(gone_env, "#!/nonexistent/hal-c2-no-env sh\n")
    File.chmod!(gone_env, 0o755)

    for program <- [missing, plain, bad, gone_env] do
      [cmd | args] = Priority.wrap([program])
      assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
      assert out =~ "[spawner] execvp(): failed"
      assert out =~ program
    end
  end

  @tag :tmp_dir
  test "a script whose interpreter is there still starts", %{tmp_dir: dir} do
    direct = Path.join(dir, "direct-script")
    File.write!(direct, "#!/bin/sh\necho started\n")
    File.chmod!(direct, 0o755)

    env = Path.join(dir, "env-script")
    File.write!(env, "#!/usr/bin/env sh\necho started\n")
    File.chmod!(env, 0o755)

    spaced = Path.join(dir, "spaced-script")
    File.write!(spaced, "#! /bin/sh\necho started\n")
    File.chmod!(spaced, 0o755)

    for program <- [direct, env, spaced] do
      [cmd | args] = Priority.wrap([program])
      assert {"started\n", 0} = System.cmd(cmd, args, stderr_to_stdout: true)
    end
  end

  # `env` is there, but what it runs is not: a script naming a gone program after
  # `#!/usr/bin/env` (an npm-installed `claude` without node) cannot be started.
  @tag :tmp_dir
  test "a script whose env interpreter cannot find its program fails as one that could not be started",
       %{tmp_dir: dir} do
    script = Path.join(dir, "env-missing")
    File.write!(script, "#!/usr/bin/env hal-c2-no-such-program\n")
    File.chmod!(script, 0o755)

    [cmd | args] = Priority.wrap([script])
    assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
    assert out =~ "[spawner] execvp(): failed"
    assert out =~ script
  end

  # Windows has no `sh` to run either prelude.
  test "a program on Windows is started as it is" do
    HalC2.Test.Env.put_app(:os_type, {:win32, :nt})
    argv = ["claude.exe", "--print"]
    assert Priority.checked(argv) == argv
    assert Priority.wrap(argv) == argv
  end

  # Adapters take an inherited variable away with `env -u`; the program `env` runs
  # is the one that has to start (hal-c2/hal-c2#2794).
  @tag :tmp_dir
  test "a program run through env -u is checked, not env", %{tmp_dir: dir} do
    bad = Path.join(dir, "bad-interpreter")
    File.write!(bad, "#!/nonexistent/hal-c2-no-interpreter\n")
    File.chmod!(bad, 0o755)

    good = Path.join(dir, "good-script")
    File.write!(good, "#!/bin/sh\necho \"started ${HAL_C2_GONE-unset}\"\n")
    File.chmod!(good, 0o755)

    for env <- ["env", System.find_executable("env")] do
      [cmd | args] = Priority.wrap([env, "-u", "HAL_C2_GONE", "--", bad])
      assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
      assert out =~ "[spawner] execvp(): failed"
      assert out =~ bad

      [cmd | args] = Priority.wrap([env, "-u", "HAL_C2_GONE", good])

      assert {"started unset\n", 0} =
               System.cmd(cmd, args, env: [{"HAL_C2_GONE", "x"}], stderr_to_stdout: true)
    end
  end

  # The interpreter after `#!` may be a script itself, which the kernel runs through
  # its own interpreter in turn. In a short folder: the kernel reads only so much of a
  # `#!` line.
  test "a script whose interpreter's interpreter is gone fails as one that could not be started" do
    dir = Path.join(System.tmp_dir!(), "hp#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    orphan = Path.join(dir, "orphan-interpreter")
    File.write!(orphan, "#!/nonexistent/hal-c2-no-interpreter\n")
    File.chmod!(orphan, 0o755)
    bad = Path.join(dir, "bad-script")
    File.write!(bad, "#!#{orphan}\n")
    File.chmod!(bad, 0o755)

    [cmd | args] = Priority.wrap([bad])
    assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
    assert out =~ "[spawner] execvp(): failed"
    assert out =~ bad

    interpreter = Path.join(dir, "script-interpreter")
    File.write!(interpreter, "#!/bin/sh\necho started\n")
    File.chmod!(interpreter, 0o755)
    good = Path.join(dir, "good-script")
    File.write!(good, "#!#{interpreter}\n")
    File.chmod!(good, 0o755)

    [cmd | args] = Priority.wrap([good])
    assert {"started\n", 0} = System.cmd(cmd, args, stderr_to_stdout: true)
  end

  # `env -S` splits its string into the program and its arguments, in a script's
  # `#!` line (an npm-installed `claude` asking node for flags) or as a command.
  @tag :tmp_dir
  test "the program env -S runs is checked, not env", %{tmp_dir: dir} do
    missing = Path.join(dir, "env-split-missing")
    File.write!(missing, "#!/usr/bin/env -S hal-c2-no-such-program --no-warnings\n")
    File.chmod!(missing, 0o755)

    for argv <- [
          [missing],
          ["env", "-S", "hal-c2-no-such-program --no-warnings"],
          ["env", "-Shal-c2-no-such-program --no-warnings"],
          ["env", "--split-string=HAL_C2_X=1 hal-c2-no-such-program"]
        ] do
      [cmd | args] = Priority.wrap(argv)
      assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
      assert out =~ "[spawner] execvp(): failed"
    end

    script = Path.join(dir, "env-split")
    File.write!(script, "#!/usr/bin/env -S sh -e\necho started\n")
    File.chmod!(script, 0o755)

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    only_here = Path.join(bin, "hal-c2-only-here")
    File.write!(only_here, "#!/bin/sh\necho started\n")
    File.chmod!(only_here, 0o755)

    # The last two are `env`'s to run: a PATH it sets, and quotes the check does not
    # split.
    for argv <- [
          [script],
          ["env", "-S", "PATH=#{bin}:/usr/bin:/bin hal-c2-only-here"],
          ["env", "-S", "sh -c 'echo started'"]
        ] do
      [cmd | args] = Priority.wrap(argv)
      assert {"started\n", 0} = System.cmd(cmd, args, stderr_to_stdout: true)
    end
  end

  # `env PATH=…` finds its program on that PATH, not the one the check sees.
  @tag :tmp_dir
  test "a program env finds on a PATH it sets still starts", %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    program = Path.join(bin, "hal-c2-only-here")
    File.write!(program, "#!/bin/sh\necho started\n")
    File.chmod!(program, 0o755)

    [cmd | args] = Priority.wrap(["env", "PATH=#{bin}:/usr/bin:/bin", "hal-c2-only-here"])
    assert {"started\n", 0} = System.cmd(cmd, args, stderr_to_stdout: true)
  end

  # No `exec` runs a builtin: like the spawner, the prelude reports one no PATH
  # entry carries as a program that could not be started.
  test "a shell builtin fails as one that could not be started" do
    [cmd | args] = Priority.wrap([":"])

    assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
    assert out =~ "[spawner] execvp(): failed"
  end

  # What the check cannot see, such as an ELF file whose loader is missing, still
  # ends as the spawner's report when the shell's own `exec` of it fails; a program
  # that starts keeps its own exit status, 127 included.
  @tag :tmp_dir
  test "a program whose exec fails past the check fails as one that could not be started",
       %{tmp_dir: dir} do
    exec_fails_past_the_check(dir, &Priority.checked/1)
  end

  # The same behind `nice`, which would otherwise exit 127 itself (hal-c2/hal-c2#2930).
  @tag :tmp_dir
  test "a program whose exec fails under nice fails as one that could not be started",
       %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo 0")
    exec_fails_past_the_check(dir, &Priority.wrap/1)
  end

  # What an adapter puts in front of its program, `env` found on PATH or by its path.
  defp env_forms do
    [
      [],
      ["env", "-u", "HAL_C2_GONE"],
      [System.find_executable("env"), "-u", "HAL_C2_GONE", "-uHAL_C2_X", "--unset=HAL_C2_Y"],
      ["env", "HAL_C2_SET=a b"],
      ["env", "PATH=#{System.get_env("PATH")}"],
      ["env", "-u", "HAL_C2_GONE", "--", "HAL_C2_SET=a b"]
    ]
  end

  defp exec_fails_past_the_check(dir, launch) do
    if orphan = Loaderless.copy(Path.join(dir, "no-loader")) do
      # Word for word the same, whatever stands in front (hal-c2/hal-c2#3840).
      outs =
        for env <- env_forms() do
          [cmd | args] = launch.(env ++ [orphan, "--flag"])
          assert {out, 125} = System.cmd(cmd, args, stderr_to_stdout: true)
          out |> String.split("\n", trim: true) |> List.last()
        end

      assert Enum.uniq(outs) == ["[spawner] execvp(): failed: cannot start '#{orphan}'"]
    end

    for env <- env_forms(), status <- [125, 126, 127] do
      [cmd | args] = launch.(env ++ ["sh", "-c", "exit #{status}"])
      assert {"", ^status} = System.cmd(cmd, args, stderr_to_stdout: true)
    end
  end

  # `env` takes its variables away and sets its own, and the program otherwise starts as
  # without one: its pid, group, nice, ignored signals, open files, stdin, arguments and
  # every other variable, also those named like the prelude's own (hal-c2/hal-c2#3840).
  @tag :tmp_dir
  test "a program behind env starts as it does without one", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo 0")
    typed = Path.join(dir, "typed")
    File.write!(typed, "typed\n")

    # A shell with a signal ignored and a file open becomes the launch, and the program
    # says what it was given.
    outer = ~S(trap '' HUP; typed=$1; shift; echo $$; exec "$@" <"$typed" 7</dev/null)

    report = ~S"""
    echo $$; ps -o pgid=,nice= -p $$; grep SigIgn /proc/$$/status 2>/dev/null
    ls /dev/fd | wc -l; cat; printf '<%s>' "$@"; echo; echo environment; exec env
    """

    words = ["a b", "", "q'\"$x`\\", "two\nlines", "*"]
    given = for name <- ~w(HAL_C2_GONE HAL_C2_X HAL_C2_Y HAL_C2_SET c d i k n), do: {name, "kept"}

    started = fn launch, env ->
      argv = launch.(env ++ ["sh", "-c", report, "sh" | words])

      {out, 0} =
        System.cmd("sh", ["-c", outer, "outer", typed | argv], env: given, stderr_to_stdout: true)

      [said, environment] = String.split(out, "environment\n", parts: 2)
      [outer_pid, pid, ps | rest] = String.split(said, "\n")
      [group, nice] = String.split(ps)
      assert pid == outer_pid
      # The port that started the outer shell gave it its group.
      assert group == pid

      # `_` is the shell's own note of what it ran last, and `SHLVL` counts shells.
      variables =
        for line <- String.split(environment, "\n", trim: true),
            [name, value] <- [String.split(line, "=", parts: 2)],
            name not in ~w(_ SHLVL),
            into: %{},
            do: {name, value}

      {{nice, rest}, variables}
    end

    for launch <- [&Priority.checked/1, &Priority.wrap/1] do
      {how, variables} = started.(launch, [])
      assert {_, [_, _ | _]} = how
      assert Enum.join(elem(how, 1), "\n") =~ "typed\n" <> Enum.map_join(words, &"<#{&1}>")
      for {name, value} <- given, do: assert(variables[name] == value)

      assert {^how, left} =
               started.(launch, ["env", "-u", "HAL_C2_GONE", "-uHAL_C2_X", "--unset=HAL_C2_Y"])

      assert left == Map.drop(variables, ~w(HAL_C2_GONE HAL_C2_X HAL_C2_Y))

      assert {^how, set} = started.(launch, ["env", "HAL_C2_SET=a b", "c=mine"])
      assert set == Map.merge(variables, %{"HAL_C2_SET" => "a b", "c" => "mine"})
    end
  end

  # What a shell would add or change itself is `env`'s alone: no shell runs behind it.
  test "a program env gives an emptied environment, or a shell's own variables, gets just that" do
    path = System.find_executable("env")

    for launch <- [&Priority.checked/1, &Priority.wrap/1] do
      [cmd | args] = launch.(["env", "-i", "HAL_C2_SET=1", path])
      assert {"HAL_C2_SET=1\n", 0} = System.cmd(cmd, args, stderr_to_stdout: true)

      [cmd | args] = launch.(["env", "-u", "PWD", "A-B=1", path])
      assert {out, 0} = System.cmd(cmd, args, stderr_to_stdout: true)
      refute out =~ ~r/^PWD=/m
      assert out =~ ~r/^A-B=1$/m
    end
  end

  # ...while a builtin shadowed by a program on PATH still runs that program.
  test "a builtin shadowed by a program on PATH still runs" do
    [cmd | args] = Priority.wrap(["true"])

    assert {"", 0} = System.cmd(cmd, args, stderr_to_stdout: true)
  end
end

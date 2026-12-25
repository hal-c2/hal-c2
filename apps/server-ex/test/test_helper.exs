HalC2.Test.StopSignal.fail_run()

# Prints what holds the VM's memory once a run grows past 2 GiB (hal-c2#2675).
HalC2.Test.MemoryWatch.start()

# A machine's own shell startup is not a test's: it may outlast a wait. A test that cares sets its own.
System.put_env("SHELL", "/bin/sh")

# Only the CLIs a test puts on the PATH are candidates, never this machine's own.
Application.put_env(
  :hal_c2,
  :provider_cli_skip_dirs,
  String.split(System.get_env("PATH") || "", ":")
)

# Exile binds a Unix socket under `System.tmp_dir!()`. Fall back to a short per-run
# directory when an inherited TMPDIR would push that path past `sockaddr_un` (hal-c2#2091).
HalC2.Test.TmpDir.ensure_short!()
HalC2.Test.TmpDir.own_egress!()

# Tests tagged :codex or :claude drive the real provider CLIs; run them with
# `mix test --include codex` / `--include claude`. Tests tagged :systemd_scope drive
# the host's real `systemd --user` manager; run them with `mix test --include systemd_scope`.
# Tests tagged :parity compare against output HAL-C2 produced before the MC, from real
# data; see HalC2.Projection.ShellParityTest.
# `HAL_C2_TEST_SLOWEST=25` ends the run with the 25 slowest tests and modules.
slowest = if HalC2.Test.SlowestFormatter.count() > 0, do: [HalC2.Test.SlowestFormatter], else: []
# `HAL_C2_TEST_TRACE=<file>` notes each test's start and end there, for a run that never ends.
trace = if HalC2.Test.TraceFormatter.path(), do: [HalC2.Test.TraceFormatter], else: []

ExUnit.start(
  # Scaled with the waits on subprocess work (`HalC2.Test.Wait`, hal-c2#2112).
  timeout: round(60_000 * HalC2.Test.Wait.scale()),
  # ExUnit's own 100 ms is short of what a busy machine takes to run a process.
  assert_receive_timeout: HalC2.Test.Wait.ms(),
  exclude: [:codex, :claude, :opencode, :parity, :backlog, :systemd_scope],
  formatters: [ExUnit.CLIFormatter | slowest ++ trace]
)

# Keep the MC's git include, if we run inside one, out of the tests.
HalC2.Test.GitEnv.scrub()
# The launch arguments of the developer's own Codex are not a test's.
System.delete_env("HAL_C2_CODEX_LAUNCH_ARGS")
# The live tests keep the sign-in they were started with (`mix test --include claude`).
unless Enum.any?(ExUnit.configuration()[:include], &(&1 == :claude or match?({:claude, _}, &1))),
  do: HalC2.Test.ClaudeEnv.scrub()

# `tmp` holds the tests' scratch folders and sits inside the checkout: git must not find
# the checkout from them, or a git action under test would commit and push the developer's work.
System.put_env("GIT_CEILING_DIRECTORIES", Path.expand("../tmp", __DIR__))

# The Gherkin specification runs only when asked for (`mix features`, or
# `HAL_C2_FEATURES=threads/*.feature mix test --only cucumber`), so a plain
# `mix test <file>` stays quick. `@backlog` and `@backlog-mc` scenarios are left out unless
# HAL_C2_FEATURES_BACKLOG=1 (`mix features --backlog`): they name behaviour the
# MC does not have yet, and fail until it does.
if globs = System.get_env("HAL_C2_FEATURES") do
  HalC2.Test.Features.compile!(String.split(globs, ","),
    backlog: System.get_env("HAL_C2_FEATURES_BACKLOG") in ["1", "true"]
  )
end

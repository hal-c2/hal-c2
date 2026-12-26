# The stateful property tests (`mix prop`), GPL-3.0 (LICENSE.md). See README.md for
# what belongs here and how to write one.
#
# PROPCHECK_NUMTESTS raises or lowers the number of cases every property runs, such
# as 1000 before a release or 20 while writing a model.
HalC2.Test.StopSignal.fail_run()
HalC2.Test.TmpDir.ensure_short!()
HalC2.Test.TmpDir.own_egress!()

# One counterexample file per property, so runs sharing a checkout don't empty one
# another's store.
HalC2.Prop.CounterExamples.install(Path.join(Path.dirname(Mix.Project.build_path()), "propcheck"))

ExUnit.start(
  exclude: [:slow],
  assert_receive_timeout: HalC2.Test.Wait.ms(),
  formatters: [ExUnit.CLIFormatter, HalC2.Prop.CounterExamples.Formatter]
)

# Keep the MC's git include, if we run inside one, out of the tests.
HalC2.Test.GitEnv.scrub()
HalC2.Test.ClaudeEnv.scrub()
# The launch arguments of the developer's own Codex are not a test's.
System.delete_env("HAL_C2_CODEX_LAUNCH_ARGS")

# Before anything starts distribution: reaches the MCs a test names as members do
# (`HalC2.Prop.Epmd`), and every other node as `:erl_epmd` does.
Application.put_env(:kernel, :epmd_module, HalC2.Prop.Epmd)

# Only the CLIs a model puts on the PATH are candidates, never this machine's own.
Application.put_env(
  :hal_c2,
  :provider_cli_skip_dirs,
  String.split(System.get_env("PATH") || "", ":")
)

# Scratch homes sit in `tmp` inside the checkout; git must not find the checkout from them.
System.put_env("GIT_CEILING_DIRECTORIES", Path.expand("../tmp", __DIR__))

import Config

# Tests start the pieces they need under their own supervisors.
config :hal_c2, start_mc: false, durable_programs: false

# Tests never run the user's login shell (`HalC2.LoginShell`); steps start a fake one.
config :hal_c2, login_shell: false

# Tests never touch the host's real systemd user manager unless a test opts in
# (with `@tag :systemd_scope`) or installs a fake runner (`HalC2.Test.FakeSystemd`).
config :hal_c2, scope_runner: :disabled

# Nothing is mounted unless a test starts `HalC2.MachineFiles` itself; peers have no
# config and leave it off too.
config :hal_c2, machine_files: false

# A test with no `:home` of its own would note its file saves in this machine's MC, and
# sweep that one's (`HalC2.FileSave`); tests of the notes set both.
config :hal_c2, file_save_notes: false
# Nor would its remembered pull request reads (`HalC2.PullRequests.SavedReads`).
config :hal_c2, save_pull_request_reads: false
config :logger, level: :warning

# Editor launches never ask this machine's systemd for a desktop session; tests of that
# name a fake.
config :hal_c2, editor_systemctl: false

# Nor do they ask this machine's file manager to show a file.
config :hal_c2, editor_gdbus: false

# Text generation never reaches a real model; tests that need it set a fake.
config :hal_c2,
  text_claude_command: "hal-c2-test-no-claude",
  text_codex_command: "hal-c2-test-no-codex"

# A pairing link printed in a test never depends on the terminal the tests run in.
config :hal_c2, pair_columns: nil

# No test runs this machine's `claude` (its health check reads and rewrites
# `~/.claude.json`); tests that need one set `:claude_command` to a fake.
config :hal_c2, claude_default_command: ["hal-c2-test-no-claude"]

# No test runs this machine's `codex`; tests that need one set `:codex_command` to a fake.
config :hal_c2, codex_default_command: ["hal-c2-test-no-codex", "app-server"]

# Nothing asks this machine's mise which CLIs it runs; tests that need it set a fake. The
# test helpers leave the machine's own PATH out of the search (`:provider_cli_skip_dirs`).
config :hal_c2, provider_cli_mise: false

# Triage never fetches HAL-C2's source from GitHub; tests that fetch point this at a
# local repository.
config :hal_c2, triage_source_url: "hal-c2-test-no-triage-source"

# No Expo credential of this machine's is ever sent to Expo; tests that sign in point this
# at a fake.
config :hal_c2, expo_graphql_url: "http://127.0.0.1:9/graphql"

# Provider update checks never reach the npm registry.
config :hal_c2, provider_update_checks: false

# Claude's reset credits are never asked for, nor this machine's Claude login read; tests
# that need them point this at a fake server and CLAUDE_CONFIG_DIR at a fake login.
config :hal_c2, claude_reset_credits_url: nil

# A redemption's limits are read again at once when a read fails.
config :hal_c2, reset_confirm_waits_ms: [0, 0]

# A name published over Tailscale is never asked for on the machine's own tailnet; tests
# that publish one front it themselves (`HalC2.Test.TailnetFront`).
config :hal_c2, tailscale_probe: [connect: {"127.0.0.1", 1}, ms: 100]

# Usage pricing never fetches the LiteLLM table; tests that price point this at a file.
config :hal_c2, usage_rates_url: "hal-c2-test-no-usage-rates.json"

# The model manifest is never fetched from GitHub; tests that refresh it point this
# at a file.
config :hal_c2, model_manifest_url: "hal-c2-test-no-model-manifest.json"

# The background policy never reads this machine's power supplies; tests that do
# point this at a directory of fake ones.
config :hal_c2, power_supply_dir: nil

# Nothing keeps this machine awake (`HalC2.KeepAwake`); tests that need it set a fake.
config :hal_c2, keep_awake: false

# fj's stored credentials are never read from this machine; tests that need them
# point this at their own keys.json.
config :hal_c2, fj_keys_paths: []

# Provider model lists are never read again on a clock; tests that need it start
# `HalC2.ModelRefresh` with their own interval.
config :hal_c2, model_refresh_ms: false

# Codex's login files are not looked at on a clock either; tests that need it start
# `HalC2.Codex.LoginWatch` with their own interval.
config :hal_c2, codex_login_check_ms: false

# No test's MC reads the machine's drives on a timer (`HalC2.Drives`); a test looks itself.
config :hal_c2, drives_check_ms: false

# The cluster process never gossips on its own clock; tests that need it send it
# `:gossip`.
config :hal_c2, cluster_gossip: :timer.hours(24)

# Every Windows editor scenario fakes its own `reg`, so none may see another's answer.
config :hal_c2, windows_editor_cache_ms: 0

# Editor scans are not kept between scenarios, and only the scenario's own folders are
# searched for editors off the PATH, never this machine's /usr/bin.
config :hal_c2, editor_scan_cache_ms: 0, editor_system_dirs: []

# Each scenario's MC has a fresh home; the Mermaid helper's font choice is kept in one
# place for them all, so only the first drawing of a run scans the system's fonts.
config :hal_c2, mermaid_font_cache: Path.join(System.tmp_dir!(), "hal-c2-test-mermaid")

# A turn's diff shows everything when git takes too long to say what a pull brought in;
# on a loaded machine a test would see that instead of what it checks.
config :hal_c2, checkpoint_turn_start_timeout_ms: 60_000

# Which models Pi writes text with is left unknown after 5 s, which a busy CI runner can take.
config :hal_c2, pi_text_models_ms: 60_000

# An OpenCode 2 fake that lists no models is asked again at once.
config :hal_c2, opencode_catalog_pause_ms: 10

# A check of a registry agent does not wait for commands its fake announces late; a test
# of that wait sets its own.
config :hal_c2, acp_check_limits: %{commands_ms: 0}

# The machine's own managed policy is never read, and this build alone lets the app
# environment say where one is, who must own it and what is deployed natively
# (`HalC2.ManagedPolicy`).
config :hal_c2, managed_policy_seam: true

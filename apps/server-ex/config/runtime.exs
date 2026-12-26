import Config

# Where the MC keeps its files (`HalC2.Paths`). `HAL_C2_MC_HOME` is a root for the
# MC alone; `HAL_C2_HOME` is the HAL-C2 root shared with other HAL-C2 installs, which
# `HalC2.Paths` ignores when it names an old home (`~/.t3`, `~/.hal-c2`). With neither,
# a release uses the XDG directories. A checkout ignores the HAL_C2_HOME a dev server
# or agent may have exported: its own `.hal-c2` wins (config.exs). T3CODE_HOME and
# T3_HOME only say where to migrate from (`HalC2.Migration`). Tests ignore both and
# stay in the checkout's `.hal-c2`, so a shell that exported a scratch MC's home (as
# AGENTS.md's test-data recipe does) never has a test open that MC's store.
present = fn name -> if (value = System.get_env(name)) not in [nil, ""], do: value end

home =
  cond do
    # `mix hal_c2.server --home-dir`, which wins over both variables.
    flag = Application.get_env(:hal_c2, :flag_home) -> flag
    config_env() == :test -> nil
    dir = present.("HAL_C2_MC_HOME") -> {:mc, dir}
    root = config_env() == :prod && present.("HAL_C2_HOME") -> {:root, root}
    true -> nil
  end

if home, do: config(:hal_c2, home: home)

# The user's variables for an MC the background service starts, before any is read below:
# every unit sets HAL_C2_WAIT_FOR_HOME, and a release run in a terminal does not. An update
# without a restart runs this file again in an MC that has them already, and whose launch
# variables are gone (`HalC2.Service.claim_launch/0`). An MC from before that has its launch
# variables still but, on the old version's modules, no `HalC2.Service.Env`: it gets the
# user's at its next restart.
if config_env() != :test and System.get_env("HAL_C2_WAIT_FOR_HOME") == "1" and
     Code.ensure_loaded?(HalC2.Service.Env),
   do: HalC2.Service.Env.load(home || if(config_env() == :dev, do: :dev))

if port = present.("HAL_C2_MC_PORT"),
  do: config(:hal_c2, port: String.to_integer(port), port_configured: true)

# The address to bind, loopback by default; a LAN or tailnet address lets other devices pair.
# `HAL_C2_MC_HOST` sits alongside `HAL_C2_MC_PORT`; `HAL_C2_HOST`, the name earlier
# installs used for it, is the fallback.
if host = present.("HAL_C2_MC_HOST") || present.("HAL_C2_HOST"),
  do: config(:hal_c2, host: host)

# A scratch MC on a copy of real data, whose projects are real checkouts, does nothing nobody
# asked for: no restart continuations or requeued runs (`HalC2.Orchestration.Recovery`), no
# limit resumes (`HalC2.Orchestration.LimitRecovery`), no idle compactions
# (`HalC2.Claude.IdleCompaction`), no boot pulls (`HalC2.Projects`), no
# background fetches (`HalC2.Vcs.Watch`), no scheduled runs (`HalC2.ScheduledTasks`).
if System.get_env("HAL_C2_MC_NO_AUTO_ACTIONS") in ~w(1 true),
  do: config(:hal_c2, auto_actions: false)

# The most tokens of history a handoff takes (`HalC2.Orchestration.Handoff`), which keeps it
# within 1,024 to 64,000. A value that is no whole number leaves the MC's own.
with cap when is_binary(cap) <- present.("HAL_C2_CONTEXT_HANDOFF_TOKEN_CAP"),
     {tokens, ""} <- Integer.parse(cap),
     do: config(:hal_c2, handoff_token_cap: tokens)

# The local trace file (`HalC2.Traces`). Sending client spans on to a collector
# is the observability plugin's job, configured in its settings, not here.
if System.get_env("HAL_C2_TRACE") in ~w(1 true), do: config(:hal_c2, trace: true)

if System.get_env("HAL_C2_PROVIDER_EVENT_LOG") in ~w(1 true),
  do: config(:hal_c2, provider_event_log: true)

# The reusable development credential (docs/operations/development.md), dev builds only.
if config_env() == :dev do
  if token = System.get_env("HAL_C2_DEV_AUTH_TOKEN"), do: config(:hal_c2, dev_auth_token: token)
end

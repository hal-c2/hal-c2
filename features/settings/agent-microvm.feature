# Sources:
#   hal-c2/hal-c2#1971 (microVM containment tier)
#   "Clean-Room Requirements and System Design" (sealed VM, checked mounts, vsock egress)
#   docs/user/project-settings.md (Agent sandbox)
#   apps/server-ex/lib/hal_c2/agent_sandbox/micro_vm.ex and micro_vm/mounts.ex
#   native/agent-microvm/src/main.rs
#   apps/server-ex/priv/agent-microvm/build.sh and guest_agent.py
#   Decisions:
#   - Cloud Hypervisor boots a pinned kernel and Alpine initramfs with two vCPUs and 1 GiB.
#   - There is no emulated network device. Stdio, control, MCP and the MC's egress proxy use vsock.
#   - The host canonicalizes every mount path and rejects workspace symlink escapes.
#   - virtiofsd enforces read-only and read-write-no-delete; the provider has no guest mount capability.
#   - The image lives in the MC cache and is built from pinned, checksum-verified inputs.
#   - A machine without KVM or the image skips the real-VM scenarios with the reason. Fail-closed
#     behavior is also unit-tested so a machine without KVM still proves that no fallback occurs.

Feature: Running agents in a microVM
  A project can put its provider process behind a guest kernel while keeping its usual stdio,
  workspace and allowlisted network access.

  Background:
    Given a connected environment "laptop" with the project "shop"

  @mc
  Scenario: A microVM agent keeps its stdio and obeys its mount policies
    Given "shop" runs its agents in a microVM
    When a microVM agent of "shop" checks its mounts and stdio
    Then its stdin reached the guest and its stdout reached the MC
    And the read-only mount rejected writes
    And the read-write-no-delete mount allowed writes but rejected deletion and renaming
    And the single-file mount stayed writable without exposing its siblings
    And the guest has its own provider runtimes
    And the guest has no network device

  @mc
  Scenario: A microVM agent's egress crosses the MC's proxy over vsock
    Given "shop" runs its agents in a microVM
    And "shop" allows its microVM agent to reach a test host
    When a microVM agent of "shop" connects through its proxy and directly
    Then the proxied connection reached the test host
    And the direct connection failed because the guest has no network device

  @mc
  Scenario: A microVM agent cannot reach a host outside its allowlist
    Given "shop" runs its agents in a microVM
    When a microVM agent of "shop" connects to an unallowed test host
    Then the MC's proxy refused it

  @mc
  Scenario: A Codex adapter talks to its app-server in a microVM
    Given "shop" runs Codex in a microVM
    When a microVM Codex thread in "shop" runs a turn
    Then the Codex session ran in a microVM

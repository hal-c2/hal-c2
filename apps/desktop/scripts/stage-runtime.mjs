/**
 * Stages what the packaged hal-c2-ljos runs next to the binary:
 *   hal-c2-mc/    the Elixir MC release (apps/server-ex/_build/prod/rel/hal_c2,
 *                   or HAL_C2_MC_RELEASE); the shell's own launcher runs its
 *                   bin/hal_c2, so no Node host is staged
 *   bin/node        the Node the MC runs its JavaScript sidecars on
 *   licenses/node/  Node's LICENSE; the app's own notices beside it come from
 *                   third-party-licenses.ts, which the release runs after this
 *
 * In a release build (HAL_C2_RELEASE set) what is bundled is first held to
 * runtime-digests.json beside this script (checkRuntimes below), and anything
 * else fails the build. Outside a release build, whatever node runs this
 * script is staged.
 *
 * `--check` only checks: it needs no build, so `mise run release:runtimes`
 * runs it before the release builds anything.
 *
 * Usage: node stage-runtime.mjs <destination> | --check
 */
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeFSP from "node:fs/promises";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const scriptDir = NodePath.dirname(NodeURL.fileURLToPath(import.meta.url));
const repoRoot = NodePath.resolve(scriptDir, "../../..");
const argument = process.argv[2];
// oxlint-disable-next-line hal-c2/no-global-process-runtime -- Standalone packaging script has no Effect runtime.
const hostPlatform = NodeOS.platform();

if (argument === undefined) {
  throw new Error("Usage: stage-runtime.mjs <destination> | --check");
}

const mcRelease = NodePath.resolve(
  process.env.HAL_C2_MC_RELEASE?.trim() ||
    NodePath.join(repoRoot, "apps/server-ex/_build/prod/rel/hal_c2"),
);
const nodePrefix = NodePath.resolve(NodePath.dirname(process.execPath), "..");
const nodeLicense = NodePath.join(nodePrefix, "LICENSE");
const nodeExecutableName = hostPlatform === "win32" ? "node.exe" : "node";

function requireFile(path, hint) {
  if (!NodeFS.existsSync(path)) throw new Error(`${path} is missing. ${hint}`);
}

/**
 * Throws unless a release built here bundles the reviewed runtimes: the running
 * Node is mise.toml's version and, byte for byte, the official binary whose
 * sha256 runtime-digests.json records, with its LICENSE beside it; and the CEF
 * version Cargo.lock pins has an archive digest recorded for this platform
 * (release:desktop holds the archive the build downloaded to it).
 */
async function checkRuntimes() {
  const miseToml = NodeFS.readFileSync(NodePath.join(repoRoot, "mise.toml"), "utf8");
  const pinned = /^node\s*=\s*"([^"]+)"/m.exec(miseToml)?.[1];
  if (pinned === undefined) throw new Error("mise.toml does not pin a node version.");
  if (process.versions.node !== pinned) {
    throw new Error(
      `Release builds stage Node ${pinned} (mise.toml), not ${process.versions.node} (${process.execPath}). ` +
        "Build with `mise run release:desktop`, which puts the pinned Node first on PATH.",
    );
  }
  requireFile(nodeLicense, "Run with a Node install that ships its LICENSE.");
  const digests = JSON.parse(
    NodeFS.readFileSync(NodePath.join(scriptDir, "runtime-digests.json"), "utf8"),
  );
  if (digests.node.version !== pinned) {
    throw new Error(
      `runtime-digests.json records Node ${digests.node.version}, but mise.toml pins ${pinned}. ` +
        "Record the new version's digests (see docs/operations/release.md).",
    );
  }
  // oxlint-disable-next-line hal-c2/no-global-process-runtime -- As hostPlatform above.
  const platform = `${hostPlatform}-${NodeOS.arch()}`;
  const expected = digests.node.platforms[platform]?.binNodeSha256;
  if (expected === undefined) {
    throw new Error(
      `runtime-digests.json has no Node digest for ${platform}; refusing to stage an unverified Node.`,
    );
  }
  const sha256 = NodeCrypto.createHash("sha256");
  for await (const chunk of NodeFS.createReadStream(process.execPath)) sha256.update(chunk);
  const actual = sha256.digest("hex");
  if (actual !== expected) {
    throw new Error(
      `${process.execPath} is not the official Node ${pinned} binary for ${platform}: ` +
        `sha256 ${actual}, expected ${expected} (runtime-digests.json).`,
    );
  }

  const cargoLock = NodeFS.readFileSync(NodePath.join(scriptDir, "../Cargo.lock"), "utf8");
  // The crate's version is <its own>+<CEF's>.
  const cef = /^name = "cef"\nversion = "[^"+]*\+([^"]+)"$/m.exec(cargoLock)?.[1];
  if (cef === undefined) throw new Error("apps/desktop/Cargo.lock has no cef version.");
  if (digests.cef.version !== cef) {
    throw new Error(
      `runtime-digests.json records CEF ${digests.cef.version}, but Cargo.lock pins ${cef}. ` +
        "Record the new archive's digest (see docs/operations/release.md).",
    );
  }
  const archive = digests.cef.platforms[platform];
  if (!archive?.archive || !archive.sha256) {
    throw new Error(`runtime-digests.json has no CEF digest for ${platform}.`);
  }
  console.log(`Node ${pinned} and CEF ${cef} are the reviewed ones for ${platform}.`);
}

if (argument === "--check") {
  await checkRuntimes();
  process.exit();
}

const destination = NodePath.resolve(argument);
requireFile(
  NodePath.join(mcRelease, "bin/hal_c2"),
  "Build it in apps/server-ex with `MIX_ENV=prod mix release`.",
);
requireFile(nodeLicense, "Run with a Node install that ships its LICENSE.");
if (process.env.HAL_C2_RELEASE) await checkRuntimes();

await NodeFSP.rm(destination, { recursive: true, force: true });
await Promise.all([
  NodeFSP.mkdir(NodePath.join(destination, "bin"), { recursive: true }),
  NodeFSP.mkdir(NodePath.join(destination, "licenses/node"), { recursive: true }),
]);
await Promise.all([
  NodeFSP.cp(mcRelease, NodePath.join(destination, "hal-c2-mc"), {
    recursive: true,
    verbatimSymlinks: true,
  }),
  NodeFSP.copyFile(process.execPath, NodePath.join(destination, "bin", nodeExecutableName)),
  NodeFSP.copyFile(nodeLicense, NodePath.join(destination, "licenses/node/LICENSE")),
]);
if (hostPlatform !== "win32") {
  await NodeFSP.chmod(NodePath.join(destination, "bin", nodeExecutableName), 0o755);
}

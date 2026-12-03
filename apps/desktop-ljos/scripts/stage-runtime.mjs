/**
 * Stages what the packaged hal-c2-ljos runs next to the binary:
 *   hal-c2-mc/    the Elixir MC release (apps/server-ex/_build/prod/rel/hal_c2,
 *                   or HAL_C2_MC_RELEASE); the shell's own launcher runs its
 *                   bin/hal_c2, so no Node host is staged
 *   bin/node        the Node the MC runs its JavaScript sidecars on
 *   licenses/node/  Node's LICENSE; the app's own notices beside it come from
 *                   third-party-licenses.ts, which the release runs after this
 *
 * In a release build (HAL_C2_RELEASE set) the Node staged here is held to
 * mise.toml's pin and to runtime-digests.json beside this script: the exact
 * version, and the sha256 of bin/node in that version's official tarball
 * (verified against Node's SHASUMS256 when the digest was recorded). Any
 * other Node fails the build. Outside a release build, whatever node runs
 * this script is staged, as before.
 *
 * Usage: node stage-runtime.mjs <destination>
 */
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeFSP from "node:fs/promises";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const scriptDir = NodePath.dirname(NodeURL.fileURLToPath(import.meta.url));
const repoRoot = NodePath.resolve(scriptDir, "../../..");
const destinationArg = process.argv[2];
// oxlint-disable-next-line hal-c2/no-global-process-runtime -- Standalone packaging script has no Effect runtime.
const hostPlatform = NodeOS.platform();

if (destinationArg === undefined) {
  throw new Error("Usage: stage-runtime.mjs <destination>");
}

const destination = NodePath.resolve(destinationArg);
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
requireFile(
  NodePath.join(mcRelease, "bin/hal_c2"),
  "Build it in apps/server-ex with `MIX_ENV=prod mix release`.",
);
requireFile(nodeLicense, "Run with a Node install that ships its LICENSE.");

if (process.env.HAL_C2_RELEASE) {
  const miseToml = NodeFS.readFileSync(NodePath.join(repoRoot, "mise.toml"), "utf8");
  const pinned = /^node\s*=\s*"([^"]+)"/m.exec(miseToml)?.[1];
  if (pinned === undefined) throw new Error("mise.toml does not pin a node version.");
  if (process.versions.node !== pinned) {
    throw new Error(
      `Release builds stage Node ${pinned} (mise.toml), not ${process.versions.node}. ` +
        "Run the release under mise (`mise exec -- ...`) so the pinned Node stages itself.",
    );
  }
  const digests = JSON.parse(
    NodeFS.readFileSync(NodePath.join(scriptDir, "runtime-digests.json"), "utf8"),
  );
  if (digests.node.version !== pinned) {
    throw new Error(
      `runtime-digests.json records Node ${digests.node.version}, but mise.toml pins ${pinned}. ` +
        "Record the new version's digests (see docs/operations/release.md).",
    );
  }
  const platform = `${hostPlatform === "darwin" ? "darwin" : hostPlatform}-${NodeOS.arch()}`;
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
}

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

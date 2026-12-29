"""stage-runtime.mjs --check refuses, before anything is built, every runtime a release must not bundle."""

import hashlib
import json
import pathlib
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("stage-runtime.mjs")


class StageRuntime(unittest.TestCase):
    """Each test gets a checkout whose pins and digests are of a Node of its own, then breaks one."""

    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        cls.root = pathlib.Path(scratch.name).resolve()
        facts = "JSON.stringify([process.execPath, process.versions.node, `${process.platform}-${process.arch}`])"
        node, cls.version, cls.platform = json.loads(
            subprocess.run(["node", "-p", facts], capture_output=True, text=True, check=True).stdout
        )
        cls.node = cls.root / "node/bin/node"
        cls.node.parent.mkdir(parents=True)
        shutil.copy(node, cls.node)
        cls.sha256 = hashlib.sha256(cls.node.read_bytes()).hexdigest()

    def setUp(self):
        self.license = self.root / "node/LICENSE"
        self.license.write_text("MIT")
        self.scripts = self.root / "repo/apps/desktop/scripts"
        self.scripts.mkdir(parents=True, exist_ok=True)
        shutil.copy(SCRIPT, self.scripts)
        self.pin(self.version)
        (self.scripts.parent / "Cargo.lock").write_text('[[package]]\nname = "cef"\nversion = "156.3.0+156.0.15"\n')
        self.digests = {
            "node": {"version": self.version, "platforms": {self.platform: {"binNodeSha256": self.sha256}}},
            "cef": {"version": "156.0.15", "platforms": {self.platform: {"archive": "cef.tar.bz2", "sha256": "0"}}},
        }

    def pin(self, version):
        (self.root / "repo/mise.toml").write_text(f'[tools]\nnode = "{version}"\n')

    def stage(self, argument="--check", **env):
        (self.scripts / "runtime-digests.json").write_text(json.dumps(self.digests))
        return subprocess.run(
            [self.node, self.scripts / "stage-runtime.mjs", argument], env=env, capture_output=True, text=True, timeout=60
        )

    def assertRefused(self, message, **run):
        result = self.stage(**run)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)

    def test_the_reviewed_runtimes_pass_without_a_build(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_another_node_than_the_pinned_one(self):
        self.pin("1.2.3")
        self.assertRefused(f"Release builds stage Node 1.2.3 (mise.toml), not {self.version} ({self.node})")

    def test_a_node_bumped_without_its_digests(self):
        self.digests["node"]["version"] = "1.2.3"
        self.assertRefused(f"runtime-digests.json records Node 1.2.3, but mise.toml pins {self.version}.")

    def test_a_node_that_is_not_the_official_binary(self):
        self.digests["node"]["platforms"][self.platform]["binNodeSha256"] = "0" * 64
        self.assertRefused(f"sha256 {self.sha256}, expected {'0' * 64}")

    def test_a_platform_without_digests(self):
        cef = self.digests["cef"]["platforms"].pop(self.platform)
        self.assertRefused(f"no CEF digest for {self.platform}")
        self.digests["cef"]["platforms"][self.platform] = cef
        del self.digests["node"]["platforms"][self.platform]
        self.assertRefused(f"no Node digest for {self.platform}")

    def test_a_cef_bumped_without_its_digest(self):
        self.digests["cef"]["version"] = "155.0.1"
        self.assertRefused("runtime-digests.json records CEF 155.0.1, but Cargo.lock pins 156.0.15.")

    def test_a_node_without_its_license(self):
        self.license.unlink()
        self.assertRefused("LICENSE is missing")

    def test_staging_a_release_checks_the_same_and_a_dev_build_does_not(self):
        mc = self.root / "mc"
        (mc / "bin").mkdir(parents=True)
        (mc / "bin/hal_c2").write_text("#!/bin/sh\n")
        out = self.root / "staged"
        self.pin("1.2.3")
        self.assertRefused(
            "Release builds stage Node 1.2.3", argument=out, HAL_C2_RELEASE="1", HAL_C2_MC_RELEASE=str(mc)
        )
        self.assertFalse(out.exists())
        result = self.stage(out, HAL_C2_MC_RELEASE=str(mc))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((out / "bin/node").exists() and (out / "hal-c2-mc/bin/hal_c2").exists())


if __name__ == "__main__":
    unittest.main()

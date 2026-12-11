"""Exercise the installer source choices without network access or Docker."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash") or "bash"
OFFICIAL = "https://github.com/PX4/PX4-Autopilot.git"
CONDOR = "https://github.com/UVicCfAR-Owner/PX4-Autopilot.git"
CONDOR_BRANCH = "CfAR-1.18.0-Condor"


class SetupSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="px4-source-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.work = self.root / "workspace"
        self.work.mkdir()
        self.source = self.work / "PX4-Autopilot"
        self.env = {
            k: v for k, v in os.environ.items()
            if not k.startswith(("PX4_", "GIT_")) and k != "SUDO_USER"
        }
        self.env.update({
            "GIT_CONFIG_GLOBAL": (self.root / "gitconfig").as_posix(),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "PX4 test",
            "GIT_AUTHOR_EMAIL": "px4-test@example.invalid",
            "GIT_COMMITTER_NAME": "PX4 test",
            "GIT_COMMITTER_EMAIL": "px4-test@example.invalid",
            "GIT_ALLOW_PROTOCOL": "file",
        })

        official = self.root / "official"
        official.mkdir()
        self.git(official, "init", "-q", "-b", "main")
        (official / "source.txt").write_text("official PX4")
        self.git(official, "add", "source.txt")
        self.git(official, "commit", "-qm", "Official release")
        self.git(official, "tag", "v1.18.0")
        self.official_commit = self.git(official, "rev-parse", "HEAD")

        condor = self.root / "condor"
        self.git(self.root, "clone", "-q", "--no-tags", official.as_uri(), str(condor))
        self.git(condor, "switch", "-qc", CONDOR_BRANCH)
        (condor / "source.txt").write_text("Condor PX4")
        (condor / "patch").mkdir()
        (condor / "patch/README.md").write_text("Provided by Condor")
        self.git(condor, "add", "source.txt", "patch/README.md")
        self.git(condor, "commit", "-qm", "Condor changes")
        self.condor_commit = self.git(condor, "rev-parse", "HEAD")
        self.env.update({
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": f"url.{official.as_uri()}.insteadOf",
            "GIT_CONFIG_VALUE_0": OFFICIAL,
            "GIT_CONFIG_KEY_1": f"url.{condor.as_uri()}.insteadOf",
            "GIT_CONFIG_VALUE_1": CONDOR,
        })

        for name in ("setup_px4_dev.sh", "start_sitl.sh", "build_firmware.sh", "Dockerfile",
                     "README.md", "DEVELOPMENT.md", ".gitignore", ".dockerignore", ".gitattributes"):
            shutil.copyfile(ROOT / name, self.work / name)
        shutil.copytree(ROOT / "scripts", self.work / "scripts")
        (self.work / "bin").mkdir()
        for name, lines in (("docker", 'printf "%s\\n" "$*" >> "$HOME/docker.calls"'),
                            ("curl", "echo unexpected download >&2\nexit 1")):
            script = self.work / "bin" / name
            script.write_bytes(f"#!/bin/bash\n{lines}\n".encode())
            script.chmod(0o755)

    def git(self, cwd, *args):
        return subprocess.check_output(["git", *args], cwd=cwd, env=self.env, text=True).strip()

    def setup(self, *args, **overrides):
        return subprocess.run(
            [BASH, "--noprofile", "--norc", "-c", '''
                export PATH="$PWD/bin:$PATH" HOME="$PWD" CCACHE_DIR="$PWD/ccache"
                exec bash setup_px4_dev.sh --skip-host-install --skip-conda \
                    --skip-image-build --skip-smoke-build "$@"
            ''', "px4-test", *args], cwd=self.work, env={**self.env, **overrides},
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=50,
        )

    def test_noninteractive_defaults_to_official_release(self):
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(self.source, "rev-parse", "HEAD"), self.official_commit)
        self.assertEqual(self.git(self.source, "config", "remote.origin.url"), OFFICIAL)
        self.assertEqual(self.git(self.source, "status", "--porcelain"), "")
        self.assertFalse((self.source / "patch").exists())

    def test_condor_uses_same_checkout_path_and_keeps_its_own_files(self):
        result = self.setup("--source", "condor")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(self.source, "rev-parse", "HEAD"), self.condor_commit)
        self.assertEqual(self.git(self.source, "branch", "--show-current"), CONDOR_BRANCH)
        self.assertEqual(self.git(self.source, "rev-parse", "v1.18.0"), self.official_commit)
        self.assertEqual((self.source / "patch/README.md").read_text(), "Provided by Condor")
        self.assertEqual(self.git(self.source, "status", "--porcelain"), "")
        self.assertFalse((self.work / "PX4-Autopilot-Condor").exists())

    def test_condor_does_not_replace_existing_official_checkout(self):
        first = self.setup("--source", "official")
        self.assertEqual(first.returncode, 0, first.stderr)
        other = self.setup("--source", "condor")
        self.assertNotEqual(other.returncode, 0)
        self.assertIn("choose a different PX4_DIR", other.stderr)
        self.assertEqual(self.git(self.source, "rev-parse", "HEAD"), self.official_commit)

    def test_condor_can_be_downloaded_directly_into_a_selected_root(self):
        target = self.root / "firmware root"
        target.mkdir()
        result = self.setup(PX4_SOURCE="condor", PX4_DIR="../firmware root")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(target, "rev-parse", "HEAD"), self.condor_commit)
        self.assertFalse(self.source.exists())


if __name__ == "__main__":
    unittest.main()

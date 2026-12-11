"""Hardware target and release checks with local Git and mocked Docker/USB."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash") or "bash"
TARGET = "px4_fmu-v6x_default"
OTHER_TARGET = "px4_fmu-v6c_default"
RELEASE_ARGS = ("--tag", "v1.18.0", "--version", "1.18.0")


class FirmwareTargetTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="px4-firmware-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.history = self.root / "firmware-history.log"
        self.source = self.root / "PX4-Autopilot"
        self.source.mkdir()
        self.env = {
            key: value for key, value in os.environ.items()
            if not key.startswith(("PX4_", "GIT_")) and key != "SUDO_USER"
        }
        self.env.update({
            "GIT_CONFIG_GLOBAL": (self.root / "gitconfig").as_posix(),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "PX4 test",
            "GIT_AUTHOR_EMAIL": "px4-test@example.invalid",
            "GIT_COMMITTER_NAME": "PX4 test",
            "GIT_COMMITTER_EMAIL": "px4-test@example.invalid",
            "TEST_PYTHON": Path(sys.executable).as_posix(),
            "PX4_FIRMWARE_LOG": self.history.as_posix(),
        })
        self.git("init", "-q", "-b", "release")
        (self.source / ".gitignore").write_bytes(b"/build/\n")
        for model in ("fmu-v6x", "fmu-v6c"):
            config = self.source / "boards" / "px4" / model / "default.px4board"
            config.parent.mkdir(parents=True)
            config.touch()
        (self.source / "Tools").mkdir()
        (self.source / "Tools/px4_uploader.py").touch()
        self.git("add", ".")
        self.git("commit", "-qm", "Initial checkout")
        self.git("branch", "older")
        self.git("commit", "--allow-empty", "-qm", "PX4 release")
        self.git("tag", "-am", "PX4 v1.18.0", "v1.18.0")
        self.git("update-ref", "refs/remotes/origin/release", "HEAD")

        self.docker_log = self.root / "docker.calls"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        mocks = {
            "docker": '''printf "%s\\n" "$*" >> "$HOME/docker.calls"
                if [[ "${MOCK_FAIL_BUILD:-}" = 1 && "$*" == *'make px4_fmu-v6x_default' ]]; then
                    exit 42
                fi
                if [[ "$*" == *Tools/px4_uploader.py* ]]; then
                    if [[ "${MOCK_FAIL_UPLOAD:-}" = 1 ]]; then exit 43; fi
                    cp -- "$PX4_DIR"/build/px4_fmu-v6x_default/.verified-upload.*.px4 "$HOME/uploaded.px4"
                fi''',
            "curl": 'touch "$HOME/download.calls"\nexit 1',
            "python3": 'exec "$TEST_PYTHON" "$@"',
        }
        for name, command in mocks.items():
            mock = bin_dir / name
            mock.write_bytes(f"#!/bin/bash\n{command}\n".encode())
            mock.chmod(0o755)

        self.setup_script = self.root / "setup_px4_dev.sh"
        shutil.copyfile(ROOT / self.setup_script.name, self.setup_script)
        self.package = self.source / "build" / TARGET / f"{TARGET}.px4"
        self.checksum = self.package.with_suffix(".px4.sha256")
        self.write_firmware()

    def git(self, *args):
        return subprocess.check_output(
            ["git", *args], cwd=self.source, env=self.env, text=True,
        ).strip()

    def write_firmware(self, *, package_hash=None, identity=None, build_description=None):
        build = self.package.parent
        header = build / "src/lib/version/build_git_version.h"
        header.parent.mkdir(parents=True, exist_ok=True)
        sha = self.git("rev-parse", "HEAD")
        description = self.git("describe", "--tags", "--match", "v[0-9]*")
        header.write_text(
            f'#define PX4_GIT_VERSION_STR "{sha}"\n'
            f'#define PX4_GIT_TAG_STR "{build_description or description}"\n',
            newline="\n",
        )
        self.package.write_text(json.dumps({
            "magic": "PX4FWv1", "version": "0.1",
            "git_hash": package_hash or sha,
            "git_identity": identity or self.git("describe", "--always", "--tags"),
        }))

    def run_script(self, script, *args, **overrides):
        return subprocess.run(
            [BASH, "--noprofile", "--norc", "-c", '''
                export PATH="$PWD/bin:$PATH" HOME="$PWD"
                export PX4_DIR="$PWD/PX4-Autopilot" CCACHE_DIR="$PWD/ccache"
                exec bash "$@"
            ''', "px4-test", script.as_posix(), *args],
            cwd=self.root, env={**self.env, **overrides},
            capture_output=True, text=True, timeout=30,
        )

    def firmware(self, *args, **overrides):
        return self.run_script(ROOT / "build_firmware.sh", *args, **overrides)

    def checksum_record(self):
        digest = hashlib.sha256(self.package.read_bytes()).hexdigest()
        return f"{digest}  {self.package.name}\n".encode()

    def history_records(self):
        return [json.loads(line) for line in self.history.read_text().splitlines()]

    def test_list_only_shows_fixed_target(self):
        result = self.firmware("list")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [TARGET])

    def test_build_uses_fixed_target_with_or_without_argument(self):
        for args in ((), (TARGET,), ("--board", TARGET)):
            with self.subTest(args=args):
                result = self.firmware("build", *args, *RELEASE_ARGS)
                self.assertEqual(result.returncode, 0, result.stderr)
        commands = self.docker_log.read_text().splitlines()
        self.assertEqual(sum(cmd.endswith(f"make {TARGET}") for cmd in commands), 3)
        self.assertEqual(self.checksum.read_bytes(), self.checksum_record())
        entries = self.history_records()
        self.assertEqual(len(entries), 3)
        for row in entries:
            self.assertEqual((row["action"], row["status"]), ("build", "success"))
            self.assertEqual(row["branch"], "release")
            self.assertEqual(row["tag"], "v1.18.0")
            self.assertEqual(row["version"], "1.18.0")
            self.assertEqual(row["git_commit"], self.git("rev-parse", "HEAD"))
            self.assertEqual(row["firmware_sha256"], self.checksum_record().decode().split()[0])
            self.assertTrue(row["timestamp_utc"].endswith("Z"))

    def test_upload_uses_recorded_checksum_without_rebuilding(self):
        (self.root / "serial").touch()
        build = self.firmware("build", *RELEASE_ARGS)
        self.assertEqual(build.returncode, 0, build.stderr)
        record = self.checksum.read_bytes()
        self.assertEqual(record, self.checksum_record())
        self.docker_log.unlink()

        result = self.firmware("upload", *RELEASE_ARGS, "--branch", "origin/release", "--port", "serial")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.docker_log.read_text()
        self.assertNotIn(f"make {TARGET}", calls)
        self.assertIn("Tools/px4_uploader.py --port serial", calls)
        self.assertIn(f"build/{TARGET}/.verified-upload.", calls)
        self.assertEqual((self.root / "uploaded.px4").read_bytes(), self.package.read_bytes())
        self.assertEqual(self.checksum.read_bytes(), record)
        self.assertEqual(list(self.package.parent.glob(".verified-upload.*.px4")), [])
        build_event, started, finished = self.history_records()
        self.assertEqual((started["action"], started["status"]), ("upload", "started"))
        self.assertEqual((finished["action"], finished["status"], finished["exit_code"]), ("upload", "success", 0))
        self.assertEqual(started["operation_id"], finished["operation_id"])
        self.assertEqual(finished["branch"], "origin/release")
        self.assertEqual(finished["firmware_sha256"], build_event["firmware_sha256"])

    def test_other_targets_are_rejected_before_docker_or_cleanup(self):
        other_build = self.source / "build" / OTHER_TARGET
        other_build.mkdir(parents=True)
        cases = (
            (("build", OTHER_TARGET), {}),
            (("upload", "--board", OTHER_TARGET), {}),
            (("clean", OTHER_TARGET), {}),
            (("build",), {"PX4_BOARD": OTHER_TARGET}),
        )
        for args, env in cases:
            with self.subTest(args=args, env=env):
                result = self.firmware(*args, **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"only {TARGET} is supported", result.stderr)
        self.assertFalse(self.docker_log.exists())
        self.assertTrue(other_build.is_dir())

    def test_setup_rejects_other_targets_before_downloading(self):
        cases = (
            (("--board", OTHER_TARGET), {}),
            ((), {"PX4_BOARD": OTHER_TARGET}),
        )
        for args, env in cases:
            with self.subTest(args=args, env=env):
                result = self.run_script(self.setup_script, "--files-only", *args, **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"only {TARGET} is supported", result.stderr)
        self.assertFalse((self.root / "download.calls").exists())

    def test_release_arguments_are_required(self):
        for action in ("build", "upload", "flash"):
            with self.subTest(action=action):
                result = self.firmware(action, "--tag", "v1.18.0")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("requires --tag and --version", result.stderr)
        result = self.run_script(self.setup_script, "--board", TARGET, "--skip-host-install")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires --tag and --version", result.stderr)
        self.assertFalse(self.docker_log.exists())
        self.assertFalse((self.root / "download.calls").exists())

    def test_wrong_tag_version_or_branch_stops_before_build(self):
        self.git("tag", "v1.17.0", "older")
        cases = (
            (("--tag", "nonexistent", "--version", "1.18.0"), "not found"),
            (("--tag", "v1.17.0", "--version", "1.17.0"), "PX4 HEAD is"),
            (("--tag", "v1.18.0", "--version", "1.17.0"), "expected '1.17.0'"),
            ((*RELEASE_ARGS, "--branch", "older"), "not in 'older' history"),
            ((*RELEASE_ARGS, "--branch", "nonexistent"), "branch 'nonexistent' not found"),
        )
        for args, error in cases:
            with self.subTest(args=args):
                result = self.firmware("build", *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
        self.assertFalse(self.docker_log.exists())

    def test_valid_fetched_branch_and_environment_defaults(self):
        result = self.firmware(
            "build", "--branch", "origin/release",
            PX4_EXPECT_TAG="v1.18.0", PX4_EXPECT_VERSION="v1.18.0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_extra_release_tag_uses_underlying_native_px4_version(self):
        self.git("commit", "--allow-empty", "-qm", "Condor release")
        self.git("tag", "condor-f32-r1")
        self.write_firmware()
        result = self.firmware("build", "--tag", "condor-f32-r1", "--version", "1.18.0")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_dirty_checkout_stops_before_docker(self):
        (self.source / "Tools/px4_uploader.py").write_text("# Uncommitted change\n")
        result = self.firmware("build", *RELEASE_ARGS)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PX4 source has local changes", result.stderr)
        self.assertFalse(self.docker_log.exists())

    def test_bad_package_or_cached_version_does_not_flash_even_with_force(self):
        (self.root / "serial").touch()
        cases = (
            ({"package_hash": "wrong"}, "Firmware git_hash:"),
            ({"identity": "wrong"}, "Firmware git_identity:"),
            ({"build_description": "v1.17.0"}, "generated PX4 version does not match"),
        )
        for fields, error in cases:
            with self.subTest(fields=fields):
                self.write_firmware(**fields)
                self.checksum.write_bytes(self.checksum_record())
                result = self.firmware("upload", *RELEASE_ARGS, "--port", "serial", "--force")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
        self.assertFalse(self.docker_log.exists())

    def test_missing_malformed_or_mismatched_checksum_blocks_upload(self):
        (self.root / "serial").touch()
        original_record = self.checksum_record()
        cases = (
            (None, "missing firmware SHA-256 record"),
            (b"not a checksum\n", "invalid firmware SHA-256 record"),
            (original_record, "Firmware SHA-256 mismatch"),
        )
        self.package.write_bytes(self.package.read_bytes() + b" ")
        for record, error in cases:
            with self.subTest(record=record):
                if record is not None:
                    self.checksum.write_bytes(record)
                result = self.firmware("upload", *RELEASE_ARGS, "--port", "serial", "--force")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                if record is None:
                    self.assertFalse(self.checksum.exists())
                else:
                    self.assertEqual(self.checksum.read_bytes(), record)
        self.assertFalse(self.docker_log.exists())

    def test_failed_build_invalidates_previous_checksum(self):
        self.checksum.write_bytes(self.checksum_record())
        result = self.firmware("build", *RELEASE_ARGS, MOCK_FAIL_BUILD="1")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertFalse(self.checksum.exists())

    def test_upload_failure_records_its_exit_code(self):
        self.checksum.write_bytes(self.checksum_record())
        (self.root / "serial").touch()
        result = self.firmware("upload", *RELEASE_ARGS, "--port", "serial", MOCK_FAIL_UPLOAD="1")
        self.assertEqual(result.returncode, 43, result.stderr)
        started, finished = self.history_records()
        self.assertEqual(finished["status"], "failed")
        self.assertEqual(finished["exit_code"], 43)
        self.assertEqual(started["operation_id"], finished["operation_id"])

    def test_upload_refuses_to_start_if_history_cannot_be_written(self):
        self.checksum.write_bytes(self.checksum_record())
        (self.root / "serial").touch()
        self.history.mkdir()
        result = self.firmware("upload", *RELEASE_ARGS, "--port", "serial")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot record firmware history", result.stderr)
        self.assertFalse(self.docker_log.exists())

    def test_setup_builds_only_verified_hardware_firmware(self):
        for relative in ("Dockerfile", "build_firmware.sh", "start_sitl.sh", "scripts"):
            source = ROOT / relative
            dest = self.root / relative
            if source.is_dir():
                shutil.copytree(source, dest)
            else:
                shutil.copyfile(source, dest)
        result = self.run_script(
            self.setup_script, "--skip-host-install", "--skip-image-build",
            "--skip-conda", "--skip-smoke-build", "--board", TARGET, *RELEASE_ARGS,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"make {TARGET}", self.docker_log.read_text())
        self.assertIn("Verified source: tag v1.18.0", result.stdout)
        self.assertEqual(self.checksum.read_bytes(), self.checksum_record())


if __name__ == "__main__":
    unittest.main()

"""CLI regression tests with mocked Docker, Conda, X11, and UDP inspection.

Run with: python3 -m unittest discover -s tests -v
No real containers, simulators, or host processes are started or stopped.
"""

import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "start_sitl.sh"

DOCKER_MOCK = r'''
import json, os, pathlib, sys
args = sys.argv[1:]
event = {"tool": "docker", "args": args, "conda_prefix": os.getenv("CONDA_PREFIX")}
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(json.dumps(event) + "\n")
stopped = pathlib.Path(os.environ["MOCK_STOPPED"])
if args[0] == "ps" and not stopped.exists():
    print("managed")
    if "label=io.px4.sitl=true" not in args:
        print("unrelated")
elif args[0] == "inspect":
    if "io.px4.workspace" in args[2]:
        print(os.environ["PX4_DIR"] if args[-1] == "managed" else "other-workspace")
    elif "io.px4.sitl" in args[2]:
        print("true" if args[-1] == "managed" else "")
    else:
        print("host")
elif args[0] == "stop":
    stopped.touch()
elif args[0] == "run":
    if "gz sim --versions" in args[-1]:
        sys.exit(0 if os.getenv("MOCK_GAZEBO", "1") == "1" else 1)
    sys.exit(int(os.getenv("MOCK_RUN_STATUS", "0")))
'''

SS_MOCK = r'''
import json, os, pathlib, sys
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(json.dumps({"tool": "ss", "args": sys.argv[1:]}) + "\n")
if (os.getenv("MOCK_PORT_BUSY") == "1"
        and not pathlib.Path(os.environ["MOCK_STOPPED"]).exists()
        and sys.argv[-1] == "sport = :18570"):
    print("UNCONN 0 0 0.0.0.0:18570 0.0.0.0:*")
'''

LSOF_MOCK = r'''
import json, os, sys
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(json.dumps({"tool": "lsof", "args": sys.argv[1:]}) + "\n")
# No host process IDs may escape the mocked port-inspection boundary.
'''

XAUTH_MOCK = r'''
import json, os, pathlib, sys
args = sys.argv[1:]
event = {"tool": "xauth", "args": args}
if "nlist" in args:
    print("0100000000")
elif "nmerge" in args:
    cookie = sys.stdin.read()
    pathlib.Path(args[1]).write_text(cookie)
    event["cookie"] = cookie
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(json.dumps(event) + "\n")
'''


class StartSitlTests(unittest.TestCase):
    def setUp(self):
        temp_root = "/tmp/opencode" if Path("/tmp/opencode").is_dir() else None
        self.temp = tempfile.TemporaryDirectory(prefix="px4-cli-test-", dir=temp_root)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.repo = self.root / "PX4-Autopilot"
        (self.repo / ".git").mkdir(parents=True)
        (self.root / "sitl-home.json").write_text("{}")
        self.log = self.root / "calls.jsonl"
        self.conda_root = self.root / "miniconda3"
        self.create_conda(self.conda_root, "px4")
        for name, program in (
            ("docker", DOCKER_MOCK), ("ss", SS_MOCK),
            ("lsof", LSOF_MOCK), ("xauth", XAUTH_MOCK),
        ):
            path = self.bin / name
            path.write_text(f"#!{sys.executable}\n" + program)
            path.chmod(0o755)

        self.env = os.environ.copy()
        for name in (
            "DISPLAY", "XAUTHORITY", "HEADLESS", "GAZEBO_TARGET", "SITL_AIRFRAME",
            "CONDA_PREFIX", "PX4_VERSION", "PX4_DOCKER_IMAGE",
            "PX4_GZ_WORLD", "PX4_SIM_SPEED_FACTOR", "PX4_GZ_SIM_RENDER_ENGINE",
            "LIBGL_ALWAYS_SOFTWARE", "SVGA_VGPU10",
            "PX4_HOME_LAT", "PX4_HOME_LON", "PX4_HOME_ALT", "MAGGCS_SITL_AREA",
            "DEFAULT_HOME_LAT", "DEFAULT_HOME_LON", "DEFAULT_HOME_ALT",
        ):
            self.env.pop(name, None)
        self.env.update({
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(self.root),
            "TMPDIR": str(self.root),
            "PX4_DIR": str(self.repo),
            "CCACHE_DIR": str(self.root / "ccache"),
            "MINICONDA_DIR": str(self.conda_root),
            "CONDA_ENV_NAME": "px4",
            "MAGGCS_SITL_HOME_FILE": str(self.root / "sitl-home.json"),
            "MOCK_LOG": str(self.log),
            "MOCK_STOPPED": str(self.root / "stopped"),
        })

    def create_conda(self, root, name):
        integration = root / "etc/profile.d/conda.sh"
        integration.parent.mkdir(parents=True)
        integration.write_text('''conda() {
    [ "$1" = activate ] || return 1
    export CONDA_PREFIX="$2"
    export PATH="$2/bin:$PATH"
}
''')
        python = root / "envs" / name / "bin/python"
        python.parent.mkdir(parents=True)
        python.symlink_to(sys.executable)

    def run_script(self, *args, **overrides):
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            cwd=self.root,
            env={**self.env, **overrides},
            text=True,
            capture_output=True,
            timeout=30,
        )

    def events(self, tool=None):
        events = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return [event for event in events if tool is None or event["tool"] == tool]

    def container_calls(self):
        return [event["args"] for event in self.events("docker") if event["args"][0] == "run"]

    def test_build_uses_v118_image_by_default(self):
        result = self.run_script("build")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("px4-dev-local:v1.18.0", self.container_calls()[-1])

    def test_build_derives_image_from_version_override(self):
        result = self.run_script("build", PX4_VERSION="v1.18.0-rc3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("px4-dev-local:v1.18.0-rc3", self.container_calls()[-1])

    def test_debug_uses_sitl_rootfs(self):
        result = self.run_script("debug")
        self.assertEqual(result.returncode, 0, result.stderr)
        command = self.container_calls()[-1][-1]
        self.assertIn("cd build/px4_sitl_default/rootfs", command)
        self.assertIn("--args ../bin/px4", command)

    def test_conda_activated_before_docker(self):
        result = self.run_script("build")
        self.assertEqual(result.returncode, 0, result.stderr)
        prefix = str(self.conda_root / "envs/px4")
        self.assertTrue(self.events("docker"))
        self.assertTrue(all(event["conda_prefix"] == prefix for event in self.events("docker")))
        self.assertNotIn("PATH=", " ".join(self.container_calls()[-1]))

    def test_custom_conda_install_and_name(self):
        custom = self.root / "custom-conda"
        self.create_conda(custom, "flight-dev")
        result = self.run_script("build", MINICONDA_DIR=str(custom), CONDA_ENV_NAME="flight-dev")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events("docker")[0]["conda_prefix"], str(custom / "envs/flight-dev"))

    def test_missing_conda_preserves_docker_only_use(self):
        result = self.run_script("build", MINICONDA_DIR=str(self.root / "missing"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("continuing with Docker only", result.stderr)
        self.assertIsNone(self.events("docker")[0]["conda_prefix"])

    def test_gazebo_defaults_to_x500_and_headless_without_display(self):
        result = self.run_script("gazebo")
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.container_calls()[-1]
        self.assertIn("HEADLESS=1", args)
        self.assertIn("DISPLAY=", args)
        self.assertIn("make -- px4_sitl gz_x500", args[-1])
        self.assertIn("cmake -S . -B build/px4_sitl_default", args[-1])
        self.assertIn("io.px4.sitl=true", args)
        self.assertIn("--tty", args)
        self.assertEqual(self.events("xauth"), [])

    def test_gazebo_model_world_and_speed_overrides(self):
        result = self.run_script("gazebo", "gz_standard_vtol", PX4_GZ_WORLD="windy", PX4_SIM_SPEED_FACTOR="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.container_calls()[-1]
        self.assertIn("make -- px4_sitl gz_standard_vtol", args[-1])
        self.assertIn("PX4_GZ_WORLD=windy", args)
        self.assertIn("PX4_SIM_SPEED_FACTOR=2", args)

    def test_gazebo_target_environment_override(self):
        result = self.run_script("gazebo", GAZEBO_TARGET="gz_x500_depth")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("make -- px4_sitl gz_x500_depth", self.container_calls()[-1][-1])

    def test_explicit_headless_does_not_need_xauth(self):
        result = self.run_script("gazebo", HEADLESS="1", DISPLAY=":0", XAUTHORITY="/nonexistent")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events("xauth"), [])
        self.assertNotIn("DISPLAY=:0", self.container_calls()[-1])

    def test_gui_forwards_authentication_and_cleans_temp_cookie(self):
        auth = self.root / "host.Xauthority"
        auth.write_text("host-cookie")
        result = self.run_script("gazebo", DISPLAY=":0", XAUTHORITY=str(auth))
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.container_calls()[-1]
        self.assertIn("DISPLAY=:0", args)
        self.assertIn("HEADLESS=", args)
        self.assertIn("XAUTHORITY=/tmp/px4-xauthority", args)
        self.assertNotIn("--privileged", args)
        self.assertTrue(any(event.get("cookie", "").startswith("ffff") for event in self.events("xauth")))
        self.assertEqual(list(self.root.glob("px4-xauth.*")), [])
        self.assertEqual(auth.read_text(), "host-cookie")

    def test_gui_cleans_cookie_when_container_fails(self):
        auth = self.root / "host.Xauthority"
        auth.write_text("host-cookie")
        result = self.run_script("gazebo", DISPLAY=":0", XAUTHORITY=str(auth), MOCK_RUN_STATUS="23")
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(list(self.root.glob("px4-xauth.*")), [])

    def test_missing_gazebo_does_not_inspect_or_release_ports(self):
        result = self.run_script("gazebo", MOCK_GAZEBO="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--gazebo --skip-host-install --skip-conda", result.stderr)
        self.assertEqual(self.events("ss"), [])
        self.assertFalse(any(event["args"][0] == "stop" for event in self.events("docker")))

    def test_invalid_gazebo_target_rejected_before_docker(self):
        result = self.run_script("gazebo", "gz_x500; touch bad")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid Gazebo target", result.stderr)
        self.assertEqual(self.events("docker"), [])

    def test_invalid_headless_setting_is_diagnosed(self):
        result = self.run_script("gazebo", HEADLESS="invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HEADLESS must be 0 or 1", result.stderr)
        self.assertEqual(self.events("ss"), [])

    def test_fallback_cleanup_filters_managed_sitl_only(self):
        result = self.run_script("sim", MOCK_PORT_BUSY="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        ps = next(event["args"] for event in self.events("docker") if event["args"][0] == "ps")
        self.assertIn("label=io.px4.sitl=true", ps)
        self.assertIn(f"label=io.px4.workspace={self.repo}", ps)
        stops = [event["args"] for event in self.events("docker") if event["args"][0] == "stop"]
        self.assertEqual(stops, [["stop", "managed"]])
        self.assertTrue(self.events("lsof"))

    def test_direct_pid_cleanup_rejects_unmanaged_container(self):
        result = subprocess.run(
            ["bash", "-c", '''
                source "$1" --help >/dev/null
                pid_container_id() { printf '%s\\n' unrelated; }
                release_sitl_pid 18570 999999
            ''', "px4-test", str(SCRIPT)],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=30,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not a managed SITL container", result.stderr)
        self.assertFalse(any(event["args"][0] == "stop" for event in self.events("docker")))

    def test_direct_pid_cleanup_stops_managed_container(self):
        result = subprocess.run(
            ["bash", "-c", '''
                source "$1" --help >/dev/null
                pid_container_id() { printf '%s\\n' managed; }
                release_sitl_pid 18570 999999
            ''', "px4-test", str(SCRIPT)],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        stops = [event["args"] for event in self.events("docker") if event["args"][0] == "stop"]
        self.assertEqual(stops, [["stop", "managed"]])

    def test_pretty_printed_saved_coordinates_are_used(self):
        (self.root / "sitl-home.json").write_text(json.dumps({"lat": 45.4726, "lon": -76.6858}, indent=2))
        result = self.run_script("sim")
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.container_calls()[-1]
        self.assertIn("PX4_HOME_LAT=45.4726", args)
        self.assertIn("PX4_HOME_LON=-76.6858", args)

    def test_invalid_preset_has_actionable_error(self):
        result = self.run_script("sim", MAGGCS_SITL_AREA="unknown")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown SITL area", result.stderr)
        self.assertEqual(self.events("docker"), [])

    def test_sih_airframe_is_quoted_not_evaluated(self):
        target = "sihsim_quadx; touch bad"
        result = self.run_script("sim", SITL_AIRFRAME=target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(shlex.split(self.container_calls()[-1][-1]), ["make", "--", "px4_sitl", target])
        self.assertFalse((self.root / "bad").exists())


if __name__ == "__main__":
    unittest.main()

# PX4 development guide

Start with the [README quick start](README.md#quick-start). Run the commands
below from the workspace root (`~/px4`) unless noted otherwise.

## Setup options

Use `./setup_px4_dev.sh --help` for the full list. Common options:

| Option | Use when |
| --- | --- |
| `--source official` or `--source condor` | You want to choose the firmware source without a prompt. |
| `--skip-host-install` | Docker and the host dependencies are already installed. |
| `--skip-conda` | You do not need to install or update host Python. |
| `--skip-image-build` | The local development image already exists. |
| `--skip-smoke-build` | You do not want to compile SITL during setup. |
| `--board px4_fmu-v6x_default --tag TAG --version VERSION` | You also want to build and verify FMUv6X firmware during setup. |

### Choose the PX4 source

If the source checkout is missing, setup prompts in an interactive terminal.
Press Enter to select official PX4; non-interactive runs also default to it.

| Choice | Source |
| --- | --- |
| `1` / `official` | [PX4 v1.18.0](https://github.com/PX4/PX4-Autopilot/tree/v1.18.0) |
| `2` / `condor` | [CfAR-1.18.0-Condor](https://github.com/UVicCfAR-Owner/PX4-Autopilot/tree/CfAR-1.18.0-Condor) |

Use `--source` or `PX4_SOURCE` to select explicitly. An explicit
`PX4_REPOSITORY` bypasses the presets and prompt. Both choices clone into
`PX4-Autopilot/` unless `PX4_DIR` is set. Setup will not replace an existing
checkout from a different source; keep it intact and choose a fresh `PX4_DIR`
if you need both versions locally. `PX4_DIR` is the checkout root itself,
not a parent directory; use an empty directory or an existing PX4 checkout.

The Condor download fetches the official `v1.18.0` tag for PX4 version
detection but keeps the Condor branch as the normal checkout. With `--board`,
setup instead verifies or checks out the requested tag. A fresh Condor
hardware setup requires that the tag be reachable from the Condor branch.
Existing checkouts are not switched.

### Set up with only one script

If you prefer not to clone the workspace repository, download the setup
script. It fetches the missing workspace files before provisioning PX4.

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl
mkdir -p ~/px4
cd ~/px4
curl -fsSL https://raw.githubusercontent.com/UVicCfAR-Owner/PX4-Autopilot/PX4_Dev_Setup/setup_px4_dev.sh \
    -o setup_px4_dev.sh
chmod +x setup_px4_dev.sh
./setup_px4_dev.sh
```

Use `--files-only` to fetch just the workspace files without provisioning PX4.
Use `PX4_WORKSPACE_REF` to pin helper downloads to a specific tag or commit.

## Gazebo Harmonic

Add `--gazebo` to the initial setup command, or rebuild the Docker image for
an existing workspace without reinstalling host packages or Python:

```bash
./setup_px4_dev.sh --gazebo --skip-host-install --skip-conda
```

Choose one launch command:

```bash
./start_sitl.sh gazebo                   # Default X500
HEADLESS=1 ./start_sitl.sh gazebo         # Headless X500
./start_sitl.sh gazebo gz_standard_vtol   # Another model
PX4_GZ_WORLD=windy PX4_SIM_SPEED_FACTOR=2 ./start_sitl.sh gazebo
```

Without `DISPLAY`, Gazebo starts headless. For a GUI, run from an X11/XWayland
session with a readable Xauthority file and `xauth` (`sudo apt-get install -y xauth`
if missing). For graphics issues, prepend `LIBGL_ALWAYS_SOFTWARE=1` to the
launch command.

Keep passing `--gazebo` when rebuilding the image. See
[PX4's Gazebo guide](https://docs.px4.io/v1.18/en/sim_gazebo_gz/) for supported
models and worlds.

## Hardware firmware

The only supported hardware target is `px4_fmu-v6x_default` (Pixhawk 6X /
FMUv6X). Both `build` and `upload` require an expected Git tag and PX4 version.
Use a clean PX4 checkout with its submodules initialized. To build during
setup, also pass `--board px4_fmu-v6x_default`.

```bash
./build_firmware.sh build --tag v1.18.0 --version 1.18.0
```

`HEAD` must match the tag's exact commit. `--version` checks the PX4 version
derived from Git, not the `PX4_VERSION` toolchain setting. With `--branch`,
the tag must also be in that local or fetched branch's history; it need not
be the branch tip. For example, once you have created or fetched the tag:

```bash
./build_firmware.sh build --branch origin/CfAR-1.18.0-Condor \
    --tag v1.18.0-1.0.0 --version 1.18.0-1.0.0
```

After a successful build, the script records the `.px4` file's SHA-256 in
`px4_fmu-v6x_default.px4.sha256` next to the firmware. Keep both files. Use
the same release arguments for `upload`, connect the matching controller by
USB, and close QGroundControl to free the serial port:

```bash
./build_firmware.sh devices
./build_firmware.sh upload --tag v1.18.0 --version 1.18.0 --port /dev/ttyACM0
```

Replace `/dev/ttyACM0` with the port shown by `devices`, or omit `--port` for
auto-detection on PX4 v1.18. `upload` never rebuilds or rewrites the checksum:
it requires a matching SHA-256 record, generated version header, and `.px4`
Git identity and commit. `--force` does not bypass these checks. After
flashing, run `ver all` in the MAVLink Console and compare `PX4 git-hash`
with the verified commit printed by the script.

Artifacts are under `PX4-Autopilot/build/px4_fmu-v6x_default/` (or the same
path under `PX4_DIR`). Use host `git` and `python3` for verification. Set
`PX4_EXPECT_TAG`, `PX4_EXPECT_VERSION`, or `PX4_EXPECT_BRANCH` to supply
defaults; explicit command-line options take precedence.

### Firmware history

The scripts append successful builds and the start/result of each upload to
`firmware-history.log` at the workspace root. Each JSON line records the UTC
time, action, status, board, version, tag, branch, Git commit, and the SHA-256
of the `.px4` file. That hash links an upload to the corresponding build.
A detached checkout has no branch name unless you supply `--branch`.

Use `tail -n 5 firmware-history.log` to see recent events, or set
`PX4_FIRMWARE_LOG` to another path. The log is separate from build outputs.

## Debugging SITL

Build and debug SIH with GDB inside the development container:

```bash
./start_sitl.sh debug
```

At the GDB prompt, type `run`. If a stale SITL instance blocks launch,
`./start_sitl.sh ports` checks the ports and can stop stale PX4 processes.

## Host Python environment

Unless you pass `--skip-conda`, setup prepares a Python 3.12 environment named
`px4` under `~/miniconda3`, with PX4's Python requirements. It is for tools
you run on the host; Docker builds do not depend on it.

```bash
source "$HOME/miniconda3/etc/profile.d/conda.sh"  # Only if Conda isn't loaded yet
conda activate px4
```

Use the same `MINICONDA_DIR` and `CONDA_ENV_NAME` overrides for setup and SITL
if you change either default. `start_sitl.sh` activates the environment for
its own commands, not for the shell you launched it from.

## Remote access and logging

To enable SSH and install `tmux`, run on the Ubuntu host:

```bash
sudo apt-get install -y openssh-server tmux
sudo systemctl enable --now ssh
```

Connect with `ssh USER@PX4_HOST` and run `tmux new -s px4` before starting
SITL in `~/px4`. Detach with **Ctrl-B**, then **D**; resume with
`tmux attach -t px4`.

| Log type | How to collect it |
| --- | --- |
| MAVLink telemetry (`.tlog`) | Enable telemetry logging in QGroundControl on the receiving PC. |
| Full PX4 ULog (`.ulg`) | Copy the SITL log directory after stopping SITL. For hardware, download the SD card logs with QGroundControl. |

The default SITL GCS link runs locally (PX4 UDP `18570`, QGroundControl UDP
`14550`). To collect telemetry on another host, explicitly configure the PX4
MAVLink destination and allow UDP `14550` on the receiver.

In the PX4 console (`pxh>`), use `logger status` to check recording or
`logger on` to start recording without arming. From the client PC, copy the
completed SITL logs with:

```bash
scp -r USER@PX4_HOST:~/px4/PX4-Autopilot/build/px4_sitl_default/rootfs/log ./px4-logs
```

For live ULog streaming, set `MAV_PROTO_VER=2` and `SDLOG_BACKEND=3`, restart
PX4, and request streaming from QGroundControl or
`PX4-Autopilot/Tools/mavlink_ulog_streaming.py`. See the
[PX4 logging guide](https://docs.px4.io/v1.18/en/dev_log/logging).

## Source changes and rebuilds

Before editing firmware, create a branch with
`git -C PX4-Autopilot switch -c my-feature`. Commit firmware changes there.
`./start_sitl.sh update` uses a fast-forward-only pull; it does not switch
the checkout to a new release tag.

| Task | Command |
| --- | --- |
| Open the development container | `./start_sitl.sh shell` (then `make tests` to run PX4 tests) |
| Format PX4 source | `./start_sitl.sh format` (changes source files) |
| Rebuild after moving a checkout | Back up logs and artifacts, then run `./start_sitl.sh clean` followed by `./start_sitl.sh build`. CMake caches absolute paths; `clean` removes all build outputs. |
| Clean the FMUv6X build | `./build_firmware.sh clean` |

For changes to PX4 itself, see the v1.18 references for
[modules](https://docs.px4.io/v1.18/en/modules/module_template),
[uORB topics](https://docs.px4.io/v1.18/en/middleware/uorb), and
[parameters](https://docs.px4.io/v1.18/en/advanced/parameters_and_configurations).

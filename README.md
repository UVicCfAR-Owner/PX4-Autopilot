# PX4 development workspace

Build and run **PX4 v1.18.0** on **Ubuntu 24.04 LTS**. Docker provides the
toolchain for SITL and flight-controller firmware. SIH simulation is included;
Gazebo Harmonic is optional.

## Quick start

Use a normal user account with `sudo` access. Do not run the setup script
with `sudo`.

> Full host setup removes ModemManager and brltty because they can claim USB
> serial ports. If you need either service, install the host dependencies
> separately and run setup with `--skip-host-install`.

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates git
git clone --depth 1 --branch PX4_Dev_Setup \
    https://github.com/UVicCfAR-Owner/PX4-Autopilot.git ~/px4
cd ~/px4
./setup_px4_dev.sh
```

On the first download, choose **1** for official PX4 v1.18.0 (the default)
or **2** for the [Condor custom branch](https://github.com/UVicCfAR-Owner/PX4-Autopilot/tree/CfAR-1.18.0-Condor).
Setup clones the selected source and its submodules, builds the Docker image,
and compiles SITL. The source checkout is not included in `PX4_Dev_Setup`.
Both choices use `PX4-Autopilot/` by default; setup creates it when cloning.
See [source selection](DEVELOPMENT.md#choose-the-px4-source)
for non-interactive options.

**Log out and back in** to apply the new Docker and USB group memberships.
Then start the SIH quadrotor:

```bash
cd ~/px4
./start_sitl.sh sim
```

Press **Ctrl-C** to stop SITL. For the default connection, run QGroundControl
on the same host, listening on UDP **14550**.

## Common tasks

Run commands from `~/px4`. Edit firmware in your selected PX4 checkout.

| Goal | Command or instructions |
| --- | --- |
| Compile SITL without launching | `./start_sitl.sh build` |
| Run Gazebo with or without a GUI | [Gazebo Harmonic](DEVELOPMENT.md#gazebo-harmonic) |
| Build or flash verified FMUv6X firmware | [Hardware firmware](DEVELOPMENT.md#hardware-firmware) |
| Trace firmware builds and uploads | [Firmware history](DEVELOPMENT.md#firmware-history) |
| Debug SIH with GDB | [Debugging SITL](DEVELOPMENT.md#debugging-sitl) |
| Work over SSH or collect logs | [Remote access and logging](DEVELOPMENT.md#remote-access-and-logging) |

See the [development guide](DEVELOPMENT.md#setup-options) for setup options,
host Python, and source maintenance.

## Root scripts

| Script | Purpose |
| --- | --- |
| [`setup_px4_dev.sh`](setup_px4_dev.sh) | Sets up host dependencies, the PX4 checkout, and the Docker image, then compiles SITL to verify the setup. |
| [`start_sitl.sh`](start_sitl.sh) | Builds SITL, runs SIH or Gazebo Harmonic, and starts GDB for SIH. |
| [`build_firmware.sh`](build_firmware.sh) | Builds `px4_fmu-v6x_default` for a verified tag/version and records its SHA-256; uploads only an existing, matching package. |

The helper under [`scripts/`](scripts/) verifies hardware firmware.

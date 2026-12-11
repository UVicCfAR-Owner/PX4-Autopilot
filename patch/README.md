# Bartington F32 update for PX4 v1.18.0

The single patch adds the DroneCAN F32 receiver and reports `sensor_id`, CAN
`priority`, and PX4 `device_id` in driver status. It uses the existing
`sensor_mag` topic and does not add a custom ULog topic or change PX4 logging.

Keep the scripts and patch together under `PX4-Autopilot/patch/`. After
checking out PX4 v1.18.0, run from the firmware source root:

```bash
bash patch/apply-bartington-f32-patch.sh --check  # Check without writing
bash patch/apply-bartington-f32-patch.sh          # Apply once; safe to rerun
```

For a native Ubuntu FMUv6X build, run
`bash patch/setup-build-px4-v6x.sh`. It installs missing tools if needed and
builds `build/px4_fmu-v6x_default/px4_fmu-v6x_default.px4` without flashing by
default. Set `PX4_REPO` or `PX4_DIR` if the scripts are outside the checkout.

## If the old ULog patch is already applied

The updater does not undo existing edits. Use a fresh v1.18.0 checkout, or
back up your changes and download the
[archived ULog patch](https://raw.githubusercontent.com/leohaijunli/px4/0e0541c8bfb4c51122e105ee30c1754e13b29108/px4-v1.18.0-bartington-f32-ulog.patch)
outside this folder. From the firmware root, reverse only that patch if the
check passes:

```bash
old_patch=/absolute/path/to/px4-v1.18.0-bartington-f32-ulog.patch
git apply --reverse --check "$old_patch" && git apply --reverse "$old_patch"
```

If the check fails, keep the existing checkout intact and use a fresh one.
Use a fresh v1.18.0 checkout if it has an earlier F32 receiver variant that
does not match the consolidated patch.

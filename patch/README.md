# Bartington F32 update for PX4 v1.18.0

The single patch adds the DroneCAN F32 receiver and reports `sensor_id`, CAN
`priority`, and PX4 `device_id` in driver status. It uses the existing
`sensor_mag` topic and does not add a custom ULog topic or change PX4 logging.

Keep the apply script and patch together under `PX4-Autopilot/patch/`. After
checking out PX4 v1.18.0, run from the firmware source root:

```bash
bash patch/apply-bartington-f32-patch.sh --check  # Check without writing
bash patch/apply-bartington-f32-patch.sh          # Apply once; safe to rerun
```


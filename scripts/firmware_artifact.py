"""Verify a PX4 package and append hardware firmware provenance as JSON lines."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import sys


def verify_package(args):
    data = args.package.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if args.sha256 and digest != args.sha256:
        raise ValueError(f"Firmware SHA-256 mismatch: expected {args.sha256}, found {digest}")
    package = json.loads(data)
    if not isinstance(package, dict) or package.get("magic") != "PX4FWv1":
        raise ValueError("Invalid PX4 firmware package")
    for field, expected in (("git_hash", args.commit), ("git_identity", args.identity)):
        if not expected or package.get(field) != expected:
            raise ValueError(f"Firmware {field}: expected {expected!r}, found {package.get(field)!r}")
    return digest


def append_history(args, digest):
    row = {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
        "action": args.action,
        "status": args.status,
        "operation_id": args.operation_id or None,
        "exit_code": args.exit_code,
        "board": args.board,
        "branch": args.branch or None,
        "tag": args.tag,
        "version": args.version,
        "git_commit": args.commit,
        "git_identity": args.identity,
        "artifact": args.artifact,
        "firmware_sha256": digest,
    }
    line = (json.dumps(row, separators=(",", ":")) + "\n").encode("utf-8")
    args.history.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(args.history, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        if os.write(fd, line) != len(line):
            raise OSError("incomplete firmware history write")
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("package", type=Path)
    parser.add_argument("commit")
    parser.add_argument("identity")
    parser.add_argument("sha256")
    parser.add_argument("--history", type=Path)
    parser.add_argument("--action", choices=("build", "upload"))
    parser.add_argument("--status", choices=("started", "success", "failed"))
    parser.add_argument("--operation-id", default="")
    parser.add_argument("--exit-code", type=int)
    for field in ("board", "branch", "tag", "version", "artifact"):
        parser.add_argument(f"--{field}", default="")
    args = parser.parse_args()
    try:
        digest = verify_package(args)
        if args.history is not None:
            append_history(args, digest)
        else:
            print(digest)
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))


if __name__ == "__main__":
    main()

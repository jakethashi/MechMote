"""Record a bounded diagnostic session over the XIAO native USB CDC port."""

import argparse
import json
import time
from datetime import datetime, timezone
from pathlib import Path


def capture(args):
    import serial

    if args.seconds <= 0:
        raise ValueError("duration must be positive")
    port = serial.Serial(args.port, 115200, timeout=0.15, exclusive=True)
    with port:
        args.session.mkdir(mode=0o700, parents=True, exist_ok=False)
        meta = {
            "utc_start": datetime.now(timezone.utc).isoformat(),
            "firmware": "0.1.0",
            "firmware_source": "assumed legacy until device manifest is decoded",
            "protocol": "MMB1",
            "raw": args.raw,
            "port": args.port,
            "requested_s": args.seconds,
            "mount": args.mount,
            "note": args.note,
            "nominal_hz": {"pcm": 16000, "xyz": 416},
            "gain_register": 20,
            "accel_range_g": 4,
            "accel_m_s2_per_lsb": 0.000122 * 9.80665,
            "pcm_unit": "signed int16, full scale divisor 32768",
            "window_us": 1000000,
            "step_us": 1000000,
            "window_timestamp": "start, half-open MCU interval",
            "anchor": "estimated last sample on MCU timer, per-block Q16 microsecond period",
        }

        def save():
            (args.session / "metadata.json").write_text(json.dumps(meta, indent=2) + "\n")

        save()
        port.write(b"S")
        time.sleep(0.1)
        port.reset_input_buffer()
        start = time.monotonic()
        size = 0
        with (args.session / "stream.bin").open("xb") as out:
            try:
                port.write(b"B" if args.raw else b"D")
                while time.monotonic() - start < args.seconds:
                    data = port.read(min(8192, port.in_waiting or 256))
                    out.write(data)
                    size += len(data)
            except KeyboardInterrupt:
                meta["stopped_by_operator"] = True
            finally:
                meta.update(duration_s=time.monotonic() - start, bytes=size)
                save()
                port.write(b"S")
    if not size:
        raise RuntimeError("no USB data received")
    print(f"{size:,} bytes in {meta['duration_s']:.2f} s → {args.session}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    cmd = sub.add_parser("capture")
    cmd.add_argument("--port", required=True)
    cmd.add_argument("--seconds", type=float, default=45)
    cmd.add_argument("--raw", action="store_true", help="explicitly record private PCM and XYZ")
    cmd.add_argument("--mount", required=True)
    cmd.add_argument("--note", default="")
    cmd.add_argument("session", type=Path)
    cmd = sub.add_parser("analyse")
    cmd.add_argument("session", type=Path)
    args = parser.parse_args()
    if args.action == "capture":
        capture(args)
    else:
        from analyse import analyse

        analyse(args.session)


if __name__ == "__main__":
    main()

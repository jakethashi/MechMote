"""Generate deterministic raw files and exercise production replay, quality and recovery on macOS."""
import argparse
from collections import defaultdict
import json
import math
import re
import shutil
import uuid
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib

import numpy as np


def write_stream(path, seconds, profile, amplitude=2000):
    templates = {}
    with path.open("wb") as stream:
        for second in range(seconds):
            records = []
            for ch in (1, 2):
                stride = {"long": 8, "down": 1 if second < 4 else 4,
                          "up": 4 if second < 4 else 1}.get(profile, 1) if ch == 1 else 1
                hz, group = (16000 // stride, 80) if ch == 1 else (416, 16)
                if profile == "long" and (second == 218 or ch == 1 and second == 310):
                    continue
                quiet = (0, 0)
                if profile == "long":
                    quiet = {98: (0, 1), 104: (0, 1), 168: (0, 1), 239: (.5, 1), 240: (0, .5)}.get(second, quiet)
                key = ch, hz, quiet
                if key not in templates:
                    t = np.arange(hz) / hz
                    v = np.rint(2000 * np.sin(t * 2 * math.pi * 52)).astype("<i2")
                    v[(t >= quiet[0]) & (t < quiet[1])] = 0
                    xyz = v if ch == 1 else np.column_stack((v, -v, v // 2)).astype("<i2")
                    xyz *= amplitude // 2000
                    templates[key] = [xyz[i:i+group].tobytes() for i in range(0, hz, group)]
                for k, raw in enumerate(templates[key]):
                    first = second * hz + k * group
                    count = len(raw) // (2 if ch == 1 else 6)
                    us = round((first + count - 1) * 1_000_000 / hz)
                    boundary = first == 0 or profile in ("up", "down", "bench16") and ch == 1 and second == 4 and k == 0
                    clipped = profile == "clip" and ch == 1 and second == 2 and k == 8
                    rebooted = profile == "boot" and second >= 4
                    anchor = 2_000_000 + us - (4_000_000 if rebooted else 0)
                    native = (first - (4*hz if rebooted else 0)) * stride
                    packet = struct.pack("<BBBBIIQI", 1, ch, int(boundary) | int(clipped) << 1, stride,
                                         9 if rebooted else 8, native, anchor, round(65_536_000_000 / hz)) + raw
                    body = struct.pack("<2sBBHQ", b"ML", 1, 1, len(packet), us) + packet
                    records.append((us, body + struct.pack("<I", zlib.crc32(body))))
            for _, record in sorted(records):
                stream.write(record)


def prepare_bench(output, ios):
    """Build inputs for an isolated physical Release test without modifying the workspace."""
    output.mkdir(parents=True, exist_ok=False)
    project = output / "ios"
    shutil.copytree(ios, project)
    app = project / "MechMote/MechMoteApp.swift"
    entry = "WindowGroup { AppSessionHost() }"
    source = app.read_text()
    if source.count(entry) != 1:
        raise ValueError("Check the current app entry before preparing the benchmark.")
    app.write_text(source.replace(entry, "WindowGroup { PhysicalReplayProbe() }") +
                   "\n" + (ios / "tests/ReplayPerformanceHost.swift").read_text())
    # Last assignment overrides the developer's production ID in the temporary copy only.
    with (project / "Signing.local.xcconfig").open("a") as signing:
        signing.write("\nMECHMOTE_BUNDLE_ID = org.example.MechMote.PlayerBench\n")
    for seconds in (600, 3600):
        session_id = str(uuid.uuid4()).upper()
        folder = output / "library" / session_id
        (folder / "raw").mkdir(parents=True)
        raw = folder / "raw/packets.mml"
        write_stream(raw, seconds, "bench16")
        channels = [dict(samples=seconds * hz, blocks=seconds * blocks, gaps=0, clipped=0, missingNative=0,
                         firstSecond=0, lastSecond=seconds - 1/hz, strides=[1], minimumHz=hz, maximumHz=hz)
                    for hz, blocks in [(16000, 200), (416, 26)]]
        manifest = dict(id=session_id, created="2026-12-11T09:00:00.000Z", format=1,
                        algorithm="MechMote FFT 250ms/100ms v1", title=f"Bench {seconds}s · synthetic 16 kHz",
                        sensor=dict(identity="fixture", firmware="fixture", range=4, gain=20, audioHz=16000, imuHz=416, policy=0),
                        notes="", conditions="Synthetic disk performance fixture", state="completed",
                        bytes=raw.stat().st_size, duration=seconds, segments=1, interruptions=0, invalidPackets=0,
                        channels=channels, anchors=[])
        (folder / "manifest.json").write_text(json.dumps(manifest))


def read_trace(path):
    """Report one run of ReplayPerformanceHost. A zero presentedTime never completes a seek."""
    log = path.read_text()
    requests = {int(g): (float(t), float(c)) for g, c, t in re.findall(
        r"replay-request generation=(\d+) cursor=([\d.]+) at=([\d.]+)", log)}
    cursors = {int(g): float(t) for g, t in re.findall(r"bench-cursor gen=(\d+) at=([\d.]+)", log)}
    maps = defaultdict(dict)
    empty = 0
    for g, channel, cursor, t, count in re.findall(
            r"replay-present id=[\w-]+/(\d+)/\d+ channel=(\w+) cursor=([\d.]+) at=([\d.]+) measured=(\d+)", log):
        generation = int(g)
        if float(t) <= 0 or generation not in requests or abs(float(cursor) - requests[generation][1]) > 1e-6:
            continue
        maps[generation].setdefault(channel, float(t))
        if float(cursor) > 12 and int(count) == 0:
            empty += 1
    for duration in [600, 3600]:
        for kind in ["hit", "miss"]:
            ids = [int(g) for g in re.findall(rf"bench-seek kind={kind} gen=(\d+) duration={duration}\.0", log)]
            pair = [1000*(max(maps[g].values())-requests[g][0]) for g in ids if len(maps[g]) == 2]
            cursor = [1000*(cursors[g]-requests[g][0]) for g in ids if g in cursors]
            print(f"{duration}s {kind}: {len(pair)}/{len(ids)} matched; "
                  f"maps p50/p95 ms {np.percentile(pair,[50,95]).round(1) if pair else 'missing'}; "
                  f"cursor update {np.percentile(cursor,[50,95]).round(1) if cursor else 'missing'}")
    print("Empty channel maps over the continuous fixture after 12 s:", empty)
    for line in log.splitlines():
        if any(tag in line for tag in ("bench-memory", "bench-device", "replay-index file", "bench-stress")):
            print(line.split(" ", 2)[-1])


def main():
    ios = Path(__file__).resolve().parents[1] / "ios"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare-bench", type=Path, help="create a new folder for the on-device Release benchmark")
    parser.add_argument("--read-trace", type=Path, help="summarize the development console log from a single benchmark run")
    args = parser.parse_args()
    if args.read_trace:
        read_trace(args.read_trace)
        return
    if args.prepare_bench:
        prepare_bench(args.prepare_bench, ios)
        return
    with tempfile.TemporaryDirectory(prefix="mm-player-") as tmp:
        folder = Path(tmp)
        for name, seconds, amplitude in [("long", 3600, 2000), ("down", 8, 2000), ("up", 8, 2000),
                                         ("boot", 8, 2000), ("clip", 8, 2000), ("single", 8, 2000), ("double", 8, 4000), ("zero", 8, 0)]:
            write_stream(folder / name, seconds, name, amplitude)
        subprocess.run(["swiftc", "-O", *(ios / "MechMote" / (name + ".swift") for name in
                       ("Measurement", "RealtimeAnalyzer", "LabFiles", "LabAnalysis")),
                        ios / "tests/LabPlayerCheck.swift", "-o", folder / "check"], check=True)
        subprocess.run([folder / "check", folder], check=True)


if __name__ == "__main__":
    main()

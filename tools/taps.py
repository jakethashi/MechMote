"""Measure mic-minus-IMU peak offsets in operator-annotated tap intervals."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path

import numpy as np
from analyse import frames, timestamps


def read_channels(session):
    channels = {1: [], 2: []}
    boots, errors = set(), Counter()
    for kind, flags, boot, seq, first, n, anchor, period, payload in frames(
        (session / "stream.bin").read_bytes(), errors
    ):
        boots.add(boot)
        if kind in channels:
            t = timestamps(n, anchor, period)
            v = np.frombuffer(payload, dtype="<i2").reshape(n, kind * 2 - 1)
            channels[kind].append((t, v, np.arange(n, dtype=np.int64) + first, np.full(n, flags)))
    if len(boots) != 1 or not all(channels.values()):
        raise ValueError(f"{session} requires both raw channels from one boot")
    return boots.pop(), {k: tuple(np.concatenate(x) for x in zip(*blocks)) for k, blocks in channels.items()}


def peak_time(channel, lo, hi):
    t, samples, index, flags = channel
    # The 150 ms directly preceding each annotated tap interval establishes a local background.
    use = (t >= lo - 150000) & (t < hi)
    ts, v = t[use], samples[use].astype(float)
    if len(ts) < 3 or np.any(flags[use]) or np.any(np.diff(index[use]) != 1):
        raise ValueError("gap or missing data near tap")
    period = np.median(np.diff(ts))
    if ts[0] > lo - 150000 + 2 * period or ts[-1] < hi - 2 * period or np.any(np.diff(ts) > 2 * period):
        raise ValueError("tap interval crosses an incomplete block or recording boundary")
    before = ts < lo
    if not before.any() or before.all() or np.max(np.abs(v)) >= 32760:
        raise ValueError("incomplete or clipped event")
    envelope = np.linalg.norm(v - np.median(v[before], axis=0), axis=1)
    noise = envelope[before]
    peak = np.flatnonzero(~before)[np.argmax(envelope[~before])]
    threshold = np.median(noise) + 6 * max(1.0, 1.4826 * np.median(np.abs(noise - np.median(noise))))
    if envelope[peak] <= threshold:
        raise ValueError("peak does not clear local noise")
    return int(ts[peak])


def measure(annotations):
    cache, results, offsets, boots = {}, [], {"start": [], "end": []}, set()
    with annotations.open(newline="") as source:
        for row in csv.DictReader(source):
            path = annotations.parent / row["session"]
            if path not in cache:
                cache[path] = read_channels(path)
            boot, channels = cache[path]
            boots.add(boot)
            phase = row["phase"]
            lo, hi = int(row["start_us"]), int(row["end_us"])
            if phase not in offsets or not 0 < hi - lo <= 300000:
                raise ValueError("Use phase start/end and an interval of at most 300 ms per known tap")
            result = dict(phase=phase, boot=boot, start_us=lo, end_us=hi)
            try:
                mic, imu = [peak_time(channels[k], lo, hi) for k in (1, 2)]
                result.update(mic_us=mic, imu_us=imu, offset_ms=(mic - imu) / 1000)
                offsets[phase].append((imu, result["offset_ms"]))
            except ValueError as exc:
                result["rejected"] = str(exc)
            results.append(result)
    if len(boots) != 1:
        raise ValueError("A drift comparison requires the same boot for both groups")
    out = {"taps": results}
    if all(len(group) >= 3 for group in offsets.values()):
        med, spread = {}, {}
        for phase, group in offsets.items():
            vals = np.array([d for _, d in group])
            med[phase] = float(np.median(vals))
            spread[phase] = float(np.median(np.abs(vals - med[phase])))
        seconds = (np.median([t for t, _ in offsets["end"]]) - np.median([t for t, _ in offsets["start"]])) / 1e6
        if seconds <= 0:
            raise ValueError("End events must follow start events")
        out.update(
            median_ms=med, mad_ms=spread, separation_s=seconds, change_in_observed_offset_ms=med["end"] - med["start"]
        )
    return out


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("annotations", type=Path, help="CSV: session,phase,start_us,end_us (MCU time)")
    print(json.dumps(measure(cli.parse_args().annotations), indent=2))

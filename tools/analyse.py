"""Decode MMB1 without filling gaps. Window comparisons use the on-board sample clock."""

import csv
import json
import struct
import wave
import zlib
from collections import Counter, defaultdict

import numpy as np

HEADER = struct.Struct("<4sBBHIIQIQI")
FEATURE = struct.Struct("<QIIIQQ7f")
DIAG = struct.Struct("<4BQQ14I")
COUNTERS = (
    "mic_gaps imu_gaps mic_dropped_blocks fifo_overruns i2c_errors mic_clipped_samples "
    "imu_clipped_samples invalid_windows usb_dropped_frames usb_queue_peak_bytes "
    "ble_overwrites ble_notify_errors mic_period_q16 imu_period_q16"
).split()
VALUES = "acc_rms_x acc_rms_y acc_rms_z acc_rms_total mic_rms mic_peak acc_peak".split()
SCALE = 0.000122 * 9.80665


def frames(data, errors):
    offset = 0
    while offset < len(data):
        at = data.find(b"MMB1", offset)
        if at < 0:
            errors["trailing_bytes"] += len(data) - offset
            break
        errors["skipped_bytes"] += at - offset
        if at + HEADER.size > len(data):
            errors["trailing_bytes"] += len(data) - at
            break
        _, kind, flags, length, boot, seq, first, n, anchor, period = HEADER.unpack_from(data, at)
        size_ok = {
            1: length == n * 2 and period,
            2: length == n * 6 and period,
            3: length == FEATURE.size and n == 1,
            4: length == DIAG.size and n == 1,
            5: length == 20 and n == 1,
        }
        if not (0 < length <= 512 and size_ok.get(kind)):
            errors["invalid_headers"] += 1
            offset = at + 1
            continue
        end = at + HEADER.size + length
        if end + 4 > len(data):
            # A corrupted length can span the last intact frame. Let the CRC decide on later candidates.
            next_magic = data.find(b"MMB1", at + 1)
            if next_magic >= 0:
                errors["truncated_candidates"] += 1
                errors["skipped_bytes"] += next_magic - at
                offset = next_magic
                continue
            errors["trailing_bytes"] += len(data) - at
            break
        if zlib.crc32(data[at:end]) != struct.unpack_from("<I", data, end)[0]:
            errors["crc_errors"] += 1
            offset = at + 1
            continue
        yield kind, flags, boot, seq, first, n, anchor, period, data[at + HEADER.size : end]
        offset = end + 4


def timestamps(n, anchor, period):
    return anchor - ((np.arange(n - 1, -1, -1, dtype=np.int64) * period + 32768) >> 16)


def rms_values(audio, imu):
    counts = imu.astype(float)
    dynamic = (counts - counts.mean(axis=0)) * SCALE
    axes = np.sqrt(np.mean(dynamic**2, axis=0))
    p = audio.astype(float) / 32768
    return np.array(
        [*axes, np.linalg.norm(axes), np.std(p), np.max(np.abs(p)), np.sqrt(np.max(np.sum(dynamic**2, axis=1)))]
    )


def write_csv(path, names, records):
    with path.open("w", newline="") as out:
        writer = csv.writer(out)
        writer.writerow(names)
        writer.writerows(records)


def analyse(session):
    metadata = json.loads((session / "metadata.json").read_text())
    data = (session / "stream.bin").read_bytes()
    errors, totals = Counter(), Counter()
    previous, first_diag, last_diag = {}, {}, {}
    samples, reported = defaultdict(list), []
    gaps, chunks, axes_rows = [], [], []
    channels = defaultdict(list)
    pcm_offset = 0
    diag_series = defaultdict(list)
    for kind, flags, boot, seq, first, n, anchor, period, payload in frames(data, errors):
        totals[kind] += 1
        key = boot, kind
        if key in previous and kind != 5:
            prev_seq, prev_next = previous[key]
            if seq != (prev_seq + 1) % (1 << 32) or (kind <= 2 and first != prev_next):
                gaps.append(
                    [
                        boot,
                        kind,
                        prev_seq,
                        seq,
                        prev_next if kind <= 2 else None,
                        first if kind <= 2 else None,
                        "index/sequence",
                    ]
                )
        previous[key] = seq, first + n
        if kind == 5:
            version, major, minor, patch, device, mic_hz, imu_hz, fs, gain, mask, _ = struct.unpack("<4BQ2H4B", payload)
            if version != 2:
                raise ValueError(f"Unknown device protocol {version}")
            metadata.update(
                firmware=f"{major}.{minor}.{patch}",
                firmware_source="device",
                device_id=f"{device:016x}",
                gain_register=gain,
                accel_range_g=fs,
                nominal_hz={"pcm": mic_hz, "xyz": imu_hz},
                configured_channels=mask,
            )
        elif kind == 3:
            reported.append((boot, seq, *FEATURE.unpack(payload)))
        elif kind == 4:
            version, mask, who, gain, mic, imu, *counts = DIAG.unpack(payload)
            d = dict(
                seq=seq,
                anchor_us=anchor,
                sensor_mask=mask,
                who_am_i=who,
                gain=gain,
                mic_samples=mic,
                imu_samples=imu,
                **dict(zip(COUNTERS, counts)),
            )
            if version != 2:
                raise ValueError(f"Unknown diagnostics version {version}")
            diag_series[boot].append(d)
            first_diag.setdefault(boot, d)
            last_diag[boot] = d
        else:
            t = timestamps(n, anchor, period)
            v = np.frombuffer(payload, dtype="<i2")
            if kind == 2:
                v = v.reshape(-1, 3)
                axes_rows.extend((boot, first + i, int(t[i]), *v[i]) for i in range(n))
            else:
                chunks.append((boot, seq, pcm_offset, first, n, anchor, period, flags, payload))
                pcm_offset += n
            if flags:
                gaps.append([boot, kind, None, seq, None, first, f"sensor flags {flags}"])
            channels[key].append((t, v))
            window = t // 1000000
            for second in np.unique(window):
                mask = window == second
                samples[boot, int(second), kind].append((first + int(np.flatnonzero(mask)[0]), v[mask]))
    if not reported or not last_diag:
        raise ValueError(f"No complete feature and diagnostics frames in {session}")
    expected = 0
    for status in last_diag.values():
        expected |= status["sensor_mask"]
    if metadata["raw"] and ((expected & 1 and not chunks) or (expected & 2 and not axes_rows)):
        raise ValueError("A channel advertised by the board has no raw samples")
    if chunks:
        with wave.open(str(session / "audio.wav"), "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            for *_, payload in chunks:
                wav.writeframesraw(payload)
        write_csv(
            session / "audio-blocks.csv",
            "boot seq wav_offset first_index n last_us period_q16 flags".split(),
            (c[:-1] for c in chunks),
        )
    if axes_rows:
        write_csv(session / "imu.csv", "boot index t_us x_i16 y_i16 z_i16".split(), axes_rows)
    write_csv(session / "gaps.csv", "boot type previous_seq next_seq expected_index next_index reason".split(), gaps)
    write_csv(
        session / "features.csv",
        "boot seq start_us mic_n imu_n flags first_mic first_imu".split() + VALUES,
        (
            r[:8] + tuple(None if r[5] & (21 if i in (4, 5) else 42) else v for i, v in enumerate(r[8:]))
            for r in reported
        ),
    )
    comparisons, excluded = [], Counter()
    for boot, seq, start, mic_n, imu_n, flags, m0, i0, *values in reported:
        if flags:
            excluded["quality_flags"] += 1
            continue
        if not metadata["raw"]:
            continue
        vectors = []
        for kind, index, length in [(1, m0, mic_n), (2, i0, imu_n)]:
            parts = samples.get((boot, start // 1000000, kind), [])
            consumed = 0
            for first, arr in parts:
                if first != index + consumed:
                    break
                consumed += len(arr)
            if consumed != length or not length:
                break
            vectors.append(np.concatenate([arr for _, arr in parts]))
        if len(vectors) != 2:
            excluded["incomplete_raw_window"] += 1
            continue
        reference = rms_values(*vectors)
        diff = np.abs(reference - values)
        # Report relative errors only above a documented floor. Absolute errors include all windows.
        relative = np.full(7, np.nan)
        np.divide(
            100 * diff, reference, where=reference > np.array([0.001] * 4 + [1 / 32768] * 2 + [0.001]), out=relative
        )
        comparisons.append((boot, seq, *diff, *relative))
    write_csv(
        session / "comparison.csv",
        ["boot", "seq"] + ["abs_" + k for k in VALUES] + ["pct_" + k for k in VALUES],
        comparisons,
    )
    rates = {}
    deltas = {}
    for boot, last in last_diag.items():
        first = first_diag[boot]
        dt = (last["anchor_us"] - first["anchor_us"]) / 1e6
        if dt > 0:
            rates[boot] = {k: (last[k + "_samples"] - first[k + "_samples"]) / dt for k in ("mic", "imu")}
        deltas[boot] = {k: last[k] - first[k] for k in COUNTERS[:9] + COUNTERS[10:12]}
    clock_checks = {}
    for boot, series in diag_series.items():
        spans = []
        for j in range(60, len(series), 60):
            a, b = series[j - 60], series[j]
            dt = (b["anchor_us"] - a["anchor_us"]) / 1e6
            spans.append({k: (b[k + "_samples"] - a[k + "_samples"]) / dt for k in ("mic", "imu")})
        if spans:
            clock_checks[boot] = {
                "60s_sample_rate_ranges_hz": {
                    k: [min(v[k] for v in spans), max(v[k] for v in spans)] for k in ("mic", "imu")
                }
            }
    result = dict(
        clock_checks=clock_checks,
        frame_counts=totals,
        parser=errors,
        gaps=len(gaps),
        first=first_diag,
        last=last_diag,
        counter_deltas=deltas,
        effective_hz=rates,
        feature_windows=len(reported),
        valid_windows=sum(r[5] == 0 for r in reported),
        compared_windows=len(comparisons),
        excluded=excluded,
        usb_bytes_per_s=len(data) / metadata["duration_s"],
    )
    if comparisons:
        diffs = np.asarray(comparisons, float)[:, 2:]
        result["max_abs"] = dict(zip(VALUES, diffs[:, :7].max(axis=0)))
        result["max_relative_pct"] = {
            k: float(np.nanmax(v)) if np.isfinite(v).any() else None for k, v in zip(VALUES, diffs[:, 7:].T)
        }
    (session / "diagnostics.json").write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    metadata.update(boot_ids=list(last_diag), observed_hz=rates, integrity="diagnostics.json", gaps="gaps.csv")
    (session / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")
    plot(session, reported, channels)
    print(
        json.dumps(
            {
                k: result[k]
                for k in ["frame_counts", "parser", "gaps", "effective_hz", "compared_windows", "valid_windows"]
            }
        )
    )


def plot(session, reported, channels):
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    fig, axes = plt.subplots(2, 1, sharex=True, figsize=(10, 5), layout="constrained")
    for boot in {r[0] for r in reported}:
        rows = [r for r in reported if r[0] == boot]
        for ax, col, bad in [(axes[0], 11, 42), (axes[1], 12, 21)]:
            # Individual markers preserve gaps and resets.
            ax.plot(
                [(r[2] + 500000) / 1e6 for r in rows],
                [r[col] if not r[5] & bad else np.nan for r in rows],
                ".",
                markersize=3,
            )
    axes[0].set_ylabel("Vibration RMS (m/s²)")
    axes[1].set_ylabel("Sound RMS (FS)")
    axes[1].set_xlabel("MCU uptime (s), window centre")
    fig.savefig(session / "rms.png", dpi=140)
    plt.close(fig)
    if channels:
        fig, axes = plt.subplots(2, 1, sharex=True, figsize=(10, 5), layout="constrained")
        for (_, kind), blocks in channels.items():
            t = np.concatenate([t for t, v in blocks]) / 1e6
            v = np.concatenate([v for t, v in blocks])
            # Show peak envelopes every 10 ms without drawing lines across gaps.
            buckets, idx = np.unique((t * 100).astype(int), return_index=True)
            amp = (
                np.abs(v.astype(float) / 32768)
                if kind == 1
                else np.linalg.norm((v - np.median(v, axis=0)) * SCALE, axis=1)
            )
            axes[kind - 1].plot(buckets / 100, np.maximum.reduceat(amp, idx), ".", markersize=1)
        axes[0].set_ylabel("Peak sound (FS)")
        axes[1].set_ylabel("Peak vibration (m/s²)")
        axes[1].set_xlabel("MCU uptime (s), 10 ms bins")
        fig.savefig(session / "signals.png", dpi=140)
        plt.close(fig)

"""Replay a single-boot MMB1 capture through the Swift analyzer and independently check its spectra."""

import argparse
import csv
import io
import struct
import subprocess
import sys
import tempfile
import wave
from collections import Counter
from pathlib import Path

import numpy as np

from analyse import SCALE, frames, timestamps


def make_packets(capture, destination):
    times, values = ([], []), ([], [])
    first_boot = None
    errors = Counter()
    with destination.open("wb") as target:
        for kind, flags, boot, _, first, count, anchor, period, payload in frames(capture.read_bytes(), errors):
            if kind not in (1, 2):
                continue
            if first_boot is None:
                first_boot = boot
            if boot != first_boot:
                raise ValueError("Select a single-boot recording for this comparison.")
            ch = kind - 1
            width = 2 if ch == 0 else 6
            raw = np.frombuffer(payload, dtype="<i2").reshape(count, width // 2)
            clipped = np.any(raw >= 32760) or np.any(raw <= -32760)
            times[ch].append(timestamps(count, anchor, period))
            values[ch].append(raw.astype(float) * (1 / 32768 if ch == 0 else SCALE))
            # Match firmware timestamp anchors when a native block spans multiple ATT values.
            for start in range(0, count, 150 // width):
                stop = min(start + 150 // width, count)
                end = anchor - (((count - stop) * period + 32768) >> 16)
                quality = int(start == 0 and bool(flags)) | (int(clipped) << 1)
                header = struct.pack("<BBBBIIQI", 1, kind, quality, 1, boot, (first + start) % 2**32, end, period)
                frame = header + payload[width * start : width * stop]
                target.write(struct.pack("<H", len(frame)) + frame)
    if any(errors[k] for k in ("invalid_headers", "crc_errors", "truncated_candidates")):
        raise ValueError(f"Damaged USB frames: {dict(errors)}")
    if not all(times):
        raise ValueError("The reference comparison needs both raw channels.")
    return [np.concatenate(t) for t in times], [np.concatenate(v) for v in values]


def run_packets(packets, executable):
    result = subprocess.run([executable, "--packets", packets], capture_output=True, text=True, check=True)
    return list(csv.DictReader(io.StringIO(result.stdout)))


def audio_only(path, executable):
    with wave.open(str(path), "rb") as wav:
        if (wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) != (16000, 1, 2):
            raise ValueError("This acoustic replay expects mono 16 kHz PCM16.")
        values = np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2")
        if not len(values):
            raise ValueError("No PCM frames in this file.")
    with tempfile.TemporaryDirectory() as directory:
        packets = Path(directory) / "packets.bin"
        with packets.open("wb") as target:
            for start in range(0, len(values), 256):
                native = values[start : start + 256]
                clipped = np.any(native >= 32760) or np.any(native <= -32760)
                for offset in range(0, len(native), 96):
                    first = start + offset
                    body = native[offset : offset + 96]
                    anchor = 2_000_000 + ((first + len(body) - 1) * 625 + 5) // 10
                    flags = int(first == 0) | (int(clipped) << 1)
                    frame = struct.pack("<BBBBIIQI", 1, 1, flags, 1, 1, first, anchor, 4096000) + body.tobytes()
                    target.write(struct.pack("<H", len(frame)) + frame)
        records = run_packets(packets, executable)
    if any(r["shared_hz"] or r["imu_rms"] for r in records):
        raise AssertionError("Acoustic-only input yielded a cross-channel result.")
    writer = csv.DictWriter(sys.stdout, fieldnames=records[0].keys())
    writer.writeheader()
    writer.writerows(records)


def compare(session, executable, intervals):
    with tempfile.TemporaryDirectory() as path:
        packets = Path(path) / "packets.bin"
        times, values = make_packets(session / "stream.bin", packets)
        records = run_packets(packets, executable)
    errors = {"audio_RMS_relative": [], "imu_RMS_relative": [], "audio_line_260_dB": [], "audio_line_320_dB": []}
    jointly_valid = sum(bool(r["audio_rms"] and r["imu_rms"]) for r in records)
    for row in records:
        end = round(float(row["end_s"]) * 1e6)
        for ch, key in enumerate(("audio", "imu")):
            if not row[f"{key}_rms"]:
                continue
            left, right = np.searchsorted(times[ch], [end - 250_000, end])
            block = values[ch][left:right]
            demeaned = block - block.mean(axis=0)
            rms = np.sqrt(np.square(demeaned).sum(axis=1).mean())
            if rms > 0:
                errors[f"{key}_RMS_relative"].append(abs(float(row[f"{key}_rms"]) - rms) / rms)
            if ch == 1:
                continue
            hann = np.hanning(len(block) + 1)[:-1]
            fft_length = 1 << (len(block) - 1).bit_length()
            transform = np.fft.rfft(demeaned[:, 0] * hann, n=fft_length)
            for hz in (260, 320):
                bin_index = round(hz / float(row["audio_bin_hz"]))
                level = 20 * np.log10(max(1e-8, np.sqrt(2) * abs(transform[bin_index]) / sum(hann)))
                errors[f"audio_line_{hz}_dB"].append(abs(level - float(row[f"audio_{hz}_db"])))
    print(f"MCU interval {records[0]['end_s']}–{records[-1]['end_s']} s, windows {len(records)}, both valid {jointly_valid}")
    print(f"Windows with a shared line: {sum(bool(r['shared_hz']) for r in records)}")
    for hz in (260, 320):
        matches = [r for r in records if r["audio_hz"] and abs(float(r["audio_hz"]) - hz) <= 3]
        if matches:
            print(f"Audio peak near {hz} Hz: {len(matches)} windows, MCU ends {matches[0]['end_s']}–{matches[-1]['end_s']} s")
    for begin, end in intervals:
        rows = [r for r in records if r["audio_rms"] and begin <= float(r["end_s"]) <= end]
        if not rows:
            raise ValueError(f"No valid sound windows end within {begin}–{end} s")
        medians = [np.median([float(r[f"audio_{hz}_db"]) for r in rows]) for hz in (260, 320)]
        print(f"MCU {begin}–{end} s, {len(rows)} windows: 260 Hz {medians[0]:.2f}, 320 Hz {medians[1]:.2f} dB re 1 FS")
    for name, discrepancies in errors.items():
        if discrepancies:
            print(f"{name}, median={np.median(discrepancies):.8g}, max={max(discrepancies):.8g}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="USB session directory or 16 kHz mono PCM16 WAV")
    parser.add_argument("executable", type=Path)
    parser.add_argument("--interval", nargs=2, type=float, action="append", default=[], metavar=("START_S", "END_S"))
    args = parser.parse_args()
    if args.source.suffix.lower() == ".wav":
        audio_only(args.source, args.executable.resolve())
    else:
        compare(args.source, args.executable.resolve(), args.interval)

"""Build the production Lab modules and check their ZIP against source packets, without playing audio."""
import argparse
import csv
import io
import json
import shutil
import struct
import subprocess
import tempfile
import wave
import zipfile
import zlib
from pathlib import Path

import numpy as np

from check_analyzer_replay import make_packets

ROOT = Path(__file__).resolve().parents[1]


def synthetic(path, seconds):
    """Deterministic PCM / XYZ. This is a software fixture, never a machine run."""
    packets = []
    for channel, rate, count in [(1, 16000, 70), (2, 416, 15)]:
        period = round(65_536_000_000 / rate)
        for start in range(0, rate * seconds, count):
            ix = np.arange(start, min(start + count, rate * seconds))
            v = np.rint(2000 * np.sin(ix * (2 * np.pi * 56 / rate))).astype("<i2")
            raw = v if channel == 1 else np.column_stack((v, -v, v // 2)).astype("<i2")
            anchor = 2_000_000 + ((int(ix[-1]) * period + 32768) >> 16)
            header = struct.pack("<BBBBIIQI", 1, channel, int(start == 0), 1, 8, start, anchor, period)
            packets.append((anchor, header + raw.tobytes()))
    with path.open("wb") as target:
        for _, body in sorted(packets):
            target.write(struct.pack("<H", len(body)) + body)


def verify(archive, reference):
    with zipfile.ZipFile(archive) as z:
        assert z.testzip() is None
        parent = next(n.removesuffix("manifest.json") for n in z.namelist() if n.endswith("/manifest.json") or n == "manifest.json")
        manifest = json.loads(z.read(parent + "manifest.json"))
        def rows(name):
            return list(csv.DictReader(io.StringIO(z.read(parent + name).decode())))
        size = index = 0
        imu = rows("imu.csv")
        audio = rows("audio-blocks.csv")
        block = sample = 0
        times = [[], []]
        values = [[], []]
        wav_data = {}
        for file in {r["wav"] for r in audio}:
            with wave.open(io.BytesIO(z.read(parent + file)), "rb") as wav:
                wav_data[file] = wav.readframes(wav.getnframes())
        with z.open(parent + "raw/packets.mml") as raw, reference.open("rb") as original:
            while header := raw.read(14):
                magic, kind, version, length, _ = struct.unpack("<2sBBHQ", header)
                payload = raw.read(length)
                assert magic == b"ML" and kind == version == 1
                assert zlib.crc32(header + payload) == struct.unpack("<I", raw.read(4))[0]
                assert struct.unpack("<H", original.read(2))[0] == length and original.read(length) == payload
                _, ch, flags, stride, boot, first, last, period = struct.unpack("<BBBBIIQI", payload[:24])
                xyz = np.frombuffer(payload[24:], dtype="<i2").reshape(-1, 1 if ch == 1 else 3)
                n = len(xyz)
                t = last - (((np.arange(n - 1, -1, -1) * period + 32768) >> 16))
                times[ch-1].append(t)
                values[ch-1].append(xyz.astype(float) * (1/32768 if ch == 1 else 0.000122 * 9.80665))
                if ch == 1:
                    row = audio[block]; block += 1
                    start = 2 * int(row["wav_first_sample"])
                    assert wav_data[row["wav"]][start:start+n*2] == payload[24:]
                    assert [int(row[k]) for k in ("boot_id","first_native_index","count","stride","t_first_mcu_us","t_last_mcu_us","period_us_q16","flags")] == [boot, first,n,stride,t[0],last,period,flags]
                else:
                    for i, vector in enumerate(xyz):
                        row = imu[sample]; sample += 1
                        assert [int(row[k]) for k in ("boot_id","native_index","t_mcu_us","x_int16","y_int16","z_int16","flags")] == [boot,(first+i) % 2**32,t[i],*vector,flags]
                size += length + 18; index += 1
            assert not original.read(1)
        assert size == manifest["bytes"] and sample == len(imu) and block == len(audio)
        max_rel = [0.0,0.0]
        times = [np.concatenate(t) for t in times]
        values = [np.concatenate(v) for v in values]
        for r in rows("features.csv"):
            end = round(float(r["window_end_mcu_s"]) * 1e6)
            for c, key in enumerate(("audio_rms_fs", "vibration_rms_m_s2")):
                if not r[key]:
                    continue
                left, right = np.searchsorted(times[c], [end - 250_000, end])
                v = values[c][left:right]
                calc = np.sqrt(np.square(v-v.mean(axis=0)).sum(axis=1).mean())
                max_rel[c] = max(max_rel[c], abs(calc-float(r[key])) / max(calc,1e-10))
        assert max(max_rel) < 1e-4, max_rel
        print(f"ZIP CRC, original payloads ({index}), segmented WAV and every XYZ row match. "
              f"Max relative RMS error versus NumPy: PCM {max_rel[0]:.3g}, XYZ {max_rel[1]:.3g}.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stream", type=Path, nargs="?", help="optional saved, single-boot MMB1 stream.bin")
    parser.add_argument("--seconds", type=int, default=6, help="length of the synthetic fixture in seconds")
    parser.add_argument("--fixture-dir", type=Path, help="copy the verified test catalogue to a new directory for simulator UI tests")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mechmote-lab-") as directory:
        work = Path(directory)
        packets = work / "packets.bin"
        if args.stream:
            make_packets(args.stream, packets)
        else:
            if args.seconds < 4:
                parser.error("Use a synthetic fixture of at least four seconds.")
            synthetic(packets, args.seconds)
        modules = ["Measurement","RealtimeAnalyzer","LabFiles","LabStore","LabAnalysis","LabExport"]
        binary = work / "LabCheck"
        subprocess.run(["swiftc","-O",*[str(ROOT / f"ios/MechMote/{m}.swift") for m in modules],
                        ROOT / "ios/tests/LabCheck.swift","-o",binary],check=True)
        fixture_args = ["--ui-fixtures"] if args.fixture_dir else []
        subprocess.run([binary, packets, work/"library", *fixture_args], check=True)
        verify(work/"reference.zip", packets)
        if args.fixture_dir:
            shutil.copytree(work/"library", args.fixture_dir)


if __name__ == "__main__":
    main()

import struct
import unittest
import zlib
from collections import Counter

import numpy as np
from analyse import HEADER, SCALE, frames, rms_values, timestamps
from taps import peak_time


class AcquisitionTests(unittest.TestCase):
    def test_crc_and_reentry(self):
        payload = struct.pack("<hh", -200, 300)
        frame = HEADER.pack(b"MMB1", 1, 0, len(payload), 1, 0, 222, 2, 2**32 + 11, 4096000) + payload
        packet = frame + struct.pack("<I", zlib.crc32(frame))
        broken = packet[:-1] + bytes([packet[-1] ^ 255])
        errors = Counter()
        good = list(frames(b"noise" + broken + packet + packet[:15], errors))
        false_header = HEADER.pack(b"MMB1", 1, 0, 512, 1, 7, 0, 256, 50000, 4096000)
        self.assertEqual(len(list(frames(false_header + packet, Counter()))), 1)
        self.assertEqual(len(good), 1)
        self.assertEqual(good[0][-1], payload)
        self.assertEqual(errors["crc_errors"], 1)
        self.assertEqual(errors["trailing_bytes"], 15)
        self.assertEqual(timestamps(2, 2**32 + 11, 4096000).tolist(), [2**32 - 52, 2**32 + 11])

    def test_synthetic_signals(self):
        t = np.arange(400)
        for a in (0, 7000):
            p = np.full(400, a, dtype="int16")
            result = rms_values(p, np.column_stack([p, p, p]))
            np.testing.assert_array_equal(result[:5], 0)
            self.assertEqual(result[5], a / 32768)
        sine = np.rint(4000 * np.sin(2 * np.pi * t / 40)).astype("int16")
        xyz = np.column_stack([sine, sine * 0, sine * 0 + 8200])
        result = rms_values(sine, xyz)
        np.testing.assert_allclose(
            result[[0, 3, 4]], [4000 * SCALE / np.sqrt(2)] * 2 + [4000 / 32768 / np.sqrt(2)], rtol=0.0002
        )

    def test_tap_peak_sign_and_rejected_background(self):
        def event(step, peak):
            t = np.arange(0, 400000, step, dtype=np.int64)
            v = np.zeros((len(t), 1), dtype=np.int16)
            if peak:
                v[np.argmin(np.abs(t - peak)), 0] = 800
            return t, v, np.arange(len(t)), np.zeros(len(t))

        mic = peak_time(event(63, 226000), 200000, 245000)
        imu = peak_time(event(2400, 220000), 200000, 245000)
        self.assertAlmostEqual((mic - imu) / 1000, 6, delta=1.3)
        with self.assertRaisesRegex(ValueError, "noise"):
            peak_time(event(63, None), 200000, 245000)

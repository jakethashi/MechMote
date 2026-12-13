#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>

namespace acq {
constexpr float AccScale = 0.000122f * 9.80665f;
constexpr uint32_t NoMic = 1, NoImu = 2, MicGap = 4, ImuGap = 8, MicClip = 16, ImuClip = 32;
inline void le16(uint8_t *p, uint16_t v) {
  p[0] = v;
  p[1] = v >> 8;
}
inline void le32(uint8_t *p, uint32_t v) {
  for (int i = 0; i < 4; i++)
    p[i] = v >> (8 * i);
}
inline void le64(uint8_t *p, uint64_t v) {
  le32(p, v);
  le32(p + 4, v >> 32);
}
inline void f32(uint8_t *p, float v) {
  uint32_t bits;
  memcpy(&bits, &v, 4);
  le32(p, bits);
}
struct Features {
  uint64_t start = 0, first[2] = {};
  uint32_t count[2] = {}, flags = 0;
  float rms[3] = {}, total = 0, mic = 0, micPeak = 0, accPeak = 0;
  static constexpr unsigned Size = 64;
  void pack(uint8_t *b) const {
    le64(b, start);
    le32(b + 8, count[0]);
    le32(b + 12, count[1]);
    le32(b + 16, flags);
    le64(b + 20, first[0]);
    le64(b + 28, first[1]);
    for (int i = 0; i < 3; i++)
      f32(b + 36 + 4 * i, rms[i]);
    f32(b + 48, total);
    f32(b + 52, mic);
    f32(b + 56, micPeak);
    f32(b + 60, accPeak);
  }
};
struct Window {
  static constexpr unsigned MaxImu = 950;
  Features f;
  int64_t sum[4] = {}, squares[4] = {};
  int16_t xyz[MaxImu][3], lo = 32767, hi = -32768;
  void reset(uint64_t start) {
    f = Features();
    f.start = start;
    memset(sum, 0, sizeof(sum));
    memset(squares, 0, sizeof(squares));
    lo = 32767;
    hi = -32768;
  }
  void add(unsigned ch, uint64_t index, const int16_t *v, uint32_t flags) {
    unsigned n = f.count[ch]++;
    if (!n)
      f.first[ch] = index;
    else if (index != f.first[ch] + n)
      f.flags |= ch ? ImuGap : MicGap;
    f.flags |= flags;
    if (ch && n >= MaxImu) {
      f.flags |= ImuGap;
      return;
    }
    if (ch)
      memcpy(xyz[n], v, 6);
    else {
      lo = std::min(lo, *v);
      hi = std::max(hi, *v);
    }
    for (unsigned a = 0; a < (ch ? 3u : 1u); a++) {
      int32_t x = v[a];
      unsigned k = ch ? a + 1 : 0;
      sum[k] += x;
      squares[k] += x * x;
      if (x <= -32760 || x >= 32760)
        f.flags |= ch ? ImuClip : MicClip;
    }
  }
  Features finish() {
    f.total = 0;
    float means[3] = {};
    for (unsigned k = 0; k < 4; k++) {
      unsigned n = f.count[k ? 1 : 0];
      if (!n) {
        f.flags |= k ? NoImu : NoMic;
        continue;
      }
      double mean = double(sum[k]) / n;
      float sd = sqrt(std::max(0., double(squares[k]) / n - mean * mean));
      if (k) {
        means[k - 1] = mean;
        f.rms[k - 1] = sd * AccScale;
        f.total += f.rms[k - 1] * f.rms[k - 1];
      } else {
        f.mic = sd / 32768.f;
        f.micPeak = std::max(std::fabs(hi / 32768.f), std::fabs(lo / 32768.f));
      }
    }
    f.total = sqrtf(f.total);
    float maxSq = 0;
    for (unsigned i = 0; i < std::min<unsigned>(f.count[1], MaxImu); i++) {
      float sq = 0;
      for (int a = 0; a < 3; a++) {
        float d = xyz[i][a] - means[a];
        sq += d * d;
      }
      maxSq = std::max(sq, maxSq);
    }
    f.accPeak = sqrtf(maxSq) * AccScale;
    if (f.count[0] && (f.count[0] < 15700 || f.count[0] > 16300))
      f.flags |= MicGap;
    if (f.count[1] && (f.count[1] < 400 || f.count[1] > 440))
      f.flags |= ImuGap;
    return f;
  }
};

} // namespace acq

#pragma once
#include "RmsWindow.h"

namespace acq {
// Short foreground Monitor windows share the acquisition clock with the 1 s measurements.
class FastLevels {
  static constexpr uint32_t Width = 40000;
  struct Bin {
    int32_t sum[4] = {};
    int64_t squares[4] = {};
    uint16_t count[2] = {};
    uint8_t flags = 0;
  };
  Bin bins[4];
  uint64_t start = 0, watermark[2] = {};
  bool enabled = false;

public:
  void subscribe(bool wanted, uint64_t now) {
    if (enabled == wanted) return;
    enabled = wanted;
    if (wanted) {
      start = (now / Width + 1) * Width;
      for (auto &bin : bins) bin = Bin{};
      watermark[0] = watermark[1] = 0;
    }
  }
  void add(unsigned ch, uint64_t time, const int16_t *values, uint32_t flags) {
    if (!enabled) return;
    watermark[ch] = std::max(time, watermark[ch]);
    if (time < start || time >= start + sizeof(bins)/sizeof(Bin) * Width) return;
    auto &b = bins[(time / Width) % 4];
    ++b.count[ch];
    b.flags |= flags;
    for (unsigned j = 0; j < (ch ? 3u : 1u); ++j) {
      unsigned axis = ch ? j+1 : 0;
      int32_t v = values[j];
      b.sum[axis] += v;
      b.squares[axis] += v*v;
      if (v <= -32760 || v >= 32760) b.flags |= ch ? ImuClip : MicClip;
    }
  }
  bool take(uint64_t now, uint32_t boot, uint8_t *out) {
    if (!enabled || now < start + Width) return false;
    if (now >= start + 4*Width) {
      // The loop stalled longer than our buffers. The sequence jump marks the loss.
      subscribe(false, now); subscribe(true, now); return false;
    }
    if (std::min(watermark[0],watermark[1]) < start+Width && now < start+Width+80000)
      return false;
    const auto index = start / Width;
    auto &b = bins[index % 4];
    if (!b.count[0]) b.flags |= NoMic;
    else if (b.count[0] < 625 || b.count[0] > 655) b.flags |= MicGap;
    if (!b.count[1]) b.flags |= NoImu;
    else if (b.count[1] < 15 || b.count[1] > 19) b.flags |= ImuGap;
    out[0] = 1; out[1] = b.flags;
    le32(out+2, boot); le32(out+6, uint32_t(index));
    for (unsigned axis=0; axis<4; ++axis) {
      const auto n = b.count[axis != 0];
      double mean = n ? double(b.sum[axis])/n : 0;
      double rms = n ? sqrt(std::max(0., double(b.squares[axis])/n-mean*mean)) : 0;
      if (!axis) f32(out+16, rms / 32768.);
      else le16(out+8+2*axis, uint16_t(std::lround(rms*AccScale*1000)));
    }
    b = Bin{};
    start += Width;
    return true;
  }
};
}

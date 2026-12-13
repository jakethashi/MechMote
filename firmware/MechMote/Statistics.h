#pragma once
#include "RmsWindow.h"

namespace acq {
// Each accepted interval is one second. Average the window powers before taking the square root.
struct LevelStatistics {
  uint32_t period = 0, seconds = 0, valid[2] = {};
  double powerSum[2] = {};
  float highest[2] = {};

  void add(const Features &f) {
    if (seconds == UINT32_MAX) return;
    ++seconds;
    const float rms[] = {f.mic, f.total};
    constexpr unsigned unusable[] = {NoMic | MicGap | MicClip, NoImu | ImuGap | ImuClip};
    for (unsigned ch = 0; ch < 2; ++ch) {
      if (!f.count[ch] || (f.flags & unusable[ch])) continue;
      ++valid[ch];
      powerSum[ch] += double(rms[ch]) * rms[ch];
      highest[ch] = std::max(highest[ch], rms[ch]);
    }
  }

  static constexpr unsigned WireSize = 40;
  void pack(uint8_t *b, uint32_t boot, bool persistent) const {
    b[0] = 1; b[1] = persistent; b[2] = b[3] = 0;
    le32(b+4, boot); le32(b+8, period); le32(b+12, seconds);
    for (unsigned ch = 0; ch < 2; ++ch) {
      auto p = b + 16 + 12*ch;
      le32(p, valid[ch]);
      f32(p+4, valid[ch] ? std::sqrt(powerSum[ch]/valid[ch]) : 0);
      f32(p+8, highest[ch]);
    }
  }
};
}

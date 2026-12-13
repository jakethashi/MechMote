#pragma once
#include <cstdint>

// 31-tap half-band FIR from firwin(31, .5, window=("kaiser", 7)) in Q15.
// One to three cascaded stages implement decimation by 2, 4 and 8.
namespace scope {
class HalfBand {
  int16_t history[32]{};
  unsigned next = 0, filled = 0;

  int sample(unsigned lag) const { return history[(next - 1 - lag) & 31]; }

public:
  void reset() { next = filled = 0; }

  bool push(int16_t input, bool take, int16_t &out, bool &clipped) {
    history[next] = input;
    next = (next + 1) & 31;
    if (filled < 31)
      ++filled;
    if (!take || filled < 31)
      return false;

    const int32_t taps[] = {-4, 35, -124, 321, -708, 1441, -3050, 10281};
    int32_t sum = sample(15) * 16384;
    for (unsigned j = 0; j < 8; ++j)
      sum += taps[j] * (sample(j * 2) + sample(30 - j * 2));
    int32_t result = (sum + (sum >= 0 ? 16384 : -16384)) / 32768;
    if (result > 32767) {
      result = 32767;
      clipped = true;
    }
    if (result < -32768) {
      result = -32768;
      clipped = true;
    }
    out = static_cast<int16_t>(result);
    return true;
  }
};

class Decimator {
  HalfBand stages[3];

public:
  void reset() {
    for (auto &stage : stages)
      stage.reset();
  }
  static unsigned delaySamples(unsigned stride) { return 15 * (stride - 1); }

  // Output represents native index 'index - delaySamples(stride)'.
  bool push(int16_t value, uint64_t index, unsigned stride, int16_t &out,
            bool &clipped) {
    for (unsigned factor = 2, stage = 0; factor <= stride; factor *= 2, ++stage)
      if (!stages[stage].push(value, (index & (factor - 1)) == 0, value,
                              clipped))
        return false;
    out = value;
    return true;
  }
};
} // namespace scope

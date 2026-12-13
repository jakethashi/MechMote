#include "../MechMote/AnalyzerFilter.h"
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <initializer_list>

constexpr double tau = 6.283185307179586;
constexpr unsigned fs = 16000;

// Verify absolute native-index alignment, group delay and passband on unaligned
// starts. Resetting must never supply invented warm-up samples to an FFT.
double tone(unsigned stride, double f, double *relativeError = nullptr) {
  scope::Decimator dec;
  uint64_t start = (1ULL << 32) - 89;
  uint64_t previous = 0;
  unsigned emitted = 0;
  double sum = 0, error = 0, expectedSum = 0;
  for (uint64_t time = start; time < start + fs; ++time) {
    auto signal = [&](uint64_t i) {
      return 8000 * std::sin(tau * (i - start) * f / fs);
    };
    int16_t input = std::lround(signal(time)), value;
    bool clipped = false;
    if (!dec.push(input, time, stride, value, clipped))
      continue;
    assert(!clipped);
    assert(time - start >= 2 * scope::Decimator::delaySamples(stride));
    if (emitted)
      assert(time - previous == stride);
    previous = time;
    ++emitted;
    double expected = signal(time - scope::Decimator::delaySamples(stride));
    sum += double(value) * value;
    error += (value - expected) * (value - expected);
    expectedSum += expected * expected;
  }
  assert(emitted >=
         (fs - 2 * scope::Decimator::delaySamples(stride)) / stride - 1);
  if (relativeError)
    *relativeError = std::sqrt(error / expectedSum);
  return std::sqrt(sum / emitted);
}

int main() {
  for (unsigned stride : {1u, 2u, 4u, 8u}) {
    double passbandError = 0;
    double passbandRMS = tone(stride, 233, &passbandError);
    assert(passbandError < 0.001);
    if (stride > 1) {
      // Above the new Nyquist frequency, a naive 'take every Nth sample'
      // aliases this tone.
      double stopbandRMS = tone(stride, fs * 0.72 / stride);
      assert(stopbandRMS / passbandRMS < 0.002);
    }
    scope::Decimator dec;
    for (unsigned run = 0; run < 2; ++run) {
      dec.reset();
      int first = -1;
      for (unsigned i = 0; i < 512; ++i) {
        bool clipped = false;
        int16_t value = 0;
        if (!dec.push(run ? int16_t(-1234) : int16_t(2222), i, stride, value,
                      clipped))
          continue;
        if (first < 0)
          first = i;
        assert(!clipped && value == (run ? -1234 : 2222));
      }
      assert(first >= 0 &&
             unsigned(first) >= 2 * scope::Decimator::delaySamples(stride));
    }
  }
  std::puts(
      "analyzer decimation, group delay, reset and native index wrap: PASS");
}

#include "../MechMote/FastLevels.h"
#include <cassert>
#include <cstdio>

static void monitorSamples(acq::FastLevels &levels, unsigned tick, bool mic = true, unsigned flags = 0) {
  for (int j = 0; j < 640 && mic; ++j) {
    int16_t pcm = 1200 + ((j & 1) ? 200 : -200);
    levels.add(0, tick * 40000ULL + j * 40000ULL / 640, &pcm, flags);
  }
  for (int j = 0; j < 16; ++j) {
    int16_t xyz[] = {int16_t(3000 + ((j & 1) ? 100 : -100)), -1200, 8100};
    levels.add(1, tick * 40000ULL + j * 2500, xyz, 0);
  }
}

static void checkMonitor() {
  acq::FastLevels levels;
  uint8_t bytes[20];
  levels.subscribe(true, 800);
  monitorSamples(levels, 1);
  monitorSamples(levels, 2);
  assert(levels.take(100100, 55, bytes) && bytes[0] == 1 && bytes[1] == 0 && bytes[2] == 55 && bytes[6] == 1);
  assert(bytes[10] == 120 && bytes[11] == 0 && bytes[12] == 0 && bytes[14] == 0);
  float mic;
  memcpy(&mic, bytes + 16, sizeof(mic));
  assert(mic == 200.f / 32768);
  monitorSamples(levels, 3, false);
  monitorSamples(levels, 4, true, acq::MicGap);
  assert(levels.take(162000, 55, bytes) && bytes[6] == 2);
  assert(levels.take(162000, 55, bytes) && bytes[6] == 3 && bytes[1] == acq::NoMic);
  monitorSamples(levels, 5);
  assert(levels.take(205000, 55, bytes) && bytes[6] == 4 && bytes[1] == acq::MicGap);
  levels.subscribe(false, 205000);
  assert(!levels.take(210000, 55, bytes));
}

int main() {
  checkMonitor();
  for (int mode = 0; mode <= 2; ++mode) {
    acq::Window w;
    w.reset(0);
    for (unsigned i = 0; i < 16000; ++i) {
      auto pcm = int16_t(mode == 0   ? 0
                         : mode == 1 ? 1234
                                     : std::lround(4500. * std::sin(i * (2. * 3.141592653589793 / 160.))));
      w.add(0, i, &pcm, 0);
    }
    for (unsigned i = 0; i < 416; ++i) {
      int16_t xyz[] = {
          int16_t(mode == 2 ? std::lround(400. * std::sin(i * (2. * 3.141592653589793 / 52.))) : 0), 0, 8197};
      w.add(1, i, xyz, 0);
    }
    auto f = w.finish();
    assert(f.flags == 0 && f.count[0] == 16000 && f.count[1] == 416);
    assert(std::fabs(f.mic - (mode == 2 ? 4500. / 32768 / std::sqrt(2.) : 0.)) < 1. / 32768);
    assert(std::fabs(f.total - (mode == 2 ? 400. * acq::AccScale / std::sqrt(2.) : 0.)) < acq::AccScale);
    assert(f.rms[2] == 0);
  }
  acq::Window w;
  w.reset(0);
  int16_t clipped = -32768;
  w.add(0, 0, &clipped, 0);
  w.add(0, 2, &clipped, 0);
  auto flags = w.finish().flags;
  assert((flags & (acq::MicGap | acq::MicClip | acq::NoImu)) == (acq::MicGap | acq::MicClip | acq::NoImu));
  puts("Device RMS: zero, DC, sine, gravity, discontinuity, rail and missing sensor passed");
}

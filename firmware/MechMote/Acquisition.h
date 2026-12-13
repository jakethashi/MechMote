#pragma once
#include <Arduino.h>
#include <cmath>
#include <cstring>
#include <algorithm>
#include "Journal.h"
#include "FastLevels.h"

// TIMER4 is reserved for acquisition. Separate capture registers avoid ISR/main races.
class SampleClock {
  uint32_t previous = 0;
  uint64_t high = 0;

public:
  void begin() {
    NRF_TIMER4->MODE = TIMER_MODE_MODE_Timer;
    NRF_TIMER4->BITMODE = TIMER_BITMODE_BITMODE_32Bit;
    NRF_TIMER4->PRESCALER = 4;
    NRF_TIMER4->TASKS_CLEAR = 1;
    NRF_TIMER4->TASKS_START = 1;
  }
  static uint32_t capture(unsigned cc) {
    NRF_TIMER4->TASKS_CAPTURE[cc] = 1;
    return NRF_TIMER4->CC[cc];
  }
  uint64_t now() {
    uint32_t t = capture(0);
    if (t < previous)
      high += 1ULL << 32;
    previous = t;
    return high + t;
  }
  uint64_t past(uint32_t t) {
    uint64_t n = now();
    return n - uint32_t(uint32_t(n) - t);
  }
};
namespace acq {
class PacketStream {
  static constexpr unsigned Capacity = 16384;
  uint8_t bytes[Capacity], frame[40 + 512 + 4];
  uint32_t head = 0, tail = 0;

public:
  bool active = false, raw = false;
  uint32_t dropped = 0, highWater = 0;
  void mode(bool start) {
    head = tail = 0;
    active = start;
  }
  void send(uint8_t type, uint8_t flags, uint32_t boot, uint32_t seq, uint64_t first, uint32_t count,
            uint64_t last, uint32_t period, const void *payload, unsigned len) {
    if (!active || (type <= 2 && !raw))
      return;
    const unsigned size = 44 + len;
    if (len > 512 || size > Capacity - (head - tail)) {
      ++dropped;
      return;
    }
    memcpy(frame, "MMB1", 4);
    frame[4] = type;
    frame[5] = flags;
    le16(frame + 6, len);
    le32(frame + 8, boot);
    le32(frame + 12, seq);
    le64(frame + 16, first);
    le32(frame + 24, count);
    le64(frame + 28, last);
    le32(frame + 36, period);
    memcpy(frame + 40, payload, len);
    le32(frame + 40 + len, checksum(frame, len + 40));
    unsigned pos = head % Capacity, n = std::min(size, Capacity - pos);
    memcpy(bytes + pos, frame, n);
    memcpy(bytes, frame + n, size - n);
    head += size;
    highWater = std::max(highWater, head - tail);
  }
  void pump() {
    if (!active || head == tail)
      return;
    auto room = Serial.availableForWrite();
    if (room <= 0)
      return;
    unsigned pos = tail % Capacity,
             n = std::min<unsigned>(room, std::min<unsigned>(head - tail, Capacity - pos));
    tail += Serial.write(bytes + pos, n);
  }
};

// Fit each source clock separately. FIFO and DMA observation points share the MCU clock.
struct Rate {
  uint64_t origin = 0, originIndex = 0, last = 0;
  uint32_t period;
  explicit Rate(float hz) : period(lround(65536. * 1e6 / hz)) {}
  uint64_t map(uint64_t observed, uint64_t lastIndex, unsigned n, bool &gap) {
    if (!origin || gap) {
      origin = observed;
      originIndex = lastIndex;
      last = observed;
      return observed;
    }
    if (observed - origin > 500000 && lastIndex > originIndex) {
      double p = double(observed - origin) * 65536 / (lastIndex - originIndex);
      if (p > period * .94 && p < period * 1.06)
        period = uint32_t(p + 0.5);
    }
    uint64_t prediction = last + ((uint64_t(n) * period + 32768) >> 16);
    int64_t error = int64_t(observed) - int64_t(prediction);
    if (error > 12000 || error < -12000) {
      gap = true;
      origin = observed;
      originIndex = lastIndex;
      last = observed;
    } else
      last = prediction + int64_t(std::max(-100., std::min(100., error * .04)));
    return last;
  }
};
class Acquisition {
  Window windows[2];
  uint64_t nextEnd = 1000000;
  uint32_t pendingFault[2] = {};
  bool on[2] = {true, true};

public:
  using BlockObserver = void (*)(unsigned, const int16_t *, unsigned, uint64_t, uint64_t, uint32_t, bool);
  BlockObserver observer = nullptr;
  FastLevels fast;
  SampleClock clock;
  PacketStream usb;
  Rate rate[2] = {Rate(16000), Rate(416)};
  uint32_t boot = 0, seq[2] = {}, clip[2] = {}, gaps[2] = {}, bleDrops = 0, invalid = 0;
  uint64_t samples[2] = {};
  Features latest;
  void begin(uint32_t session, bool mic, bool imu) {
    boot = session;
    on[0] = mic;
    on[1] = imu;
    clock.begin();
    windows[0].reset(0);
    windows[1].reset(1000000);
  }
  void fault(unsigned ch) {
    ++gaps[ch];
    const auto flag = ch ? ImuGap : MicGap;
    pendingFault[ch] |= flag;
    auto sec = clock.now() / 1000000;
    auto &w = windows[sec % 2];
    if (w.f.start == sec * 1000000)
      w.f.flags |= flag;
  }
  void block(unsigned ch, const int16_t *v, unsigned n, uint64_t observed, uint64_t first) {
    if (!n)
      return;
    bool gap = pendingFault[ch] != 0;
    uint64_t anchor = rate[ch].map(observed, first + n - 1, n, gap);
    if (gap && !pendingFault[ch])
      fault(ch);
    uint32_t mark = pendingFault[ch];
    pendingFault[ch] = 0;
    unsigned axes = ch ? 3 : 1;
    usb.send(ch + 1, mark, boot, seq[ch]++, first, n, anchor, rate[ch].period, v, n * axes * 2);
    if (observer) observer(ch, v, n, first, anchor, rate[ch].period, gap);
    bool late = false;
    for (unsigned j = 0; j < n; j++) {
      uint64_t back = (uint64_t(n - 1 - j) * rate[ch].period + 32768) >> 16;
      if (back > anchor)
        continue;
      uint64_t t = anchor - back, start = t / 1000000 * 1000000;
      auto &w = windows[(t / 1000000) % 2];
      if (w.f.start != start) {
        late = true;
        continue;
      }
      const int16_t *s = v + j * axes;
      for (unsigned a = 0; a < axes; a++)
        if (s[a] <= -32760 || s[a] >= 32760) {
          ++clip[ch];
          break;
        }
      w.add(ch, first + j, s, mark);
      fast.add(ch, t, s, mark);
    }
    if (late)
      fault(ch);
    samples[ch] += n;
  }
  bool update() {
    uint64_t now = clock.now();
    if (now < nextEnd + 90000)
      return false;
    auto &w = windows[((nextEnd / 1000000) - 1) % 2];
    latest = w.finish();
    if (!on[0])
      latest.flags |= NoMic;
    if (!on[1])
      latest.flags |= NoImu;
    if (latest.flags)
      ++invalid;
    uint8_t b[Features::Size];
    latest.pack(b);
    usb.send(3, 0, boot, nextEnd / 1000000, 0, 1, nextEnd, 0, b, sizeof(b));
    w.reset(nextEnd + 1000000);
    nextEnd += 1000000;
    return true;
  }
};
} // namespace acq

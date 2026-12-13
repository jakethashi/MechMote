#pragma once
#include "Monitor.h"
#include "Acquisition.h"
#include <PDM.h>
#ifndef MECHMOTE_CHANNEL_MASK
#define MECHMOTE_CHANNEL_MASK 3
#endif
#include <nrf_gpio.h>

template <unsigned Size> struct SampleWindow {
  float data[Size] = {};
  uint32_t count = 0;
  void add(float x) { data[count++ % Size] = x; }
  void copy(float *out) const {
    for (unsigned i = 0; i < Size; i++)
      out[i] = data[(count + i) % Size];
  }
};
class Sensors {
  static constexpr uint8_t address = 0x6a;
  struct AudioBlock {
    uint64_t first;
    uint32_t end;
    uint16_t size;
    int16_t values[256];
  };
  static constexpr unsigned Slots = 16;
  AudioBlock audio[Slots];
  volatile uint32_t produced = 0, consumed = 0;
  volatile uint32_t micLoss = 0;
  uint64_t audioIndex = 0, imuIndex = 0;
  bool priming = true;
  int16_t imuBlock[16][3];
  unsigned imuFill = 0;
  SampleWindow<mech::N> microphone, acc[3];
  uint32_t micBad = 0, imuBad = 0, clipped = 0;
  mech::MicDecimator decimate;
  // TWIM1 is dedicated to the onboard IMU on this Sense revision. Use the
  // hardware repeated start and STOP shortcuts; a stalled bus must not block USB or PDM.
  void startBus() {
    auto *bus = NRF_TWIM1;
    bus->ENABLE = 0;
    uint32_t sda = g_ADigitalPinMap[PIN_WIRE1_SDA], scl = g_ADigitalPinMap[PIN_WIRE1_SCL];
    for (uint32_t pin : {sda, scl})
      nrf_gpio_cfg(pin, NRF_GPIO_PIN_DIR_INPUT, NRF_GPIO_PIN_INPUT_CONNECT, NRF_GPIO_PIN_PULLUP,
                   NRF_GPIO_PIN_S0D1, NRF_GPIO_PIN_NOSENSE);
    bus->PSEL.SDA = sda;
    bus->PSEL.SCL = scl;
    bus->FREQUENCY = TWIM_FREQUENCY_FREQUENCY_K400;
    bus->INTENCLR = 0xffffffff;
    bus->ENABLE = TWIM_ENABLE_ENABLE_Enabled;
  }
  bool transfer(uint8_t *tx, unsigned txSize, uint8_t *rx, unsigned rxSize) {
    auto *bus = NRF_TWIM1;
    bus->ADDRESS = address;
    bus->EVENTS_STOPPED = 0;
    bus->EVENTS_ERROR = 0;
    bus->ERRORSRC = bus->ERRORSRC;
    bus->TXD.PTR = reinterpret_cast<uint32_t>(tx);
    bus->TXD.MAXCNT = txSize;
    bus->RXD.PTR = reinterpret_cast<uint32_t>(rx);
    bus->RXD.MAXCNT = rxSize;
    bus->SHORTS =
        rxSize ? (TWIM_SHORTS_LASTTX_STARTRX_Msk | TWIM_SHORTS_LASTRX_STOP_Msk) : TWIM_SHORTS_LASTTX_STOP_Msk;
    __DMB();
    bus->TASKS_STARTTX = 1;
    const uint32_t started = micros();
    while (!bus->EVENTS_STOPPED && !bus->EVENTS_ERROR && micros() - started < 3000) {
    }
    bool ok = bus->EVENTS_STOPPED && !bus->EVENTS_ERROR && bus->TXD.AMOUNT == txSize &&
              (!rxSize || bus->RXD.AMOUNT == rxSize);
    if (!ok) {
      bus->SHORTS = 0;
      bus->TASKS_STOP = 1;
      const uint32_t stop = micros();
      while (!bus->EVENTS_STOPPED && micros() - stop < 500) {
      }
      startBus();
    }
    __DMB();
    return ok;
  }
  bool reg(uint8_t r, uint8_t v) {
    uint8_t tx[] = {r, v};
    return transfer(tx, 2, nullptr, 0);
  }
  bool bytes(uint8_t r, uint8_t *dst, uint8_t n) { return transfer(&r, 1, dst, n); }
  void restartFifo() {
    imuBad = millis();
    measure.fault(1);
    imuFill = 0;
    for (auto &axis : acc)
      axis.count = 0;
    reg(0x0a, 0);
    reg(0x0a, 0x36); // Continuous FIFO at 416 Hz, XYZ accelerometer only.
  }

public:
  acq::Acquisition measure;
  uint32_t fifoOverruns = 0, busErrors = 0;
  uint8_t identity = 0;
  bool micOK = false, imuOK = false;
  uint32_t audioDrops() const { return micLoss; }
  uint32_t imuLoss = 0;
  uint32_t micSamples() const { return uint32_t(measure.samples[0]); }
  uint32_t imuSamples() const { return uint32_t(measure.samples[1]); }
  float accelerationMagnitude() const {
    if (!acc[0].count)
      return 0;
    float squared = 0;
    for (const auto &axis : acc) {
      float sample = axis.data[(axis.count - 1) % mech::N];
      squared += sample * sample;
    }
    return std::sqrt(squared);
  }
  void onAudio() {
    uint32_t end = SampleClock::capture(1);
    // Always drain the BSP double buffer, including the initial empty DMA buffer.
    unsigned n = PDM.available() / 2;
    if (!n)
      return;
    if (priming || produced - consumed >= Slots || n > 256) {
      int16_t discard[32];
      unsigned read = 0;
      while (PDM.available() >= 2) {
        int got = PDM.read(discard, std::min<int>(sizeof(discard), PDM.available()));
        if (got <= 0)
          break;
        read += got / 2;
      }
      if (!priming) {
        ++micLoss;
        audioIndex += read;
      }
      priming = false;
      return;
    }
    auto &b = audio[produced % Slots];
    b.size = PDM.read(b.values, n * 2) / 2;
    b.first = audioIndex;
    b.end = end;
    audioIndex += b.size;
    __DMB();
    ++produced;
  }
  void begin(void (*callback)(), uint32_t boot, bool startAudio = true) {
    measure.begin(boot, MECHMOTE_CHANNEL_MASK & 1, MECHMOTE_CHANNEL_MASK & 2);
    if (MECHMOTE_CHANNEL_MASK & 2) {
      pinMode(PIN_LSM6DS3TR_C_POWER, OUTPUT_H0H1);
      digitalWrite(PIN_LSM6DS3TR_C_POWER, HIGH);
      delay(35);
      startBus();
      imuOK = bytes(0x0f, &identity, 1) && identity == 0x6a && reg(0x12, 0x44) && reg(0x11, 0) &&
              reg(0x0a, 0) && reg(0x10, 0x68) && reg(0x08, 1) && reg(0x0a, 0x36);
    }
    if (startAudio) enableAudio(callback);
  }
  void enableAudio(void (*callback)()) {
    if (!micOK && (MECHMOTE_CHANNEL_MASK & 1)) {
      priming = true;
      PDM.setBufferSize(512);
      PDM.onReceive(callback);
      micOK = PDM.begin(1, 16000);
      if (micOK)
        PDM.setGain(20);
    }
  }
  void disableAudio() {
    if (micOK) PDM.end();
    micOK = false;
    consumed = produced;
    microphone.count = 0;
    measure.fault(0);
  }
  void poll() {
    static uint64_t expected = 0;
    while (consumed != produced) {
      __DMB();
      const auto &b = audio[consumed % Slots];
      if (b.first != expected) {
        measure.fault(0);
        microphone.count = 0;
        micBad = millis();
      }
      expected = b.first + b.size;
      measure.block(0, b.values, b.size, measure.clock.past(b.end), b.first);
      for (unsigned i = 0; i < b.size; i++) {
        int16_t v = b.values[i];
        if (v >= 32760 || v <= -32760)
          clipped = millis();
        float sample;
        if (decimate.sample(v, sample))
          microphone.add(sample);
      }
      __DMB();
      ++consumed;
    }
    if (!imuOK)
      return;
    uint8_t st[2];
    auto before = measure.clock.now();
    if (!bytes(0x3a, st, 2)) {
      ++imuLoss;
      ++busErrors;
      restartFifo();
      return;
    }
    uint64_t snapshot = (before + measure.clock.now()) / 2;
    if (st[1] & 0x40) {
      ++imuLoss;
      ++fifoOverruns;
      restartFifo();
      return;
    }
    unsigned words = st[0] | ((st[1] & 15) << 8);
    while (words >= 3) {
      uint8_t b[6];
      for (int k = 0; k < 3; k++)
        if (!bytes(0x3e, b + 2 * k, 2)) {
          ++imuLoss;
          ++busErrors;
          restartFifo();
          return;
        }
      for (int k = 0; k < 3; k++) {
        int16_t v = int16_t(b[2 * k] | (uint16_t(b[2 * k + 1]) << 8));
        imuBlock[imuFill][k] = v;
        if (v >= 32760 || v <= -32760)
          imuBad = millis();
        acc[k].add(v * acq::AccScale);
      }
      ++imuIndex;
      ++imuFill;
      if (imuFill == 16) {
        uint64_t age = ((uint64_t(2 * (words / 3) - 1) * measure.rate[1].period + 65536) >> 17);
        measure.block(1, imuBlock[0], imuFill, snapshot - age, imuIndex - imuFill);
        imuFill = 0;
      }
      words -= 3;
    }
  }
  bool frames(mech::Spectrum &spec, const mech::Config &cfg, float f0, float f1, mech::Peak &m,
              mech::Peak &a) {
    static uint32_t previousMic = 0, previousImu = 0;
    float samples[mech::N];
    uint32_t now = millis();
    if (micOK && microphone.count >= mech::N && microphone.count != previousMic) {
      microphone.copy(samples);
      m = spec.run(samples, 1000, cfg, f0);
      if (now - clipped < 300)
        m.quality = mech::Clip;
      if (now - micBad < 300)
        m.quality = mech::Gap;
    } else
      m.quality = mech::Gap;
    if (imuOK && acc[0].count >= mech::N && acc[0].count != previousImu) {
      float sum = 0, strongest = -1;
      for (auto &axis : acc) {
        axis.copy(samples);
        auto p = spec.run(samples, 416, cfg, f1);
        sum += p.rms * p.rms;
        if (p.quality == mech::Good && p.rms > strongest) {
          a = p;
          strongest = p.rms;
        }
      }
      a.rms = std::sqrt(sum);
      if (now - imuBad < 310)
        a.quality = mech::Gap;
    } else
      a.quality = mech::Gap;
    previousMic = microphone.count;
    previousImu = acc[0].count;
    return microphone.count >= mech::N || acc[0].count >= mech::N;
  }
};

#pragma once
#include "AnalyzerFilter.h"
#include <atomic>

// The sensor loop produces complete, MCU-timestamped blocks. Only the worker
// may wait for a SoftDevice notification credit. Each queue is bounded
// independently.
namespace scope {
BLECharacteristic samples(MM_UUID("0a")), control(MM_UUID("0b"));
constexpr unsigned Header = 24, MaxPayload = 244;
struct Chunk {
  uint64_t lastUs;
  uint32_t first, period, session, queuedAt;
  uint16_t count;
  uint8_t stride, flags;
  int16_t values[256];
};
QueueHandle_t queues[2]{};
TaskHandle_t sender = nullptr;
std::atomic<uint32_t> session{0}, pressure{0}, policy{0}, usable{0},
    linkPayload{0};
Decimator filter;

void subscription(uint16_t, BLECharacteristic *, uint16_t cccd) {
  uint32_t previous = session.load();
  session.store(((previous & ~1u) + 2u) | (cccd & 1u));
  usable.store(0);
  if (sender)
    xTaskNotifyGive(sender);
}
void disconnected(uint16_t handle, uint8_t) {
  if (!Bluefruit.connected(handle))
    subscription(handle, nullptr, 0);
}
bool validPolicy(unsigned p) {
  return p == 0 || p == 1 || p == 2 || p == 4 || p == 8;
}
void authorize(uint16_t handle, BLECharacteristic *,
               ble_gatts_evt_write_t *request) {
  bool valid = !request->offset && request->len == 2 && request->data[0] == 1 &&
               validPolicy(request->data[1]);
  ble_gatts_rw_authorize_reply_params_t reply{};
  reply.type = BLE_GATTS_AUTHORIZE_TYPE_WRITE;
  auto &response = reply.params.write;
  response.gatt_status =
      valid ? BLE_GATT_STATUS_SUCCESS : BLE_GATT_STATUS_ATTERR_APP_BEGIN;
  if (valid) {
    response.update = 1;
    response.len = 2;
    response.p_data = request->data;
  }
  if (sd_ble_gatts_rw_authorize_reply(handle, &reply) == NRF_SUCCESS && valid)
    policy.store(request->data[1]);
}

unsigned selectStride(uint32_t current, uint32_t now) {
  static uint32_t lastSession, lastPolicy, checkedAt, lastPressure, stableSince,
      selectedAt;
  static uint32_t retryDelay, probeAt;
  static unsigned stride = 1, busyWindows;
  uint32_t requested = policy.load(), dropped = pressure.load();
  if (current != lastSession || requested != lastPolicy) {
    stride = requested ? requested : 1;
    lastSession = current;
    lastPolicy = requested;
    checkedAt = stableSince = selectedAt = now;
    lastPressure = dropped;
    retryDelay = 45000;
    probeAt = busyWindows = 0;
  } else if (!requested && now - checkedAt >= 1500) {
    bool busy = dropped - lastPressure >= 2;
    busyWindows = busy ? busyWindows + 1 : 0;
    if (dropped != lastPressure)
      stableSince = now;
    // Ignore transient backpressure during radio negotiation, and after each
    // change.
    if (stride < 8 && busyWindows >= 2 && now - selectedAt >= 6000) {
      if (probeAt && now - probeAt < 20000)
        retryDelay = std::min<uint32_t>(360000, retryDelay * 2);
      stride *= 2;
      selectedAt = stableSince = now;
      probeAt = busyWindows = 0;
    } else if (stride > 1 && now - stableSince >= retryDelay) {
      stride /= 2;
      probeAt = selectedAt = stableSince = now;
      busyWindows = 0;
    }
    checkedAt = now;
    lastPressure = dropped;
  }
  return stride;
}

uint64_t intervalUs(unsigned samplesBack, uint32_t period) {
  return (uint64_t(samplesBack) * period + 32768) >> 16;
}

void enqueue(unsigned ch, const Chunk &block) {
  // Drop oldest under load. A consumer can free a slot between these
  // operations.
  if (xQueueSend(queues[ch], &block, 0) != pdTRUE) {
    static Chunk evicted;
    if (xQueueReceive(queues[ch], &evicted, 0) == pdTRUE)
      ++pressure;
    if (xQueueSend(queues[ch], &block, 0) != pdTRUE)
      ++pressure;
  }
  xTaskNotifyGive(sender);
}

// Fill notifications across acquisition-block boundaries. This saves one short
// radio packet for nearly every 256-sample DMA block on an MTU-185 iPhone.
void pack(unsigned ch, const Chunk &block, unsigned payload) {
  static Chunk pending[2]{};
  Chunk &packet = pending[ch];
  unsigned axes = ch ? 3 : 1;
  unsigned capacity = (payload - Header) / (2 * axes);
  if (ch)
    capacity = std::min<unsigned>(32, capacity);
  bool changed = packet.session != block.session ||
                 packet.stride != block.stride ||
                 packet.first + packet.count * packet.stride != block.first;
  if (packet.count &&
      (changed || (block.flags & 1) || packet.count >= capacity)) {
    if (packet.session == block.session)
      enqueue(ch, packet);
    packet.count = 0;
  }
  for (unsigned offset = 0; offset < block.count;) {
    if (!packet.count) {
      packet.session = block.session;
      packet.queuedAt = block.queuedAt;
      packet.stride = block.stride;
      packet.first = block.first + offset * block.stride;
      packet.flags = offset ? 0 : (block.flags & 1);
    }
    unsigned n =
        std::min<unsigned>(capacity - packet.count, block.count - offset);
    memcpy(packet.values + packet.count * axes, block.values + offset * axes,
           n * axes * 2);
    packet.flags |= block.flags & 2;
    packet.period = block.period;
    packet.count += n;
    offset += n;
    packet.lastUs =
        block.lastUs - intervalUs(block.count - offset, block.period);
    if (packet.count == capacity) {
      enqueue(ch, packet);
      packet.count = 0;
    }
  }
}

void observeSession(uint32_t current, unsigned ch, const int16_t *input, unsigned n, uint64_t first,
             uint64_t lastUs, uint32_t period, bool gap) {
  if (!(current & 1) || usable.load() != current)
    return;
  static Chunk block; // The acquisition loop is the only producer.
  static uint32_t seen[2]{};
  static uint64_t expected[2]{};
  static unsigned lastStride = 0;
  static bool micGap = false;
  unsigned axes = ch ? 3 : 1;
  if (n > sizeof(block.values) / sizeof(int16_t) / axes) {
    ++pressure;
    return;
  }
  uint32_t now = millis();
  unsigned stride = ch ? 1 : selectStride(current, now);
  gap |= current != seen[ch] || first != expected[ch];
  seen[ch] = current;
  expected[ch] = first + n;
  if (!ch && (gap || stride != lastStride)) {
    filter.reset();
    micGap = true;
    lastStride = stride;
  }
  // clip denotes the native input block or a saturated FIR output.
  bool clipped = false;
  for (unsigned j = 0; j < n * axes; ++j)
    if (input[j] >= 32760 || input[j] <= -32760) {
      clipped = true;
      break;
    }
  block.session = current;
  block.queuedAt = now;
  block.stride = stride;
  block.period = period * stride;
  block.first = uint32_t(first);
  block.lastUs = lastUs;
  if (stride == 1) {
    block.count = n;
    memcpy(block.values, input, n * axes * sizeof(int16_t));
  } else {
    block.count = 0;
    uint64_t center = 0;
    for (unsigned j = 0; j < n; ++j) {
      int16_t value;
      if (!filter.push(input[j], first + j, stride, value, clipped))
        continue;
      center = first + j - Decimator::delaySamples(stride);
      if (!block.count)
        block.first = uint32_t(center);
      block.values[block.count++] = value;
    }
    if (!block.count)
      return;
    uint64_t back = intervalUs(unsigned(first + n - 1 - center), period);
    if (back > lastUs) {
      micGap = true;
      return;
    }
    block.lastUs -= back;
  }
  block.flags = uint8_t((gap || (!ch && micGap)) | (clipped << 1));
  if (!ch)
    micGap = false;
  pack(ch, block, linkPayload.load());
}

void observe(unsigned ch, const int16_t *v, unsigned n, uint64_t first, uint64_t last, uint32_t period, bool gap) {
  observeSession(session.load(),ch,v,n,first,last,period,gap);
}

struct Continuity {
  uint32_t session = 0, next = 0;
  unsigned stride = 0;
};
template <class Emit>
void transmit(unsigned ch, const Chunk &block, unsigned payload, Continuity &sent, Emit emit) {
  uint8_t frame[MaxPayload];
  unsigned bytesPerSample = ch ? 6 : 2;
  unsigned capacity = (payload - Header) / bytesPerSample;
  bool gap = (block.flags & 1) || sent.session != block.session ||
             sent.stride != block.stride || sent.next != block.first;
  for (unsigned offset = 0; offset < block.count;) {
    if (session.load() != block.session)
      return;
    if (millis() - block.queuedAt > 180) {
      ++pressure;
      return;
    }
    unsigned count = std::min<unsigned>(block.count - offset, capacity);
    frame[0] = 1;
    frame[1] = ch + 1;
    frame[2] = (block.flags & 2) | gap;
    frame[3] = block.stride;
    acq::le32(frame + 4, sensors.measure.boot);
    acq::le32(frame + 8, block.first + offset * block.stride);
    acq::le64(frame + 12,
              block.lastUs -
                  intervalUs(block.count - offset - count, block.period));
    acq::le32(frame + 20, block.period);
    memcpy(frame + Header, block.values + offset * (ch ? 3 : 1),
           count * bytesPerSample);
    if (!emit(frame, Header + count * bytesPerSample)) {
      ++pressure;
      return;
    }
    offset += count;
    gap = false;
    sent.session = block.session;
    sent.stride = block.stride;
    sent.next = block.first + offset * block.stride;
  }
}

void worker(void *) {
  Chunk block;
  Continuity sent[2];
  uint32_t previous = 0, lastNegotiation = 0, subscribedAt = 0;
  uint16_t oldInterval = 0;
  unsigned stage = 0;
  for (;;) {
    uint32_t current = session.load();
    if (!(current & 1)) {
      if (oldInterval) {
        auto *conn = Bluefruit.Connection(Bluefruit.connHandle());
        if (conn && conn->connected() &&
            conn->getConnectionInterval() != oldInterval)
          conn->requestConnectionParameter(oldInterval);
        oldInterval = 0;
      }
      ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
      continue;
    }
    auto handle = Bluefruit.connHandle();
    auto *conn = Bluefruit.Connection(handle);
    if (!conn || !conn->connected() || !samples.notifyEnabled(handle)) {
      ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(40));
      continue;
    }
    uint32_t now = millis();
    if (current != previous) {
      previous = current;
      oldInterval = conn->getConnectionInterval();
      subscribedAt = now;
      lastNegotiation = now - 200;
      stage = 0;
    }
    // Link layer procedures complete asynchronously. Allow the peer to
    // negotiate each one.
    if (stage < 4 && now - lastNegotiation >= 200) {
      lastNegotiation = now;
      switch (stage++) {
      case 0:
        if (conn->getMtu() == 23)
          conn->requestMtuExchange(247);
        break;
      case 1:
        if (conn->getDataLength() < 251)
          conn->requestDataLengthUpdate();
        break;
      case 2:
        if (conn->getPHY() != BLE_GAP_PHY_2MBPS)
          conn->requestPHY(BLE_GAP_PHY_2MBPS);
        break;
      case 3:
        if (conn->getConnectionInterval() > 12)
          conn->requestConnectionParameter(12);
        break;
      }
    }
    unsigned mtu = conn->getMtu();
    if (mtu >= 39 && now - subscribedAt >= 1400) {
      unsigned payload = std::min<unsigned>(MaxPayload, mtu - 3);
      linkPayload.store(payload);
      usable.store(current);
      // A short XYZ FIFO block precedes the next microphone block when both are
      // ready.
      unsigned channel = 1;
      if (xQueueReceive(queues[1], &block, 0) != pdTRUE) {
        channel = 0;
        if (xQueueReceive(queues[0], &block, 0) != pdTRUE) {
          ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(50));
          continue;
        }
      }
      if (block.session == current)
        transmit(channel, block, payload, sent[channel], [handle](uint8_t *frame, unsigned len) {
          return samples.notify(handle, frame, len);
        });
    } else {
      ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(50));
    }
  }
}

// Explicit USB bench query while the binary capture is stopped.
void linkInfo() {
  auto *conn = Bluefruit.Connection(Bluefruit.connHandle());
  if (!conn || !conn->connected()) {
    Serial.println("LINK,disconnected");
    return;
  }
  Serial.printf("LINK,%u,%u,%u,%u,%lu,%lu\n", conn->getMtu(),
                conn->getDataLength(), conn->getPHY(),
                conn->getConnectionInterval(), (unsigned long)policy.load(),
                (unsigned long)pressure.load());
}

bool begin() {
  queues[0] = xQueueCreate(24, sizeof(Chunk));
  queues[1] = xQueueCreate(4, sizeof(Chunk));
  if (!queues[0] || !queues[1] ||
      xTaskCreate(worker, "mm-scope", 768, nullptr, 1, &sender) != pdPASS)
    return false;
  samples.setProperties(CHR_PROPS_NOTIFY);
  samples.setPermission(SECMODE_OPEN, SECMODE_NO_ACCESS);
  samples.setMaxLen(MaxPayload);
  samples.setCccdWriteCallback(subscription, false);
  if (samples.begin() != NRF_SUCCESS)
    return false;
  control.setProperties(CHR_PROPS_READ | CHR_PROPS_WRITE);
  control.setPermission(SECMODE_OPEN, SECMODE_OPEN);
  control.setFixedLen(2);
  control.setWriteAuthorizeCallback(authorize, false);
  if (control.begin() != NRF_SUCCESS)
    return false;
  uint8_t data[] = {1, 0};
  control.write(data, sizeof(data));
  Bluefruit.Periph.setDisconnectCallback(disconnected);
  sensors.measure.observer = observe;
  return true;
}
} // namespace scope

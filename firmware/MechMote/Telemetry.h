#pragma once
// BLE notifications may wait for SoftDevice credits. Acquisition notifications are sent from the worker.
struct LiveEnvelope {
  uint32_t boot, seq;
  uint8_t data[acq::Features::Size], status[20];
};
BLECharacteristic deviceInfo(MM_UUID("06")), measurementStatus(MM_UUID("07")), measurementLive(MM_UUID("08"));
BLECharacteristic detailStatus(MM_UUID("09")), fastLevelsChr(MM_UUID("0c"));
bool fastAvailable = false;
QueueHandle_t telemetryQueue;
volatile uint32_t notifyFailures = 0;
TaskHandle_t telemetryTask = nullptr;
QueueHandle_t legacyQueue;
struct LegacyUpdate {
  BLECharacteristic *characteristic;
  uint16_t connection;
  uint8_t size, value[20];
};

// Command replies remain readable immediately. Only radio credit waits move to the task.
void sendLegacy(BLECharacteristic &c, const uint8_t *bytes, unsigned size) {
  uint16_t handle = Bluefruit.connHandle();
  if (!telemetryTask || !Bluefruit.connected(handle) || !c.notifyEnabled(handle)) return;
  LegacyUpdate update{&c, handle, uint8_t(size), {}};
  memcpy(update.value, bytes, size);
  if (xQueueSend(legacyQueue, &update, 0) != pdTRUE) ++sensors.measure.bleDrops;
  xTaskNotifyGive(telemetryTask);
}

// Allow short SoftDevice credit stalls in the worker, bounded by this window's deadline.
bool sendLive(uint16_t conn, const uint8_t *packet, unsigned size, uint32_t started) {
  do {
    if (!measurementLive.notifyEnabled(conn))
      return false;
    if (measurementLive.notify(conn, packet, size))
      return true;
    delay(12);
  } while (millis() - started < 350);
  return false;
}
void telemetryWorker(void *) {
  LiveEnvelope e;
  for (;;) {
    if (xQueueReceive(telemetryQueue, &e, 0) != pdTRUE) {
      LegacyUpdate legacy;
      if (xQueueReceive(legacyQueue, &legacy, 0) != pdTRUE) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
      } else if (Bluefruit.connected(legacy.connection) && legacy.characteristic->notifyEnabled(legacy.connection)) {
        if (!legacy.characteristic->notify(legacy.connection, legacy.value, legacy.size)) ++notifyFailures;
      }
      continue;
    }
    auto handle = Bluefruit.connHandle();
    auto *connection = Bluefruit.Connection(handle);
    if (!connection || !connection->connected())
      continue;
    if (measurementLive.notifyEnabled(handle)) {
      uint8_t packet[10 + acq::Features::Size] = {2};
      acq::le32(packet + 2, e.seq);
      acq::le32(packet + 6, e.boot);
      uint32_t started = millis();
      if (connection->getMtu() >= sizeof(packet) + 3) {
        packet[1] = 0x80;
        memcpy(packet + 10, e.data, sizeof(e.data));
        if (!sendLive(handle, packet, sizeof(packet), started))
          ++notifyFailures;
      } else {
        for (unsigned i = 0; i < sizeof(e.data); i += 10) {
          unsigned n = std::min<unsigned>(10, sizeof(e.data) - i);
          packet[1] = i / 10;
          memcpy(packet + 10, e.data + i, n);
          if (!sendLive(handle, packet, 10 + n, started)) {
            ++notifyFailures;
            break;
          }
        }
      }
    }
    if (measurementStatus.notifyEnabled(handle) && !measurementStatus.notify(handle, e.status, 20))
      ++notifyFailures;
  }
}

// Shared by USB and BLE DEVICE_INFO: protocol, firmware major, minor, patch.
uint8_t manifest[20] = {2, 0, 2, 4};
void sendManifest() {
  auto &a = sensors.measure;
  a.usb.send(5, 0, a.boot, 0, 0, 1, a.clock.now(), 0, manifest, sizeof(manifest));
}
void fillMeasurement(LiveEnvelope &e) {
  auto &a = sensors.measure;
  e.boot = a.boot;
  e.seq = a.latest.start / 1000000 + 1;
  a.latest.pack(e.data);
  e.status[0] = 2;
  e.status[1] = sensors.micOK | (sensors.imuOK << 1);
  acq::le32(e.status + 2, a.boot);
  acq::le32(e.status + 6, e.seq);
  acq::le16(e.status + 10, std::min<uint32_t>(65535, a.gaps[0]));
  acq::le16(e.status + 12, std::min<uint32_t>(65535, a.gaps[1]));
  acq::le16(e.status + 14, std::min<uint32_t>(65535, sensors.fifoOverruns));
  acq::le16(e.status + 16, std::min<uint32_t>(65535, a.invalid));
  acq::le16(e.status + 18, std::min<uint32_t>(65535, a.bleDrops + notifyFailures));
}
void publishMeasurement() {
  auto &a = sensors.measure;
  LiveEnvelope e{};
  fillMeasurement(e);
  measurementStatus.write(e.status, 20);
  uint8_t detail[20] = {2, 1};
  acq::le32(detail + 2, a.clip[0]);
  acq::le32(detail + 6, a.clip[1]);
  acq::le32(detail + 10, sensors.audioDrops());
  acq::le32(detail + 14, sensors.busErrors);
  acq::le16(detail + 18, std::min<uint32_t>(65535, a.usb.dropped));
  detailStatus.write(detail, 20);
  if (telemetryTask && Bluefruit.connected()) {
    if (uxQueueMessagesWaiting(telemetryQueue))
      ++a.bleDrops;
    xQueueOverwrite(telemetryQueue, &e);
    xTaskNotifyGive(telemetryTask);
  }
  uint8_t d[76] = {2, e.status[1], sensors.identity, 20};
  acq::le64(d + 4, a.samples[0]);
  acq::le64(d + 12, a.samples[1]);
  uint32_t counters[] = {a.gaps[0],
                         a.gaps[1],
                         sensors.audioDrops(),
                         sensors.fifoOverruns,
                         sensors.busErrors,
                         a.clip[0],
                         a.clip[1],
                         a.invalid,
                         a.usb.dropped,
                         a.usb.highWater,
                         a.bleDrops,
                         notifyFailures,
                         a.rate[0].period,
                         a.rate[1].period};
  for (unsigned i = 0; i < 14; i++)
    acq::le32(d + 20 + 4 * i, counters[i]);
  a.usb.send(4, 0, a.boot, e.seq, 0, 1, a.clock.now(), 0, d, sizeof(d));
}

void monitorLevels() {
  if (!fastAvailable) return;
  auto &a = sensors.measure;
  static uint32_t checked = 0;
  if (millis() - checked >= 20) {
    checked = millis();
    auto conn = Bluefruit.connHandle();
    a.fast.subscribe(Bluefruit.connected(conn) && fastLevelsChr.notifyEnabled(conn), a.clock.now());
  }
  uint8_t packet[20];
  if (a.fast.take(a.clock.now(), a.boot, packet))
    sendLegacy(fastLevelsChr, packet, sizeof(packet));
}

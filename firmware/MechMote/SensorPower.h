#pragma once

// Original XIAO nRF52840 Sense, Seeed nRF52 BSP 1.1.13.
namespace boardPower {
constexpr uint8_t chargePin = 23; // D23 = P0.17, active-low open-drain CHG.
constexpr uint8_t subscribeFlag = 4;
constexpr uint8_t deviceCapability = 32;
bool cellObserved = false, chargeLow = false, sampled = false;
uint32_t lastPoll = 0, lowSince = 0, lastSample = 0;
uint8_t packet[4] = {1, 0, 0, 0};

void begin() {
  digitalWrite(VBAT_ENABLE, LOW);
  pinMode(VBAT_ENABLE, OUTPUT);
  pinMode(chargePin, INPUT_PULLUP);
  analogReadResolution(12);
  analogReference(AR_INTERNAL_3_0);
  analogSampleTime(40);
}

bool refresh(uint32_t now) {
  if (now - lastPoll >= 50) {
    bool low = digitalRead(chargePin) == LOW;
    if (low && (!chargeLow || now - lastPoll > 250)) lowSince = now;
    chargeLow = low;
    lastPoll = now;
  }
  if (sampled && now - lastSample < 5000) return false;
  lastSample = now;
  sampled = true;
  packet[1] = packet[2] = packet[3] = 0;
  uint32_t usb = 0;
  if (sd_power_usbregstatus_get(&usb) != NRF_SUCCESS) return true;
  bool plugged = (usb & POWER_USBREGSTATUS_VBUSDETECT_Msk) != 0;
  bool charging = plugged && chargeLow && now - lowSince >= 1000;
  // 3 V ADC range and 1 MΩ / 510 kΩ sense divider.
  uint16_t mv = (uint64_t(analogRead(PIN_VBAT)) * 3000 * 1510 + 4096 * 255) / (4096 * 510);
  bool valid = mv >= 2500 && mv <= 4300;
  if (!valid) cellObserved = false;
  else if (!plugged || charging) cellObserved = true;
  packet[1] = plugged ? 2 : 0;
  if (valid && cellObserved) {
    // On USB the charger can bias an empty battery terminal.
    packet[1] = !plugged ? 1 : charging ? 3 : 4;
    acq::le16(packet + 2, mv);
  }
  return true;
}
}

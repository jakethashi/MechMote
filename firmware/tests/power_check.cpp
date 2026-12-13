#include <cassert>
#include <cstdint>
#include <cstdio>

enum { LOW, HIGH, OUTPUT, INPUT_PULLUP, AR_INTERNAL_3_0, PIN_VBAT, VBAT_ENABLE };
constexpr int NRF_SUCCESS = 0;
constexpr uint32_t POWER_USBREGSTATUS_VBUSDETECT_Msk = 1;
uint32_t usb = 1;
int adc = 1750, pin = HIGH, usbError = 0;
void digitalWrite(int p, int level) { assert(p == VBAT_ENABLE && level == LOW); }
void pinMode(int, int) {}
void analogReadResolution(int bits) { assert(bits == 12); }
void analogReference(int reference) { assert(reference == AR_INTERNAL_3_0); }
void analogSampleTime(int time) { assert(time == 40); }
int analogRead(int p) { assert(p == PIN_VBAT); return adc; }
int digitalRead(int p) { assert(p == 23); return pin; }
int sd_power_usbregstatus_get(uint32_t *value) { *value = usb; return usbError; }
namespace acq { void le16(uint8_t *p, uint16_t n) { p[0] = n; p[1] = n >> 8; } }
#include "../MechMote/SensorPower.h"

int main() {
  boardPower::begin();
  auto packet = boardPower::packet;
  assert(boardPower::refresh(0) && packet[0] == 1 && packet[1] == 2 && !packet[2] && !packet[3]);
  // Brief CHG pulses on an empty USB-powered board must not synthesize a cell.
  pin = LOW;
  assert(!boardPower::refresh(4950) && boardPower::refresh(5000) && packet[1] == 2);
  for (uint32_t now = 5050; now <= 10000; now += 50) boardPower::refresh(now);
  assert(packet[1] == 3 && (packet[2] + 256*packet[3]) == 3795);
  pin = HIGH;
  assert(boardPower::refresh(15000) && packet[1] == 4);
  usb = 0;
  assert(boardPower::refresh(20000) && packet[1] == 1);
  adc = 0;
  assert(boardPower::refresh(25000) && !packet[1] && !packet[2] && !packet[3]);
  usb = 1; adc = 1750;
  assert(boardPower::refresh(30000) && packet[1] == 2);
  usbError = 1;
  assert(boardPower::refresh(35000) && !packet[1] && !packet[2] && !packet[3]);
  std::puts("PASS XIAO power reports: USB only, charge debounce, cell voltage, battery, missing or invalid reading");
}

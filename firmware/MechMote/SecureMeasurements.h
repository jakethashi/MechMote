// Included inside securityBoard. The acquisition loop owns Sensors and the red
// LED. Only the authentication worker owns the AEAD context and sends over BLE.
constexpr unsigned WireOverhead = 1 + 24 + 1; // GATT message, AEAD, channel
std::atomic<uint32_t> captureEpoch{0}, captureGeneration{0};
uint32_t acquisitionGeneration = 0, announcedAt = 0;
uint64_t startedUs = 0;
uint8_t requestedFlags = 0;
bool powerSubscribed = false, powerPending = false;
uint8_t negotiationStep=0;
uint32_t negotiateAt=0;
bool sensorsStarted = false, capturing = false;
std::atomic<bool> imuAvailable{false};
struct Report { uint32_t generation; LiveEnvelope value; };
struct Levels { uint32_t generation; uint8_t bytes[20]; };
QueueHandle_t reports, levels;
scope::Continuity continuity[2];

void stopCapture() {
  captureEpoch.store(0);
  ++captureGeneration;
  scope::subscription(0, nullptr, 0);
  requestedFlags = 0;
  negotiationStep=0;
}
bool protectedSend(uint16_t handle, const uint8_t *body, unsigned len) {
  uint8_t packet[244] = {4};
  if (stage != Stage::Active || !same(workerEpoch,handle)) return false;
  auto n = mm_seal(crypto,body,len,packet+1,sizeof(packet)-1);
  return n && send(workerEpoch,handle,packet,n+1);
}
bool dataSend(uint16_t h, uint8_t channel, const uint8_t *data, unsigned len) {
  uint8_t body[219];
  if (len + 1 > sizeof(body)) return false;
  body[0] = channel;
  memcpy(body+1,data,len);
  return protectedSend(h,body,len+1);
}
bool describe(uint16_t h) {
  uint8_t info[20] = {2,0,3,0};
  acq::le32(info+4,NRF_FICR->DEVICEID[0]); acq::le32(info+8,NRF_FICR->DEVICEID[1]);
  acq::le16(info+12,16000); acq::le16(info+14,416);
  info[16]=4; info[17]=20; info[18]=MECHMOTE_CHANNEL_MASK; info[19]=3 | boardPower::deviceCapability;
  uint8_t status[20] = {2,uint8_t(imuAvailable.load() ? 2 : 0)};
  acq::le32(status+2,bootID); acq::le32(status+6,millis()/1000);
  return dataSend(h,6,info,sizeof(info)) && dataSend(h,7,status,sizeof(status));
}
bool configure(uint16_t h, const Request &r) {
  uint8_t body[3];
  if (r.len != 1+24+sizeof(body) ||
      mm_open(crypto,r.bytes+1,r.len-1,body,sizeof(body)) != sizeof(body) ||
      body[0]!=0x51 || !scope::validPolicy(body[2])) return false;
  const uint8_t captureFlags = body[1] & ~boardPower::subscribeFlag;
  if (captureFlags!=0 && captureFlags!=1 && captureFlags!=3) return false;
  auto *conn=Bluefruit.Connection(h);
  if (!conn || conn->getMtu()<101) return false;
  if (!captureFlags) stopCapture();
  else {
    scope::policy.store(body[2]);
    scope::linkPayload.store(std::min<unsigned>(244,conn->getMtu()-3)-WireOverhead);
    if (!requestedFlags) { ++captureGeneration; captureEpoch.store(r.epoch); negotiateAt=millis(); }
    if ((requestedFlags^captureFlags) & 2) {
      scope::subscription(h,nullptr,(captureFlags & 2) ? 1 : 0);
      if (captureFlags & 2) scope::usable.store(scope::session.load());
    }
    requestedFlags=captureFlags;
  }
  bool wantsPower = (body[1] & boardPower::subscribeFlag) != 0;
  if (wantsPower && !powerSubscribed) powerPending = true;
  powerSubscribed = wantsPower;
  body[0]=0x52;
  return protectedSend(h,body,sizeof(body));
}
void observeCapture(unsigned ch,const int16_t *v,unsigned n,uint64_t first,uint64_t last,uint32_t period,bool gap) {
  // A FIFO/PCM block can straddle authorization. Withhold the entire block.
  const auto rawSession=scope::session.load();
  if (!capturing || captureEpoch.load()!=linkEpoch || acquisitionGeneration!=captureGeneration.load() ||
      last < startedUs + scope::intervalUs(n-1,period)) return;
  scope::observeSession(rawSession,ch,v,n,first,last,period,gap);
}
void pollSensors() {
  if (!sensorsStarted) return;
  auto &a=sensors.measure;
  uint32_t generation=captureGeneration.load(), epoch=captureEpoch.load();
  bool wanted=epoch && epoch==linkEpoch && linkHandle!=BLE_CONN_HANDLE_INVALID;
  if (capturing && (!wanted || acquisitionGeneration!=generation)) {
    sensors.disableAudio();
    digitalWrite(LED_RED,HIGH);
    a.fast.subscribe(false,a.clock.now());
    capturing=false;
  }
  if (!capturing && wanted && epoch==captureEpoch.load() && generation==captureGeneration.load()) {
    acquisitionGeneration=generation;
    startedUs=a.clock.now(); announcedAt=millis();
    digitalWrite(LED_RED,LOW);
    // Verify the output latch before enabling PDM (physical visibility is a separate test).
    if (!nrf_gpio_pin_out_read(g_ADigitalPinMap[LED_RED])) sensors.enableAudio(audioReceived);
    capturing=true;
    a.fast.subscribe(true,startedUs);
  }
  if (capturing) digitalWrite(LED_RED,sensors.micOK && (millis()-announcedAt)%1000<150 ? LOW : HIGH);
  sensors.poll();
  if (a.update() && capturing && a.latest.start>=startedUs) {
    Report report{}; report.generation=acquisitionGeneration;
    fillMeasurement(report.value);
    acq::le16(report.value.status+18, std::min<uint32_t>(65535, a.bleDrops+scope::pressure.load()));
    if (uxQueueMessagesWaiting(reports)) ++a.bleDrops;
    xQueueOverwrite(reports,&report);
    xTaskNotifyGive(scope::sender);
  }
  Levels level; level.generation=acquisitionGeneration;
  if (capturing && a.fast.take(a.clock.now(),a.boot,level.bytes)) {
    if (xQueueSend(levels,&level,0)!=pdTRUE) ++a.bleDrops;
    xTaskNotifyGive(scope::sender);
  }
}
void negotiateLink(uint16_t h) {
  if (!(requestedFlags & 2) || negotiationStep>=3 || millis()-negotiateAt<250) return;
  auto *conn=Bluefruit.Connection(h);
  if (!conn) return;
  negotiateAt=millis();
  switch (negotiationStep++) {
  case 0: if (conn->getDataLength()<251) conn->requestDataLengthUpdate(); break;
  case 1: if (conn->getPHY()!=BLE_GAP_PHY_2MBPS) conn->requestPHY(BLE_GAP_PHY_2MBPS); break;
  case 2: if (conn->getConnectionInterval()>12) conn->requestConnectionParameter(12); break;
  }
}
bool sendSummary(uint16_t h, const LiveEnvelope &value) {
  uint8_t packet[10+acq::Features::Size]={2,0x80};
  acq::le32(packet+2,value.seq); acq::le32(packet+6,value.boot);
  if (scope::linkPayload.load()>=sizeof(packet)) {
    memcpy(packet+10,value.data,sizeof(value.data));
    return dataSend(h,8,packet,sizeof(packet));
  }
  for (unsigned offset=0;offset<sizeof(value.data);offset+=10) {
    unsigned n=std::min<unsigned>(10,sizeof(value.data)-offset);
    packet[1]=offset/10;
    memcpy(packet+10,value.data+offset,n);
    if (!dataSend(h,8,packet,10+n)) return false;
  }
  return true;
}
bool drainMeasurements(uint16_t h) {
  if (!requestedFlags || !same(workerEpoch,h) || captureEpoch.load()!=workerEpoch) return false;
  negotiateLink(h);
  const auto generation=captureGeneration.load();
  Report r;
  if (xQueueReceive(reports,&r,0)==pdTRUE) {
    if (r.generation==generation) {
      if (!dataSend(h,7,r.value.status,20) || !sendSummary(h,r.value)) ++scope::pressure;
    }
    return true;
  }
  Levels l;
  if (xQueueReceive(levels,&l,0)==pdTRUE) {
    if (l.generation==generation && !dataSend(h,12,l.bytes,sizeof(l.bytes))) ++scope::pressure;
    return true;
  }
  if (!(requestedFlags & 2)) return false;
  scope::Chunk block;
  unsigned ch=1;
  if (xQueueReceive(scope::queues[1],&block,0)!=pdTRUE) {
    ch=0;
    if (xQueueReceive(scope::queues[0],&block,0)!=pdTRUE) return false;
  }
  if (block.session==scope::session.load())
    scope::transmit(ch,block,scope::linkPayload.load(),continuity[ch],[h](uint8_t *bytes,unsigned len){
      return dataSend(h,10,bytes,len);
    });
  return true;
}

#include <bluefruit.h>
#include "Journal.h"
#include "Sensors.h"

using namespace mech;
#ifndef MECHMOTE_LEGACY_TRACKING
#define MECHMOTE_LEGACY_TRACKING 1
#endif
#define MM_UUID(s) "bac400" s "-0472-4c12-8665-35709c0ed001"
BLEService service(MM_UUID("00"));
BLECharacteristic statusChr(MM_UUID("01")),liveChr(MM_UUID("02")),configChr(MM_UUID("03")),
                  eventChr(MM_UUID("04")),historyChr(MM_UUID("05"));

Config config;
Sensors sensors;
#include "Telemetry.h"
#include "AnalyzerTransport.h"
Spectrum spectrum;
Journal journal;
acq::LevelStatistics statistics;
BLECharacteristic statsChr(MM_UUID("0d"));
bool statsAvailable=false;
uint64_t firstStatsWindow=0;
void updateStatsValue(){
  if(!statsAvailable)return;
  uint8_t b[acq::LevelStatistics::WireSize];
  statistics.pack(b,sensors.measure.boot,journal.healthy);
  statsChr.write(b,sizeof(b));
}
void countStats(){
  if(sensors.measure.latest.start>=firstStatsWindow)statistics.add(sensors.measure.latest);
  if(journal.healthy && statistics.seconds-journal.remembered.seconds>=60)
    journal.saveStatistics(statistics,millis());
  updateStatsValue();
}
Calibration calibration;
SecondAverage micSecond,imuSecond;
CoastTracker tracks[3];
bool calibrating=false,active=false,alarm=false;
uint32_t lastFrame=0,lastSecond=0,lastMinute=0, lastGreen=0;
unsigned consecutive=0,activityVotes=0;
QueueHandle_t incoming;

struct Command {bool history; uint8_t bytes[20]; uint8_t len;};
void receive(uint16_t, BLECharacteristic *c,uint8_t *data,uint16_t n) {
  if(!n || n>20) return;
  Command cmd{};cmd.history=(c==&historyChr);cmd.len=n;memcpy(cmd.bytes,data,n);
  xQueueSend(incoming,&cmd,0);
}
void audioReceived(){sensors.onAudio();}
uint16_t u16(const uint8_t *p){return p[0]|(uint16_t(p[1])<<8);}
uint32_t u32(const uint8_t *p){uint32_t v;memcpy(&v,p,4);return v;}
void put16(uint8_t *p,uint16_t v){memcpy(p,&v,2);}
void put32(uint8_t *p,uint32_t v){memcpy(p,&v,4);}
uint16_t scaled(float v,float scale){return uint16_t(std::min(65535.f,std::max(0.f,v*scale+0.5f)));}
uint8_t flags(){return active|(alarm<<1)|(calibrating<<2)|(journal.healthy<<3)|(sensors.micOK<<4)|(sensors.imuOK<<5);}
void statusUpdate(){
  uint8_t b[16]={1,flags()};put16(b+2,config.profile);put32(b+4,journal.latest);put32(b+8,journal.boot);
  put32(b+12,Journal::capacity);statusChr.write(b,16);sendLegacy(statusChr,b,16);
}
void configReply(uint8_t code){
  uint8_t b[10]={1,code};put16(b+2,config.low);put16(b+4,config.high);
  put16(b+6,config.threshold);put16(b+8,config.hold);configChr.write(b,10);sendLegacy(configChr,b,10);
}
void record(Kind kind,Channel channel=System,Reason why=Good,uint32_t a=0,uint32_t b=0,uint32_t c=0,float ref=0){
  Entry e;e.kind=kind;e.channel=channel;e.reason=why;e.tick=millis();e.profile=config.profile;
  e.ref10=scaled(ref,10);e.a=a;e.b=b;e.c=c;
  if(journal.append(e)){
    if(kind==Coast || kind==Started || kind==Stopped || kind==Calibrated)lastGreen=millis();
    uint8_t packet[8]={1,uint8_t(kind),uint8_t(channel),uint8_t(why)};
    put32(packet+4,e.id);sendLegacy(eventChr,packet,8);
  }
  statusUpdate();
}
void resetTracking(){
  for(auto &t:tracks) t.reset();
  consecutive=activityVotes=0;alarm=active=false;
}
void commands(){
  Command cmd;
  if(xQueueReceive(incoming,&cmd,0)!=pdTRUE) return;
  uint8_t *p=cmd.bytes;
  if(cmd.history){
    uint8_t reply[20]={1,2};
    if(cmd.len==6 && p[0]==1 && (p[5]==0 || p[5]==12 || p[5]==24)){
      Entry e;reply[2]=p[5];put32(reply+4,u32(p+1));
      if(journal.get(u32(p+1),e)){reply[1]=0;reply[3]=std::min<int>(12,sizeof(e)-p[5]);memcpy(reply+8,reinterpret_cast<uint8_t*>(&e)+p[5],reply[3]);}
      else reply[1]=1;
    }
    historyChr.write(reply,20);sendLegacy(historyChr,reply,20);return;
  }
  if(cmd.len<2 || p[0]!=1){configReply(2);return;}
  if(p[1]==1 && cmd.len==2){
    calibration.reset();calibrating=true;resetTracking();
  } else if(p[1]==2 && cmd.len==10){
    Config next=config;
    next.low=u16(p+2);next.high=u16(p+4);next.threshold=u16(p+6);next.hold=u16(p+8);
    if(next.low<5 || next.high>350 || next.high<next.low+20 || next.threshold<2 ||
       next.threshold>30 || !next.hold || next.hold>120){configReply(2);return;}
    bool bandChanged=next.low!=config.low || next.high!=config.high;
    if(bandChanged) next.base=Profile{};
    if(!journal.save(next)){configReply(3);return;}
    config=next;resetTracking();calibration.reset();calibrating=bandChanged;
  } else if(p[1]==3 && cmd.len==6 && u32(p+2)>=1700000000u) {
    record(Clock,System,Good,u32(p+2));
  } else if(p[1]==4 && cmd.len==6 && u32(p+2)==statistics.period && journal.healthy){
    if(!journal.startStatisticsPeriod(statistics,u32(p+2),millis())){updateStatsValue();configReply(3);return;}
    firstStatsWindow=(sensors.measure.clock.now()/1000000+1)*1000000;
    updateStatsValue();
  } else {configReply(2);return;}
  configReply(0);statusUpdate();
}
void standard(uint32_t now,const Peak &mic,const Peak &imu){
  uint8_t packet[20]={1,flags(),uint8_t(mic.quality),uint8_t(imu.quality)};
  put16(packet+4,scaled(mic.hz,10));put16(packet+6,scaled(imu.hz,10));
  put16(packet+8,scaled(mic.rms,10000));put16(packet+10,scaled(imu.rms,1000));put32(packet+12,now);
  put16(packet+16,std::min<uint32_t>(65535,sensors.audioDrops()));put16(packet+18,std::min<uint32_t>(65535,sensors.imuLoss));
  liveChr.write(packet,20);sendLegacy(liveChr,packet,20);
  if(calibrating){
    Config next=config;
    if(calibration.add(mic,imu,next.base)){
      ++next.profile;
      if(journal.save(next)){config=next;calibrating=false;record(Calibrated);}
    }
    return;
  }
  if(!config.base.hz[0] || !config.base.hz[1]) return;
  if(imu.quality==Gap || imu.quality==Clip || mic.quality==Gap || mic.quality==Clip){consecutive=activityVotes=0;return;}
  bool moving=imu.rms>config.base.rms[1]*(active?0.18f:0.30f);
  activityVotes=moving==active?0:activityVotes+1;
  if(activityVotes>=2){active=moving;activityVotes=0;record(active?Started:Stopped);}
  bool deviates=false;
  for(unsigned k=0;k<2;k++){
    float width=std::max(config.base.mad[k]*1.4826f,config.base.rms[k]*0.1f);
    deviates|=std::fabs((k?imu.rms:mic.rms)-config.base.rms[k])>width*config.threshold;
  }
  consecutive=(active && moving && deviates)?consecutive+1:0;
  if(!alarm && consecutive>=config.hold){alarm=true;record(Alarm);}
  if(alarm && !consecutive){alarm=false;statusUpdate();}
  if(now-lastMinute>=60000){lastMinute=now;record(Minute,System,Good,scaled(mic.rms,10000),scaled(imu.rms,1000),flags());}
}
// USB diagnostic command T streams derived features. S or disconnection stops it.
bool tracing=false;
char traceRow[200];
unsigned traceSize=0,traceOffset=0;
uint32_t traceDrops=0;
// Read-only bench queries work before calibration and without a BLE central.
void usbInfo(){
  Serial.printf("INFO,1,%lu,%u,%lu,%lu,%lu,%lu,%u\n",(unsigned long)millis(),flags(),
    (unsigned long)journal.boot,(unsigned long)journal.latest,(unsigned long)sensors.micSamples(),
    (unsigned long)sensors.imuSamples(),scaled(sensors.accelerationMagnitude(),1000));
}
void usbHistory(uint32_t id){
  Entry entry;
  if(!journal.get(id,entry)){Serial.println("HISTORY,missing");return;}
  const auto *bytes=reinterpret_cast<const uint8_t*>(&entry);
  const char digits[]="0123456789abcdef";
  char hex[2*sizeof(entry)+1];
  for(size_t i=0;i<sizeof(entry);i++){
    hex[2*i]=digits[bytes[i]>>4];hex[2*i+1]=digits[bytes[i]&15];
  }
  hex[sizeof(hex)-1]=0;
  Serial.print("HISTORY,");Serial.println(hex);
}
// USB-only radio outage for the physical reconnect bench. Re-advertise even if the host goes away.
uint32_t radioOffAt=0;
void radioBench(){
  if(!radioOffAt || millis()-radioOffAt<5000)return;
  radioOffAt=0;Bluefruit.Advertising.restartOnDisconnect(true);
  bool ok=Bluefruit.Advertising.start(0);
  if(Serial && !sensors.measure.usb.active && Serial.availableForWrite()>=24)
    Serial.println(ok?"ADVERTISING":"ADVERTISING_FAILED");
}
void pumpTrace(){
  static bool readingID=false;
  static uint32_t requested=0;
  if(!Serial){if(sensors.measure.usb.active)sensors.measure.usb.mode(false);tracing=false;traceSize=0;traceOffset=0;readingID=false;return;}
  while(Serial.available()){
    int cmd=Serial.read();
    auto &stream=sensors.measure.usb;
    if(cmd=='S'){stream.mode(false);tracing=false;traceSize=traceOffset=0;readingID=false;continue;}
    if(cmd=='B' || cmd=='D'){
      tracing=false;traceSize=traceOffset=0;readingID=false;stream.raw=cmd=='B';stream.mode(true);sendManifest();continue;
    }
    if(stream.active)continue;
    if(readingID){
      if(cmd>='0' && cmd<='9' && requested<=(UINT32_MAX-uint32_t(cmd-'0'))/10){
        requested=requested*10+uint32_t(cmd-'0');continue;
      }
      if(cmd=='\n' || cmd=='\r')usbHistory(requested);
      readingID=false;continue;
    }
    if(cmd=='L' && !tracing && !radioOffAt && Bluefruit.connected()){
      Bluefruit.Advertising.restartOnDisconnect(false);Bluefruit.Advertising.stop();
      if(Bluefruit.disconnect(Bluefruit.connHandle()))radioOffAt=millis();
      else Bluefruit.Advertising.restartOnDisconnect(true);
    }
    if(cmd=='I' && !tracing)usbInfo();
    if(cmd=='A' && !tracing)scope::linkInfo();
    if(cmd=='H' && !tracing){readingID=true;requested=0;}
    if(cmd=='T'){tracing=true;traceDrops=0;}

  }
  sensors.measure.usb.pump();
  if(traceOffset<traceSize){
    int room=Serial.availableForWrite();
    if(room>0) traceOffset+=Serial.write(reinterpret_cast<uint8_t*>(traceRow)+traceOffset,
                                         std::min<unsigned>(room,traceSize-traceOffset));
  }
}
void trace(uint32_t now,const Peak &m,const Peak &i){
  if(!tracing)return;
  if(traceOffset<traceSize){++traceDrops;return;}
  // Integers keep USB trace independent of printf float support in the BSP.
  int n=snprintf(traceRow,sizeof(traceRow),"%lu,%u,%u,%u,%u,%u,%u,%lu,%lu,%lu,%u,%u,%u,%u,%u,%u\n",
    (unsigned long)now,scaled(m.hz,10),scaled(i.hz,10),scaled(m.rms,10000),scaled(i.rms,1000),
    unsigned(m.quality),unsigned(i.quality),(unsigned long)sensors.audioDrops(),
    (unsigned long)sensors.imuLoss,(unsigned long)traceDrops,scaled(m.band[0],1e6),scaled(m.band[1],1e6),
    scaled(m.band[2],1e6),scaled(i.band[0],1e3),scaled(i.band[1],1e3),scaled(i.band[2],1e3));
  if(n>0 && unsigned(n)<sizeof(traceRow)){traceSize=n;traceOffset=0;}
}
void processFrame(uint32_t now,bool missingFrames){
  Peak m,i;
  if(!sensors.frames(spectrum,config,tracks[0].follow()*config.base.hz[0],tracks[1].follow()*config.base.hz[1],m,i)) return;
  if(missingFrames){m.quality=Gap;i.quality=Gap;}
  trace(now,m,i); micSecond.add(m);imuSecond.add(i);
  if(!calibrating && config.base.hz[0]>0 && config.base.hz[1]>0){
    Peak f=combine(m,i,config.base);
    Peak ps[]={m,i,f};float refs[]={config.base.hz[0],config.base.hz[1],1};
    const uint32_t centers[]={now-128,now-308,now-218};
    for(unsigned k=0;k<3;k++){
      auto result=tracks[k].step(centers[k],ps[k].hz/refs[k],ps[k].quality);
      if(result.ready) record(result.reason==Good?Coast:Rejected,Channel(k+1),result.reason,result.t80,
          result.t50,result.reason==Good?result.t50-result.t80:0,k<2?refs[k]:0);
    }
  }
  if(now-lastSecond>=1000){lastSecond=now;standard(now,micSecond.take(),imuSecond.take());}
}
void characteristic(BLECharacteristic &c,uint8_t properties,uint8_t len,bool encrypted=false){
  c.setProperties(properties);c.setPermission(SECMODE_OPEN,encrypted?SECMODE_ENC_NO_MITM:SECMODE_OPEN);
  c.setMaxLen(len);if(properties&CHR_PROPS_WRITE)c.setWriteCallback(receive);c.begin();
}
void legacyAcquisitionSetup(){
  Serial.begin(115200);
  pinMode(LED_RED,OUTPUT);pinMode(LED_BLUE,OUTPUT);
  incoming=xQueueCreate(12,sizeof(Command));
  journal.begin(config);
  // Reserve notification credits for several ATT packets per connection event.
  Bluefruit.configAttrTableSize(2560);
  Bluefruit.configPrphConn(247,100,10,1);
  Bluefruit.begin(1,0);Bluefruit.setName("MechMote");
  service.begin();
  characteristic(statusChr,CHR_PROPS_READ|CHR_PROPS_NOTIFY,16);
  characteristic(liveChr,CHR_PROPS_READ|CHR_PROPS_NOTIFY,20);
  characteristic(configChr,CHR_PROPS_READ|CHR_PROPS_WRITE|CHR_PROPS_NOTIFY,10,true);
  characteristic(eventChr,CHR_PROPS_NOTIFY,8);
  characteristic(historyChr,CHR_PROPS_READ|CHR_PROPS_WRITE|CHR_PROPS_NOTIFY,20);
  characteristic(deviceInfo,CHR_PROPS_READ,20);
  characteristic(measurementStatus,CHR_PROPS_READ|CHR_PROPS_NOTIFY,20);
  characteristic(measurementLive,CHR_PROPS_NOTIFY,74);
  characteristic(detailStatus,CHR_PROPS_READ,20);
  bool analyzerAvailable=scope::begin();
  fastLevelsChr.setProperties(CHR_PROPS_NOTIFY);
  fastLevelsChr.setPermission(SECMODE_OPEN,SECMODE_NO_ACCESS);
  fastLevelsChr.setFixedLen(20);
  fastAvailable=fastLevelsChr.begin()==NRF_SUCCESS;
  statsChr.setProperties(CHR_PROPS_READ);
  statsChr.setPermission(SECMODE_OPEN,SECMODE_NO_ACCESS);
  statsChr.setFixedLen(acq::LevelStatistics::WireSize);
  statsAvailable=statsChr.begin()==NRF_SUCCESS;
  uint8_t *info=manifest;
  acq::le32(info+4,NRF_FICR->DEVICEID[0]);acq::le32(info+8,NRF_FICR->DEVICEID[1]);
  acq::le16(info+12,16000);acq::le16(info+14,416);info[16]=4;info[17]=20;info[18]=MECHMOTE_CHANNEL_MASK;
  info[19]=(analyzerAvailable ? 1 : 0) | (fastAvailable ? 2 : 0) | (statsAvailable ? 4 : 0);
  deviceInfo.write(info,20);
  uint32_t boot=journal.boot;
  if(!journal.healthy || !boot){
    // Give the SoftDevice RNG a bounded startup interval when the flash is unavailable.
    auto start=millis();
    while(sd_rand_application_vector_get(reinterpret_cast<uint8_t*>(&boot),4)!=NRF_SUCCESS){
      if(millis()-start>=100){boot=micros() ^ NRF_FICR->DEVICEID[0];break;}
      yield();
    }
  }
  statistics=journal.remembered;
  if(!statistics.period){
    statistics.period=boot ? boot : 1;
    if(journal.healthy)journal.saveStatistics(statistics,millis());
  }
  sensors.begin(audioReceived,boot);
  updateStatsValue();
  uint8_t initial[20]={2,uint8_t(sensors.micOK | (sensors.imuOK<<1))};
  acq::le32(initial+2,boot);measurementStatus.write(initial,20);
  uint8_t detail[20]={2,1};detailStatus.write(detail,20);
  telemetryQueue=xQueueCreate(1,sizeof(LiveEnvelope));
  legacyQueue=xQueueCreate(12,sizeof(LegacyUpdate));
  if(telemetryQueue && legacyQueue)xTaskCreate(telemetryWorker,"mm-ble",512,nullptr,TASK_PRIO_NORMAL,&telemetryTask);
  statusUpdate();configReply(0);
  Bluefruit.Advertising.addFlags(BLE_GAP_ADV_FLAGS_LE_ONLY_GENERAL_DISC_MODE);
  Bluefruit.Advertising.addService(service);Bluefruit.ScanResponse.addName();
  Bluefruit.Advertising.restartOnDisconnect(true);Bluefruit.Advertising.start(0);
}
void legacyAcquisitionLoop(){
  sensors.poll();monitorLevels();if(sensors.measure.update()){publishMeasurement();countStats();}radioBench();pumpTrace();commands();uint32_t now=millis();
  if(MECHMOTE_LEGACY_TRACKING && now-lastFrame>=32){bool missing=now-lastFrame>96;lastFrame=now;processFrame(now,missing);}
  digitalWrite(LED_GREEN,lastGreen && now-lastGreen<180 ? LOW:HIGH);
  digitalWrite(LED_BLUE,calibrating && now%500<200?LOW:HIGH);
  digitalWrite(LED_RED,alarm || (!journal.healthy && now%1000<200)?LOW:HIGH);
  yield();
}

#include "SecureBoard.h"
void setup(){securityBoard::begin();}
void loop(){securityBoard::pollSensors();securityBoard::usbVersion();delay(1);}

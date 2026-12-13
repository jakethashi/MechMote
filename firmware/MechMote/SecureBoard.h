#pragma once
#include <mechmote_security.h>
#include "SecurityStore.h"
#include "SensorPower.h"

// Cable personalization patches only the bytes following this marker in the
// validated application image. The untouched template performs an update.
struct ProvisionPage { uint8_t marker[16]; secure::Ticket ticket; uint8_t crc[4]; };
__attribute__((used,aligned(256))) static const ProvisionPage provisionPage =
  {{'M','M','-','P','R','O','V','-','V','1',0x72,0x89,0xa2,0xec,0x59,0x1b},{},{}};

namespace securityBoard {
BLECharacteristic input(MM_UUID("20")), output(MM_UUID("21")), metadata(MM_UUID("22"));
secure::Store store(journal.storage());
alignas(16) uint8_t crypto[1024];
struct Request { uint32_t epoch; uint16_t handle,len; uint8_t bytes[128]; };
QueueHandle_t requests;
volatile uint32_t linkEpoch=0;
volatile uint16_t linkHandle=BLE_CONN_HANDLE_INVALID;
uint32_t workerEpoch=0, deadline=0, bootID=0, counter=0;
uint32_t imageCRC=0;
enum class Stage { Locked, Waiting, Proof, Active };
Stage stage=Stage::Locked;
bool provisioned=false;
uint8_t bootFailure=0;
uint8_t installedReceipt[16];

bool randomBytes(uint8_t *dest, unsigned count){
  unsigned filled=0;uint32_t start=millis();
  while(filled<count){
    uint8_t available=0;
    if(sd_rand_application_bytes_available_get(&available)!=NRF_SUCCESS)return false;
    auto chunk=std::min<unsigned>(available,count-filled);
    if(chunk && sd_rand_application_vector_get(dest+filled,chunk)==NRF_SUCCESS) filled+=chunk;
    if(filled==count) return true;
    if(millis()-start>=500)return false;
    delay(1);
  }
  return true;
}
void event(ble_evt_t *e){
  if(e->header.evt_id==BLE_GAP_EVT_CONNECTED || e->header.evt_id==BLE_GAP_EVT_DISCONNECTED){
    ++linkEpoch;
    linkHandle=e->header.evt_id==BLE_GAP_EVT_CONNECTED ? e->evt.gap_evt.conn_handle : BLE_CONN_HANDLE_INVALID;
  }
}
void written(uint16_t h,BLECharacteristic *,uint8_t *b,uint16_t n){
  if(!requests || !n || n>sizeof(Request::bytes) || h!=linkHandle)return;
  Request r{};r.epoch=linkEpoch;r.handle=h;r.len=n;memcpy(r.bytes,b,n);
  xQueueSend(requests,&r,0);
}
bool same(uint32_t epoch,uint16_t h){
  return epoch==linkEpoch && h!=BLE_CONN_HANDLE_INVALID && h==linkHandle && Bluefruit.connected(h);
}
bool send(uint32_t epoch,uint16_t h,const uint8_t *b,unsigned n){
  auto *conn=Bluefruit.Connection(h);
  return same(epoch,h) && conn && conn->getMtu()>=n+3 && output.notifyEnabled(h) && output.notify(h,b,n);
}
#include "SecureMeasurements.h"

void lock(uint16_t h){
  stopCapture();
  stage=Stage::Locked;mm_clear(crypto);
  if(same(workerEpoch,h))Bluefruit.disconnect(h);
}
void publishMetadata(){
  uint8_t state=provisioned && store.available() ? (store.waitMs(millis()) ? 2 : 1)
                                                 : (bootFailure ? bootFailure : store.failureCode());
  uint8_t bytes[18]={1,state};
  if(state==1)memcpy(bytes+2,store.ticket().salt,16);
  metadata.write(bytes,sizeof(bytes));
}
void handle(const Request &r){
  if(!same(r.epoch,r.handle) || workerEpoch!=r.epoch)return;
  const auto h=r.handle;
  if ((stage==Stage::Waiting || stage==Stage::Proof) && int32_t(millis()-deadline)>=0){lock(h);return;}
  if(stage==Stage::Waiting && r.len==66 && r.bytes[0]==1){
    if(!provisioned || !store.reserve(millis())){lock(h);return;}
    uint8_t seed[32]={}, reply[98]={2};
    const auto &t=store.ticket();
    bool ok=randomBytes(seed,sizeof(seed)) && mm_board_reply(crypto,t.verifier,t.salt,seed,r.bytes+1,reply+1);
    volatile uint8_t *wipe=seed; for(unsigned i=0;i<sizeof(seed);++i) wipe[i]=0;
    if(!ok || !send(r.epoch,h,reply,sizeof(reply))){lock(h);return;}
    stage=Stage::Proof;
  } else if(stage==Stage::Proof && r.len==33 && r.bytes[0]==3){
    if(!mm_board_finish(crypto,r.bytes+1) || !same(r.epoch,h) || !store.confirm()){lock(h);return;}
    stage=Stage::Active;counter=0;
  } else if(stage==Stage::Active && r.bytes[0]==4){
    if (!configure(h,r)) lock(h);
  } else {lock(h);}
}
void worker(void *){
  scope::sender=xTaskGetCurrentTaskHandle();
  for(;;){
    if(boardPower::refresh(millis())) powerPending=true;
    uint32_t epoch=linkEpoch;
    uint16_t h=linkHandle;
    if(workerEpoch!=epoch){
      powerSubscribed=false;
      stopCapture();mm_clear(crypto);workerEpoch=epoch;stage=Stage::Locked;
      if(h==BLE_CONN_HANDLE_INVALID){
        xQueueReset(requests);publishMetadata();Bluefruit.Advertising.start(0);
      }else{
        stage=Stage::Waiting;deadline=millis()+25000;
        publishMetadata();
        // Let the central read the reason, then release the transport slot.
        if(!provisioned || !store.available() || store.waitMs(millis()))deadline=millis()+3000;
      }
    }
    Request r;
    if(xQueueReceive(requests,&r,0)==pdTRUE)handle(r);
    if(!same(workerEpoch,h)){ulTaskNotifyTake(pdTRUE,pdMS_TO_TICKS(10));continue;}
    if((stage==Stage::Waiting || stage==Stage::Proof) && int32_t(millis()-deadline)>=0){lock(h);continue;}
    if(stage==Stage::Active && counter==0){
      uint8_t hello[27]={0x50,1,2};
      acq::le32(hello+3,bootID); memcpy(hello+7,installedReceipt,16);
      acq::le32(hello+23,++counter);
      if(!protectedSend(h,hello,sizeof(hello)) || !describe(h)){lock(h);continue;}
    }
    if(stage==Stage::Active && powerSubscribed && powerPending) {
      // Replaced by a fresh sample in five seconds if notification credits run out.
      powerPending=false;
      dataSend(h,17,boardPower::packet,sizeof(boardPower::packet));
    }
    if(stage==Stage::Active && drainMeasurements(h)) continue;
    ulTaskNotifyTake(pdTRUE,pdMS_TO_TICKS(5));
  }
}
extern "C" { extern uint8_t __flash_arduino_start, __etext, __data_start__, __data_end__; }
void usbVersion(){
  if(!Serial || !Serial.available())return;
  if(Serial.read()=='V' && Serial.availableForWrite()>=48){
    Serial.printf("MMSEC,1,0.3.0-dev4,%08lx,%08lx,%u\n",
                  (unsigned long)imageCRC,(unsigned long)bootID,unsigned(provisioned));
  }
}
void begin(){
  boardPower::begin();
  uintptr_t end=uintptr_t(&__etext)+(uintptr_t(&__data_end__)-uintptr_t(&__data_start__));
  // Exclude the personalized page: the public build fingerprint identifies
  // executable code and never acts as an oracle over a registration record.
  uintptr_t pageAt=uintptr_t(&provisionPage);
  imageCRC=checksum(&__flash_arduino_start,pageAt-uintptr_t(&__flash_arduino_start)) ^
           checksum(reinterpret_cast<const void*>(pageAt+sizeof(provisionPage)),end-pageAt-sizeof(provisionPage));
  digitalWrite(LED_RED,HIGH);pinMode(LED_RED,OUTPUT);
  Serial.begin(115200); // CDC remains available for the BSP's 1200-baud serial DFU.
  Bluefruit.configPrphConn(247,100,10,1);
  if(!Bluefruit.begin(1,0))return;
  Bluefruit.autoConnLed(false); Bluefruit.setName("MechMote"); mm_init(crypto);
  ProvisionPage page;
  const volatile uint8_t *src=reinterpret_cast<const volatile uint8_t*>(&provisionPage);
  uint8_t *dest=reinterpret_cast<uint8_t*>(&page);
  for(unsigned i=0;i<sizeof(page);++i)dest[i]=src[i];
  const secure::Ticket empty{};
  // Every cable copy, including an update, carries its own receipt. A blank
  // development template may boot for recovery without enrolling a PIN.
  bool blank=!memcmp(&page.ticket,&empty,sizeof(empty)) && u32(page.crc)==0;
  bool valid=page.ticket.mode<=2 && (blank || checksum(&page.ticket,sizeof(page.ticket))==u32(page.crc));
  if(!page.ticket.mode && memcmp(&page.ticket,&empty,offsetof(secure::Ticket,receipt)))valid=false;
  if(page.ticket.mode && (!mm_valid_record(page.ticket.verifier) ||
      !memcmp(page.ticket.salt,empty.salt,sizeof(empty.salt)) ||
      !memcmp(page.ticket.receipt,empty.receipt,sizeof(empty.receipt))))valid=false;
  if(!valid) bootFailure=3;
  else if(!randomBytes(reinterpret_cast<uint8_t*>(&bootID),sizeof(bootID))) bootFailure=4;
  else if(!journal.openFlash()) bootFailure=5;
  else if(!store.boot(page.ticket,millis())) bootFailure=store.failureCode();
  else if(!mm_valid_record(store.ticket().verifier)) bootFailure=7;
  else {
    provisioned=true;
    // A conflicting first install leaves the original owner active. Never
    // acknowledge the rejected install to the phone that requested it.
    if(store.imageAccepted()) memcpy(installedReceipt,page.ticket.receipt,sizeof(installedReceipt));
  }
  if(service.begin()!=NRF_SUCCESS)return;
  input.setProperties(CHR_PROPS_WRITE);input.setPermission(SECMODE_NO_ACCESS,SECMODE_OPEN);
  input.setMaxLen(128);input.setWriteCallback(written,false);
  output.setProperties(CHR_PROPS_NOTIFY);output.setPermission(SECMODE_OPEN,SECMODE_NO_ACCESS);output.setMaxLen(244);
  metadata.setProperties(CHR_PROPS_READ);metadata.setPermission(SECMODE_OPEN,SECMODE_NO_ACCESS);metadata.setFixedLen(18);
  if(input.begin()!=NRF_SUCCESS || output.begin()!=NRF_SUCCESS || metadata.begin()!=NRF_SUCCESS)return;
  publishMetadata();
  requests=xQueueCreate(4,sizeof(Request));
  reports=xQueueCreate(1,sizeof(Report));
  levels=xQueueCreate(6,sizeof(Levels));
  scope::queues[0]=xQueueCreate(24,sizeof(scope::Chunk));
  scope::queues[1]=xQueueCreate(4,sizeof(scope::Chunk));
  if(!reports || !levels || !scope::queues[0] || !scope::queues[1])return;
  sensors.begin(audioReceived,bootID,false);
  imuAvailable.store(sensors.imuOK);
  sensors.measure.observer=observeCapture;
  sensorsStarted=true;
  if(!requests || xTaskCreate(worker,"mm-auth",6144,nullptr,TASK_PRIO_NORMAL,nullptr)!=pdPASS)return;
  Bluefruit.setEventCallback(event);Bluefruit.Advertising.restartOnDisconnect(false);
  Bluefruit.Advertising.addFlags(BLE_GAP_ADV_FLAGS_LE_ONLY_GENERAL_DISC_MODE);
  Bluefruit.Advertising.addService(service);Bluefruit.ScanResponse.addName();Bluefruit.Advertising.start(0);
}
} // namespace securityBoard

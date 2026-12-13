#pragma once
#include "Journal.h"

// File format: little endian. One complete record fits a NOR page. Only the
// two sectors immediately beyond the owned journal are used for credentials.
namespace secure {
struct Ticket {
  uint8_t mode, salt[16], verifier[97], receipt[16];
};
static_assert(sizeof(Ticket) == 130, "ticket encoding");
struct Record {
  uint32_t magic, serial, attempts;
  uint8_t pending;
  Ticket ticket;
  uint8_t reserved[1];
  uint32_t crc;
};
static_assert(offsetof(Record,crc) == 144, "record encoding");

class Store {
  Adafruit_SPIFlash &flash;
  static constexpr unsigned Base = 64*4096, Pages = 32, Page = 256;
  static constexpr uint32_t Magic = 0x31534d4d;
  Record state{};
  int last = -1;
  bool healthy = false, activated = false;
  bool accepted = false;
  enum Failure : uint8_t { None = 0, Storage = 5, Unregistered = 6, Damaged = 7, Write = 8 };
  Failure failure = None;
  uint32_t cooldownStart = 0;
  bool fail(Failure reason) { failure=reason; return false; }
  static bool blank(const uint8_t *data, size_t count) {
    for (size_t i=0;i<count;++i) if(data[i]!=0xff) return false;
    return true;
  }
  bool save(Record next) {
    if (!healthy) return false;
    if (state.serial == UINT32_MAX) { healthy=false; return fail(Write); }
    next.magic=Magic; next.serial=state.serial+1;
    next.crc=checksum(&next,offsetof(Record,crc));
    unsigned page=(last+1)%Pages;
    healthy=false; // read back each reservation/commit before releasing any response.
    if (page%16==0 && last>=0 && !flash.eraseSector(64+page/16)) return fail(Write);
    auto address=Base+page*Page;
    const auto *bytes=reinterpret_cast<const uint8_t*>(&next);
    Record check{};
    if (flash.writeBuffer(address,bytes,sizeof(next))!=sizeof(next) ||
        flash.readBuffer(address,reinterpret_cast<uint8_t*>(&check),sizeof(check))!=sizeof(check) ||
        memcmp(&next,&check,sizeof(check))) return fail(Write);
    state=next; last=page; healthy=true;
    return true;
  }
  bool ownsJournalOrEmpty() {
    // Older builds stored the signature at offset zero or 256. Preserve a
    // foreign volume even when the caller has confirmed a MechMote takeover.
    uint32_t first=0,second=0;
    if(flash.readBuffer(0,reinterpret_cast<uint8_t*>(&first),4)!=4 ||
       flash.readBuffer(256,reinterpret_cast<uint8_t*>(&second),4)!=4)return fail(Storage);
    return first==0x314a4d4d || second==0x314a4d4d || journalEmpty(false);
  }
  bool journalEmpty(bool erase) {
    uint8_t page[Page];
    for(unsigned sector=1;sector<64;++sector){
      if(erase && !flash.eraseSector(sector)) return fail(Write);
      for(unsigned off=0;off<4096;off+=Page){
        if(flash.readBuffer(sector*4096+off,page,Page)!=Page) return fail(Storage);
        if(!blank(page,Page)) return erase ? fail(Write) : false;
      }
    }
    return true;
  }
public:
  explicit Store(Adafruit_SPIFlash &storage):flash(storage){}
  bool load(uint32_t now) {
    state={}; last=-1; healthy=false; activated=false; accepted=false; failure=None; cooldownStart=now;
    if(flash.size()<Base+Pages*Page) return fail(Storage);
    uint8_t page[Page];
    for(unsigned i=0;i<Pages;++i){
      if(flash.readBuffer(Base+i*Page,page,Page)!=Page) return fail(Storage);
      if(blank(page,Page)) continue;
      Record r; memcpy(&r,page,sizeof(r));
      if(r.magic!=Magic || !r.serial || (r.serial-1)%Pages!=i || r.pending>1 ||
         (r.ticket.mode!=1 && r.ticket.mode!=2) ||
         r.crc!=checksum(&r,offsetof(Record,crc))) return fail(Damaged);
      if(r.serial>state.serial){state=r;last=i;}
    }
    healthy=true; return true;
  }
  bool boot(const Ticket &image,uint32_t now){
    if(!load(now) || image.mode>2) return false;
    if(image.mode==1 && state.serial && memcmp(&image,&state.ticket,sizeof(image))){
      // Refuse the new installer receipt. A completed enrollment keeps serving
      // its original verifier and attempt history; an unfinished transaction stays locked.
      activated=!state.pending;
      return activated;
    }
    if(image.mode && (!state.serial || memcmp(image.salt,state.ticket.salt,16))){
      if(image.mode==2 && !ownsJournalOrEmpty()) return false;
      Record begin{};begin.pending=1;begin.ticket=image;
      if(!save(begin)) return false;
    } else if(image.mode && memcmp(&image,&state.ticket,sizeof(image))) return false;
    if(state.pending){
      if(state.ticket.mode==2 && (!ownsJournalOrEmpty() || !journalEmpty(true))) return false;
      Record commit=state;commit.pending=0;
      if(!save(commit)) return false;
    }
    if(!state.serial) return fail(Unregistered);
    accepted=activated=healthy && !state.pending;
    return activated;
  }
  bool available()const{return healthy && activated;}
  bool imageAccepted()const{return available() && accepted;}
  uint8_t failureCode()const{return failure;}
  const Ticket &ticket()const{return state.ticket;}
  uint32_t waitMs(uint32_t now) const{
    if(state.attempts<5)return 0;
    uint32_t limit=std::min<uint32_t>(900000,30000UL<<std::min<uint32_t>(5,state.attempts-5));
    uint32_t elapsed=now-cooldownStart;
    return elapsed>=limit?0:limit-elapsed;
  }
  bool reserve(uint32_t now){
    if(!available() || waitMs(now))return false;
    Record next=state;
    if(next.attempts<10) ++next.attempts;
    if(!save(next)) return false;
    cooldownStart=now;return true;
  }
  bool confirm(){
    if(!available())return false;
    Record next=state;next.attempts=0;return save(next);
  }
};
}

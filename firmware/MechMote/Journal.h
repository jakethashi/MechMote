#pragma once
#include "Monitor.h"
#include "Statistics.h"
#include <Adafruit_SPIFlash.h>
#include <cstring>

struct __attribute__((packed)) Entry {
  uint8_t version=1, kind=0, channel=0, reason=0;
  uint32_t id=0, boot=0, tick=0;
  uint16_t profile=0, ref10=0;
  uint32_t a=0, b=0, c=0;
};
static_assert(sizeof(Entry)==32,"BLE record size");
inline uint32_t checksum(const void *src,size_t bytes) {
  uint32_t crc=0xffffffff;
  auto p=static_cast<const uint8_t*>(src);
  while(bytes--) {crc^=*p++; for(unsigned i=0;i<8;i++) crc=(crc>>1)^(0xedb88320u & (0u-(crc&1u)));}
  return ~crc;
}

class Journal {
  static constexpr uint32_t sector=4096, stride=64, first=3*sector;
  static constexpr uint32_t magic=0x314a4d4d;
  // Keep the first flash page intact. Some shipped boards already use it.
  static constexpr uint32_t identityAddress=256;
  struct Stored {Entry data; uint32_t crc;};
  // The legacy event and its CRC remain readable in the first 36 bytes.
  struct Extended { Stored event; uint8_t moments[24]; uint32_t crc; };
  static_assert(sizeof(Extended)==stride,"one statistics checkpoint per journal slot");
  struct Settings {uint32_t generation; mech::Config value; uint32_t crc;};
  Adafruit_FlashTransport_QSPI bus;
  Adafruit_SPIFlash flash{&bus};
  uint32_t generation=0, configSector=0;
  uint32_t address(uint32_t id) const {return first+((id-1)%capacity)*stride;}
  template<class T> bool read(uint32_t addr,T &data) {
    return flash.readBuffer(addr,reinterpret_cast<uint8_t*>(&data),sizeof(T))==sizeof(T);
  }
  template<class T> bool program(uint32_t addr,const T &data) {
    if(flash.writeBuffer(addr,reinterpret_cast<const uint8_t*>(&data),sizeof(T))!=sizeof(T)) return false;
    T verify; return read(addr,verify) && !memcmp(&data,&verify,sizeof(T));
  }
  bool erased(const uint8_t *p,size_t n) {
    for(size_t i=0;i<n;++i) if(p[i]!=0xff) return false;
    return true;
  }
public:
  // 61 data sectors plus two config sectors and one volume identity.
  static constexpr uint32_t capacity=61*sector/stride;
  uint32_t latest=0,boot=0;
  bool healthy=false;
  acq::LevelStatistics remembered;
  bool openFlash() {
    // Identification table for the two Puya densities, internal command set as in Seeed BSP.
    static const SPIFlash_Device_t supported[]={
      {1u<<21,5000,0x85,0x60,0x15,80,2,true,true,true,true,true,false,false},
      {1u<<22,5000,0x85,0x60,0x16,80,2,true,true,true,true,true,false,false}};
    return flash.begin(supported,2) && flash.size() >= 64*sector;
  }
  Adafruit_SPIFlash &storage() { return flash; }
  bool begin(mech::Config &cfg) {
    if (!openFlash()) return false;
    uint32_t legacySignature,signature;
    if(!read(0,legacySignature) || !read(identityAddress,signature)) return false;
    uint8_t page[256];
    if(legacySignature!=magic && signature!=magic) {
      if(!read(0,page)) return false;
      // Only accept an unknown nonempty prefix when it is the only used page
      // on the chip. Never erase the identity sector or existing foreign bytes.
      uint32_t checkEnd=erased(page,sizeof(page))?64*sector:flash.size();
      for(uint32_t pos=identityAddress;pos<checkEnd;pos+=sizeof(page))
        if(!read(pos,page) || !erased(page,sizeof(page))) return false;
      const uint32_t identity=magic;
      if(!program(identityAddress,identity)) return false;
    }
    for(unsigned s=1;s<=2;s++) {
      Settings settings;
      if(!read(s*sector,settings)) return false;
      if(settings.crc==checksum(&settings,offsetof(Settings,crc)) && settings.generation>generation) {
        cfg=settings.value; generation=settings.generation; configSector=s;
      }
    }
    uint32_t newestStats=0;
    for(uint32_t pos=first;pos<64*sector;pos+=sizeof(page)) {
      if(!read(pos,page)) return false;
      for(unsigned i=0;i<sizeof(page);i+=stride) {
        Stored entry;
        memcpy(&entry,page+i,sizeof(entry));
        if(entry.data.version==1 && entry.data.id && address(entry.data.id)==pos+i &&
           entry.crc==checksum(&entry.data,sizeof(Entry))) {
          latest=std::max(latest,entry.data.id);
          if(entry.data.kind==mech::Statistics && entry.data.id>newestStats) {
            Extended saved;
            memcpy(&saved,page+i,sizeof(saved));
            if(saved.crc==checksum(&saved,offsetof(Extended,crc))) {
              const auto &e=entry.data;
              remembered.period=e.a; remembered.seconds=e.b; remembered.valid[0]=e.c;
              remembered.valid[1]=uint32_t(e.profile) | (uint32_t(e.ref10)<<16);
              memcpy(remembered.powerSum,saved.moments,16);
              memcpy(remembered.highest,saved.moments+16,8);
              newestStats=e.id;
            }
          }
        }
      }
    }
    healthy=true;
    Entry marker; marker.kind=mech::Boot;
    if(!append(marker)) return false;
    boot=marker.id;
    return true;
  }
  bool save(const mech::Config &cfg) {
    if(!healthy) return false;
    uint32_t dest=configSector==1?2:1;
    Settings settings{}; settings.generation=generation+1; settings.value=cfg;
    settings.crc=checksum(&settings,offsetof(Settings,crc));
    if(!flash.eraseSector(dest) || !program(dest*sector,settings)) {healthy=false;return false;}
    generation=settings.generation;configSector=dest;return true;
  }
  bool get(uint32_t id,Entry &entry) {
    if(!healthy || !id || id>latest || latest-id>=capacity) return false;
    Stored s;
    if(!read(address(id),s) || s.data.id!=id || s.crc!=checksum(&s.data,sizeof(Entry))) return false;
    entry=s.data;return true;
  }
  bool startStatisticsPeriod(acq::LevelStatistics &current,uint32_t expected,uint32_t tick) {
    if(!healthy || current.period!=expected || latest==UINT32_MAX) return false;
    acq::LevelStatistics next;
    next.period=latest+1;
    if(!saveStatistics(next,tick)) return false;
    current=next;
    return true;
  }
  bool saveStatistics(const acq::LevelStatistics &stats,uint32_t tick) {
    Entry e;
    e.kind=mech::Statistics; e.tick=tick; e.a=stats.period; e.b=stats.seconds; e.c=stats.valid[0];
    e.profile=uint16_t(stats.valid[1]); e.ref10=uint16_t(stats.valid[1]>>16);
    if(!append(e,&stats)) return false;
    remembered=stats;
    return true;
  }
  bool append(Entry &entry) { return append(entry,nullptr); }

private:
  bool append(Entry &entry,const acq::LevelStatistics *stats) {
    if(!healthy) return false;
    // A torn nonempty slot is skipped. Erase only when entering a different data sector.
    for(uint32_t id=latest+1;id && id-latest<=capacity;++id) {
      uint32_t pos=address(id);
      if(pos%sector==0) {if(!flash.eraseSector(pos/sector)) break;}
      else {
        uint8_t bytes[stride];
        if(!read(pos,bytes)) break;
        if(!erased(bytes,sizeof(bytes))) continue;
      }
      entry.id=id;entry.boot=entry.kind==mech::Boot?id:boot;
      Stored s{entry,checksum(&entry,sizeof(entry))};
      if(stats) {
        Extended extended{};
        extended.event=s;
        memcpy(extended.moments,stats->powerSum,16);
        memcpy(extended.moments+16,stats->highest,8);
        extended.crc=checksum(&extended,offsetof(Extended,crc));
        if(!program(pos,extended)) break;
      } else if(!program(pos,s)) break;
      latest=id;return true;
    }
    healthy=false;return false;
  }
};

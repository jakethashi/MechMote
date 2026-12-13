// Memory-backed NOR for power-loss tests of the production journal.
#pragma once
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
struct Adafruit_FlashTransport_QSPI {};
struct SPIFlash_Device_t { unsigned bytes,delay,manufacturer,type,density,mhz,mask;bool a,b,c,d,e,f,g; };
struct Adafruit_SPIFlash {
  inline static std::array<uint8_t,512*1024> memory;
  inline static bool tear=false;
  inline static int failEraseSector=-1, writesBeforeFailure=-1;
  explicit Adafruit_SPIFlash(Adafruit_FlashTransport_QSPI*){}
  bool begin(const SPIFlash_Device_t*,size_t){return true;}
  uint32_t size() const {return memory.size();}
  uint32_t readBuffer(uint32_t addr,uint8_t *dst,uint32_t n){
    if(addr+n>size())return 0;
    std::memcpy(dst,memory.data()+addr,n);return n;
  }
  uint32_t writeBuffer(uint32_t addr,const uint8_t *src,uint32_t n){
    if(addr+n>size())return 0;
    if(writesBeforeFailure==0){writesBeforeFailure=-1;return 0;}
    if(writesBeforeFailure>0)--writesBeforeFailure;
    if(tear){n/=2;tear=false;}
    for(unsigned i=0;i<n;i++) memory[addr+i]&=src[i];
    return n;
  }
  bool eraseSector(uint32_t s){
    if(s>=size()/4096)return false;
    if(int(s)==failEraseSector){failEraseSector=-1;return false;}
    std::fill_n(memory.begin()+4096*s,4096,0xff);return true;
  }
};

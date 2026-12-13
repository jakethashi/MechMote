#include "mechmote_security.h"
#include "../MechMote/SecurityStore.h"
#include <cassert>
#include <cstdio>

struct Endpoint {
  alignas(16) uint8_t bytes[1024]{};
  Endpoint(){mm_init(bytes);}
  ~Endpoint(){mm_clear(bytes);}
};
struct Fixture {
  Endpoint phone,board;
  uint8_t salt[16]{1}, pin[6]={'0','0','0','1','2','3'}, verifier[97]{};
  uint8_t phoneSeed[32]{1},boardSeed[32]{2},hello[65]{},reply[97]{},proof[32]{};
  Fixture(){assert(mm_record(pin,salt,verifier));}
  void shares(){
    assert(mm_client_start(phone.bytes,pin,salt,phoneSeed,hello));
    assert(mm_board_reply(board.bytes,verifier,salt,boardSeed,hello,reply));
  }
  void finish(){
    assert(mm_client_finish(phone.bytes,reply,proof));
    assert(mm_board_finish(board.bytes,proof));
  }
};
static void transport(){
  Fixture f;
  uint8_t sample[224]={0x51},sealed[248]{},decoded[224]{};
  assert(!mm_seal(f.board.bytes,sample,sizeof(sample),sealed,sizeof(sealed)));
  assert(mm_valid_record(f.verifier));uint8_t corrupt[97]{};assert(!mm_valid_record(corrupt));
  f.shares();
  assert(!mm_seal(f.board.bytes,sample,sizeof(sample),sealed,sizeof(sealed)));
  f.finish();
  assert(mm_seal(f.board.bytes,sample,sizeof(sample),sealed,sizeof(sealed))==248);
  auto encrypted=std::array<uint8_t,248>{}; memcpy(encrypted.data(),sealed,sizeof(sealed));
  for (auto position : {0, 8, 247}){
    sealed[position]^=1;memset(decoded,0x55,sizeof(decoded));
    assert(!mm_open(f.phone.bytes,sealed,248,decoded,sizeof(decoded)));
    for(auto byte:decoded)assert(byte==0x55);
    sealed[position]^=1;
  }
  assert(!mm_open(f.board.bytes,sealed,248,decoded,sizeof(decoded)));
  assert(mm_open(f.phone.bytes,sealed,248,decoded,sizeof(decoded))==224);
  assert(!memcmp(decoded,sample,sizeof(sample)));
  assert(!mm_open(f.phone.bytes,sealed,248,decoded,sizeof(decoded)));
  assert(mm_seal(f.phone.bytes,sample,20,sealed,sizeof(sealed))==44);
  assert(mm_open(f.board.bytes,sealed,44,decoded,sizeof(decoded))==20);
  ++f.phoneSeed[0];++f.boardSeed[0];f.shares();f.finish();
  assert(!mm_open(f.phone.bytes,encrypted.data(),248,decoded,sizeof(decoded)));
  assert(mm_seal(f.board.bytes,sample,224,sealed,248)==248);
  assert(memcmp(encrypted.data(),sealed,248));
  assert(mm_open(f.phone.bytes,sealed,248,decoded,224)==224);
  uint8_t wrong[6]={'0','0','0','1','2','4'};
  assert(mm_client_start(f.phone.bytes,wrong,f.salt,f.phoneSeed,f.hello));
  assert(mm_board_reply(f.board.bytes,f.verifier,f.salt,f.boardSeed,f.hello,f.reply));
  assert(!mm_client_finish(f.phone.bytes,f.reply,f.proof));
  assert(!mm_board_finish(f.board.bytes,f.proof));
  assert(!mm_seal(f.board.bytes,sample,1,sealed,248));
  wrong[0]='A';assert(!mm_record(wrong,f.salt,f.verifier));
  puts("PASS FFI mutual confirmation, wrong PIN, freshness, directions, tamper, replay, output withholding");
}
static void syntheticLoad(){
  Fixture f; f.shares(); f.finish();
  constexpr unsigned rate=34496,duration=1800;
  unsigned bytes=0,frames=0;
  uint8_t input[216]{},sealed[240]{},decoded[216]{};
  while(bytes < rate*duration){
    unsigned count=std::min<unsigned>(sizeof(input),rate*duration-bytes);
    for(unsigned i=0;i<count;++i)input[i]=uint8_t(bytes+i+frames);
    size_t wire=mm_seal(f.board.bytes,input,count,sealed,sizeof(sealed));
    assert(wire==count+24);
    assert(mm_open(f.phone.bytes,sealed,wire,decoded,sizeof(decoded))==count);
    assert(!memcmp(input,decoded,count));bytes+=count;++frames;
  }
  std::printf("PASS synthetic host transport: %u plaintext bytes, %u authenticated frames\n",bytes,frames);
}
static void repeatedFirst(){
  using namespace secure;
  Adafruit_SPIFlash::memory.fill(0xff);
  Journal journal;
  Store store(journal.storage());
  Fixture endpoints;
  Ticket first{};first.mode=1;first.receipt[0]=1;
  memcpy(first.salt,endpoints.salt,sizeof(first.salt));
  memcpy(first.verifier,endpoints.verifier,sizeof(first.verifier));
  assert(store.boot(first,0) && store.imageAccepted());
  for(unsigned i=0;i<5;++i)assert(store.reserve(0));
  Ticket second=first;second.salt[0]++;second.receipt[0]++;
  uint8_t otherPIN[6]={'0','0','0','1','2','4'};
  assert(mm_record(otherPIN,second.salt,second.verifier));
  const auto original=Adafruit_SPIFlash::memory;
  Store reboot(journal.storage());
  for(auto image : {second,first}){
    // Both a fresh First and a different receipt using the original salt
    // must be refused without modifying the established credentials.
    image.receipt[0]++;
    assert(reboot.boot(image,10000) && reboot.available() && !reboot.imageAccepted());
    assert(!reboot.failureCode() && !memcmp(&first,&reboot.ticket(),sizeof(first)));
    assert(reboot.waitMs(10000)==30000 && !reboot.reserve(39999));
    assert(Adafruit_SPIFlash::memory==original);
  }
  auto &owner=reboot.ticket();
  assert(reboot.reserve(40000));
  assert(mm_client_start(endpoints.phone.bytes,otherPIN,owner.salt,endpoints.phoneSeed,endpoints.hello));
  assert(mm_board_reply(endpoints.board.bytes,owner.verifier,owner.salt,endpoints.boardSeed,endpoints.hello,endpoints.reply));
  assert(!mm_client_finish(endpoints.phone.bytes,endpoints.reply,endpoints.proof));
  assert(reboot.reserve(100000));
  assert(mm_client_start(endpoints.phone.bytes,endpoints.pin,owner.salt,endpoints.phoneSeed,endpoints.hello));
  assert(mm_board_reply(endpoints.board.bytes,owner.verifier,owner.salt,endpoints.boardSeed,endpoints.hello,endpoints.reply));
  endpoints.finish();assert(reboot.confirm());
  assert(!reboot.imageAccepted());
  assert(reboot.boot(first,0) && reboot.imageAccepted());
  Ticket update{};update.receipt[0]=3;
  assert(reboot.boot(update,0) && reboot.imageAccepted());
  assert(!memcmp(&first,&reboot.ticket(),sizeof(first)));
  Adafruit_SPIFlash::memory.fill(0xff);
  Adafruit_SPIFlash::writesBeforeFailure=1;
  assert(!store.boot(first,0) && store.failureCode()==8 && !store.imageAccepted());
  assert(!reboot.boot(second,0) && !reboot.available() && !reboot.imageAccepted());
  assert(reboot.boot(first,0) && reboot.available() && reboot.imageAccepted());
  puts("PASS conflicting First rejected, old PIN authenticates, new PIN refused, receipt and cooldown preserved across restarts");
}
static void persistence(){
  using namespace secure;
  Adafruit_SPIFlash::memory.fill(0xff);
  Journal j; Store store(j.storage());
  Ticket first{};first.mode=1;first.salt[0]=1;first.receipt[0]=2;first.verifier[0]=3;
  Ticket update{};
  assert(!store.boot(update,0) && store.failureCode()==6 && !store.imageAccepted());
  assert(store.boot(first,0));
  for(unsigned i=0;i<5;++i)assert(store.reserve(0));
  assert(!store.reserve(29999));
  Store restarted(j.storage());assert(restarted.boot(update,50000));
  assert(!restarted.reserve(79999));assert(restarted.reserve(80000));
  assert(!restarted.reserve(139999));assert(restarted.reserve(140000));
  assert(restarted.confirm());
  for(unsigned i=0;i<80;i++){assert(restarted.reserve(i));assert(restarted.confirm());}
  // Existing journal survives normal updates. Ownership erase touches only sectors 1..63.
  auto &memory=Adafruit_SPIFlash::memory;
  memory[0]=0x57;memory[4096]=0x12;memory[63*4096]=0x34;memory[66*4096]=0x56;
  assert(restarted.boot(update,0));assert(memory[4096]==0x12 && memory[63*4096]==0x34);
  auto next=first;next.salt[0]=2;assert(restarted.boot(next,0) && !restarted.imageAccepted());
  next.mode=2;assert(!restarted.boot(next,0));assert(memory[4096]==0x12);
  uint32_t signature=0x314a4d4d;memcpy(memory.data()+256,&signature,4);
  const auto original=memory;
  Adafruit_SPIFlash::failEraseSector=35;
  assert(!restarted.boot(next,0) && restarted.failureCode()==8);assert(!restarted.available());
  assert(memory[4096]==255 && memory[63*4096]==0x34);
  const auto pending=memory;
  assert(!restarted.boot(first,0) && !restarted.available() && !restarted.imageAccepted());
  assert(memory==pending && memory[63*4096]==0x34);
  assert(restarted.boot(update,0));assert(restarted.ticket().salt[0]==2 && memory[63*4096]==255);
  memory=original;
  Adafruit_SPIFlash::writesBeforeFailure=1; // reset after wiping, before activation
  assert(!restarted.boot(next,0));assert(!restarted.available());
  assert(restarted.boot(update,0));assert(restarted.ticket().salt[0]==2);
  assert(restarted.boot(next,0));
  assert(memory[0]==0x57 && memory[4096]==255 && memory[63*4096]==255 && memory[66*4096]==0x56);
  assert(restarted.boot(update,0));assert(restarted.ticket().salt[0]==2);
  assert(restarted.boot(first,0) && !restarted.imageAccepted());assert(restarted.boot(update,0));
  Adafruit_SPIFlash::tear=true;assert(!restarted.reserve(0));assert(!restarted.available() && restarted.failureCode()==8);
  assert(!restarted.boot(update,0) && !restarted.imageAccepted() && restarted.failureCode()==7);
  puts("PASS NOR reservation, cooldown after reboot, rollover, update, takeover, torn reservation");
}
int main(){transport();repeatedFirst();persistence();syntheticLoad();}

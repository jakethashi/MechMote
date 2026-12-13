#include "../MechMote/Journal.h"
#include <cassert>
#include <iostream>

static void storage() {
  using Flash=Adafruit_SPIFlash;
  Flash::memory.fill(0xff);Flash::memory[1024]=0x13;
  mech::Config cfg;Journal foreign;assert(!foreign.begin(cfg));assert(Flash::memory[1024]==0x13);
  Flash::memory.fill(0xff);
  Flash::memory[0]=0x57;Flash::memory.back()=0x44;
  Journal occupied;assert(!occupied.begin(cfg) && Flash::memory[256]==0xff);
  Flash::memory.back()=0xff;
  Journal first;assert(first.begin(cfg) && first.boot==1);
  assert(Flash::memory[0]==0x57 && Flash::memory[256]!=0xff);
  cfg.profile=9;assert(first.save(cfg));
  cfg.profile=10;Flash::tear=true;assert(!first.save(cfg));
  Journal reboot;mech::Config recovered;
  assert(reboot.begin(recovered) && recovered.profile==9 && reboot.boot==2);
  Entry e;e.kind=mech::Alarm;Flash::tear=true;assert(!reboot.append(e));
  Journal third;assert(third.begin(recovered) && third.boot==4);
  assert(!third.get(3,e));assert(third.get(2,e) && e.boot==2);
  for(unsigned i=0;i<Journal::capacity+8;i++){e.kind=mech::Minute;assert(third.append(e));}
  assert(!third.get(1,e));assert(third.get(third.latest,e));
  Journal fourth;assert(fourth.begin(recovered) && fourth.latest==third.latest+1);
  // An existing old-layout volume can still recover its configuration and history.
  std::copy_n(Flash::memory.begin()+256,4,Flash::memory.begin());
  std::fill_n(Flash::memory.begin()+256,4,0xff);
  Journal legacy;assert(legacy.begin(recovered) && legacy.latest==fourth.latest+1 && recovered.profile==9);
}
static void statistics() {
  using Flash=Adafruit_SPIFlash;
  Flash::memory.fill(0xff);
  mech::Config cfg; Journal first; assert(first.begin(cfg));
  acq::LevelStatistics stats; stats.period=first.boot;
  acq::Features f;
  f.count[0]=16000; f.count[1]=423;
  f.mic=.25f; f.total=3; stats.add(f);
  f.mic=.5f; f.total=4; stats.add(f);
  f.flags=acq::ImuGap; stats.add(f);
  f.flags=acq::MicClip; f.count[1]=0; stats.add(f);
  assert(stats.seconds==4 && stats.valid[0]==3 && stats.valid[1]==2);
  assert(stats.highest[0]==.5 && stats.highest[1]==4);
  assert(stats.powerSum[0]==.5625 && stats.powerSum[1]==25);
  assert(first.saveStatistics(stats,1000));
  Journal reboot; assert(reboot.begin(cfg));
  auto restored=reboot.remembered;
  assert(restored.period==stats.period && restored.powerSum[1]==25 && restored.valid[0]==3);
  assert(!reboot.startStatisticsPeriod(restored,999,2000));
  Flash::tear=true;
  assert(!reboot.startStatisticsPeriod(restored,stats.period,2000) && restored.seconds==4);
  Journal recovered; assert(recovered.begin(cfg) && recovered.remembered.seconds==4);
  assert(recovered.startStatisticsPeriod(restored,stats.period,3000));
  assert(restored.period!=stats.period && restored.seconds==0 && restored.highest[1]==0);
  assert(!recovered.startStatisticsPeriod(restored,stats.period,3001));
  Journal afterReset; assert(afterReset.begin(cfg) && afterReset.remembered.period==restored.period);
  // Simulate power loss after the base record + CRC landed but before all the extended data.
  auto pos=3*4096 + (recovered.latest-1)%Journal::capacity*64;
  Flash::memory[pos+63]^=1;
  Journal damaged; assert(damaged.begin(cfg) && damaged.remembered.period==stats.period);
  assert(damaged.remembered.valid[1]==2);
}

static mech::CoastTracker armed(){
  mech::CoastTracker t;for(unsigned i=0;i<20;i++) assert(!t.step(i*32,1,mech::Good).ready);return t;
}
static void tracking(){
  auto t=armed();unsigned events=0;
  for(unsigned i=0;i<52;i++){
    auto m=t.step(640+32*i,1.f-i*0.0125f,mech::Good);
    if(m.ready){assert(m.reason==mech::Good && m.t50-m.t80==768);events++;}
  }
  assert(events==1);
  t=armed();auto m=t.step(640,0.5f,mech::Good);assert(m.ready && m.reason==mech::Jump);
  for(auto reason:{mech::Clip,mech::Gap,mech::Weak,mech::Disagree}){
    t=armed();assert(t.step(640,0,reason).reason==reason);
    assert(!t.step(672,0,reason).ready);
  }
  t=armed();for(unsigned i=0;i<500;i++)assert(!t.step(640+32*i,1.f,mech::Good).ready);
  mech::Profile p;p.hz[0]=100;p.hz[1]=50;
  mech::Peak a,b;a.quality=b.quality=mech::Good;a.hz=80;b.hz=40;
  assert(mech::combine(a,b,p).quality==mech::Good);
  b.hz=50;assert(mech::combine(a,b,p).quality==mech::Disagree);
}
int main(){storage();statistics();tracking();std::cout<<"Flash recovery, wrap, crossings, negative controls and fusion passed\n";}

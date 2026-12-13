#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace mech {
constexpr unsigned N = 256;
enum Kind : uint8_t { Boot=1, Calibrated, Started, Stopped, Alarm, Coast, Rejected, Minute, Clock, Statistics };
enum Channel : uint8_t { System, Mic, Imu, Fused };
enum Reason : uint8_t { Good, Weak, Jump, Gap, Clip, Timeout, Disagree, Reversal };
struct Peak { float hz=0, rms=0, band[3]={}; Reason quality=Weak; };
struct Measure { uint32_t t80=0, t50=0; Reason reason=Good; bool ready=false; };
struct Profile { float hz[2]={}, rms[2]={}, mad[2]={}; };
struct Config { Profile base; uint16_t low=10, high=180, threshold=6, hold=3, profile=0; };

inline float median(float *values, unsigned count) {
  std::sort(values, values+count);
  return count%2 ? values[count/2] : (values[count/2-1]+values[count/2])*0.5f;
}

// Fixed-size FFT used by the board and the desktop replay.
class MicDecimator {
  float stages[4]={}; unsigned phase=0;
public:
  bool sample(int16_t input,float &out) {
    float x=input/32768.f;
    for(auto &stage:stages){stage+=0.12f*(x-stage);x=stage;}
    if(++phase!=16) return false;
    phase=0;out=x;return true;
  }
};

class Spectrum {
  float real[N], imag[N], window[N], twiddleR[N/2], twiddleI[N/2];
public:
  Spectrum() {
    for (unsigned i=0;i<N;i++) window[i]=0.5f-0.5f*std::cos(6.2831853f*i/(N-1));
    for (unsigned i=0;i<N/2;i++) {
      twiddleR[i]=std::cos(-6.2831853f*i/N); twiddleI[i]=std::sin(-6.2831853f*i/N);
    }
  }
  Peak run(const float *samples, float rate, const Config &cfg, float follow=0) {
    Peak p;
    float mean=0, energy=0;
    for (unsigned i=0;i<N;i++) mean+=samples[i]/N;
    for (unsigned i=0;i<N;i++) {
      float x=samples[i]-mean; energy+=x*x;
      real[i]=x*window[i]; imag[i]=0;
    }
    p.rms=std::sqrt(energy/N);
    for (unsigned i=1,j=0;i<N;i++) {
      unsigned bit=N>>1; while (j&bit) { j^=bit; bit>>=1; } j^=bit;
      if (i<j) std::swap(real[i],real[j]);
    }
    for (unsigned len=2;len<=N;len*=2)
      for (unsigned start=0;start<N;start+=len)
        for (unsigned j=0;j<len/2;j++) {
          unsigned a=start+j,b=a+len/2,k=j*N/len;
          float r=twiddleR[k]*real[b]-twiddleI[k]*imag[b];
          float q=twiddleI[k]*real[b]+twiddleR[k]*imag[b];
          real[b]=real[a]-r; imag[b]=imag[a]-q; real[a]+=r; imag[a]+=q;
        }
    for (unsigned i=0;i<N/2;i++) {
      real[i]=real[i]*real[i]+imag[i]*imag[i];
      if(i) p.band[i*rate/N<50?0:(i*rate/N<150?1:2)]+=real[i]/(N*N);
    }
    const int lo=std::max(2,int(std::ceil(cfg.low*N/rate)));
    const int hi=std::min(int(N/2)-2,int(cfg.high*N/rate));
    if(hi-lo<3) return p;
    float noise=0, best=0, rival=0;
    int peak=0;
    for(int k=lo;k<=hi;k++) {
      noise+=real[k];
      if(real[k]<real[k-1] || real[k]<=real[k+1]) continue;
      if(follow>0 && std::fabs(k*rate/N-follow)>std::max(2*rate/N,follow*0.18f)) continue;
      if(real[k]>best) { rival=best; best=real[k]; peak=k; } else rival=std::max(rival,real[k]);
    }
    if(!peak || best<1e-14f || best<3*noise/(hi-lo+1) || rival>best*0.8f) return p;
    float a=std::log(std::max(real[peak-1],1e-20f)), b=std::log(best), c=std::log(std::max(real[peak+1],1e-20f));
    float curve=2*(a-2*b+c);
    float offset=std::fabs(curve)>1e-6f ? (a-c)/curve : 0;
    p.hz=(peak+offset)*rate/N; p.quality=Good;
    return p;
  }
};

class SecondAverage {
  float energy=0, tones[48]={}, bands[3]={}; unsigned count=0, ntone=0; Reason fault=Good;
public:
  void add(const Peak &p) {
    ++count;energy+=p.rms*p.rms;
    for(unsigned k=0;k<3;k++) bands[k]+=p.band[k];
    if(p.quality==Good && ntone<48) tones[ntone++]=p.hz;
    if(p.quality==Gap || p.quality==Clip) fault=p.quality;
  }
  Peak take(){
    Peak p;
    if(count){
      p.rms=std::sqrt(energy/count);
      for(unsigned k=0;k<3;k++) p.band[k]=bands[k]/count;
      if(ntone && ntone*2>=count) {p.hz=median(tones,ntone);p.quality=Good;}
    }
    if(fault!=Good || count<12) p.quality=fault==Good?Gap:fault;
    *this=SecondAverage();return p;
  }
};

class Calibration {
  static constexpr unsigned Count=15;
  float hz[2][Count], level[2][Count]; unsigned n=0;
public:
  void reset(){ n=0; }
  bool add(const Peak &mic,const Peak &imu,Profile &profile) {
    if(mic.quality!=Good || imu.quality!=Good) { reset(); return false; }
    const Peak pair[]={mic,imu};
    for(unsigned c=0;c<2;c++) {hz[c][n]=pair[c].hz; level[c][n]=pair[c].rms;}
    if(++n<Count) return false;
    Profile candidate;
    for(unsigned c=0;c<2;c++) {
      candidate.hz[c]=median(hz[c],Count);
      if(hz[c][Count-2]-hz[c][1]>candidate.hz[c]*0.1f) {reset();return false;}
      candidate.rms[c]=median(level[c],Count);
      for(auto &x:level[c]) x=std::fabs(x-candidate.rms[c]);
      candidate.mad[c]=median(level[c],Count);
    }
    profile=candidate; reset(); return true;
  }
};

class CoastTracker {
  enum State { Idle, Armed, Falling, Wait } state=Idle;
  struct Frame {uint32_t time=0;float ratio=0;};
  Frame recent[4];
  unsigned write=0, filled=0, stable=0;
  bool seen80=false;
  bool confirmed(float threshold,uint32_t &first) const {
    if(filled<3) return false;
    for(unsigned age=1;age<=3;age++) if(recent[(write+4-age)%4].ratio>threshold) return false;
    first=recent[(write+1)%4].time;return true;
  }
  uint32_t start=0, first80=0, first50=0;
  float last=0;
  Measure finish(Reason why) {
    Measure result; result.t80=first80; result.t50=first50; result.reason=why; result.ready=true;
    state=Wait; stable=0; last=0; return result;
  }
public:
  void reset(){ *this=CoastTracker(); }
  float follow() const { return state==Falling || state==Armed ? last : 0; }
  Measure step(uint32_t time,float ratio,Reason quality) {
    if(quality==Good){
      recent[write].time=time;recent[write].ratio=ratio;write=(write+1)%4;
      if(filled<4) ++filled;
    } else filled=0;
    bool baseline=quality==Good && ratio>=0.95f && ratio<=1.05f;
    if(state==Idle || state==Wait) {
      stable=baseline ? stable+1 : 0;
      if(stable>=12) {state=Armed;last=ratio;first80=first50=0;seen80=false;}
      return {};
    }
    if(quality!=Good) return finish(quality);
    if(state==Armed && baseline) {last=ratio;return {};}
    if(state==Armed && ratio>1.05f) {reset();return {};}
    if(last-ratio>0.22f || ratio-last>0.12f) return finish(Jump);
    if(state==Armed) {
      state=Falling; start=time; seen80=false; first80=first50=0;
    }
    if(ratio>0.98f && time-start>96) return finish(Reversal);
    if(time-start>8000) return finish(Timeout);
    last=ratio;
    if(!seen80) seen80=confirmed(0.8f,first80);
    if(confirmed(0.5f,first50)) return finish(seen80 && first50!=first80 ? Good : Jump);
    return {};
  }
};

inline Peak combine(Peak a,Peak b,const Profile &ref) {
  Peak p;
  if(a.quality!=Good || b.quality!=Good) {p.quality=a.quality!=Good?a.quality:b.quality;return p;}
  float x=a.hz/ref.hz[0], y=b.hz/ref.hz[1];
  if(std::fabs(x-y)>0.12f) {p.quality=Disagree;return p;}
  p.quality=Good;p.hz=(x+y)/2;return p;
}
} // namespace mech

#import <Foundation/Foundation.h>
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsthostapplication.h"
#include <unistd.h>
#include <cmath>
using namespace Steinberg;
using namespace Steinberg::Vst;

class Host final : public IHostApplication {
public:
    uint32 addRef() override { return 1; }
    uint32 release() override { return 1; }
    tresult queryInterface(const TUID id,void** out) override {
        *out=nullptr;
        if(memcmp(id,IHostApplication_iid,16) && memcmp(id,FUnknown_iid,16)) return kNoInterface;
        *out=this; return kResultOk;
    }
    tresult getName(String128 name) override { memcpy(name,u"G3 Mixer",sizeof(u"G3 Mixer")); return kResultOk; }
    tresult createInstance(TUID,TUID,void** out) override { *out=nullptr; return kNoInterface; }
};
static bool transfer(int fd,void* data,size_t n) {
    auto p=(char*)data;
    while(n) {
        ssize_t k=fd==0?read(fd,p,n):write(fd,p,n);
        if(k<0 && errno==EINTR) continue;
        if(k<=0) return false;
        p+=k; n-=k;
    }
    return true;
}
int main(int argc,char** argv) { @autoreleasepool {
    if(argc!=2) return 1;
    int out=dup(1); dup2(2,1);
    NSURL* url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]] isDirectory:YES];
    CFBundleRef bundle=CFBundleCreate(nullptr,(__bridge CFURLRef)url);
    if(!bundle || !CFBundleLoadExecutable(bundle)) return 2;
    auto entry=(bool(*)(CFBundleRef))CFBundleGetFunctionPointerForName(bundle,CFSTR("bundleEntry"));
    auto exitModule=(bool(*)())CFBundleGetFunctionPointerForName(bundle,CFSTR("bundleExit"));
    auto get=(IPluginFactory*(*)())CFBundleGetFunctionPointerForName(bundle,CFSTR("GetPluginFactory"));
    if(!get || (entry && !entry(bundle))) return 3;
    auto factory=get(); if(!factory) return 4;
    Host host;
    IComponent* component=nullptr;
    for(int i=0;i<factory->countClasses();i++){
        PClassInfo info{};
        if(factory->getClassInfo(i,&info)==kResultOk && !strcmp(info.category,kVstAudioEffectClass) &&
           factory->createInstance(info.cid,IComponent_iid,(void**)&component)==kResultOk && component) break;
    }
    if(!component || component->initialize(&host)!=kResultOk) return 5;
    IAudioProcessor* fx=nullptr;
    if(component->queryInterface(IAudioProcessor_iid,(void**)&fx)!=kResultOk || !fx) return 6;
    SpeakerArrangement in=SpeakerArr::kStereo,output=in;
    if(component->getBusCount(kAudio,kInput)!=1 || component->getBusCount(kAudio,kOutput)!=1 ||
       fx->canProcessSampleSize(kSample32)!=kResultOk) return 7;
    fx->setBusArrangements(&in,1,&output,1);
    for(auto dir:{kInput,kOutput}) {
        SpeakerArrangement actual=0;
        if(fx->getBusArrangement(dir,0,actual)!=kResultOk || actual!=SpeakerArr::kStereo ||
           component->activateBus(kAudio,dir,0,true)!=kResultOk) return 8;
    }
    constexpr int frames=128;
    ProcessSetup setup{kRealtime,kSample32,frames,48000};
    if(fx->setupProcessing(setup)!=kResultOk || component->setActive(true)!=kResultOk) return 9;
    fx->setProcessing(true);
    float block[frames*2],left[frames],right[frames],ol[frames],orr[frames];
    float* src[]={left,right}; float* dst[]={ol,orr};
    AudioBusBuffers a,b;
    a.numChannels=b.numChannels=2; a.channelBuffers32=src; b.channelBuffers32=dst;
    ProcessData d;
    d.numSamples=frames; d.numInputs=d.numOutputs=1; d.inputs=&a; d.outputs=&b;
    d.processMode=kRealtime; d.symbolicSampleSize=kSample32;
    uint32 header[]={0x47335633,fx->getLatencySamples()};
    if(!transfer(out,header,sizeof(header))) return 10;
    while(transfer(0,block,sizeof(block))) { @autoreleasepool {
        for(int i=0;i<frames;i++){ left[i]=block[i*2]; right[i]=block[i*2+1]; ol[i]=orr[i]=0; }
        a.silenceFlags=b.silenceFlags=0;
        if(fx->process(d)!=kResultOk) return 11;
        for(int i=0;i<frames;i++){
            block[i*2]=std::isfinite(ol[i])?ol[i]:0;
            block[i*2+1]=std::isfinite(orr[i])?orr[i]:0;
        }
        if(!transfer(out,block,sizeof(block))) break;
    }}
    fx->setProcessing(false); component->setActive(false); fx->release();
    component->terminate(); component->release(); factory->release();
    if(exitModule) exitModule();
    CFRelease(bundle);
    return 0;
}}

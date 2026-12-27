#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include <cstring>
using namespace Steinberg;
using namespace Steinberg::Vst;
struct Fixture : IComponent, IAudioProcessor, IPluginFactory {
 uint32 addRef() override {return 1;}
 uint32 release() override {return 1;}
 tresult queryInterface(const TUID id,void** p) override {
   if(memcmp(id,IAudioProcessor_iid,16)) return kNoInterface;
   *p=static_cast<IAudioProcessor*>(this);return kResultOk;
 }
 tresult initialize(FUnknown*) override{return kResultOk;}
 tresult terminate() override{return kResultOk;}
 tresult getFactoryInfo(PFactoryInfo*) override{return kNotImplemented;}
 int32 countClasses() override{return 1;}
 tresult getClassInfo(int32,PClassInfo* i) override{strcpy(i->category,kVstAudioEffectClass);return kResultOk;}
 tresult createInstance(FIDString,FIDString id,void** p) override {
    if(memcmp(id,IComponent_iid,16))return kNoInterface;
    *p=static_cast<IComponent*>(this);return kResultOk;
 }
 tresult getControllerClassId(TUID) override{return kNotImplemented;}
 tresult setIoMode(IoMode) override{return kNotImplemented;}
 int32 getBusCount(MediaType t,BusDirection) override{return t==kAudio;}
 tresult getBusInfo(MediaType,BusDirection,int32,BusInfo&) override{return kNotImplemented;}
 tresult getRoutingInfo(RoutingInfo&,RoutingInfo&) override{return kNotImplemented;}
 tresult activateBus(MediaType,BusDirection,int32,TBool) override{return kResultOk;}
 tresult setActive(TBool) override{return kResultOk;}
 tresult setState(IBStream*) override{return kNotImplemented;}
 tresult getState(IBStream*) override{return kNotImplemented;}
 tresult setBusArrangements(SpeakerArrangement*,int32,SpeakerArrangement*,int32) override{return kResultOk;}
 tresult getBusArrangement(BusDirection,int32,SpeakerArrangement& a) override{a=SpeakerArr::kStereo;return kResultOk;}
 tresult canProcessSampleSize(int32 s) override{return s==kSample32?kResultOk:kResultFalse;}
 uint32 getLatencySamples() override{return 0;}
 tresult setupProcessing(ProcessSetup& s) override{return s.sampleRate==48000?kResultOk:kResultFalse;}
 tresult setProcessing(TBool) override{return kResultOk;}
 tresult process(ProcessData& d) override{
   for(int c=0;c<2;c++)for(int i=0;i<d.numSamples;i++)d.outputs[0].channelBuffers32[c][i]=d.inputs[0].channelBuffers32[c][i]*(c?0.25f:0.5f);
   return kResultOk;
 }
 uint32 getTailSamples() override{return 0;}
};
extern "C" IPluginFactory* GetPluginFactory(){static Fixture f;return &f;}

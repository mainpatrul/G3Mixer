// SPDX-License-Identifier: AGPL-3.0-only
#include <juce_audio_processors/juce_audio_processors.h>
#include <thread>
#include <unistd.h>
using namespace juce;

struct Editor : DocumentWindow {
    Editor(AudioProcessor& p): DocumentWindow(p.getName(), Colours::black, closeButton) {
        setUsingNativeTitleBar(true);
        auto* e=p.createEditorIfNeeded();
        if(!e) e=new GenericAudioProcessorEditor(p);
        setContentOwned(e,true);
        centreWithSize(getWidth(), getHeight());
    }
    void closeButtonPressed() override { setVisible(false); }
};
static bool transfer(int fd, void* data, size_t count) {
    auto ptr=static_cast<char*>(data);
    while(count){
        auto n=fd==0?read(fd,ptr,count):write(fd,ptr,count);
        if(n<0 && errno==EINTR) continue;
        if(n<=0) return false;
        count-=n; ptr+=n;
    }
    return true;
}
int main(int argc,char** argv){
    if(argc!=4) return 1;
    int out=dup(1); dup2(2,1);
    ScopedJuceInitialiser_GUI gui;
    VST3PluginFormat fmt;
    OwnedArray<PluginDescription> types;
    fmt.findAllTypesForFile(types,argv[1]);
    String error;
    std::unique_ptr<AudioPluginInstance> fx;
    for(auto* t:types) if(!t->isInstrument && (fx=fmt.createInstanceFromDescription(*t,48000,128,error))) break;
    if(!fx) return 2;
    fx->disableNonMainBuses();
    if(!fx->setChannelLayoutOfBus(true,0,AudioChannelSet::stereo()) ||
       !fx->setChannelLayoutOfBus(false,0,AudioChannelSet::stereo())) return 3;
    File state(argv[2]), request(argv[3]);
    MemoryBlock saved;
    if(state.loadFileAsData(saved) && saved.getSize()) fx->setStateInformation(saved.getData(),(int)saved.getSize());
    fx->prepareToPlay(48000,128);
    uint32 header[]={0x47335633,(uint32)fx->getLatencySamples()};
    if(!transfer(out,header,sizeof header)) return 4;
    std::atomic<bool> done{false};
    std::thread audio([&]{
        AudioBuffer<float> buffer(2,128); MidiBuffer midi;
        float pcm[256];
        while(transfer(0,pcm,sizeof pcm)){
            for(int i=0;i<256;i++) buffer.setSample(i%2,i/2,pcm[i]);
            midi.clear();
            { const ScopedLock l(fx->getCallbackLock()); fx->processBlock(buffer,midi); }
            for(int i=0;i<256;i++){
                auto x=buffer.getSample(i%2,i/2);
                pcm[i]=std::isfinite(x)?x:0;
            }
            if(!transfer(out,pcm,sizeof pcm)) break;
        }
        done=true;
    });
    std::unique_ptr<Editor> editor;
    auto save=[&]{
        MemoryBlock data;
        { const ScopedLock l(fx->getCallbackLock()); fx->getStateInformation(data); }
        if(data.getSize() && data!=saved && state.replaceWithData(data.getData(),data.getSize())) saved=data;
    };
    int ticks=0;
    while(!done){
        MessageManager::getInstance()->runDispatchLoopUntil(40);
        if(request.existsAsFile()){
            request.deleteFile();
            if(!editor) editor=std::make_unique<Editor>(*fx);
            editor->setVisible(true); editor->toFront(true);
        }
        if(++ticks%40==0 && editor) save();
    }
    audio.join(); editor.reset(); save(); fx->releaseResources();
}

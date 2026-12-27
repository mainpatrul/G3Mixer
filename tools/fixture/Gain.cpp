// SPDX-License-Identifier: AGPL-3.0-only
#include <juce_audio_processors/juce_audio_processors.h>
using namespace juce;
struct Gain:AudioProcessor{
 Gain():AudioProcessor(BusesProperties().withInput("In",AudioChannelSet::stereo()).withOutput("Out",AudioChannelSet::stereo())){}
 const String getName()const override{return "Gain";}
 void prepareToPlay(double,int)override{}
 void releaseResources()override{}
 void processBlock(AudioBuffer<float>& b,MidiBuffer&)override{b.applyGain(0.5f);}
 double getTailLengthSeconds()const override{return 0;}
 bool acceptsMidi()const override{return false;}
 bool producesMidi()const override{return false;}
 bool hasEditor()const override{return true;}
 AudioProcessorEditor* createEditor()override{return new GenericAudioProcessorEditor(*this);}
 int getNumPrograms()override{return 1;}
 int getCurrentProgram()override{return 0;}
 void setCurrentProgram(int)override{}
 const String getProgramName(int)override{return "Default";}
 void changeProgramName(int,const String&)override{}
 void getStateInformation(MemoryBlock& b)override{b.append("test",4);}
 void setStateInformation(const void*,int)override{}
};
AudioProcessor* JUCE_CALLTYPE createPluginFilter(){return new Gain;}

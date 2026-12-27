// Runs the actual driver adapter in a normal process; does not load it into coreaudiod.
#include <assert.h>
#include <stdio.h>
#include "../src/router/G3RouterDriver.c"

static AudioObjectPropertyAddress mapAddress = { G3RouteMapProperty, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static OSStatus setMap(CFDictionaryRef map) {
    return G3Set(gAudioServerPlugInDriverRef, kObjectID_Device, getpid(), &mapAddress, 0, NULL, sizeof(map), &map);
}
static void checkGain(UInt32 id, uint32_t lane, float gain) {
    float data[3 * G3_CHANNELS];
    for (size_t i = 0; i < sizeof(data) / sizeof(*data); ++i) data[i] = 0.9;
    data[0] = 0.125; data[1] = -0.25;
    data[G3_CHANNELS] = NAN; data[G3_CHANNELS + 1] = INFINITY;
    data[2 * G3_CHANNELS] = 0.25; data[2 * G3_CHANNELS + 1] = -0.5;
    assert(!G3DoIO(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Output, id, kAudioServerPlugInIOOperationProcessOutput, 3, NULL, data, NULL));
    for (size_t f = 0; f < 3; ++f) for (size_t c = 0; c < G3_CHANNELS; ++c) {
        float expected = 0;
        if (f != 1 && c == lane * 2) expected = f == 0 ? 0.125 : 0.25;
        if (f != 1 && c == lane * 2 + 1) expected = f == 0 ? -0.25 : -0.5;
        assert(data[f * G3_CHANNELS + c] == expected * gain);
    }
}
static void checkClient(UInt32 id,uint32_t lane) { checkGain(id,lane,1); }
int main(void) {
    G3InstallHooks();
    Boolean will = false, inPlace = false;
    assert(!G3WillDo(gAudioServerPlugInDriverRef, kObjectID_Device, 0, kAudioServerPlugInIOOperationProcessOutput, &will, &inPlace));
    assert(will && inPlace);
    AudioServerPlugInClientInfo a = { .mClientID = 0, .mBundleID = CFSTR("com.example.music.helper") };
    AudioServerPlugInClientInfo b = { .mClientID = UINT32_MAX, .mBundleID = CFSTR("com.example.musicplayer") };
    assert(!G3AddClient(gAudioServerPlugInDriverRef, kObjectID_Device, &a));
    assert(!G3AddClient(gAudioServerPlugInDriverRef, kObjectID_Device, &b));
    checkClient(a.mClientID, 0);
    int music = 2, chat = 4, invalid = 6;
    CFNumberRef m = CFNumberCreate(NULL, kCFNumberIntType, &music), c = CFNumberCreate(NULL, kCFNumberIntType, &chat), bad = CFNumberCreate(NULL, kCFNumberIntType, &invalid);
    CFMutableDictionaryRef map = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(map, CFSTR("com.example.music"), m);
    assert(!setMap(map));
    checkClient(a.mClientID, 2); checkClient(b.mClientID, 0); // dot boundary; no overmatching
    for (int attenuation=0; attenuation<=101; ++attenuation) {
        int route = 2 | (attenuation << 8);
        CFNumberRef v = CFNumberCreate(NULL,kCFNumberIntType,&route);
        CFDictionarySetValue(map,CFSTR("com.example.music"),v);
        CFRelease(v);
        assert((setMap(map) == 0) == (attenuation <= 100));
        checkGain(a.mClientID,2,attenuation > 100 ? 0 : (100-attenuation)/100.0f);
        checkClient(b.mClientID,0);
    }
    CFDictionarySetValue(map,CFSTR("com.example.music"),m);
    CFDictionarySetValue(map, CFSTR("com.example.music.helper"), c);
    assert(!setMap(map)); checkClient(a.mClientID, 4); // longest prefix
    CFDictionarySetValue(map, CFSTR("com.example.music.helper"), bad);
    assert(setMap(map)); checkClient(a.mClientID, 4); // invalid transaction is atomic
    CFPropertyListRef readback = NULL; UInt32 used = 0;
    assert(!G3Get(gAudioServerPlugInDriverRef, kObjectID_Device, getpid(), &mapAddress, 0, NULL, sizeof(readback), &used, &readback));
    assert(used == sizeof(readback) && CFDictionaryGetCount(readback) == 2);
    CFRelease(readback);
    assert(!G3RemoveClient(gAudioServerPlugInDriverRef, kObjectID_Device, &a)); checkClient(a.mClientID, 0);
    assert(!G3AddClient(gAudioServerPlugInDriverRef, kObjectID_Device, &a)); checkClient(a.mClientID, 4);
    for (uint32_t lane = 0; lane < G3_LANES; ++lane) {
        int value = lane; CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &value);
        CFDictionarySetValue(map, CFSTR("com.example.music.helper"), n); CFRelease(n);
        assert(!setMap(map)); checkClient(a.mClientID, lane);
    }
    assert(G3Get(gAudioServerPlugInDriverRef, kObjectID_Device, getpid(), &mapAddress, 0, NULL, 0, &used, &readback) == kAudioHardwareBadPropertySizeError);
    for (UInt32 id = 1; id < G3_MAX_CLIENTS - 1; ++id) {
        AudioServerPlugInClientInfo x = { .mClientID = id };
        assert(!G3AddClient(gAudioServerPlugInDriverRef, kObjectID_Device, &x));
    }
    AudioServerPlugInClientInfo overflow = { .mClientID = G3_MAX_CLIENTS + 1 };
    assert(G3AddClient(gAudioServerPlugInDriverRef, kObjectID_Device, &overflow));
    CFRelease(m); CFRelease(c); CFRelease(bad); CFRelease(map);
    puts("PASS: HAL hooks, all six stereo lanes, client lifecycle/capacity, live reassignment, helper bundle matching, malformed map rollback, nonfinite sanitization.");
    puts("No HAL driver installed; no default output or G3 HID changed.");
    return 0;
}

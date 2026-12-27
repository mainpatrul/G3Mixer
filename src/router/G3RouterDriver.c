// SPDX-License-Identifier: GPL-3.0-or-later
// BlackHole remains an unmodified, pinned dependency. This adapter adds per-client routing.
// Prototype: 12-channel HAL transport; stereo application sources only. Not installed automatically.
#include <stdatomic.h>
#include "G3RouterCore.h"
#define BlackHole_Create BlackHole_BaseCreate
#include "BlackHole.c"
#undef BlackHole_Create

enum { G3RouteMapProperty = 'grtm' };
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "IO requires lock-free 64-bit atomics");
typedef struct { _Atomic uint64_t key; char bundle[G3_BUNDLE_SIZE]; } G3Client;
static G3Client g3Clients[G3_MAX_CLIENTS];
static G3RouteTable g3Routes;
static pthread_mutex_t g3ControlLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t g3Once = PTHREAD_ONCE_INIT;

static bool G3Device(AudioObjectID object) { return object == kObjectID_Device; }
static bool G3Property(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    return G3Device(object) && address && address->mScope == kAudioObjectPropertyScopeGlobal &&
        address->mElement == kAudioObjectPropertyElementMain &&
        (address->mSelector == G3RouteMapProperty || address->mSelector == kAudioObjectPropertyCustomPropertyInfoList);
}
static uint64_t G3ClientKey(UInt32 client, uint32_t lane) { return ((uint64_t)lane << 32) | client; }

static OSStatus G3AddClient(AudioServerPlugInDriverRef driver, AudioObjectID device, const AudioServerPlugInClientInfo *info) {
    if (!info) return kAudioHardwareIllegalOperationError;
    OSStatus status = BlackHole_AddDeviceClient(driver, device, info);
    if (status || !G3Device(device)) return status;
    pthread_mutex_lock(&g3ControlLock);
    int empty = -1;
    for (int i = 0; i < G3_MAX_CLIENTS; ++i) {
        uint64_t key = atomic_load_explicit(&g3Clients[i].key, memory_order_acquire);
        if (key != UINT64_MAX && (UInt32)key == info->mClientID) { empty = i; break; }
        if (key == UINT64_MAX && empty < 0) empty = i;
    }
    if (empty < 0) status = kAudioHardwareIllegalOperationError;
    else {
        G3Client *c = &g3Clients[empty];
        c->bundle[0] = 0;
        if (info->mBundleID && !CFStringGetCString(info->mBundleID, c->bundle, sizeof(c->bundle), kCFStringEncodingUTF8)) c->bundle[0] = 0;
        atomic_store_explicit(&c->key, G3ClientKey(info->mClientID, G3LaneForBundle(&g3Routes, c->bundle)), memory_order_release);
    }
    pthread_mutex_unlock(&g3ControlLock);
    return status;
}
static OSStatus G3RemoveClient(AudioServerPlugInDriverRef driver, AudioObjectID device, const AudioServerPlugInClientInfo *info) {
    if (!info) return kAudioHardwareIllegalOperationError;
    OSStatus status = BlackHole_RemoveDeviceClient(driver, device, info);
    if (status || !G3Device(device)) return status;
    pthread_mutex_lock(&g3ControlLock);
    for (int i = 0; i < G3_MAX_CLIENTS; ++i) {
        uint64_t key = atomic_load_explicit(&g3Clients[i].key, memory_order_acquire);
        if (key != UINT64_MAX && (UInt32)key == info->mClientID) atomic_store_explicit(&g3Clients[i].key, UINT64_MAX, memory_order_release);
    }
    pthread_mutex_unlock(&g3ControlLock);
    return noErr;
}
static OSStatus G3WillDo(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation, Boolean *will, Boolean *inPlace) {
    OSStatus status = BlackHole_WillDoIOOperation(driver, device, client, operation, will, inPlace);
    if (!status && G3Device(device) && operation == kAudioServerPlugInIOOperationProcessOutput) {
        if (will) *will = true;
        if (inPlace) *inPlace = true;
    }
    return status;
}
static OSStatus G3DoIO(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream, UInt32 client, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) {
    if (driver == gAudioServerPlugInDriverRef && G3Device(device) && stream == kObjectID_Stream_Output && operation == kAudioServerPlugInIOOperationProcessOutput) {
        if (!main) return kAudioHardwareIllegalOperationError;
        uint32_t lane = 0;
        for (int i = 0; i < G3_MAX_CLIENTS; ++i) {
            uint64_t key = atomic_load_explicit(&g3Clients[i].key, memory_order_acquire);
            if (key != UINT64_MAX && (UInt32)key == client) { lane = key >> 32; break; }
        }
        G3RouteStereo(main, frames, lane);
        return noErr;
    }
    return BlackHole_DoIOOperation(driver, device, stream, client, operation, frames, cycle, main, secondary);
}

static Boolean G3Has(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a) {
    if (d == gAudioServerPlugInDriverRef && G3Property(o, a)) return true;
    return BlackHole_HasProperty(d, o, pid, a);
}
static OSStatus G3Settable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *value) {
    if (d == gAudioServerPlugInDriverRef && G3Property(o, a)) {
        if (!value) return kAudioHardwareIllegalOperationError;
        *value = a->mSelector == G3RouteMapProperty; return noErr;
    }
    return BlackHole_IsPropertySettable(d, o, pid, a, value);
}
static OSStatus G3Size(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *size) {
    if (d == gAudioServerPlugInDriverRef && G3Property(o, a)) {
        if (!size) return kAudioHardwareIllegalOperationError;
        *size = a->mSelector == G3RouteMapProperty ? sizeof(CFPropertyListRef) : sizeof(AudioServerPlugInCustomPropertyInfo);
        return noErr;
    }
    return BlackHole_GetPropertyDataSize(d, o, pid, a, qs, q, size);
}
static OSStatus G3Get(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, UInt32 *used, void *out) {
    if (d == gAudioServerPlugInDriverRef && G3Property(o, a)) {
        UInt32 required = 0; G3Size(d, o, pid, a, qs, q, &required);
        if (!used || !out || size < required) return kAudioHardwareBadPropertySizeError;
        *used = required;
        if (a->mSelector == kAudioObjectPropertyCustomPropertyInfoList) {
            *(AudioServerPlugInCustomPropertyInfo *)out = (AudioServerPlugInCustomPropertyInfo){G3RouteMapProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone};
        } else {
            CFMutableDictionaryRef map = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (!map) return kAudioHardwareUnspecifiedError;
            pthread_mutex_lock(&g3ControlLock);
            for (size_t i = 0; i < g3Routes.count; ++i) {
                CFStringRef key = CFStringCreateWithCString(NULL, g3Routes.entries[i].bundle, kCFStringEncodingUTF8);
                int lane = g3Routes.entries[i].lane;
                CFNumberRef value = CFNumberCreate(NULL, kCFNumberIntType, &lane);
                if (key && value) CFDictionarySetValue(map, key, value);
                if (key) CFRelease(key);
                if (value) CFRelease(value);
            }
            pthread_mutex_unlock(&g3ControlLock);
            *(CFPropertyListRef *)out = map; // Host owns the returned reference.
        }
        return noErr;
    }
    return BlackHole_GetPropertyData(d, o, pid, a, qs, q, size, used, out);
}
static OSStatus G3Set(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    if (d == gAudioServerPlugInDriverRef && G3Property(o, a) && a->mSelector == G3RouteMapProperty) {
        if (!data || size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFTypeRef map = *(CFTypeRef const *)data;
        if (!map || CFGetTypeID(map) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
        CFIndex count = CFDictionaryGetCount(map);
        if (count > G3_MAX_ROUTES) return kAudioHardwareIllegalOperationError;
        const void *keys[G3_MAX_ROUTES], *values[G3_MAX_ROUTES];
        CFDictionaryGetKeysAndValues(map, keys, values);
        G3RouteTable next = { .count = (size_t)count };
        for (CFIndex i = 0; i < count; ++i) {
            if (CFGetTypeID(keys[i]) != CFStringGetTypeID() || CFGetTypeID(values[i]) != CFNumberGetTypeID()) return kAudioHardwareIllegalOperationError;
            int lane = -1;
            if (!CFNumberGetValue(values[i], kCFNumberIntType, &lane) || lane < 0 || (lane & 255) >= G3_LANES || (lane >> 8) > 100 ||
                !CFStringGetCString(keys[i], next.entries[i].bundle, G3_BUNDLE_SIZE, kCFStringEncodingUTF8) || !next.entries[i].bundle[0]) return kAudioHardwareIllegalOperationError;
            next.entries[i].lane = lane;
        }
        pthread_mutex_lock(&g3ControlLock);
        g3Routes = next;
        for (int i = 0; i < G3_MAX_CLIENTS; ++i) {
            uint64_t key = atomic_load_explicit(&g3Clients[i].key, memory_order_acquire);
            if (key != UINT64_MAX) atomic_store_explicit(&g3Clients[i].key, G3ClientKey((UInt32)key, G3LaneForBundle(&g3Routes, g3Clients[i].bundle)), memory_order_release);
        }
        pthread_mutex_unlock(&g3ControlLock);
        if (gPlugIn_Host) gPlugIn_Host->PropertiesChanged(gPlugIn_Host, o, 1, a);
        return noErr;
    }
    return BlackHole_SetPropertyData(d, o, pid, a, qs, q, size, data);
}
static void G3InstallHooks(void) {
    for (int i = 0; i < G3_MAX_CLIENTS; ++i) atomic_init(&g3Clients[i].key, UINT64_MAX);
    gAudioServerPlugInDriverInterface.AddDeviceClient = G3AddClient;
    gAudioServerPlugInDriverInterface.RemoveDeviceClient = G3RemoveClient;
    gAudioServerPlugInDriverInterface.WillDoIOOperation = G3WillDo;
    gAudioServerPlugInDriverInterface.DoIOOperation = G3DoIO;
    gAudioServerPlugInDriverInterface.HasProperty = G3Has;
    gAudioServerPlugInDriverInterface.IsPropertySettable = G3Settable;
    gAudioServerPlugInDriverInterface.GetPropertyDataSize = G3Size;
    gAudioServerPlugInDriverInterface.GetPropertyData = G3Get;
    gAudioServerPlugInDriverInterface.SetPropertyData = G3Set;
}
void *G3Router_Create(CFAllocatorRef allocator, CFUUIDRef type) {
    pthread_once(&g3Once, G3InstallHooks);
    return BlackHole_BaseCreate(allocator, type);
}

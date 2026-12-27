// SPDX-License-Identifier: GPL-3.0-or-later
// Stereo application routing before the HAL mixes clients. No allocation or locks in IO.
#ifndef G3_ROUTER_CORE_H
#define G3_ROUTER_CORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <math.h>

enum { G3_LANES = 6, G3_CHANNELS = 12, G3_MAX_ROUTES = 64, G3_MAX_CLIENTS = 128, G3_BUNDLE_SIZE = 256 };
// Channel pairs: System, Game, Music, Browser, Chat, Virtual. Unassigned clients -> System.
typedef struct { char bundle[G3_BUNDLE_SIZE]; uint32_t lane; } G3RouteEntry;
typedef struct { size_t count; G3RouteEntry entries[G3_MAX_ROUTES]; } G3RouteTable;

static inline uint32_t G3LaneForBundle(const G3RouteTable *table, const char *bundle) {
    size_t best = 0;
    uint32_t lane = 0;
    for (size_t i = 0; i < table->count; ++i) {
        const G3RouteEntry *entry = &table->entries[i];
        size_t n = strlen(entry->bundle);
        // Prefix must end at a bundle component boundary; com.foo != com.foobar.
        if (n > best && !strncmp(entry->bundle, bundle, n) && (bundle[n] == 0 || bundle[n] == '.')) {
            best = n; lane = entry->lane;
        }
    }
    return lane;
}

static inline void G3RouteStereo(float *pcm, size_t frames, uint32_t lane) {
    // Packed with the route in the atomic client key. No lookups on the audio thread.
    uint32_t attenuation = lane >> 8;
    lane &= 255;
    if (lane >= G3_LANES || attenuation > 100) return;
    float gain = (100 - attenuation) / 100.0f;
    for (size_t f = 0; f < frames; ++f) {
        float *p = pcm + f * G3_CHANNELS;
        float left = isfinite(p[0]) ? p[0] : 0;
        float right = isfinite(p[1]) ? p[1] : 0;
        for (size_t c = 0; c < G3_CHANNELS; ++c) p[c] = 0;
        p[lane * 2] = left * gain; p[lane * 2 + 1] = right * gain;
    }
}
#endif

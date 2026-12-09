// Core Audio IOProc for the private aggregate device "tap + speaker".
// Input: the aggregate's input buffers; the tap's starts at tapFirstBuffer (the speaker's own inputs, if any,
// come first and are switched off through kAudioDevicePropertyIOProcStreamUsage, so they arrive as NULL).
// Output: the speaker's buffers; left/right go to its first two channels, everything else is zeroed.
#include "tb_dsp.h"

#include <mach/mach_time.h>
#if defined(__x86_64__)
#include <xmmintrin.h>
#endif
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define HOST_CHUNK 1024

struct tb_host {
    tb_engine *engine;
    int tapFirst;
    int generatorOnly;
    _Atomic int listenOnly;
    _Atomic int testInput;
    float inL[HOST_CHUNK], inR[HOST_CHUNK], outL[HOST_CHUNK], outR[HOST_CHUNK];
    uint32_t rng;
    float pink[3];
    double phase;
    double secPerTick;
    _Atomic uint64_t callbacks, frames, signalFrames, lastSignalCallback;
    _Atomic float load, maxLoad;
    _Atomic int inputBuffers, outputBuffers, lastFrames;
};

tb_host *tb_host_create(tb_engine *engine, int tapFirstBuffer, int generatorOnly) {
    tb_host *h = calloc(1, sizeof(tb_host));
    if (!h) return NULL;
    h->engine = engine;
    h->tapFirst = tapFirstBuffer < 0 ? 0 : tapFirstBuffer;
    h->generatorOnly = generatorOnly;
    h->rng = 0x12345678u;
    atomic_store(&h->listenOnly, 1);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    h->secPerTick = (double)tb.numer / (double)tb.denom * 1e-9;
    return h;
}

void tb_host_destroy(tb_host *h) { free(h); }
void tb_host_set_listen_only(tb_host *h, int v) { if (h) atomic_store(&h->listenOnly, v ? 1 : 0); }
void tb_host_set_test_input(tb_host *h, int mode) { if (h) atomic_store(&h->testInput, mode); }

void tb_host_get_stats(tb_host *h, tb_host_stats *s) {
    if (!h || !s) return;
    s->callbacks = atomic_load(&h->callbacks);
    s->frames = atomic_load(&h->frames);
    s->signalFrames = atomic_load(&h->signalFrames);
    s->lastSignalCallback = atomic_load(&h->lastSignalCallback);
    s->load = atomic_load(&h->load);
    s->maxLoad = atomic_load(&h->maxLoad);
    s->inputBuffers = atomic_load(&h->inputBuffers);
    s->outputBuffers = atomic_load(&h->outputBuffers);
    s->lastFrames = atomic_load(&h->lastFrames);
}

/// Reads channel `ch` (counting across buffers starting at `first`) into dst; returns 0 if it does not exist.
static int read_channel(const AudioBufferList *list, int first, int ch, int offset, int n, float *dst) {
    if (!list) return 0;
    int base = 0;
    for (UInt32 b = (UInt32)first; b < list->mNumberBuffers; b++) {
        const AudioBuffer *buf = &list->mBuffers[b];
        int nch = (int)buf->mNumberChannels;
        if (nch < 1) continue;
        if (ch < base + nch) {
            if (!buf->mData) return 0;
            int frames = (int)(buf->mDataByteSize / (sizeof(float) * (UInt32)nch));
            const float *p = (const float *)buf->mData;
            int j = ch - base;
            for (int i = 0; i < n; i++) {
                int f = offset + i;
                dst[i] = f < frames ? p[f * nch + j] : 0.f;
            }
            return 1;
        }
        base += nch;
    }
    return 0;
}

static void write_output(AudioBufferList *list, int offset, int n, const float *l, const float *r) {
    int base = 0;
    int total = 0;   // channels of the whole device, so a mono speaker gets the sum
    for (UInt32 k = 0; k < list->mNumberBuffers; k++) total += (int)list->mBuffers[k].mNumberChannels;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        AudioBuffer *buf = &list->mBuffers[b];
        int nch = (int)buf->mNumberChannels;
        if (nch < 1 || !buf->mData) { base += nch > 0 ? nch : 0; continue; }
        int frames = (int)(buf->mDataByteSize / (sizeof(float) * (UInt32)nch));
        float *p = (float *)buf->mData;
        for (int j = 0; j < nch; j++) {
            int ch = base + j;
            for (int i = 0; i < n; i++) {
                int f = offset + i;
                if (f >= frames) break;
                float v;
                if (total == 1) v = 0.5f * (l[i] + r[i]);
                else if (ch == 0) v = l[i];
                else if (ch == 1) v = r[i];
                else v = 0.f;
                p[f * nch + j] = v;
            }
        }
        base += nch;
    }
}

static int output_frames(const AudioBufferList *list) {
    if (!list) return 0;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        const AudioBuffer *buf = &list->mBuffers[b];
        if (buf->mNumberChannels > 0 && buf->mData)
            return (int)(buf->mDataByteSize / (sizeof(float) * buf->mNumberChannels));
    }
    return 0;
}

static void test_signal(tb_host *h, float *l, float *r, int n) {
    double fs = tb_engine_sample_rate(h->engine);
    for (int i = 0; i < n; i++) {
        h->rng = h->rng * 1664525u + 1013904223u;
        float white = ((float)(h->rng >> 8) / 8388608.f) - 1.f;
        h->pink[0] = 0.99765f * h->pink[0] + white * 0.0990460f;
        h->pink[1] = 0.96300f * h->pink[1] + white * 0.2965164f;
        h->pink[2] = 0.57000f * h->pink[2] + white * 1.0526913f;
        float pink = (h->pink[0] + h->pink[1] + h->pink[2] + white * 0.1848f) * 0.05f;
        h->phase += 2.0 * 3.14159265358979323846 * 60.0 / fs;
        if (h->phase > 6.283185307179586) h->phase -= 6.283185307179586;
        float s = (float)sin(h->phase) * 0.1f;
        l[i] = pink + s;
        r[i] = 0.7f * pink + s;
    }
}

OSStatus tb_host_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now, const AudioBufferList *_Nonnull input,
                        const AudioTimeStamp *_Nonnull inputTime, AudioBufferList *_Nonnull output,
                        const AudioTimeStamp *_Nonnull outputTime, void *_Nullable client) {
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    tb_host *h = (tb_host *)client;
    if (!h || !h->engine || !output) return noErr;
#if defined(__x86_64__)
    _mm_setcsr(_mm_getcsr() | 0x8040);       // flush-to-zero and denormals-are-zero: decaying tails stay cheap on Intel
#endif
    uint64_t t0 = mach_absolute_time();
    uint64_t cb = atomic_fetch_add_explicit(&h->callbacks, 1, memory_order_relaxed) + 1;
    int frames = output_frames(output);
    atomic_store_explicit(&h->inputBuffers, input ? (int)input->mNumberBuffers : -1, memory_order_relaxed);
    atomic_store_explicit(&h->outputBuffers, (int)output->mNumberBuffers, memory_order_relaxed);
    atomic_store_explicit(&h->lastFrames, frames, memory_order_relaxed);
    if (frames <= 0) return noErr;

    const int listen = atomic_load_explicit(&h->listenOnly, memory_order_relaxed);
    const int test = atomic_load_explicit(&h->testInput, memory_order_relaxed);
    uint64_t signal = 0;
    for (int off = 0; off < frames; off += HOST_CHUNK) {
        int n = frames - off < HOST_CHUNK ? frames - off : HOST_CHUNK;
        if (test) {
            test_signal(h, h->inL, h->inR, n);
        } else if (h->generatorOnly) {
            memset(h->inL, 0, sizeof(float) * (size_t)n);
            memset(h->inR, 0, sizeof(float) * (size_t)n);
        } else {
            if (!read_channel(input, h->tapFirst, 0, off, n, h->inL)) memset(h->inL, 0, sizeof(float) * (size_t)n);
            if (!read_channel(input, h->tapFirst, 1, off, n, h->inR)) memcpy(h->inR, h->inL, sizeof(float) * (size_t)n);
        }
        float pk = 0.f;
        for (int i = 0; i < n; i++) {
            float a = fabsf(h->inL[i]) > fabsf(h->inR[i]) ? fabsf(h->inL[i]) : fabsf(h->inR[i]);
            if (a > pk) pk = a;
        }
        if (pk > 1e-6f) signal += (uint64_t)n;
        tb_process_ex(h->engine, h->inL, h->inR, h->outL, h->outR, n, listen);
        write_output(output, off, n, h->outL, h->outR);
    }
    atomic_fetch_add_explicit(&h->frames, (uint64_t)frames, memory_order_relaxed);
    if (signal) {
        atomic_fetch_add_explicit(&h->signalFrames, signal, memory_order_relaxed);
        atomic_store_explicit(&h->lastSignalCallback, cb, memory_order_relaxed);
    }
    double spent = (double)(mach_absolute_time() - t0) * h->secPerTick;
    double budget = (double)frames / tb_engine_sample_rate(h->engine);
    float load = (float)(spent / budget);
    float old = atomic_load_explicit(&h->load, memory_order_relaxed);
    atomic_store_explicit(&h->load, old + (load - old) * 0.05f, memory_order_relaxed);
    if (load > atomic_load_explicit(&h->maxLoad, memory_order_relaxed))
        atomic_store_explicit(&h->maxLoad, load, memory_order_relaxed);
    return noErr;
}

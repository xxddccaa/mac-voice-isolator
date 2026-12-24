#include "CAudioIO.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif

// ---------------------------------------------------------------------------
// Ring buffer

struct vi_ring {
    float *data;
    size_t capacity; // power of two
    size_t mask;
    _Atomic size_t write_pos; // total samples ever written
    _Atomic size_t read_pos;  // total samples ever read
};

static size_t next_pow2(size_t v)
{
    size_t p = 1;
    while (p < v) {
        p <<= 1;
    }
    return p;
}

vi_ring *vi_ring_create(size_t min_capacity)
{
    vi_ring *r = calloc(1, sizeof(vi_ring));
    if (!r) {
        return NULL;
    }
    r->capacity = next_pow2(min_capacity < 2 ? 2 : min_capacity);
    r->mask = r->capacity - 1;
    r->data = calloc(r->capacity, sizeof(float));
    if (!r->data) {
        free(r);
        return NULL;
    }
    atomic_init(&r->write_pos, 0);
    atomic_init(&r->read_pos, 0);
    return r;
}

void vi_ring_destroy(vi_ring *r)
{
    if (r) {
        free(r->data);
        free(r);
    }
}

size_t vi_ring_capacity(const vi_ring *r)
{
    return r->capacity;
}

size_t vi_ring_available(const vi_ring *r)
{
    size_t w = atomic_load_explicit(&((vi_ring *)r)->write_pos, memory_order_acquire);
    size_t rd = atomic_load_explicit(&((vi_ring *)r)->read_pos, memory_order_acquire);
    return w - rd;
}

size_t vi_ring_write(vi_ring *r, const float *src, size_t n)
{
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_relaxed);
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    size_t space = r->capacity - (w - rd);
    if (n > space) {
        n = space;
    }
    size_t start = w & r->mask;
    size_t first = r->capacity - start;
    if (first > n) {
        first = n;
    }
    memcpy(r->data + start, src, first * sizeof(float));
    if (n > first) {
        memcpy(r->data, src + first, (n - first) * sizeof(float));
    }
    atomic_store_explicit(&r->write_pos, w + n, memory_order_release);
    return n;
}

size_t vi_ring_read(vi_ring *r, float *dst, size_t n)
{
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    size_t avail = w - rd;
    if (n > avail) {
        n = avail;
    }
    size_t start = rd & r->mask;
    size_t first = r->capacity - start;
    if (first > n) {
        first = n;
    }
    memcpy(dst, r->data + start, first * sizeof(float));
    if (n > first) {
        memcpy(dst + first, r->data, (n - first) * sizeof(float));
    }
    atomic_store_explicit(&r->read_pos, rd + n, memory_order_release);
    return n;
}

size_t vi_ring_discard(vi_ring *r, size_t n)
{
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    size_t avail = w - rd;
    if (n > avail) {
        n = avail;
    }
    atomic_store_explicit(&r->read_pos, rd + n, memory_order_release);
    return n;
}

void vi_ring_clear(vi_ring *r)
{
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    atomic_store_explicit(&r->read_pos, w, memory_order_release);
}

// ---------------------------------------------------------------------------
// Shared IO state

vi_io *vi_io_create(size_t in_capacity, size_t out_capacity, uint32_t max_frames_per_callback)
{
    vi_io *io = calloc(1, sizeof(vi_io));
    if (!io) {
        return NULL;
    }
    io->in_ring = vi_ring_create(in_capacity);
    io->out_ring = vi_ring_create(out_capacity);
    io->scratch_frames = max_frames_per_callback;
    io->scratch = calloc(max_frames_per_callback, sizeof(float));
    if (!io->in_ring || !io->out_ring || !io->scratch) {
        vi_io_destroy(io);
        return NULL;
    }
#ifdef __APPLE__
    io->wakeup = (void *)dispatch_semaphore_create(0);
#endif
    io->prime_samples = 48000 / 20;  // 50 ms
    io->max_samples = 48000 / 5;     // 200 ms
    io->target_samples = 48000 / 10; // 100 ms
    return io;
}

void vi_io_destroy(vi_io *io)
{
    if (!io) {
        return;
    }
    vi_ring_destroy(io->in_ring);
    vi_ring_destroy(io->out_ring);
    free(io->scratch);
#ifdef __APPLE__
    if (io->wakeup) {
        dispatch_release((dispatch_semaphore_t)io->wakeup);
    }
#endif
    free(io);
}

bool vi_io_wait(vi_io *io, uint32_t timeout_ms)
{
    if (vi_ring_available(io->in_ring) > 0) {
        return true;
    }
#ifdef __APPLE__
    if (io->wakeup) {
        // Store-load barrier paired with vi_input_render prevents missed wakeups
        // while avoiding semaphore signals when the reader is already active.
        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeout_ms * 1000000LL);
        for (int attempt = 0; attempt < 2; attempt++) {
            __atomic_store_n(&io->input_waiting, 1, __ATOMIC_RELAXED);
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            if (vi_ring_available(io->in_ring) > 0) {
                if (__atomic_exchange_n(&io->input_waiting, 0, __ATOMIC_ACQ_REL) == 0) {
                    // Producer claimed the wakeup; drain if already posted.
                    dispatch_semaphore_wait((dispatch_semaphore_t)io->wakeup, DISPATCH_TIME_NOW);
                }
                return true;
            }
            bool woke = dispatch_semaphore_wait((dispatch_semaphore_t)io->wakeup, deadline) == 0;
            __atomic_store_n(&io->input_waiting, 0, __ATOMIC_RELAXED);
            if (vi_ring_available(io->in_ring) > 0) {
                return true;
            }
            if (!woke) {
                return false;
            }
            // Consumed a leftover token with no samples yet: wait until the original deadline.
        }
        return vi_ring_available(io->in_ring) > 0;
    }
#endif
    (void)io;
    (void)timeout_ms;
    return false;
}

void vi_io_reset(vi_io *io)
{
    vi_ring_clear(io->in_ring);
    vi_ring_clear(io->out_ring);
    __atomic_store_n(&io->input_waiting, 0, __ATOMIC_RELAXED);
#ifdef __APPLE__
    if (io->wakeup) {
        while (dispatch_semaphore_wait((dispatch_semaphore_t)io->wakeup, DISPATCH_TIME_NOW) == 0) {
        }
    }
#endif
    uint32_t zero = 0;
    __atomic_store_n((uint32_t *)&io->input_peak, zero, __ATOMIC_RELAXED);
    __atomic_store_n((uint32_t *)&io->output_peak, zero, __ATOMIC_RELAXED);
    __atomic_store_n(&io->underruns, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&io->overflows, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&io->discards, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&io->input_frames, 0, __ATOMIC_RELAXED);
    io->primed = false;
}

void vi_io_reset_output(vi_io *io)
{
    vi_ring_clear(io->out_ring);
    io->primed = false;
    uint32_t zero = 0;
    __atomic_store_n((uint32_t *)&io->output_peak, zero, __ATOMIC_RELAXED);
}

void vi_io_set_pacing(vi_io *io, uint32_t prime_samples, uint32_t target_samples, uint32_t max_samples)
{
    const uint32_t prev_max = __atomic_load_n(&io->max_samples, __ATOMIC_RELAXED);
    if (max_samples >= prev_max) {
        __atomic_store_n(&io->max_samples, max_samples, __ATOMIC_RELEASE);
        __atomic_store_n(&io->target_samples, target_samples, __ATOMIC_RELEASE);
        __atomic_store_n(&io->prime_samples, prime_samples, __ATOMIC_RELEASE);
    } else {
        __atomic_store_n(&io->prime_samples, prime_samples, __ATOMIC_RELEASE);
        __atomic_store_n(&io->target_samples, target_samples, __ATOMIC_RELEASE);
        __atomic_store_n(&io->max_samples, max_samples, __ATOMIC_RELEASE);
    }
}

vi_io_counters vi_io_get_counters(const vi_io *io)
{
    vi_io_counters c;
    c.underruns = __atomic_load_n(&io->underruns, __ATOMIC_RELAXED);
    c.overflows = __atomic_load_n(&io->overflows, __ATOMIC_RELAXED);
    c.discards = __atomic_load_n(&io->discards, __ATOMIC_RELAXED);
    c.input_frames = __atomic_load_n(&io->input_frames, __ATOMIC_RELAXED);
    return c;
}

static float take_peak(float *p)
{
    uint32_t zero = 0;
    uint32_t bits = __atomic_exchange_n((uint32_t *)p, zero, __ATOMIC_RELAXED);
    float v;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static void raise_peak(float *p, float v)
{
    float cur;
    uint32_t bits = __atomic_load_n((uint32_t *)p, __ATOMIC_RELAXED);
    memcpy(&cur, &bits, sizeof(cur));
    if (v > cur) {
        memcpy(&bits, &v, sizeof(v));
        __atomic_store_n((uint32_t *)p, bits, __ATOMIC_RELAXED);
    }
}

float vi_io_take_input_peak(vi_io *io)
{
    return take_peak(&io->input_peak);
}

float vi_io_take_output_peak(vi_io *io)
{
    return take_peak(&io->output_peak);
}

static float block_peak(const float *x, size_t n)
{
    float m = 0;
    for (size_t i = 0; i < n; i++) {
        float a = fabsf(x[i]);
        if (a > m) {
            m = a;
        }
    }
    return m;
}

size_t vi_io_pull_output(vi_io *io, float *dst, size_t frames)
{
    size_t avail = vi_ring_available(io->out_ring);
    // Swift changes the pacing while this runs: read each field atomically once,
    // so the check and the arithmetic below use consistent values.
    const size_t prime = __atomic_load_n(&io->prime_samples, __ATOMIC_ACQUIRE);
    const size_t target = __atomic_load_n(&io->target_samples, __ATOMIC_ACQUIRE);
    const size_t max_samples = __atomic_load_n(&io->max_samples, __ATOMIC_ACQUIRE);

    // Keep latency bounded when the mic clock runs a bit faster than ours.
    if (avail > max_samples && avail > target) {
        vi_ring_discard(io->out_ring, avail - target);
        avail = target;
        __atomic_add_fetch(&io->discards, 1, __ATOMIC_RELAXED);
    }

    if (!io->primed && avail >= prime) {
        io->primed = true;
    }

    size_t got = 0;
    if (io->primed) {
        got = vi_ring_read(io->out_ring, dst, frames);
        if (got < frames) {
            // Ran dry: play silence and wait for a fresh cushion.
            io->primed = false;
            __atomic_add_fetch(&io->underruns, 1, __ATOMIC_RELAXED);
        }
    }
    if (got < frames) {
        memset(dst + got, 0, (frames - got) * sizeof(float));
    }

    raise_peak(&io->output_peak, block_peak(dst, frames));
    return got;
}

#ifdef __APPLE__

static OSStatus vi_input_render(void *inRefCon,
                         AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp,
                         UInt32 inBusNumber,
                         UInt32 inNumberFrames,
                         AudioBufferList *ioData)
{
    vi_io *io = (vi_io *)inRefCon;
    if (!io || !io->input_unit || inNumberFrames > io->scratch_frames) {
        return noErr;
    }

    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 1;
    abl.mBuffers[0].mDataByteSize = inNumberFrames * sizeof(float);
    abl.mBuffers[0].mData = io->scratch;

    OSStatus err = AudioUnitRender((AudioUnit)io->input_unit, ioActionFlags, inTimeStamp,
                                   inBusNumber, inNumberFrames, &abl);
    if (err != noErr) {
        return err;
    }

    raise_peak(&io->input_peak, block_peak(io->scratch, inNumberFrames));
    __atomic_add_fetch(&io->input_frames, inNumberFrames, __ATOMIC_RELAXED);

    size_t written = vi_ring_write(io->in_ring, io->scratch, inNumberFrames);
    if (written < inNumberFrames) {
        __atomic_add_fetch(&io->overflows, 1, __ATOMIC_RELAXED);
    }

    if (io->wakeup) {
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        if (__atomic_load_n(&io->input_waiting, __ATOMIC_RELAXED) != 0 &&
            __atomic_exchange_n(&io->input_waiting, 0, __ATOMIC_ACQ_REL) != 0) {
            dispatch_semaphore_signal((dispatch_semaphore_t)io->wakeup);
        }
    }
    return noErr;
}

static OSStatus vi_output_render(void *inRefCon,
                          AudioUnitRenderActionFlags *ioActionFlags,
                          const AudioTimeStamp *inTimeStamp,
                          UInt32 inBusNumber,
                          UInt32 inNumberFrames,
                          AudioBufferList *ioData)
{
    vi_io *io = (vi_io *)inRefCon;
    if (!ioData || ioData->mNumberBuffers == 0) {
        return noErr;
    }

    float *first = (float *)ioData->mBuffers[0].mData;
    vi_io_pull_output(io, first, inNumberFrames);

    for (UInt32 b = 1; b < ioData->mNumberBuffers; b++) {
        memcpy(ioData->mBuffers[b].mData, first, inNumberFrames * sizeof(float));
    }
    return noErr;
}

OSStatus vi_attach_input(vi_io *io, AudioUnit unit)
{
    io->input_unit = (void *)unit;
    AURenderCallbackStruct cb = {.inputProc = vi_input_render, .inputProcRefCon = io};
    return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
                                kAudioUnitScope_Global, 0, &cb, sizeof(cb));
}

OSStatus vi_attach_output(vi_io *io, AudioUnit unit)
{
    AURenderCallbackStruct cb = {.inputProc = vi_output_render, .inputProcRefCon = io};
    return AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                kAudioUnitScope_Input, 0, &cb, sizeof(cb));
}

#endif

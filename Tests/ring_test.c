// Unit test for the lock-free ring and atomic vi_io helpers (runs on any platform):
// cc -std=c11 -I App/Sources/CAudioIO/include Tests/ring_test.c App/Sources/CAudioIO/CAudioIO.c -lm -lpthread (on macOS add: -framework AudioToolbox)
#include "CAudioIO.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>

#define N 2000000
static vi_ring *R;

static void *producer(void *a)
{
    float buf[97];
    size_t v = 0;
    while (v < N) {
        size_t k = 0;
        for (; k < 97 && v + k < N; k++) {
            buf[k] = (float)((v + k) % 100000);
        }
        size_t w = 0;
        while (w < k) {
            w += vi_ring_write(R, buf + w, k - w);
        }
        v += k;
    }
    return a;
}

int main(void)
{
    vi_ring *r = vi_ring_create(5);
    assert(vi_ring_capacity(r) == 8);
    float a[10] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10}, b[10];
    assert(vi_ring_write(r, a, 10) == 8);
    assert(vi_ring_available(r) == 8);
    assert(vi_ring_read(r, b, 3) == 3 && b[0] == 1 && b[2] == 3);
    assert(vi_ring_write(r, a, 3) == 3);
    assert(vi_ring_discard(r, 2) == 2);
    assert(vi_ring_read(r, b, 10) == 6 && b[0] == 6 && b[2] == 8 && b[3] == 1 && b[5] == 3);
    vi_ring_destroy(r);

    R = vi_ring_create(1024);
    pthread_t t;
    pthread_create(&t, 0, producer, 0);
    size_t v = 0;
    float buf[61];
    while (v < N) {
        size_t k = vi_ring_read(R, buf, 61);
        for (size_t i = 0; i < k; i++) {
            assert(buf[i] == (float)((v + i) % 100000));
        }
        v += k;
    }
    pthread_join(t, 0);
    vi_ring_destroy(R);

    // Verify atomic pacing, counters, reset_output and non-blocking wait on available input.
    vi_io *io = vi_io_create(1024, 1024, 256);
    assert(io != NULL);
    vi_io_set_pacing(io, 16, 32, 64);
    assert(io->prime_samples == 16 && io->target_samples == 32 && io->max_samples == 64);
    vi_io_set_pacing(io, 8, 16, 32);
    assert(io->prime_samples == 8 && io->target_samples == 16 && io->max_samples == 32);

    float out[16];
    float block[48];
    for (int i = 0; i < 48; i++) block[i] = 0.5f;
    assert(vi_ring_write(io->out_ring, block, 48) == 48);
    // Avail (48) > max (32): trimmed down to target (16), discards incremented.
    assert(vi_io_pull_output(io, out, 16) == 16);
    assert(out[0] == 0.5f);
    vi_io_counters c = vi_io_get_counters(io);
    assert(c.discards == 1 && c.underruns == 0);
    // Next pull runs dry -> underrun incremented.
    assert(vi_io_pull_output(io, out, 16) == 0);
    c = vi_io_get_counters(io);
    assert(c.underruns == 1);

    // Output reset clears ring, primed flag and output peak.
    assert(vi_ring_write(io->out_ring, block, 16) == 16);
    vi_io_reset_output(io);
    assert(vi_ring_available(io->out_ring) == 0 && !io->primed && vi_io_take_output_peak(io) == 0.0f);

    // Wait returns immediately when input samples are already buffered,
    // and returns false when empty (even after a stale semaphore signal).
    assert(vi_ring_write(io->in_ring, block, 8) == 8);
    assert(vi_io_wait(io, 50) == true);
    vi_ring_clear(io->in_ring);
    assert(vi_io_wait(io, 5) == false);
    vi_io_reset(io);
    c = vi_io_get_counters(io);
    assert(c.underruns == 0 && c.discards == 0 && c.overflows == 0 && c.input_frames == 0);
    vi_io_destroy(io);

    printf("ring ok\n");
    return 0;
}

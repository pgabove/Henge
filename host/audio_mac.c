/* The guest's sound on the host (Mac or iOS): the default output device through an AudioUnit
   whose render callback pulls PCM straight from the virtio-snd ring. The unit
   is set to the stream's own format, and CoreAudio converts to the device.

   The device asks for a start or a stop on a guest CPU, holding the device lock. Making,
   starting and stopping a unit waits on the audio server, which can take long (a busy audio
   session) or, with the server wedged, never return: every other CPU then waited behind that
   lock, or for this CPU's TLBI acknowledgements, and the whole Mac stopped. So the unit is
   made, started and stopped on a queue of its own, in order, and nothing else waits for it:

   - A start the server has not finished within three seconds, or that fails, tells the device
     (hv_virtio_snd_host_failed) to drain the ring by the clock and try again later, so the
     guest's sound never stalls on the host's. A start that finishes after the device gave up
     stops its unit again, so the ring never has two readers.
   - The render callback reads the device through `live`, which detach clears and then waits
     only for a callback already running (microseconds), so a detach (a pause, a save, the end)
     never waits on the server either, and no callback touches a device detached since.

   The input (microphone) backend is iDream's own and stays on the CPU thread: it only hands the
   request to the Swift capture side (Sharing.swift), which does not wait on the audio server. */
#include "audio_mac.h"

#include <AudioToolbox/AudioToolbox.h>
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>

/* The Mac's default output device, or the iOS app's own output (the app sets its audio session to playback). */
#if TARGET_OS_IPHONE
#define HV_OUTPUT_UNIT kAudioUnitSubType_RemoteIO
#else
#define HV_OUTPUT_UNIT kAudioUnitSubType_DefaultOutput
#endif
#include <stdio.h>
#include <string.h>

#define START_PATIENCE_NS (3000ull * 1000 * 1000)

/* The audio queue's. */
static AudioComponentInstance unit;
static int unit_running;
static unsigned cur_channels, cur_format, cur_rate;
static unsigned reports;

static _Atomic(HvVirtioSnd *) live;  /* the device the render callback may pull from (0: detached) */
static _Atomic int in_render;        /* render callbacks running now */
static _Atomic uint64_t starts_asked, starts_done;
static _Atomic int gave_up;          /* the device drains by the clock until the next start */
static _Atomic int unit_made;        /* a unit exists (the queue's `unit`), for detach to know there is work */

/* What went wrong, by its OSStatus (often four characters), for the first few failures. */
static void report(const char *what, OSStatus st) {
    if (reports >= 12) return;
    reports++;
    uint32_t u = (uint32_t)st;
    char cc[5] = {(char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0};
    int printable = 1;
    for (int i = 0; i < 4; i++) printable &= cc[i] >= 32 && cc[i] < 127;
    if (printable) fprintf(stderr, "hengevm: sound: %s failed: '%s' (%d)\n", what, cc, (int)st);
    else fprintf(stderr, "hengevm: sound: %s failed: %d\n", what, (int)st);
}

static OSStatus render(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                       UInt32 frames, AudioBufferList *io) {
    (void)ref, (void)flags, (void)ts, (void)bus, (void)frames;
    atomic_fetch_add(&in_render, 1);
    HvVirtioSnd *d = atomic_load(&live);
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        if (d) hv_virtio_snd_pull(d, io->mBuffers[i].mData, io->mBuffers[i].mDataByteSize);
        else memset(io->mBuffers[i].mData, 0, io->mBuffers[i].mDataByteSize);
    }
    atomic_fetch_sub(&in_render, 1);
    return noErr;
}

static dispatch_queue_t audio_queue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t q;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t a = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("henge.audio", a);
    });
    return q;
}

/* On the audio queue. */
static void teardown(void) {
    if (unit) {
        AudioOutputUnitStop(unit);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = NULL;
    }
    atomic_store(&unit_made, 0);
    unit_running = 0;
    cur_channels = cur_format = cur_rate = 0;
}

/* On the audio queue. */
static int start_now(unsigned channels, unsigned format, unsigned rate_hz) {
    if (unit && (channels != cur_channels || format != cur_format || rate_hz != cur_rate)) teardown();
    if (!unit) {
        AudioComponentDescription desc = {kAudioUnitType_Output, HV_OUTPUT_UNIT,
                                          kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent comp = AudioComponentFindNext(NULL, &desc);
        OSStatus made = comp ? AudioComponentInstanceNew(comp, &unit) : -1;
        if (made != noErr) {
            unit = NULL;
            report("no output unit", made);
            return -1;
        }
        atomic_store(&unit_made, 1);
        unsigned bytes = format == HV_VSND_FMT_S16 ? 2 : 4;
        AudioStreamBasicDescription f = {0};
        f.mSampleRate = rate_hz;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = (format == HV_VSND_FMT_FLOAT ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) |
                         kAudioFormatFlagIsPacked;
        f.mBytesPerPacket = f.mBytesPerFrame = bytes * channels;
        f.mFramesPerPacket = 1;
        f.mChannelsPerFrame = channels;
        f.mBitsPerChannel = bytes * 8;
        AURenderCallbackStruct cb = {render, NULL};
        OSStatus st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
        if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
        if (st == noErr) st = AudioUnitInitialize(unit);
        if (st != noErr) {
            fprintf(stderr, "hengevm: sound: the output device refused %u ch, format %u, %u Hz\n", channels, format, rate_hz);
            report("initialize", st);
            AudioComponentInstanceDispose(unit);
            unit = NULL;
            atomic_store(&unit_made, 0);
            return -1;
        }
        cur_channels = channels, cur_format = format, cur_rate = rate_hz;
    }
    if (!unit_running) {
        OSStatus st = AudioOutputUnitStart(unit);
        if (st == noErr) unit_running = 1;
        else report("start", st); /* iOS: '!pla' during a call, or with the app's audio session inactive */
    }
    return unit_running ? 0 : -1;
}

/* The device: drain the ring by the clock, and try the host's player again later. */
static void fail_to_clock(HvVirtioSnd *d) {
    atomic_store(&gave_up, 1);
    hv_virtio_snd_host_failed(d);
}

/* On a guest CPU: queued, so it never waits on the audio server. Returns 0 (accepted); a real failure
   comes back through fail_to_clock. */
static int start(void *opaque, unsigned channels, unsigned format, unsigned rate_hz) {
    HvVirtioSnd *d = opaque;
    atomic_store(&gave_up, 0);
    uint64_t n = atomic_fetch_add(&starts_asked, 1) + 1;
    dispatch_async(audio_queue(), ^{
        int r = atomic_load(&gave_up) ? -1 : start_now(channels, format, rate_hz);
        if (r == 0 && atomic_load(&gave_up)) { /* too late: the clock drains it now */
            if (unit) AudioOutputUnitStop(unit);
            unit_running = 0;
            r = -1;
        }
        atomic_store(&starts_done, n);
        if (r != 0) fail_to_clock(d);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)START_PATIENCE_NS), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (atomic_load(&starts_done) < n) {
            fprintf(stderr, "hengevm: sound: the host's audio did not start within three seconds; the guest's sound plays by the clock\n");
            fail_to_clock(d);
        }
    });
    return 0;
}

static void stop(void *opaque) {
    (void)opaque;
    dispatch_async(audio_queue(), ^{
        if (unit && unit_running) AudioOutputUnitStop(unit);
        unit_running = 0;
    });
}

/* Throw the output unit away, keeping the device attached, so the next start builds a new one for whatever
   output is current (after an interruption or a media services reset). The input/mic side is not touched. */
static void reset_unit(void *opaque) {
    (void)opaque;
    atomic_store(&gave_up, 1); /* a start still in flight stops itself rather than read the torn-down unit */
    dispatch_async(audio_queue(), ^{ teardown(); });
}


static HvVirtioSnd *attached_snd;
static hv_audio_mic_start_cb mic_start_cb;
static hv_audio_mic_stop_cb mic_stop_cb;

static int rx_start(void *opaque, unsigned channels, unsigned format, unsigned rate_hz) {
    (void)opaque;
    hv_audio_mic_start_cb cb = __atomic_load_n(&mic_start_cb, __ATOMIC_ACQUIRE);
    return cb ? cb(channels, format, rate_hz) : -1;
}

static void rx_stop(void *opaque) {
    (void)opaque;
    hv_audio_mic_stop_cb cb = __atomic_load_n(&mic_stop_cb, __ATOMIC_ACQUIRE);
    if (cb) cb();
}

void hv_audio_set_mic_callbacks(hv_audio_mic_start_cb start_cb, hv_audio_mic_stop_cb stop_cb) {
    __atomic_store_n(&mic_start_cb, start_cb, __ATOMIC_RELEASE);
    __atomic_store_n(&mic_stop_cb, stop_cb, __ATOMIC_RELEASE);
}

uint32_t hv_audio_push_mic(const void *pcm, uint32_t len) {
    HvVirtioSnd *d = __atomic_load_n(&attached_snd, __ATOMIC_ACQUIRE);
    return d ? hv_virtio_snd_push(d, pcm, len) : 0;
}

void hv_audio_attach(HvVirtioSnd *d) {
    atomic_store(&gave_up, 0);
    __atomic_store_n(&attached_snd, d, __ATOMIC_RELEASE);
    d->backend = (HvVirtioSndBackend){start, stop, reset_unit, d};
    d->rx_backend = (HvVirtioSndBackend){rx_start, rx_stop, NULL, d};
    atomic_store(&live, d);
}

/* Once this returns no render callback touches the device; the output unit goes on the queue. The guest's
   CPUs are stopped here, so no start comes in meanwhile; with no unit and none on its way there is nothing
   to queue. The mic is stopped first, as before. */
void hv_audio_detach(void) {
    __atomic_store_n(&attached_snd, NULL, __ATOMIC_RELEASE);
    rx_stop(NULL);
    atomic_store(&live, NULL);
    while (atomic_load(&in_render)) sched_yield(); /* a callback that read `live` before: a few microseconds */
    if (atomic_load(&unit_made) || atomic_load(&starts_done) != atomic_load(&starts_asked))
        dispatch_async(audio_queue(), ^{ teardown(); });
}

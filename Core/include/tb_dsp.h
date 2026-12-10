// Timbre DSP core: real-time safe sound processing for the whole Mac.
// Everything that runs on the audio thread lives in C: no allocation, no locks, no Objective-C/Swift runtime.
// The app (Swift) decides *what* to do and hands over a tb_params snapshot; this file only does it.
#ifndef TB_DSP_H
#define TB_DSP_H

#include <stdint.h>
#include <stdbool.h>
#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TB_MAX_BANDS 40          // EQ bells (graphic grid + room-correction bells)
#define TB_BLOCK 256             // internal processing chunk; longer IO buffers are split
#define TB_RING_FRAMES 65536     // analysis ring capacity, stereo frames, power of two

typedef enum {
    TB_STEREO_SPEAKERS = 0,      // width only
    TB_STEREO_HEADPHONES = 1,    // crossfeed / virtual speakers in front of you
} tb_stereo_mode;

/// One complete description of the processing. Copied whole; the audio thread never sees a half-written one.
typedef struct {
    int   enabled;               // 0 = bypass (crossfaded and latency matched)
    float preGainDb;             // headroom before processing
    float outGainDb;             // makeup before the limiter
    float ceilingDb;             // limiter ceiling, dBFS
    float hpfHz;                 // 0 = off; 4th-order high-pass (keeps small speakers out of their own limiter)
    float vbassAmount;           // 0..1 psychoacoustic bass (harmonics of what the speaker can't play)
    float vbassHz;               // content below this feeds the harmonic generator; harmonics land in vbassHz..3x
    int   bandCount;
    float bandHz[TB_MAX_BANDS];
    float bandQ[TB_MAX_BANDS];
    float bandGainL[TB_MAX_BANDS];   // dB
    float bandGainR[TB_MAX_BANDS];   // dB
    float exciterAmount;         // 0..1 high harmonics ("air")
    float exciterHz;
    int   stereoMode;            // tb_stereo_mode
    float width;                 // 1 = unchanged; side channel above ~150 Hz
    float spatialAmount;         // headphones: 0..1 crossfeed with head delay
    float ambience;              // 0..1 small-room reflections and short tail
    float compAmount;            // 0..1 glue/punch compressor macro
    float balance;               // -1 (left) .. 1 (right)
    float dryGainDb;             // level of the unprocessed signal while bypassed (level-matched A/B), 0 = as is
    float spreadAmount;          // speakers: 0..1 widener for two close speakers (partial crosstalk cancellation on
                                 //   the side signal, 250 Hz - 7 kHz; centre and mono untouched)
    float spreadDelayUs;         // extra path to the far ear, microseconds (from speaker spacing), 20..400
    float spreadGain;            // 0..0.8 strength of the cancelled crosstalk (side gain at most 1/(1-g))
    float sceneAmount;           // headphones: 0..1 "scene": quiet room reflections (out of the head) and part of the
                                 //   side signal on virtual speakers beside/behind; the direct sound is never filtered
} tb_params;

typedef struct {
    float inPeak, inRms;         // linear, last block
    float outPeak, outRms;
    float compGainDb;            // <= 0
    float limGainDb;             // <= 0
    float wetMix;                // 0..1 current bypass crossfade
    float limHoldDb;             // deepest limiter gain reduction since the previous tb_get_meters call
    float progMix;               // 0..1: 0 while the programme is silenced (listen-only, test signals, queued audio)
} tb_meters;

typedef struct tb_engine tb_engine;

tb_engine *tb_engine_create(double sampleRate);
void tb_engine_destroy(tb_engine *e);

/// Head responses for the scene: [3 directions: 60, 110, 160 degrees][near ear, far ear][TB_SCENE_TAPS] for a source on
/// the left, at 44.1 or 48 kHz. Set once per rate, before engines that should use it are created.
#define TB_SCENE_TAPS 128
void tb_scene_set_hrir(double sampleRate, const float *table);
int tb_scene_available(double sampleRate);
double tb_engine_sample_rate(const tb_engine *e);
/// Processing delay of the wet path (limiter lookahead), frames.
int tb_engine_latency(const tb_engine *e);

/// Any thread except the audio thread. Lock-free hand-over (triple buffer).
void tb_set_params(tb_engine *e, const tb_params *p);
void tb_params_default(tb_params *p);

/// Audio thread. Non-interleaved stereo, in-place allowed (out may equal in).
void tb_process(tb_engine *e, const float *inL, const float *inR, float *outL, float *outR, int frames);
/// Same, but listenOnly = 1 keeps the program silent (the Mac still plays it itself); test signals still play.
void tb_process_ex(tb_engine *e, const float *inL, const float *inR, float *outL, float *outR, int frames,
                   int listenOnly);

/// Snapshot of the meters (any thread).
void tb_get_meters(tb_engine *e, tb_meters *m);

// ---- Analysis rings: the audio thread writes, one reader thread reads. which: 0 = before processing, 1 = after.
/// Copies up to maxFrames newest-unread interleaved stereo frames; returns frames copied.
int tb_read_ring(tb_engine *e, int which, float *dstInterleaved, int maxFrames);

// ---- Test signals (hearing test tones, room sweeps). While a generator is active the program is muted
// and the generator plays unprocessed, so levels and measurements are exact.
typedef struct {
    int   active;                // 0/1
    float freqHz;
    float levelDb;               // dBFS of the sine peak
    int   channelMask;           // 1 = left, 2 = right, 3 = both
    int   pulsed;                // 1 = 300 ms on / 200 ms off beeps
} tb_tone;
void tb_set_tone(tb_engine *e, const tb_tone *t);
/// Queue raw stereo samples (interleaved) to play once, e.g. a sweep. Returns frames accepted.
int tb_queue_samples(tb_engine *e, const float *interleaved, int frames);
/// Frames of queued samples already played since the engine started (for aligning recordings).
uint64_t tb_queue_played(tb_engine *e);
int tb_queue_pending(tb_engine *e);
/// Mute the program (music) without bypassing, e.g. during a measurement.
void tb_set_program_mute(tb_engine *e, int mute);

// ---- Offline helpers for the app (curve fitting / display). Magnitude response in dB of one bell.
double tb_bell_db(double fs, double f0, double q, double gainDb, double f);

// ---- Core Audio host: the IOProc that reads the tap, runs the engine and writes the speaker.
typedef struct tb_host tb_host;

typedef struct {
    uint64_t callbacks;
    uint64_t frames;
    uint64_t signalFrames;       // frames whose tap input was not digital silence
    uint64_t lastSignalCallback; // callback index when signal was last seen
    float    load;               // processing time / buffer duration, smoothed
    float    maxLoad;
    int      inputBuffers;       // what the IOProc actually received (diagnostics)
    int      outputBuffers;
    int      lastFrames;
} tb_host_stats;

/// tapFirstBuffer: index of the first input AudioBuffer that belongs to the tap (device inputs come first).
tb_host *tb_host_create(tb_engine *engine, int tapFirstBuffer, int generatorOnly);
void tb_host_destroy(tb_host *h);
/// 1 = do not output the program (the tap is not muting the Mac yet, so the Mac plays it itself).
void tb_host_set_listen_only(tb_host *h, int listenOnly);
/// Test mode: ignore the tap and feed a generated signal as the program (plumbing tests).
void tb_host_set_test_input(tb_host *h, int mode); // 0 = tap, 1 = pink-ish noise + sine
void tb_host_get_stats(tb_host *h, tb_host_stats *s);
OSStatus tb_host_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                        const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull inputTime,
                        AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull outputTime,
                        void *_Nullable client);

#ifdef __cplusplus
}
#endif
#endif

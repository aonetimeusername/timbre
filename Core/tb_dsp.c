// Timbre DSP core. See tb_dsp.h for the contract.
//
// Chain (per 256-frame block):
//   headroom -> psychoacoustic bass source -> high-pass (speaker protection) -> + harmonics -> EQ bells
//   -> exciter -> stereo (width | headphone crossfeed) -> ambience -> balance -> compressor -> limiter
//   -> bypass crossfade with the latency-matched dry signal -> program mute -> test generator.
// Filters are Cytomic/Simper trapezoidal SVFs: they stay well behaved while their gain is being moved.
#include "tb_dsp.h"

#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define SC_DLY 4096                                // reflection delay line, enough for 35 ms up to 96 kHz
#define SC_REFL 6
#define SC_MID_G 0.19953f                          // -14 dB: the reflections' mid (what both ears hear alike)
#define SC_SIDE_G 0.56234f                         // -5 dB: the reflections' side

#define TB_PI 3.14159265358979323846
#define TB_HRIR_TAPS TB_SCENE_TAPS
#define SUB 32                      // EQ coefficient update interval, frames
#define LIM_CAP 1024                // limiter / dry delay capacity (power of two)
#define LIM_MASK (LIM_CAP - 1)
#define QUEUE_FRAMES (1u << 19)     // ~10.9 s at 48 kHz of queued test signal
#define ER_CAP 16384                // early reflections buffer (power of two)
#define FDN_CAP 16384
#define ITD_CAP 128
#define SPR_CAP 64                  // widener delay line (power of two; 400 us at 96 kHz fits)
#define RING_MASK (TB_RING_FRAMES - 1)

static inline float clampf(float x, float lo, float hi) { return x < lo ? lo : (x > hi ? hi : x); }
static inline float fmaxf3(float a, float b) { return a > b ? a : b; }
static inline float db2lin(float db) { return powf(10.f, db * 0.05f); }
static inline float lin2db(float x) { return 20.f * log10f(x > 1e-12f ? x : 1e-12f); }
/// Safety only: identity below 95 % of c, then a tanh knee that never reaches c. The limiter keeps the music under
/// the ceiling and c sits 0.4 dB above it, so ordinary peaks never reach the knee (shaping peaks here is audible
/// as grit on every kick of a loud master).
static inline float softclip(float x, float c) {
    const float k = 0.95f;
    float a = fabsf(x) / c;
    if (a <= k) return x;
    float y = c * (k + (1.f - k) * tanhf((a - k) / (1.f - k)));
    return x < 0.f ? -y : y;
}
static inline float sane(float x) { return x == x ? clampf(x, -8.f, 8.f) : 0.f; }

// ---------------------------------------------------------------- SVF
typedef struct { float ic1, ic2; } svf_s;
typedef struct { float a1, a2, a3, m0, m1, m2; } svf_c;

static inline float svf_tick(const svf_c *c, svf_s *s, float v0) {
    float v3 = v0 - s->ic2;
    float v1 = c->a1 * s->ic1 + c->a2 * v3;
    float v2 = s->ic2 + c->a2 * s->ic1 + c->a3 * v3;
    s->ic1 = 2.f * v1 - s->ic1;
    s->ic2 = 2.f * v2 - s->ic2;
    return c->m0 * v0 + c->m1 * v1 + c->m2 * v2;
}

static double prewarp(double fs, double f) {
    double x = f / fs;
    if (x > 0.4999) x = 0.4999;
    if (x < 1e-7) x = 1e-7;
    return tan(TB_PI * x);
}

static void svf_core(svf_c *c, double g, double k) {
    double a1 = 1.0 / (1.0 + g * (g + k));
    c->a1 = (float)a1;
    c->a2 = (float)(g * a1);
    c->a3 = (float)(g * g * a1);
}

static void svf_lowpass(svf_c *c, double fs, double f, double q) {
    svf_core(c, prewarp(fs, f), 1.0 / q);
    c->m0 = 0.f; c->m1 = 0.f; c->m2 = 1.f;
}

static void svf_highpass(svf_c *c, double fs, double f, double q) {
    double k = 1.0 / q;
    svf_core(c, prewarp(fs, f), k);
    c->m0 = 1.f; c->m1 = (float)-k; c->m2 = -1.f;
}

struct tb_engine;
static void vb_filters(struct tb_engine *e, double fs, float vbHz);
static void scene_init(struct tb_engine *e, double fs);

static void svf_bell(svf_c *c, double g, double q, double db) {
    double A = pow(10.0, db / 40.0);
    double k = 1.0 / (q * A);
    svf_core(c, g, k);
    c->m0 = 1.f; c->m1 = (float)(k * (A * A - 1.0)); c->m2 = 0.f;
}

double tb_bell_db(double fs, double f0, double q, double gainDb, double f) {
    if (fabs(gainDb) < 1e-9) return 0.0;
    double A = pow(10.0, gainDb / 40.0);
    double w = prewarp(fs, f) / prewarp(fs, f0);
    double re = 1.0 - w * w;
    double num = re * re + (A * w / q) * (A * w / q);
    double den = re * re + (w / (A * q)) * (w / (A * q));
    return 10.0 * log10(num / den);
}

// ---------------------------------------------------------------- engine
#define P_DIRTY 4

/// Look-ahead peak limiter: peak hold over W frames -> instant attack, smooth release -> box average over W.
/// The gain for a frame pushed now is meant for the frame W-1 frames older (the caller delays the signal).
typedef struct {
    uint32_t n, h, t;
    float v[LIM_CAP];
    uint32_t idx[LIM_CAP];
    float rel;
    double boxSum;
    float box[LIM_CAP];
    int boxPos;
} lim_state;

static void lim_reset(lim_state *s, int W) {
    s->n = s->h = s->t = 0;
    s->rel = 1.f;
    for (int i = 0; i < LIM_CAP; i++) s->box[i] = 1.f;
    s->boxSum = W;
    s->boxPos = 0;
}

static inline float lim_step(lim_state *s, float req, int W, float kRel) {
    uint32_t idx = s->n++;
    while (s->t != s->h && s->v[(s->t - 1) & LIM_MASK] >= req) s->t--;
    s->v[s->t & LIM_MASK] = req;
    s->idx[s->t & LIM_MASK] = idx;
    s->t++;
    while ((uint32_t)(idx - s->idx[s->h & LIM_MASK]) >= (uint32_t)W) s->h++;
    float held = s->v[s->h & LIM_MASK];
    if (held < s->rel) s->rel = held;
    else s->rel += (held - s->rel) * kRel;
    s->boxSum += s->rel - s->box[s->boxPos];
    s->box[s->boxPos] = s->rel;
    if (++s->boxPos >= W) s->boxPos = 0;
    float g = (float)(s->boxSum / W);
    return g > 1.f ? 1.f : g;
}

struct tb_engine {
    double fs;
    float kSmooth;         // per-sample one-pole, ~20 ms
    float kSub;            // per-SUB-block one-pole, ~30 ms
    float kBlock;          // per-TB_BLOCK one-pole, ~40 ms

    // parameter hand-over (triple buffer)
    tb_params pbuf[3];
    _Atomic int pmid;
    int prodIdx, consIdx;
    os_unfair_lock prodLock;

    // gains
    float pre, preTgt, outG, outTgt, ceil;
    float wet, wetTgt, wetStep;

    // high-pass (two cascaded SVFs = 4th-order Butterworth)
    float hpfHz;
    int hpfOn;
    svf_c hpfC[2];
    svf_s hpfS[2][2];      // [channel][stage]

    // psychoacoustic bass
    float vbHz, vbAmt, vbAmtTgt, vbEnv, vbEnvS, vbEnvRel, vbEnvAtt, vbEnvSm;
    svf_c vbLP, vbSrcHP, vbHP[2], vbLP2[2];
    svf_s vbLPs[2], vbSrcHPs, vbHPs[2], vbLP2s[2];

    // EQ
    int nb;
    double bandHz[TB_MAX_BANDS], bandQ[TB_MAX_BANDS], bandG[TB_MAX_BANDS];
    float dbCur[2][TB_MAX_BANDS], dbTgt[2][TB_MAX_BANDS];
    svf_c bc[2][TB_MAX_BANDS];
    svf_s bs[2][TB_MAX_BANDS];

    // exciter
    float exHz, exAmt, exAmtTgt, exEnv[2], exRel;
    svf_c exHP, exHP2;
    svf_s exHPs[2], exHP2s[2];

    // stereo
    int stereoMode;
    float width, widthTgt, sideLP, kSide;

    // scene (headphones): reflections of the direct pair and part of the side signal, through head responses
    float scAmt, scAmtTgt;
    int scAvail;                                   // a head-response table exists for this rate
    float scH[3][2][TB_HRIR_TAPS];                 // [direction][near, far][tap], time-reversed for the dot product
    float scHist[6][2 * TB_HRIR_TAPS];             // cluster inputs (doubled ring), [dir * 2 + side]
    int scHPos;
    float scDly[SC_DLY];                           // reflection source: the band-limited side signal
    int scPos;
    float scHP, scHP2, scLP;
    float kScHP, kScLP;
    int scD[2][SC_REFL];                           // reflection delays in samples, [speaker][reflection]
    // widener (speakers)
    float spr, sprTgt, sprG, sprD;
    svf_c sprHP, sprLP;
    svf_s sprHPs, sprLPs;
    float sprBuf[SPR_CAP], sprShadow, kSprShadow;
    int sprPos;
    float spat, spatTgt, cfLP[2], cfComp[2], kCf;
    float itd[2][ITD_CAP];
    int itdPos, itdN;

    // ambience
    float amb, ambTgt;
    float *er;             // interleaved stereo ER_CAP
    int erPos;
    int erTapL[6], erTapR[6];
    float erLP[2], kErLP, wetHP[2], kWetHP;
    float *fdn[4];
    int fdnLen[4], fdnPos[4];
    float fdnG[4], fdnLP[4], kFdnLP;

    // balance
    float bal, balTgt;
    float dryG, dryGTgt;       // bypassed (dry) level, smoothed

    // compressor
    float comp, compTgt, compGs, kAtt, kRel;

    // limiter + dry delay
    int W;
    lim_state lim;
    lim_state dryLim;          // "Hold: original" raised to the processed loudness: limited like the program, never clipped
    int dryLimOn;
    float kLimRel;
    float dlL[LIM_CAP], dlR[LIM_CAP], dryL[LIM_CAP], dryR[LIM_CAP];
    uint32_t dlPos;

    // program mute + generator
    _Atomic int programMute;
    float prog;
    _Atomic int toneActive, toneMask, tonePulsed;
    _Atomic float toneFreq, toneLevelDb;
    double tonePhase;
    float toneLvl, toneGL, toneGR;
    uint64_t toneT;
    float *queue;
    _Atomic uint64_t qW, qR;

    // analysis rings
    float *ring[2];
    _Atomic uint64_t ringW[2];
    uint64_t ringR[2];

    // meters
    _Atomic float mInPeak, mInRms, mOutPeak, mOutRms, mComp, mLim, mWet, mLimHold, mProg;
};

void tb_params_default(tb_params *p) {
    memset(p, 0, sizeof(*p));
    p->enabled = 1;
    p->preGainDb = 0;
    p->outGainDb = 0;
    p->ceilingDb = -1.0f;
    p->hpfHz = 0;
    p->vbassAmount = 0;
    p->vbassHz = 100;
    p->bandCount = 0;
    p->exciterAmount = 0;
    p->exciterHz = 4000;
    p->stereoMode = TB_STEREO_SPEAKERS;
    p->width = 1;
    p->spatialAmount = 0;
    p->ambience = 0;
    p->compAmount = 0;
    p->balance = 0;
    p->dryGainDb = 0;
    p->spreadAmount = 0;
    p->spreadDelayUs = 130;
    p->spreadGain = 0.5f;
}

static float onepole_k(double fs, double seconds, double step) {
    return (float)(1.0 - exp(-step / (seconds * fs)));
}

tb_engine *tb_engine_create(double sampleRate) {
    if (!(sampleRate > 8000.0 && sampleRate < 400000.0)) return NULL;
    tb_engine *e = calloc(1, sizeof(tb_engine));
    if (!e) return NULL;
    double fs = sampleRate;
    e->fs = fs;
    e->kSmooth = onepole_k(fs, 0.020, 1);
    e->kSub = onepole_k(fs, 0.030, SUB);
    e->kBlock = onepole_k(fs, 0.040, TB_BLOCK);
    e->prodLock = OS_UNFAIR_LOCK_INIT;
    e->prodIdx = 0;
    e->consIdx = 2;
    tb_params_default(&e->pbuf[1]);
    atomic_store(&e->pmid, 1 | P_DIRTY);

    e->pre = e->preTgt = 1.f;
    e->outG = e->outTgt = 1.f;
    e->ceil = db2lin(-1.f);
    e->wet = 1.f; e->wetTgt = 1.f;
    e->dryG = e->dryGTgt = 1.f;
    svf_highpass(&e->sprHP, fs, 250, 0.7071);
    svf_lowpass(&e->sprLP, fs, 7000, 0.7071);
    e->kSprShadow = onepole_k(fs, 1.0 / (2 * TB_PI * 5000.0), 1);
    e->sprG = 0.5f;
    e->sprD = (float)(130e-6 * fs);
    e->wetStep = (float)(1.0 / (0.040 * fs));

    e->hpfHz = 10.f;
    svf_highpass(&e->hpfC[0], fs, e->hpfHz, 0.5412);
    svf_highpass(&e->hpfC[1], fs, e->hpfHz, 1.3066);

    e->vbHz = 100.f;
    vb_filters(e, fs, 100.f);
    svf_highpass(&e->vbSrcHP, fs, 30, 0.7071);
    e->vbEnvRel = (float)exp(-1.0 / (0.080 * fs));
    e->vbEnvAtt = (float)exp(-1.0 / (0.004 * fs));
    e->vbEnvSm = (float)exp(-1.0 / (0.010 * fs));

    e->exHz = 4000.f;
    svf_highpass(&e->exHP, fs, 4000, 0.7071);
    svf_highpass(&e->exHP2, fs, 6000, 0.7071);
    e->exRel = (float)exp(-1.0 / (0.010 * fs));

    e->width = e->widthTgt = 1.f;
    e->kSide = onepole_k(fs, 1.0 / (2 * TB_PI * 150.0), 1);
    scene_init(e, fs);
    e->kCf = onepole_k(fs, 1.0 / (2 * TB_PI * 700.0), 1);
    e->itdN = (int)lround(0.00028 * fs);
    if (e->itdN < 1) e->itdN = 1;
    if (e->itdN > ITD_CAP - 1) e->itdN = ITD_CAP - 1;

    e->er = calloc(ER_CAP * 2, sizeof(float));
    static const float tapsL[6] = {7.3f, 11.9f, 17.1f, 23.7f, 31.3f, 38.9f};
    static const float tapsR[6] = {8.1f, 12.7f, 16.3f, 24.9f, 29.9f, 40.1f};
    for (int i = 0; i < 6; i++) {
        e->erTapL[i] = (int)lround(tapsL[i] * 0.001 * fs);
        e->erTapR[i] = (int)lround(tapsR[i] * 0.001 * fs);
        if (e->erTapL[i] >= ER_CAP) e->erTapL[i] = ER_CAP - 1;
        if (e->erTapR[i] >= ER_CAP) e->erTapR[i] = ER_CAP - 1;
    }
    e->kErLP = onepole_k(fs, 1.0 / (2 * TB_PI * 6000.0), 1);
    e->kWetHP = onepole_k(fs, 1.0 / (2 * TB_PI * 250.0), 1);
    static const float fdnMs[4] = {31.7f, 37.1f, 41.9f, 47.3f};
    const double rt60 = 0.38;
    for (int i = 0; i < 4; i++) {
        e->fdn[i] = calloc(FDN_CAP, sizeof(float));
        int len = (int)lround(fdnMs[i] * 0.001 * fs);
        if (len >= FDN_CAP) len = FDN_CAP - 1;
        e->fdnLen[i] = len;
        e->fdnG[i] = (float)pow(10.0, -3.0 * (len / fs) / rt60);
    }
    e->kFdnLP = onepole_k(fs, 1.0 / (2 * TB_PI * 4500.0), 1);

    e->kAtt = (float)exp(-1.0 / (0.010 * fs));
    e->kRel = (float)exp(-1.0 / (0.160 * fs));

    e->W = (int)lround(0.0015 * fs);
    if (e->W < 2) e->W = 2;
    if (e->W > LIM_CAP / 2) e->W = LIM_CAP / 2;
    e->kLimRel = onepole_k(fs, 0.060, 1);
    lim_reset(&e->lim, e->W);
    lim_reset(&e->dryLim, e->W);

    e->prog = 1.f;
    atomic_store(&e->toneFreq, 1000.f);
    atomic_store(&e->toneLevelDb, -60.f);
    atomic_store(&e->toneMask, 3);
    e->queue = calloc(QUEUE_FRAMES * 2, sizeof(float));
    e->ring[0] = calloc(TB_RING_FRAMES * 2, sizeof(float));
    e->ring[1] = calloc(TB_RING_FRAMES * 2, sizeof(float));

    if (!e->er || !e->queue || !e->ring[0] || !e->ring[1] || !e->fdn[0] || !e->fdn[1] || !e->fdn[2] || !e->fdn[3]) {
        tb_engine_destroy(e);
        return NULL;
    }
    return e;
}

void tb_engine_destroy(tb_engine *e) {
    if (!e) return;
    free(e->er);
    for (int i = 0; i < 4; i++) free(e->fdn[i]);
    free(e->queue);
    free(e->ring[0]);
    free(e->ring[1]);
    free(e);
}

double tb_engine_sample_rate(const tb_engine *e) { return e ? e->fs : 0; }
int tb_engine_latency(const tb_engine *e) { return e ? e->W - 1 : 0; }

void tb_set_params(tb_engine *e, const tb_params *p) {
    if (!e || !p) return;
    os_unfair_lock_lock(&e->prodLock);
    e->pbuf[e->prodIdx] = *p;
    int prev = atomic_exchange_explicit(&e->pmid, e->prodIdx | P_DIRTY, memory_order_acq_rel);
    e->prodIdx = prev & 3;
    os_unfair_lock_unlock(&e->prodLock);
}

/// Harmonic generator filters: the source is what the speaker cannot play (LR4 below vbHz), the harmonics keep
/// to the octave and a half above it (Butterworth 4 high-pass at vbHz, low-pass at 3 x vbHz).
static void vb_filters(tb_engine *e, double fs, float vbHz) {
    e->vbHz = vbHz;
    svf_lowpass(&e->vbLP, fs, vbHz, 0.7071);
    svf_highpass(&e->vbHP[0], fs, vbHz, 0.5412);
    svf_highpass(&e->vbHP[1], fs, vbHz, 1.3066);
    svf_lowpass(&e->vbLP2[0], fs, vbHz * 3, 0.5412);
    svf_lowpass(&e->vbLP2[1], fs, vbHz * 3, 1.3066);
}

static void apply_params(tb_engine *e, const tb_params *p) {
    const double fs = e->fs;
    e->wetTgt = p->enabled ? 1.f : 0.f;
    e->preTgt = db2lin(clampf(p->preGainDb, -24.f, 12.f));
    e->outTgt = db2lin(clampf(p->outGainDb, -24.f, 18.f));
    e->ceil = db2lin(clampf(p->ceilingDb, -12.f, 0.f));

    int hpfOn = p->hpfHz >= 15.f;
    if (hpfOn && !e->hpfOn) memset(e->hpfS, 0, sizeof(e->hpfS));
    e->hpfOn = hpfOn;
    float hpf = clampf(p->hpfHz < 10.f ? 10.f : p->hpfHz, 10.f, 300.f);
    if (fabsf(hpf - e->hpfHz) > 0.01f) {
        e->hpfHz = hpf;
        svf_highpass(&e->hpfC[0], fs, hpf, 0.5412);
        svf_highpass(&e->hpfC[1], fs, hpf, 1.3066);
    }

    e->vbAmtTgt = clampf(p->vbassAmount, 0.f, 1.f);
    float vbHz = clampf(p->vbassHz, 40.f, 250.f);
    if (fabsf(vbHz - e->vbHz) > 0.01f) {
        vb_filters(e, fs, vbHz);
    }

    int n = p->bandCount < 0 ? 0 : (p->bandCount > TB_MAX_BANDS ? TB_MAX_BANDS : p->bandCount);
    for (int b = 0; b < n; b++) {
        double hz = p->bandHz[b] < 10 ? 10 : p->bandHz[b];
        double q = p->bandQ[b] < 0.1 ? 0.1 : (p->bandQ[b] > 30 ? 30 : p->bandQ[b]);
        if (b >= e->nb || fabs(hz - e->bandHz[b]) > 1e-3 || fabs(q - e->bandQ[b]) > 1e-4) {
            if (b >= e->nb) {
                e->dbCur[0][b] = e->dbCur[1][b] = 0.f;
                memset(&e->bs[0][b], 0, sizeof(svf_s));
                memset(&e->bs[1][b], 0, sizeof(svf_s));
            }
            e->bandHz[b] = hz;
            e->bandQ[b] = q;
            e->bandG[b] = prewarp(fs, hz);
            svf_bell(&e->bc[0][b], e->bandG[b], q, e->dbCur[0][b]);
            svf_bell(&e->bc[1][b], e->bandG[b], q, e->dbCur[1][b]);
        }
        e->dbTgt[0][b] = clampf(p->bandGainL[b], -24.f, 18.f);
        e->dbTgt[1][b] = clampf(p->bandGainR[b], -24.f, 18.f);
    }
    for (int b = n; b < e->nb; b++) e->dbTgt[0][b] = e->dbTgt[1][b] = 0.f;   // fade out, keep the slot
    if (n > e->nb) e->nb = n;

    e->exAmtTgt = clampf(p->exciterAmount, 0.f, 1.f);
    float exHz = clampf(p->exciterHz, 1000.f, 12000.f);
    if (fabsf(exHz - e->exHz) > 0.01f) {
        e->exHz = exHz;
        svf_highpass(&e->exHP, fs, exHz, 0.7071);
        svf_highpass(&e->exHP2, fs, exHz * 1.5, 0.7071);
    }

    e->stereoMode = p->stereoMode == TB_STEREO_HEADPHONES ? TB_STEREO_HEADPHONES : TB_STEREO_SPEAKERS;
    e->widthTgt = clampf(p->width, 0.f, 2.f);
    e->spatTgt = e->stereoMode == TB_STEREO_HEADPHONES ? clampf(p->spatialAmount, 0.f, 1.f) : 0.f;
    e->ambTgt = clampf(p->ambience, 0.f, 1.f);
    e->compTgt = clampf(p->compAmount, 0.f, 1.f);
    e->balTgt = clampf(p->balance, -1.f, 1.f);
    e->dryGTgt = p->dryGainDb == 0.f ? 1.f : db2lin(clampf(p->dryGainDb, -12.f, 3.f));
    e->sprTgt = p->stereoMode == TB_STEREO_SPEAKERS ? clampf(p->spreadAmount, 0.f, 1.f) : 0.f;
    e->scAmtTgt = p->stereoMode == TB_STEREO_HEADPHONES && e->scAvail ? clampf(p->sceneAmount, 0.f, 1.f) : 0.f;
    e->sprG = clampf(p->spreadGain, 0.f, 0.8f);
    e->sprD = clampf((float)(clampf(p->spreadDelayUs, 20.f, 400.f) * 1e-6 * fs), 1.f, (float)(SPR_CAP - 2));
}

static int take_params(tb_engine *e) {
    if (!(atomic_load_explicit(&e->pmid, memory_order_acquire) & P_DIRTY)) return 0;
    int prev = atomic_exchange_explicit(&e->pmid, e->consIdx, memory_order_acq_rel);
    e->consIdx = prev & 3;
    apply_params(e, &e->pbuf[e->consIdx]);
    return 1;
}

static void ring_write(tb_engine *e, int which, const float *l, const float *r, int n) {
    uint64_t w = atomic_load_explicit(&e->ringW[which], memory_order_relaxed);
    float *buf = e->ring[which];
    for (int i = 0; i < n; i++) {
        size_t p = (size_t)((w + (uint64_t)i) & RING_MASK) * 2;
        buf[p] = l[i];
        buf[p + 1] = r[i];
    }
    atomic_store_explicit(&e->ringW[which], w + (uint64_t)n, memory_order_release);
}

int tb_read_ring(tb_engine *e, int which, float *dst, int maxFrames) {
    if (!e || which < 0 || which > 1 || maxFrames <= 0) return 0;
    uint64_t w = atomic_load_explicit(&e->ringW[which], memory_order_acquire);
    uint64_t r = e->ringR[which];
    if (w - r > TB_RING_FRAMES / 2) r = w - TB_RING_FRAMES / 4;    // reader fell behind: jump to recent audio
    uint64_t avail = w - r;
    int n = avail < (uint64_t)maxFrames ? (int)avail : maxFrames;
    const float *buf = e->ring[which];
    for (int i = 0; i < n; i++) {
        size_t p = (size_t)((r + (uint64_t)i) & RING_MASK) * 2;
        dst[2 * i] = buf[p];
        dst[2 * i + 1] = buf[p + 1];
    }
    e->ringR[which] = r + (uint64_t)n;
    return n;
}

void tb_set_tone(tb_engine *e, const tb_tone *t) {
    if (!e || !t) return;
    atomic_store(&e->toneFreq, clampf(t->freqHz, 20.f, (float)(e->fs * 0.45)));
    atomic_store(&e->toneLevelDb, clampf(t->levelDb, -120.f, 0.f));
    atomic_store(&e->toneMask, t->channelMask & 3);
    atomic_store(&e->tonePulsed, t->pulsed ? 1 : 0);
    atomic_store(&e->toneActive, t->active ? 1 : 0);
}

int tb_queue_samples(tb_engine *e, const float *src, int frames) {
    if (!e || !src || frames <= 0) return 0;
    uint64_t w = atomic_load_explicit(&e->qW, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&e->qR, memory_order_acquire);
    uint64_t space = QUEUE_FRAMES - (w - r);
    int n = (uint64_t)frames < space ? frames : (int)space;
    for (int i = 0; i < n; i++) {
        size_t p = (size_t)((w + (uint64_t)i) & (QUEUE_FRAMES - 1)) * 2;
        e->queue[p] = src[2 * i];
        e->queue[p + 1] = src[2 * i + 1];
    }
    atomic_store_explicit(&e->qW, w + (uint64_t)n, memory_order_release);
    return n;
}

uint64_t tb_queue_played(tb_engine *e) { return e ? atomic_load(&e->qR) : 0; }
int tb_queue_pending(tb_engine *e) { return e ? (int)(atomic_load(&e->qW) - atomic_load(&e->qR)) : 0; }
void tb_set_program_mute(tb_engine *e, int mute) { if (e) atomic_store(&e->programMute, mute ? 1 : 0); }

void tb_get_meters(tb_engine *e, tb_meters *m) {
    if (!e || !m) return;
    m->inPeak = atomic_load_explicit(&e->mInPeak, memory_order_relaxed);
    m->inRms = atomic_load_explicit(&e->mInRms, memory_order_relaxed);
    m->outPeak = atomic_load_explicit(&e->mOutPeak, memory_order_relaxed);
    m->outRms = atomic_load_explicit(&e->mOutRms, memory_order_relaxed);
    m->compGainDb = atomic_load_explicit(&e->mComp, memory_order_relaxed);
    m->limGainDb = atomic_load_explicit(&e->mLim, memory_order_relaxed);
    m->wetMix = atomic_load_explicit(&e->mWet, memory_order_relaxed);
    m->limHoldDb = atomic_exchange_explicit(&e->mLimHold, 0.f, memory_order_relaxed);
    m->progMix = atomic_load_explicit(&e->mProg, memory_order_relaxed);
}

// ---------------------------------------------------------------- processing stages
static void stage_bass_and_hpf(tb_engine *e, float *L, float *R, int n) {
    const float amt = e->vbAmt;
    const float gain = 1.0f;
    for (int i = 0; i < n; i++) {
        // harmonics from the mono low band (before the high-pass removes it)
        float m = 0.5f * (L[i] + R[i]);
        float lo = svf_tick(&e->vbLP, &e->vbLPs[0], m);
        lo = svf_tick(&e->vbLP, &e->vbLPs[1], lo);                 // LR4 low-pass
        lo = svf_tick(&e->vbSrcHP, &e->vbSrcHPs, lo);               // no rumble into the shaper
        // Normaliser: a peak follower with a real attack, then smoothed. An instant one ripples at the beat
        // rate of two bass notes and smears sidebands every few hertz over the whole low-mid range.
        float a = fabsf(lo);
        e->vbEnv = a > e->vbEnv ? e->vbEnvAtt * e->vbEnv + (1.f - e->vbEnvAtt) * a : e->vbEnv * e->vbEnvRel;
        e->vbEnvS = e->vbEnvSm * e->vbEnvS + (1.f - e->vbEnvSm) * e->vbEnv;
        float env = fmaxf3(e->vbEnvS, 0.7f * e->vbEnv);
        float h = 0.f;
        if (env > 1e-6f) {
            float u = lo / env;
            u = clampf(1.118f * u / sqrtf(1.f + 0.25f * u * u), -1.2f, 1.2f);   // soft limit near +-1
            float u2 = u * u;
            float t2 = 2.f * u2 - 1.f;                              // Chebyshev: 2nd and 3rd harmonics only;
            float t3 = (4.f * u2 - 3.f) * u;                        // higher orders mostly add difference tones
            h = (0.9f * t2 + 0.12f * t3) * env;
        }
        h = svf_tick(&e->vbHP[0], &e->vbHPs[0], h);
        h = svf_tick(&e->vbHP[1], &e->vbHPs[1], h);
        h = svf_tick(&e->vbLP2[0], &e->vbLP2s[0], h);
        h = svf_tick(&e->vbLP2[1], &e->vbLP2s[1], h);

        float l = L[i], r = R[i];
        if (e->hpfOn) {     // off means truly off: even a 10 Hz high-pass rotates the phase of a loud master's bass
            l = svf_tick(&e->hpfC[0], &e->hpfS[0][0], l);
            l = svf_tick(&e->hpfC[1], &e->hpfS[0][1], l);
            r = svf_tick(&e->hpfC[0], &e->hpfS[1][0], r);
            r = svf_tick(&e->hpfC[1], &e->hpfS[1][1], r);
        }
        float add = amt * gain * h;
        L[i] = l + add;
        R[i] = r + add;
    }
}

static void stage_eq(tb_engine *e, float *L, float *R, int n) {
    for (int c = 0; c < 2; c++) {
        float *x = c ? R : L;
        for (int s0 = 0; s0 < n; s0 += SUB) {
            int m = n - s0 < SUB ? n - s0 : SUB;
            for (int b = 0; b < e->nb; b++) {
                float cur = e->dbCur[c][b];
                const float tgt = e->dbTgt[c][b];
                if (cur != tgt) {
                    cur += (tgt - cur) * e->kSub;
                    if (fabsf(tgt - cur) < 1e-3f) cur = tgt;
                    e->dbCur[c][b] = cur;
                    svf_bell(&e->bc[c][b], e->bandG[b], e->bandQ[b], cur);
                }
                if (cur == 0.f) {
                    e->bs[c][b].ic1 = e->bs[c][b].ic2 = 0.f;
                    continue;
                }
                const svf_c co = e->bc[c][b];
                svf_s st = e->bs[c][b];
                float *p = x + s0;
                for (int i = 0; i < m; i++) p[i] = svf_tick(&co, &st, p[i]);
                e->bs[c][b] = st;
            }
        }
    }
}

static void stage_exciter(tb_engine *e, float *L, float *R, int n) {
    const float amt = e->exAmt * 0.45f;
    for (int c = 0; c < 2; c++) {
        float *x = c ? R : L;
        for (int i = 0; i < n; i++) {
            float hp = svf_tick(&e->exHP, &e->exHPs[c], x[i]);
            float a = fabsf(hp);
            e->exEnv[c] = a > e->exEnv[c] ? a : e->exEnv[c] * e->exRel;
            float env = e->exEnv[c];
            float d = 0.f;
            if (env > 1e-7f) {
                float u = clampf(hp / env, -1.f, 1.f);
                float u2 = u * u;
                d = (0.55f * (2.f * u2 - 1.f) + 0.35f * (4.f * u2 - 3.f) * u) * env;
            }
            d = svf_tick(&e->exHP2, &e->exHP2s[c], d);
            x[i] += amt * d;
        }
    }
}

// Scene (headphones). Two speakers at +/-30 deg in a small room, built only from what is added, and only from what
// is already "around" in the mix: the side signal (L - R) above 400 Hz feeds a few quiet early reflections from the
// sides and behind, through head responses. That is what moves the wide parts (doubles, pads, reverb tails) out of
// the head. A centred voice, kick or bass has no side signal, so it passes bit for bit in each ear. Each speaker's
// side content is +S (left) and -S (right). Directions index the table: 0 = 60 deg, 1 = 110 deg, 2 = 160 deg;
// `same` = the reflection arrives from the speaker's side. The right speaker's paths differ a little (a real room
// is never symmetric). Six reflections rather than three: more room for the same colouration, because their combs
// fall in different places. What reaches the ears is then split into its own mid and side and weighted apart: the
// side part (what the two ears hear differently) carries the space, the mid part mostly colours, so it is kept
// 9 dB lower. The two weights are set on real music, not on test signals: with them each ear changes by at most
// 0.5 dB per octave on all 14 tracks of the survey set (tools/survey.py --vs scene=0); before them, up to 1.7 dB on
// wide mixes (a 1-4 kHz lift), which a hard-left test signal did not show.
static const struct { float ms[2]; int dir; int same; float db; } sc_refl[SC_REFL] = {
    { { 11.0f, 11.7f }, 0, 1, -5.5f },     // side wall
    { { 14.0f, 13.2f }, 0, 0, -10.0f },    // opposite side wall
    { { 17.0f, 16.5f }, 1, 0, -8.5f },     // far back corner
    { { 20.5f, 21.6f }, 1, 1, -11.0f },    // near back corner
    { { 24.0f, 24.9f }, 2, 1, -11.5f },    // back wall
    { { 29.0f, 27.8f }, 2, 0, -13.0f },    // back wall, the long way
};
// Head responses for the reflections (60, 110 and 160 degrees), one set per rate. They are measured on the user's
// own Mac when the app starts (Sources/Audio/HRIR.swift) and handed over once with tb_scene_set_hrir; until then,
// and at other rates, the scene stays off.
static float sc_tab[2][3][2][TB_HRIR_TAPS];
static atomic_int sc_tab_ready[2];

static int scene_rate_index(double fs) {
    if (fabs(fs - 44100.0) < 500.0) return 0;
    if (fabs(fs - 48000.0) < 500.0) return 1;
    return -1;
}

void tb_scene_set_hrir(double fs, const float *table) {
    const int r = scene_rate_index(fs);
    if (r < 0 || table == NULL || atomic_load(&sc_tab_ready[r])) return;
    memcpy(sc_tab[r], table, sizeof(sc_tab[r]));
    atomic_store(&sc_tab_ready[r], 1);
}

int tb_scene_available(double fs) {
    const int r = scene_rate_index(fs);
    return r >= 0 && atomic_load(&sc_tab_ready[r]) && 0.035 * fs < SC_DLY;
}

static void scene_init(tb_engine *e, double fs) {
    const int r = scene_rate_index(fs);
    const float (*tab)[2][TB_HRIR_TAPS] = tb_scene_available(fs) ? sc_tab[r] : NULL;
    e->scAvail = tab != NULL;
    if (!e->scAvail) return;
    for (int d = 0; d < 3; d++)
        for (int ear = 0; ear < 2; ear++)
            for (int k = 0; k < TB_HRIR_TAPS; k++)
                e->scH[d][ear][k] = tab[d][ear][TB_HRIR_TAPS - 1 - k];
    for (int sp = 0; sp < 2; sp++)
        for (int j = 0; j < SC_REFL; j++) e->scD[sp][j] = (int)lround(sc_refl[j].ms[sp] * 0.001 * fs);
    e->kScHP = onepole_k(fs, 1.0 / (2 * TB_PI * 400.0), 1);
    e->kScLP = onepole_k(fs, 1.0 / (2 * TB_PI * 7000.0), 1);
}

static void scene_reset(tb_engine *e) {
    e->scAmt = 0.f;
    memset(e->scHist, 0, sizeof(e->scHist));
    memset(e->scDly, 0, sizeof(e->scDly));
    e->scHP = e->scHP2 = e->scLP = 0.f;
}

// Two dot products over the same window. Reordering the sums is allowed here (and only here) so the compiler can
// use SIMD: the result differs from the strict order by rounding only.
static inline void scene_dot2(const float *restrict hn, const float *restrict hf, const float *restrict w, int T,
                              float *near, float *far) {
#pragma clang fp reassociate(on)
    float a = 0.f, b = 0.f;
    for (int k = 0; k < T; k++) { a += hn[k] * w[k]; b += hf[k] * w[k]; }
    *near = a;
    *far = b;
}

static void stage_scene(tb_engine *e, float *L, float *R, int n) {
    if (!e->scAvail || (e->scAmt == 0.f && e->scAmtTgt == 0.f)) return;
    const int T = TB_HRIR_TAPS;
    float g[SC_REFL];
    for (int j = 0; j < SC_REFL; j++) g[j] = db2lin(sc_refl[j].db);
    for (int i = 0; i < n; i++) {
        e->scAmt += (e->scAmtTgt - e->scAmt) * e->kSmooth;
        if (e->scAmtTgt == 0.f && e->scAmt < 1e-5f) { scene_reset(e); return; }
        const float a = e->scAmt;
        float l = L[i], r = R[i];
        // the side signal, band-limited (two one-pole high-passes at 400 Hz, a low-pass at 7 kHz), feeds the reflections
        const float side = 0.5f * (l - r);
        e->scHP += (side - e->scHP) * e->kScHP;
        const float h1 = side - e->scHP;
        e->scHP2 += (h1 - e->scHP2) * e->kScHP;
        e->scLP += ((h1 - e->scHP2) - e->scLP) * e->kScLP;
        e->scDly[e->scPos] = e->scLP;
        float x[6] = {0};
        for (int j = 0; j < SC_REFL; j++) {
            for (int sp = 0; sp < 2; sp++) {
                const int side_ = sc_refl[j].same ? sp : 1 - sp;
                const float v = e->scDly[(e->scPos - e->scD[sp][j]) & (SC_DLY - 1)];
                x[sc_refl[j].dir * 2 + side_] += g[j] * (sp == 0 ? v : -v);     // left speaker +S, right -S
            }
        }
        for (int c = 0; c < 6; c++) x[c] *= a;
        // through the head responses: each cluster reaches its own side's ear directly, the other one round the head
        const int hp = e->scHPos;
        float addL = 0.f, addR = 0.f;
        for (int c = 0; c < 6; c++) {
            e->scHist[c][hp] = e->scHist[c][hp + T] = x[c];
            const float *w = &e->scHist[c][hp + 1];
            const float *hn = e->scH[c >> 1][0], *hf = e->scH[c >> 1][1];
            float near, far;
            scene_dot2(hn, hf, w, T, &near, &far);
            if ((c & 1) == 0) { addL += near; addR += far; } else { addR += near; addL += far; }
        }
        e->scHPos = (hp + 1) % T;
        e->scPos = (e->scPos + 1) & (SC_DLY - 1);
        const float mm = SC_MID_G * 0.5f * (addL + addR), ss = SC_SIDE_G * 0.5f * (addL - addR);
        L[i] = l + mm + ss;
        R[i] = r + mm - ss;
    }
}

static void stage_stereo(tb_engine *e, float *L, float *R, int n) {
    for (int i = 0; i < n; i++) {
        e->width += (e->widthTgt - e->width) * e->kSmooth;
        e->spat += (e->spatTgt - e->spat) * e->kSmooth;
        float l = L[i], r = R[i];
        // width on the side channel above ~150 Hz (bass stays centred)
        float mid = 0.5f * (l + r), side = 0.5f * (l - r);
        e->sideLP += (side - e->sideLP) * e->kSide;
        float sideHi = side - e->sideLP;
        side += (e->width - 1.f) * sideHi;
        // widener: y = s + g * shadow(y delayed by the far-ear path). The side signal then carries the inverse of
        // the crosstalk between two close speakers, so each ear hears more of its own channel. Feedback gain stays
        // below 1 (g <= 0.8, the shadow low-pass <= 1), so it is stable for any input.
        e->spr += (e->sprTgt - e->spr) * e->kSmooth;
        if (e->spr > 1e-5f || e->sprTgt > 0.f) {
            float sb = svf_tick(&e->sprHP, &e->sprHPs, side);
            sb = svf_tick(&e->sprLP, &e->sprLPs, sb);
            float pos = (float)e->sprPos - e->sprD;
            while (pos < 0.f) pos += SPR_CAP;
            int i0 = (int)pos;
            float fr = pos - (float)i0;
            float yd = e->sprBuf[i0 & (SPR_CAP - 1)] * (1.f - fr) + e->sprBuf[(i0 + 1) & (SPR_CAP - 1)] * fr;
            e->sprShadow += (yd - e->sprShadow) * e->kSprShadow;
            float y = sb + e->sprG * e->sprShadow;
            e->sprBuf[e->sprPos] = y;
            e->sprPos = (e->sprPos + 1) & (SPR_CAP - 1);
            side += e->spr * (y - sb);
        } else if (e->spr != 0.f) {
            e->spr = 0.f;
            memset(&e->sprHPs, 0, sizeof(e->sprHPs));
            memset(&e->sprLPs, 0, sizeof(e->sprLPs));
            memset(e->sprBuf, 0, sizeof(e->sprBuf));
            e->sprShadow = 0.f;
        }
        l = mid + side;
        r = mid - side;
        // headphones: each ear also hears the other speaker, a little later and darker
        e->cfLP[0] += (l - e->cfLP[0]) * e->kCf;
        e->cfLP[1] += (r - e->cfLP[1]) * e->kCf;
        int wp = e->itdPos;
        e->itd[0][wp] = e->cfLP[0];
        e->itd[1][wp] = e->cfLP[1];
        int rp = (wp - e->itdN + ITD_CAP) % ITD_CAP;
        e->itdPos = (wp + 1) % ITD_CAP;
        float c = 0.45f * e->spat;
        float ol = l + c * e->itd[1][rp];
        float or_ = r + c * e->itd[0][rp];
        // keep mono bass level: low shelf of -20log(1+c)
        float cut = 1.f - 1.f / (1.f + c);
        e->cfComp[0] += (ol - e->cfComp[0]) * e->kCf;
        e->cfComp[1] += (or_ - e->cfComp[1]) * e->kCf;
        L[i] = ol - cut * e->cfComp[0];
        R[i] = or_ - cut * e->cfComp[1];
    }
}

static void stage_ambience(tb_engine *e, float *L, float *R, int n) {
    static const float erG[6] = {0.42f, 0.36f, 0.30f, 0.24f, 0.18f, 0.13f};
    for (int i = 0; i < n; i++) {
        e->amb += (e->ambTgt - e->amb) * e->kSmooth;
        int p = e->erPos;
        e->er[2 * p] = L[i];
        e->er[2 * p + 1] = R[i];
        float el = 0.f, er = 0.f;
        for (int t = 0; t < 6; t++) {
            int srcL = (t & 1) ? 0 : 1;          // alternate sides
            int pl = (p - e->erTapL[t]) & (ER_CAP - 1);
            int pr = (p - e->erTapR[t]) & (ER_CAP - 1);
            el += erG[t] * e->er[2 * pl + srcL];
            er += erG[t] * e->er[2 * pr + (1 - srcL)];
        }
        e->erPos = (p + 1) & (ER_CAP - 1);
        e->erLP[0] += (el - e->erLP[0]) * e->kErLP;
        e->erLP[1] += (er - e->erLP[1]) * e->kErLP;
        el = e->erLP[0];
        er = e->erLP[1];

        float y[4];
        for (int k = 0; k < 4; k++) {
            int rp = (e->fdnPos[k] - e->fdnLen[k] + FDN_CAP) % FDN_CAP;
            y[k] = e->fdn[k][rp];
        }
        float a = y[0] + y[1], b = y[0] - y[1], c = y[2] + y[3], d = y[2] - y[3];
        float mx[4] = {0.5f * (a + c), 0.5f * (b + d), 0.5f * (a - c), 0.5f * (b - d)};
        float inp[4] = {el, er, el, er};
        for (int k = 0; k < 4; k++) {
            float v = mx[k] * e->fdnG[k];
            e->fdnLP[k] += (v - e->fdnLP[k]) * e->kFdnLP;
            e->fdn[k][e->fdnPos[k]] = e->fdnLP[k] + 0.35f * inp[k];
            e->fdnPos[k] = (e->fdnPos[k] + 1) % FDN_CAP;
        }
        float wl = 0.55f * el + 0.30f * (y[0] + y[2]);
        float wr = 0.55f * er + 0.30f * (y[1] + y[3]);
        e->wetHP[0] += (wl - e->wetHP[0]) * e->kWetHP;
        e->wetHP[1] += (wr - e->wetHP[1]) * e->kWetHP;
        wl -= e->wetHP[0];
        wr -= e->wetHP[1];
        float g = 0.55f * e->amb;
        L[i] += g * wl;
        R[i] += g * wr;
    }
}

static float stage_comp(tb_engine *e, float *L, float *R, int n) {
    e->comp += (e->compTgt - e->comp) * e->kBlock;
    if (e->compTgt < 0.003f && e->comp < 0.003f) {
        e->comp = 0.f;
        e->compGs = 0.f;
        return 0.f;
    }
    const float amt = e->comp;
    const float T = -10.f - 20.f * amt;
    const float ratio = 1.f + 3.f * amt;
    const float knee = 8.f;
    const float slope = 1.f / ratio - 1.f;
    const float makeup = 0.35f * (-T) * (1.f - 1.f / ratio);
    float minG = 0.f;
    for (int i = 0; i < n; i++) {
        float x = fmaxf3(fabsf(L[i]), fabsf(R[i]));
        float xdb = lin2db(x);
        float over = xdb - T;
        float gc;
        if (2.f * over < -knee) gc = 0.f;
        else if (2.f * fabsf(over) <= knee) { float t = over + knee * 0.5f; gc = slope * t * t / (2.f * knee); }
        else gc = slope * over;
        if (gc < e->compGs) e->compGs = e->kAtt * e->compGs + (1.f - e->kAtt) * gc;
        else e->compGs = e->kRel * e->compGs + (1.f - e->kRel) * gc;
        if (e->compGs < minG) minG = e->compGs;
        float g = db2lin(e->compGs + makeup);
        L[i] *= g;
        R[i] *= g;
    }
    return minG;
}

/// Last line of defence: if a filter ever blew up, clear every state and output silence for this block.
static void recover(tb_engine *e, float *outL, float *outR, int n) {
    memset(e->hpfS, 0, sizeof(e->hpfS));
    memset(e->vbLPs, 0, sizeof(e->vbLPs));
    memset(&e->vbSrcHPs, 0, sizeof(e->vbSrcHPs));
    memset(e->vbHPs, 0, sizeof(e->vbHPs));
    memset(e->vbLP2s, 0, sizeof(e->vbLP2s));
    e->vbEnv = e->vbEnvS = 0.f;
    memset(e->bs, 0, sizeof(e->bs));
    memset(e->exHPs, 0, sizeof(e->exHPs));
    memset(e->exHP2s, 0, sizeof(e->exHP2s));
    e->exEnv[0] = e->exEnv[1] = 0.f;
    e->sideLP = 0.f;
    memset(&e->sprHPs, 0, sizeof(e->sprHPs));
    memset(&e->sprLPs, 0, sizeof(e->sprLPs));
    memset(e->sprBuf, 0, sizeof(e->sprBuf));
    e->sprShadow = 0.f;
    e->cfLP[0] = e->cfLP[1] = e->cfComp[0] = e->cfComp[1] = 0.f;
    memset(e->itd, 0, sizeof(e->itd));
    memset(e->er, 0, sizeof(float) * ER_CAP * 2);
    for (int k = 0; k < 4; k++) { memset(e->fdn[k], 0, sizeof(float) * FDN_CAP); e->fdnLP[k] = 0.f; }
    e->erLP[0] = e->erLP[1] = e->wetHP[0] = e->wetHP[1] = 0.f;
    e->compGs = 0.f;
    memset(e->dlL, 0, sizeof(e->dlL));
    memset(e->dlR, 0, sizeof(e->dlR));
    for (int i = 0; i < n; i++) outL[i] = outR[i] = 0.f;
}

// ---------------------------------------------------------------- main entry
static void process_block(tb_engine *e, const float *inL, const float *inR, float *outL, float *outR, int n,
                          int listenOnly) {
    float L[TB_BLOCK], R[TB_BLOCK];
    take_params(e);
    ring_write(e, 0, inL, inR, n);

    float inPk = 0.f, inSq = 0.f;
    for (int i = 0; i < n; i++) {
        float l = inL[i], r = inR[i];
        l = sane(l);                 // NaN / Inf guard: a broken source must not poison the filters
        r = sane(r);
        float a = fmaxf3(fabsf(l), fabsf(r));
        if (a > inPk) inPk = a;
        inSq += 0.5f * (l * l + r * r);
        e->pre += (e->preTgt - e->pre) * e->kSmooth;
        L[i] = l * e->pre;
        R[i] = r * e->pre;
    }

    e->vbAmt += (e->vbAmtTgt - e->vbAmt) * e->kBlock;
    e->exAmt += (e->exAmtTgt - e->exAmt) * e->kBlock;
    stage_bass_and_hpf(e, L, R, n);
    stage_eq(e, L, R, n);
    stage_exciter(e, L, R, n);
    stage_stereo(e, L, R, n);
    stage_scene(e, L, R, n);
    stage_ambience(e, L, R, n);
    for (int i = 0; i < n; i++) {
        e->bal += (e->balTgt - e->bal) * e->kSmooth;
        L[i] *= e->bal > 0.f ? 1.f - e->bal : 1.f;
        R[i] *= e->bal < 0.f ? 1.f + e->bal : 1.f;
    }
    float compMin = stage_comp(e, L, R, n);

    // limiter (look-ahead W frames: peak hold -> release -> box average; output delayed W-1)
    const int W = e->W;
    const uint32_t D = (uint32_t)(W - 1);
    float limMin = 1.f;
    const int programOn = !listenOnly && !atomic_load_explicit(&e->programMute, memory_order_relaxed);
    const int toneOn = atomic_load_explicit(&e->toneActive, memory_order_relaxed);
    const uint64_t qPending = atomic_load_explicit(&e->qW, memory_order_acquire) - atomic_load_explicit(&e->qR, memory_order_relaxed);
    const float progTgt = (programOn && !toneOn && qPending == 0) ? 1.f : 0.f;
    float progStep = (float)(1.0 / (0.020 * e->fs));
    for (int i = 0; i < n; i++) {
        e->outG += (e->outTgt - e->outG) * e->kSmooth;
        float l = L[i] * e->outG, r = R[i] * e->outG;
        float pk = fmaxf3(fabsf(l), fabsf(r));
        // the look-ahead limiter holds every sample at the ceiling (the box average of the held gain reaches the
        // peak's requirement by the time the peak leaves the delay line)
        const float limCeil = e->ceil;
        float req = pk > limCeil ? limCeil / pk : 1.f;
        float g = lim_step(&e->lim, req, W, e->kLimRel);
        if (g < limMin) limMin = g;

        // the original for "Hold: original": its level-matching gain is applied before the delay, and when it
        // raises the level the same look-ahead limiter holds the same ceiling (never a clipper on the reference)
        if (e->dryG != e->dryGTgt) {
            // snap once a step no longer moves the float (otherwise it stalls ~1e-4 short of 1 and the original
            // never returns to bit-exact)
            float next = e->dryG + (e->dryGTgt - e->dryG) * e->kSmooth;
            e->dryG = (next == e->dryG || fabsf(e->dryGTgt - next) < 1e-6f) ? e->dryGTgt : next;
        }
        float dIn = sane(inL[i]), dInR = sane(inR[i]);
        if (e->dryG != 1.f) { dIn *= e->dryG; dInR *= e->dryG; }     // exactly 1 keeps the bypass bit-exact
        float gd = 1.f;
        if (e->dryG > 1.f || e->dryLimOn) {
            float dpk = e->dryG > 1.f ? fmaxf3(fabsf(dIn), fabsf(dInR)) : 0.f;
            gd = lim_step(&e->dryLim, dpk > limCeil ? limCeil / dpk : 1.f, W, e->kLimRel);
            e->dryLimOn = 1;
            if (e->dryG <= 1.f && e->dryLim.rel > 0.9999f) {   // released: back to the exact, untouched original
                lim_reset(&e->dryLim, W);
                e->dryLimOn = 0;
                gd = 1.f;
            }
        }

        uint32_t wp = e->dlPos & LIM_MASK, rp = (e->dlPos - D) & LIM_MASK;
        e->dlPos++;
        e->dlL[wp] = l;
        e->dlR[wp] = r;
        e->dryL[wp] = dIn;
        e->dryR[wp] = dInR;
        float wl = softclip(e->dlL[rp] * g, e->ceil * 1.047f), wr = softclip(e->dlR[rp] * g, e->ceil * 1.047f);
        float dl = e->dryL[rp], dr = e->dryR[rp];
        if (gd != 1.f) { dl *= gd; dr *= gd; }

        if (e->wet < e->wetTgt) { e->wet += e->wetStep; if (e->wet > e->wetTgt) e->wet = e->wetTgt; }
        else if (e->wet > e->wetTgt) { e->wet -= e->wetStep; if (e->wet < e->wetTgt) e->wet = e->wetTgt; }
        float ol = e->wet * wl + (1.f - e->wet) * dl;
        float or_ = e->wet * wr + (1.f - e->wet) * dr;

        if (e->prog < progTgt) { e->prog += progStep; if (e->prog > 1.f) e->prog = 1.f; }
        else if (e->prog > progTgt) { e->prog -= progStep; if (e->prog < 0.f) e->prog = 0.f; }
        outL[i] = ol * e->prog;
        outR[i] = or_ * e->prog;
    }
    // the final safety: the limiter already holds the ceiling, this only catches rounding
    for (int i = 0; i < n; i++) {
        outL[i] = clampf(outL[i], -1.f, 1.f);
        outR[i] = clampf(outR[i], -1.f, 1.f);
    }

    // test generator (unprocessed, after the program)
    {
        float lvlTgt = toneOn ? db2lin(atomic_load_explicit(&e->toneLevelDb, memory_order_relaxed)) : 0.f;
        int mask = atomic_load_explicit(&e->toneMask, memory_order_relaxed);
        int pulsed = atomic_load_explicit(&e->tonePulsed, memory_order_relaxed);
        double w = 2.0 * TB_PI * atomic_load_explicit(&e->toneFreq, memory_order_relaxed) / e->fs;
        float glT = (mask & 1) ? 1.f : 0.f, grT = (mask & 2) ? 1.f : 0.f;
        const float kLvl = onepole_k(e->fs, 0.015, 1);
        const double period = 0.5 * e->fs, onLen = 0.3 * e->fs, ramp = 0.015 * e->fs;
        if (toneOn || e->toneLvl > 1e-7f) {
            for (int i = 0; i < n; i++) {
                e->toneLvl += (lvlTgt - e->toneLvl) * kLvl;
                e->toneGL += (glT - e->toneGL) * kLvl;
                e->toneGR += (grT - e->toneGR) * kLvl;
                float env = 1.f;
                if (pulsed) {
                    double t = fmod((double)e->toneT, period);
                    if (t >= onLen) env = 0.f;
                    else if (t < ramp) env = (float)(0.5 - 0.5 * cos(TB_PI * t / ramp));
                    else if (t > onLen - ramp) env = (float)(0.5 - 0.5 * cos(TB_PI * (onLen - t) / ramp));
                }
                e->toneT++;
                e->tonePhase += w;
                if (e->tonePhase > 2.0 * TB_PI) e->tonePhase -= 2.0 * TB_PI;
                float s = (float)sin(e->tonePhase) * e->toneLvl * env;
                outL[i] += s * e->toneGL;
                outR[i] += s * e->toneGR;
            }
        } else {
            e->toneT = 0;
            e->tonePhase = 0;
        }
        if (qPending > 0) {
            uint64_t r = atomic_load_explicit(&e->qR, memory_order_relaxed);
            int m = qPending < (uint64_t)n ? (int)qPending : n;
            for (int i = 0; i < m; i++) {
                size_t p = (size_t)((r + (uint64_t)i) & (QUEUE_FRAMES - 1)) * 2;
                outL[i] += e->queue[p];
                outR[i] += e->queue[p + 1];
            }
            atomic_store_explicit(&e->qR, r + (uint64_t)m, memory_order_release);
        }
    }

    if (!isfinite(outL[0] + outL[n - 1] + outR[0] + outR[n - 1])) recover(e, outL, outR, n);
    ring_write(e, 1, outL, outR, n);
    float outPk = 0.f, outSq = 0.f;
    for (int i = 0; i < n; i++) {
        float a = fmaxf3(fabsf(outL[i]), fabsf(outR[i]));
        if (a > outPk) outPk = a;
        outSq += 0.5f * (outL[i] * outL[i] + outR[i] * outR[i]);
    }
    atomic_store_explicit(&e->mInPeak, inPk, memory_order_relaxed);
    atomic_store_explicit(&e->mInRms, sqrtf(inSq / (float)n), memory_order_relaxed);
    atomic_store_explicit(&e->mOutPeak, outPk, memory_order_relaxed);
    atomic_store_explicit(&e->mOutRms, sqrtf(outSq / (float)n), memory_order_relaxed);
    atomic_store_explicit(&e->mComp, compMin, memory_order_relaxed);
    atomic_store_explicit(&e->mLim, lin2db(limMin), memory_order_relaxed);
    {
        float hold = atomic_load_explicit(&e->mLimHold, memory_order_relaxed);
        float now = lin2db(limMin);
        if (now < hold) atomic_store_explicit(&e->mLimHold, now, memory_order_relaxed);
    }
    atomic_store_explicit(&e->mWet, e->wet, memory_order_relaxed);
    atomic_store_explicit(&e->mProg, e->prog, memory_order_relaxed);
}

void tb_process_ex(tb_engine *e, const float *inL, const float *inR, float *outL, float *outR, int frames,
                   int listenOnly) {
    if (!e) return;
    int off = 0;
    while (off < frames) {
        int n = frames - off < TB_BLOCK ? frames - off : TB_BLOCK;
        process_block(e, inL + off, inR + off, outL + off, outR + off, n, listenOnly);
        off += n;
    }
}

void tb_process(tb_engine *e, const float *inL, const float *inR, float *outL, float *outR, int frames) {
    tb_process_ex(e, inL, inR, outL, outR, frames, 0);
}

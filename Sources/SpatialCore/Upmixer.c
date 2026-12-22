//
//  Upmixer.c
//
//  Splits a stereo mix into centre, hard-panned and ambient parts per frequency band, then
//  spreads them over a 7.1.4 bed. All splits are amplitude-complementary, so at zero
//  settings the front pair reproduces the input exactly.
//

#include "include/SpatialCore.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Signals that come out of the frequency domain.
enum { B_L, B_R, B_C, B_LFE, B_SL, B_SR, B_AL, B_AR, B_HL, B_HR, B_COUNT };

typedef struct {
    float *buf;
    uint32_t len, pos;
} delay_line;

typedef struct {
    delay_line pre, ap[2];
} decorrelator;

// Eight-line feedback delay network. One line per side, rear and ceiling speaker, so the
// tail reaches the listener from all around instead of from the front.
enum { FDN = 8 };
typedef struct {
    delay_line line[FDN];
    float damp[FDN];
    float gain[FDN];
    float decay, dampCoef, hpCoef, hpL, hpR;
} room_reverb;

struct ssa_upmixer {
    double fs;
    uint32_t n, hop, bins, fill;
    vDSP_Length log2n;
    FFTSetup fft;
    float *window, *frame;
    float *inL, *inR;                 // last n input frames
    float *ola[B_COUNT];              // overlap-add accumulators, n long
    float *ready[B_COUNT];            // finished output for the current hop
    DSPSplitComplex XL, XR, Y;
    float *pll, *prr, *plrRe, *plrIm; // smoothed covariance per bin
    float *bassGuard, *heightTilt;    // fixed per-bin weights
    float *lowEnd;                    // LFE low-pass
    float *tone, *tonePos;            // equaliser gain, and position between two tone bands
    float *mL, *mR, *cen, *hardL, *hardR, *scratch;
    float covAlpha;
    decorrelator dec[8];              // sides, rears, front heights, rear heights
    room_reverb room;
    bool wide;
    float surround;
    float *frontCut, *lfeGain;        // crossover of the wide mode
    delay_line late[2];               // surrounds arrive after the front
};

static bool delay_init(delay_line *d, uint32_t len) {
    d->len = len < 1 ? 1 : len;
    d->pos = 0;
    d->buf = calloc(d->len, sizeof(float));
    return d->buf != NULL;
}

static inline float decorrelate(decorrelator *d, float x) {
    float y = d->pre.buf[d->pre.pos];
    d->pre.buf[d->pre.pos] = x;
    if (++d->pre.pos == d->pre.len) d->pre.pos = 0;
    for (int i = 0; i < 2; i++) {
        delay_line *a = &d->ap[i];
        const float g = 0.55f;
        float z = a->buf[a->pos];
        float v = y - g * z;
        a->buf[a->pos] = v;
        if (++a->pos == a->len) a->pos = 0;
        y = z + g * v;
    }
    return y;
}

static void room_set_decay(room_reverb *r, double fs, float seconds) {
    if (seconds == r->decay) return;
    r->decay = seconds;
    float t = seconds < 0.1f ? 0.1f : (seconds > 5 ? 5 : seconds);
    for (int i = 0; i < FDN; i++)
        r->gain[i] = powf(10.0f, -3.0f * (float)r->line[i].len / (t * (float)fs));
}

static inline void room_tick(room_reverb *r, float l, float room_r, float *out) {
    // The low end stays dry, otherwise bass notes smear.
    r->hpL += r->hpCoef * (l - r->hpL);
    r->hpR += r->hpCoef * (room_r - r->hpR);
    const float inL = 0.35f * (l - r->hpL), inR = 0.35f * (room_r - r->hpR);

    float x[FDN];
    for (int i = 0; i < FDN; i++) {
        float y = r->line[i].buf[r->line[i].pos];
        r->damp[i] += r->dampCoef * (y - r->damp[i]);
        out[i] = r->damp[i];
        x[i] = r->damp[i] * r->gain[i];
    }
    // Fast Hadamard transform: energy-preserving mixing between all lines.
    for (int span = 1; span < FDN; span <<= 1)
        for (int i = 0; i < FDN; i += span << 1)
            for (int j = i; j < i + span; j++) {
                float a = x[j], b = x[j + span];
                x[j] = a + b;
                x[j + span] = a - b;
            }
    for (int i = 0; i < FDN; i++) {
        delay_line *d = &r->line[i];
        // The tiny offset keeps the loop out of denormal range during silence.
        d->buf[d->pos] = x[i] * 0.35355339f + ((i & 1) ? inR : inL) + 1e-18f;
        if (++d->pos == d->len) d->pos = 0;
    }
}

// Linear interpolation in a table with rising x.
static float lookup(const float (*t)[2], int n, float x) {
    if (x <= t[0][0]) return t[0][1];
    for (int i = 1; i < n; i++)
        if (x < t[i][0]) return t[i - 1][1] + (t[i][1] - t[i - 1][1]) * (x - t[i - 1][0]) / (t[i][0] - t[i - 1][0]);
    return t[n - 1][1];
}

static float smoothstep(float lo, float hi, float x) {
    float t = (x - lo) / (hi - lo);
    t = t < 0 ? 0 : (t > 1 ? 1 : t);
    return t * t * (3 - 2 * t);
}

ssa_upmixer *ssa_upmixer_create(double fs) {
    if (!(fs >= 8000 && fs <= 384000)) return NULL;
    ssa_upmixer *u = calloc(1, sizeof *u);
    if (!u) return NULL;
    u->fs = fs;
    // About 43 ms of context at any sample rate.
    u->log2n = (vDSP_Length)lround(log2(2048.0 * fs / 48000.0));
    if (u->log2n < 8) u->log2n = 8;
    u->n = 1u << u->log2n;
    u->hop = u->n / 4;
    u->bins = u->n / 2;
    u->fft = vDSP_create_fftsetup(u->log2n, kFFTRadix2);

    float **full[] = { &u->window, &u->frame, &u->inL, &u->inR };
    bool ok = u->fft != NULL;
    for (size_t i = 0; i < sizeof full / sizeof *full; i++)
        ok &= (*full[i] = calloc(u->n, sizeof(float))) != NULL;
    for (int b = 0; b < B_COUNT; b++) {
        ok &= (u->ola[b] = calloc(u->n, sizeof(float))) != NULL;
        ok &= (u->ready[b] = calloc(u->hop, sizeof(float))) != NULL;
    }
    float **half[] = { &u->XL.realp, &u->XL.imagp, &u->XR.realp, &u->XR.imagp, &u->Y.realp, &u->Y.imagp,
                       &u->pll, &u->prr, &u->plrRe, &u->plrIm, &u->bassGuard, &u->heightTilt,
                       &u->frontCut, &u->lfeGain, &u->lowEnd, &u->tone, &u->tonePos, &u->mL, &u->mR, &u->cen, &u->hardL, &u->hardR, &u->scratch };
    for (size_t i = 0; i < sizeof half / sizeof *half; i++)
        ok &= (*half[i] = calloc(u->bins, sizeof(float))) != NULL;

    // Mutually prime-ish delays, so no two speakers carry the same ambience.
    static const float ms[8][3] = {
        { 11.3f, 3.11f, 7.43f }, { 12.7f, 3.47f, 6.89f },   // Ls  Rs
        { 19.1f, 4.03f, 9.17f }, { 21.7f, 4.49f, 8.53f },   // Lrs Rrs
        {  7.9f, 2.63f, 5.81f }, {  8.9f, 2.89f, 5.39f },   // Ltf Rtf
        { 15.3f, 3.67f, 7.97f }, { 16.9f, 3.91f, 8.21f },   // Ltr Rtr
    };
    for (int i = 0; i < 8; i++) {
        ok &= delay_init(&u->dec[i].pre, (uint32_t)(ms[i][0] * fs / 1000));
        ok &= delay_init(&u->dec[i].ap[0], (uint32_t)(ms[i][1] * fs / 1000));
        ok &= delay_init(&u->dec[i].ap[1], (uint32_t)(ms[i][2] * fs / 1000));
    }
    static const float roomMs[FDN] = { 23.1f, 24.7f, 31.3f, 33.7f, 27.9f, 29.3f, 37.1f, 41.9f };
    for (int i = 0; i < FDN; i++)
        ok &= delay_init(&u->room.line[i], (uint32_t)(roomMs[i] * fs / 1000));
    for (int i = 0; i < 2; i++) ok &= delay_init(&u->late[i], (uint32_t)(4.96 * fs / 1000));
    if (!ok) { ssa_upmixer_destroy(u); return NULL; }
    room_set_decay(&u->room, fs, 0.4f);
    u->room.dampCoef = 1.0f - expf(-2.0f * (float)M_PI * 6000.0f / (float)fs);
    u->room.hpCoef = 1.0f - expf(-2.0f * (float)M_PI * 180.0f / (float)fs);

    // Periodic square-root Hann, used for analysis and synthesis. At 75 % overlap the
    // products sum to 2, and vDSP's real FFT round trip scales by 2n.
    for (uint32_t i = 0; i < u->n; i++)
        u->window[i] = (float)sin(M_PI * i / u->n);
    for (uint32_t k = 0; k < u->bins; k++) {
        float f = (float)(k * fs / u->n);
        u->bassGuard[k] = smoothstep(90, 220, f);
        u->heightTilt[k] = 0.25f + 0.75f * smoothstep(400, 3500, f);
        // A filter here has no delay, so the LFE adds to the bass of the other speakers.
        // One that lags cancels it instead.
        static const float cut[][2] = { { 30, -17.9f }, { 50, -11 }, { 70, -7.5f }, { 90, -5 }, { 110, -3.8f }, { 130, -2.9f },
                                        { 160, -2 }, { 200, -1.4f }, { 300, -0.7f }, { 500, -0.3f }, { 900, 0 } };
        static const float bass[][2] = { { 30, 1.8f }, { 50, 1.3f }, { 70, 0.8f }, { 90, 0.6f }, { 110, 0 }, { 160, -0.3f },
                                         { 200, -0.6f }, { 500, -1 } };
        u->frontCut[k] = powf(10, lookup(cut, 11, f) / 20);
        u->lfeGain[k] = powf(10, lookup(bass, 8, f) / 20);
        u->lowEnd[k] = 1.0f - smoothstep(60, 160, f);
        u->tone[k] = 1.0f;
        float pos = 2.0f * log2f(fmaxf(f, 1.0f) / ssa_tone_frequency(0));
        u->tonePos[k] = fminf(SSA_TONE_BANDS - 1.001f, fmaxf(0, pos));
    }
    u->covAlpha = 1.0f - expf(-(float)u->hop / (0.09f * (float)fs));
    return u;
}

void ssa_upmixer_destroy(ssa_upmixer *u) {
    if (!u) return;
    if (u->fft) vDSP_destroy_fftsetup(u->fft);
    float *all[] = { u->window, u->frame, u->inL, u->inR, u->XL.realp, u->XL.imagp, u->XR.realp, u->XR.imagp,
                     u->Y.realp, u->Y.imagp, u->pll, u->prr, u->plrRe, u->plrIm, u->bassGuard, u->heightTilt,
                     u->frontCut, u->lfeGain, u->lowEnd, u->tone, u->tonePos, u->mL, u->mR, u->cen, u->hardL, u->hardR, u->scratch };
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) free(all[i]);
    for (int b = 0; b < B_COUNT; b++) { free(u->ola[b]); free(u->ready[b]); }
    for (int i = 0; i < 2; i++) free(u->late[i].buf);
    for (int i = 0; i < 8; i++) {
        free(u->dec[i].pre.buf);
        free(u->dec[i].ap[0].buf);
        free(u->dec[i].ap[1].buf);
        free(u->room.line[i].buf);
    }
    free(u);
}

float ssa_tone_frequency(uint32_t band) { return 31.25f * exp2f(0.5f * (float)band); }

void ssa_upmixer_set_tone(ssa_upmixer *u, const float *gains) {
    for (uint32_t k = 0; k < u->bins; k++) {
        const int b = (int)u->tonePos[k];
        const float t = u->tonePos[k] - (float)b;
        u->scratch[k] = (gains[b] + t * (gains[b + 1] - gains[b])) * 0.115129255f; // dB to nepers
    }
    const int n = (int)u->bins;
    vvexpf(u->tone, u->scratch, &n);
}

uint32_t ssa_upmixer_latency(const ssa_upmixer *u) { return u->n; }

static void analyse(ssa_upmixer *u, const float *in, DSPSplitComplex *X) {
    vDSP_vmul(in, 1, u->window, 1, u->frame, 1, u->n);
    vDSP_ctoz((const DSPComplex *)u->frame, 2, X, 1, u->bins);
    vDSP_fft_zrip(u->fft, X, 1, u->log2n, kFFTDirection_Forward);
}

static void synthesise(ssa_upmixer *u, int band) {
    vDSP_fft_zrip(u->fft, &u->Y, 1, u->log2n, kFFTDirection_Inverse);
    vDSP_ztoc(&u->Y, 1, (DSPComplex *)u->frame, 2, u->bins);
    float scale = 1.0f / (4.0f * (float)u->n); // 2n from the FFT, 2 from the overlap
    vDSP_vsmul(u->frame, 1, &scale, u->frame, 1, u->n);
    float *ola = u->ola[band];
    vDSP_vma(u->frame, 1, u->window, 1, ola, 1, ola, 1, u->n);
    memcpy(u->ready[band], ola, u->hop * sizeof(float));
    memmove(ola, ola + u->hop, (u->n - u->hop) * sizeof(float));
    memset(ola + u->n - u->hop, 0, u->hop * sizeof(float));
}

void ssa_upmixer_set_wide(ssa_upmixer *u, bool wide, float surround) {
    u->wide = wide;
    u->surround = surround;
}

static void delay_clear(delay_line *d) { memset(d->buf, 0, d->len * sizeof(float)); }

void ssa_upmixer_reset(ssa_upmixer *u) {
    memset(u->inL, 0, u->n * sizeof(float));
    memset(u->inR, 0, u->n * sizeof(float));
    for (int b = 0; b < B_COUNT; b++) {
        memset(u->ola[b], 0, u->n * sizeof(float));
        memset(u->ready[b], 0, u->hop * sizeof(float));
    }
    for (int i = 0; i < 2; i++) delay_clear(&u->late[i]);
    for (int i = 0; i < 8; i++) {
        delay_clear(&u->dec[i].pre);
        delay_clear(&u->dec[i].ap[0]);
        delay_clear(&u->dec[i].ap[1]);
        delay_clear(&u->room.line[i]);
    }
}

// The proportions below were measured on the stereo upmix of macOS 27.
static void transform_wide(ssa_upmixer *u) {
    // By how far a sound is panned: 0 centre, 1 fully to one side.
    static const float centre[][2] = { { 0, 0.99f }, { 0.105f, 0.939f }, { 0.22f, 0.86f }, { 0.342f, 0.766f }, { 0.47f, 0.671f },
                                       { 0.6f, 0.492f }, { 0.724f, 0.35f }, { 0.835f, 0.246f }, { 0.923f, 0.126f }, { 0.98f, 0.045f }, { 1, 0 } };
    static const float front[][2] = { { 0, 0.063f }, { 0.105f, 0.239f }, { 0.22f, 0.405f }, { 0.342f, 0.541f }, { 0.47f, 0.651f },
                                      { 0.6f, 0.803f }, { 0.724f, 0.891f }, { 0.835f, 0.938f }, { 0.923f, 0.977f }, { 0.98f, 0.989f }, { 1, 1 } };
    const uint32_t K = u->bins;
    const float *lr = u->XL.realp, *li = u->XL.imagp, *rr = u->XR.realp, *ri = u->XR.imagp;
    float *gFront = u->mL, *gCentre = u->cen, *gSurround = u->mR;
    for (uint32_t k = 1; k < K; k++) {
        const float pl = u->pll[k], pr = u->prr[k], re = u->plrRe[k], im = u->plrIm[k];
        const float diff = pl - pr, d = sqrtf(diff * diff + 4 * (re * re + im * im)) + 1e-12f;
        const float unrelated = fminf(1, fmaxf(0, pl + pr - d) / (pl + pr + 1e-12f));
        const float panned = fminf(1, fabsf(diff) / d);
        // Fitted, because averaging over a short time underestimates ambience.
        const float related = fmaxf(0, 1 - unrelated / 1.065f);
        const float g = re > 0 ? lookup(front, 11, panned) : 1; // opposite phase has no place in the middle
        gCentre[k] = re > 0 ? sqrtf(related) * lookup(centre, 11, panned) : 0;
        gFront[k] = sqrtf(g * g + (0.713f - g * g) * (1 - powf(related, 0.91f)));
        gSurround[k] = 0.586f * u->surround * powf(fminf(1, unrelated / 0.835f), 0.61f);
    }
    gCentre[0] = gFront[0] = gSurround[0] = 0;

    static const int bands[] = { B_L, B_R, B_C, B_LFE, B_AL, B_AR };
    for (int i = 0; i < 6; i++) {
        float *yr = u->Y.realp, *yi = u->Y.imagp;
        for (uint32_t k = 0; k < K; k++) {
            float gl = 0, gr = 0;
            const float cut = u->frontCut[k];
            switch (bands[i]) {
                case B_L: gl = cut * gFront[k]; break;
                case B_R: gr = cut * gFront[k]; break;
                case B_C: gl = gr = cut * (float)M_SQRT1_2 * gCentre[k]; break;
                case B_LFE: gl = gr = 0.5f * u->lfeGain[k]; break;
                case B_AL: gl = cut * gSurround[k]; break;
                case B_AR: gr = cut * gSurround[k]; break;
            }
            yr[k] = gl * lr[k] + gr * rr[k];
            yi[k] = gl * li[k] + gr * ri[k];
        }
        synthesise(u, bands[i]);
    }
}

static void transform(ssa_upmixer *u, const ssa_params *p) {
    const uint32_t K = u->bins;
    analyse(u, u->inL, &u->XL);
    analyse(u, u->inR, &u->XR);
    const float *lr = u->XL.realp, *li = u->XL.imagp, *rr = u->XR.realp, *ri = u->XR.imagp;
    const float a = u->covAlpha, eps = 1e-12f;

    for (uint32_t k = 1; k < K; k++) {
        u->pll[k] += a * (lr[k] * lr[k] + li[k] * li[k] - u->pll[k]);
        u->prr[k] += a * (rr[k] * rr[k] + ri[k] * ri[k] - u->prr[k]);
        u->plrRe[k] += a * (lr[k] * rr[k] + li[k] * ri[k] - u->plrRe[k]);
        u->plrIm[k] += a * (li[k] * rr[k] - lr[k] * ri[k] - u->plrIm[k]);

        if (u->wide) continue;
        const float pl = u->pll[k], pr = u->prr[k], re = u->plrRe[k], im = u->plrIm[k];
        const float diff = pl - pr;
        const float d = sqrtf(diff * diff + 4 * (re * re + im * im)) + eps;
        // The smaller eigenvalue of the covariance matrix is the power both channels
        // hold without sharing it: reverb, room tone, wide pads.
        const float amb = fmaxf(0, 0.5f * (pl + pr - d));
        // Sound that is in opposite phase left/right has no place in front of you either.
        const float anti = fmaxf(0, -re) / (sqrtf(pl * pr) + eps);
        const float guard = u->bassGuard[k];
        u->mL[k] = guard * fminf(1, fmaxf(amb / (pl + eps), anti));
        u->mR[k] = guard * fminf(1, fmaxf(amb / (pr + eps), anti));
        const float mid = fmaxf(0, 2 * re / d);
        u->cen[k] = mid * mid;
        const float side = diff / d;
        u->hardL[k] = side > 0 ? guard * side * side : 0;
        u->hardR[k] = side < 0 ? guard * side * side : 0;
    }
    if (u->wide) return transform_wide(u);
    // Bin 0 packs DC and Nyquist together. Keep both in front.
    u->mL[0] = u->mR[0] = u->cen[0] = u->hardL[0] = u->hardR[0] = 0;

    // Average neighbouring bins to avoid isolated flickering ones ("musical noise").
    float *masks[] = { u->mL, u->mR, u->cen, u->hardL, u->hardR };
    for (int m = 0; m < 5; m++) {
        float *x = masks[m], prev = x[0];
        for (uint32_t k = 1; k + 1 < K; k++) {
            float cur = x[k];
            x[k] = 0.25f * prev + 0.5f * cur + 0.25f * x[k + 1];
            prev = cur;
        }
    }

    // Take ambience out of the front only as far as it is played elsewhere.
    const float moved = fminf(0.75f, 0.45f * (p->surround + 0.5f * p->height));
    for (int band = 0; band < B_COUNT; band++) {
        float *yr = u->Y.realp, *yi = u->Y.imagp;
        for (uint32_t k = 0; k < K; k++) {
            const float dL = 1 - u->mL[k], dR = 1 - u->mR[k];           // direct shares
            const float c = 0.5f * p->center * u->cen[k];               // to the centre, from each side
            const float wl = p->wide * u->hardL[k], wr = p->wide * u->hardR[k];
            float gl = 0, gr = 0;
            switch (band) {
                case B_L: gl = 1 - moved * u->mL[k] - dL * (c + wl); gr = -dR * c; break;
                case B_R: gr = 1 - moved * u->mR[k] - dR * (c + wr); gl = -dL * c; break;
                case B_C: gl = (float)M_SQRT2 * dL * c; gr = (float)M_SQRT2 * dR * c; break;
                case B_LFE: gl = gr = 0.5f * p->lfe * u->lowEnd[k]; break;
                case B_SL: gl = dL * wl; break;
                case B_SR: gr = dR * wr; break;
                case B_AL: gl = u->mL[k] + p->reflect * dL * u->bassGuard[k]; break;
                case B_AR: gr = u->mR[k] + p->reflect * dR * u->bassGuard[k]; break;
                case B_HL: gl = u->heightTilt[k] * (u->mL[k] + p->reflect * dL * u->bassGuard[k]); break;
                case B_HR: gr = u->heightTilt[k] * (u->mR[k] + p->reflect * dR * u->bassGuard[k]); break;
            }
            gl *= u->tone[k];
            gr *= u->tone[k];
            yr[k] = gl * lr[k] + gr * rr[k];
            yi[k] = gl * li[k] + gr * ri[k];
        }
        synthesise(u, band);
    }
}

void ssa_upmixer_process(ssa_upmixer *u, const float *left, const float *right,
                         float *const *bed, uint32_t frames, const ssa_params *p) {
    const uint32_t tail = u->n - u->hop;
    room_set_decay(&u->room, u->fs, p->decay);
    uint32_t done = 0;
    while (done < frames) {
        uint32_t m = u->hop - u->fill;
        if (m > frames - done) m = frames - done;
        const uint32_t f = u->fill;

        if (u->wide) {
            static const int front[] = { B_L, B_R, B_C, B_LFE };
            for (int c = 0; c < 4; c++) memcpy(bed[c] + done, u->ready[front[c]] + f, m * sizeof(float));
            for (int c = 0; c < 2; c++)
                for (uint32_t i = 0; i < m; i++) {
                    delay_line *d = &u->late[c];
                    bed[SSA_LS + c][done + i] = d->buf[d->pos];
                    d->buf[d->pos] = u->ready[B_AL + c][f + i];
                    if (++d->pos == d->len) d->pos = 0;
                }
            for (int c = SSA_LRS; c < SSA_BED_CHANNELS; c++) memset(bed[c] + done, 0, m * sizeof(float));
        } else for (uint32_t i = 0; i < m; i++) {
            const uint32_t o = done + i;
            const float aL = u->ready[B_AL][f + i], aR = u->ready[B_AR][f + i];
            const float hL = u->ready[B_HL][f + i], hR = u->ready[B_HR][f + i];
            const float l = u->ready[B_L][f + i], r = u->ready[B_R][f + i], c = u->ready[B_C][f + i];
            float wet[FDN];
            room_tick(&u->room, l + 0.7071f * c + aL, r + 0.7071f * c + aR, wet);
            for (int w = 0; w < FDN; w++) wet[w] *= p->room;
            bed[SSA_L][o] = l;
            bed[SSA_R][o] = r;
            bed[SSA_C][o] = c;
            bed[SSA_LS][o] = u->ready[B_SL][f + i] + 0.8f * p->surround * decorrelate(&u->dec[0], aL) + wet[0];
            bed[SSA_RS][o] = u->ready[B_SR][f + i] + 0.8f * p->surround * decorrelate(&u->dec[1], aR) + wet[1];
            bed[SSA_LRS][o] = 0.7f * p->surround * decorrelate(&u->dec[2], aL) + wet[2];
            bed[SSA_RRS][o] = 0.7f * p->surround * decorrelate(&u->dec[3], aR) + wet[3];
            bed[SSA_LTF][o] = 0.8f * p->height * decorrelate(&u->dec[4], hL) + 0.7f * wet[4];
            bed[SSA_RTF][o] = 0.8f * p->height * decorrelate(&u->dec[5], hR) + 0.7f * wet[5];
            bed[SSA_LTR][o] = 0.6f * p->height * decorrelate(&u->dec[6], hL) + 0.7f * wet[6];
            bed[SSA_RTR][o] = 0.6f * p->height * decorrelate(&u->dec[7], hR) + 0.7f * wet[7];
            bed[SSA_LFE][o] = u->ready[B_LFE][f + i];
        }
        memcpy(u->inL + tail + f, left + done, m * sizeof(float));
        memcpy(u->inR + tail + f, right + done, m * sizeof(float));
        u->fill += m;
        done += m;

        if (u->fill == u->hop) {
            transform(u, p);
            memmove(u->inL, u->inL + u->hop, tail * sizeof(float));
            memmove(u->inR, u->inR + u->hop, tail * sizeof(float));
            u->fill = 0;
        }
    }
}

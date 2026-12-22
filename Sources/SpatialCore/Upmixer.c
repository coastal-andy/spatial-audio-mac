//
//  Upmixer.c
//
//  Compares left and right in each frequency band and decides how much of it is centred,
//  panned or ambience. All proportions were measured on the stereo upmix of macOS 27 by
//  playing test signals through it, and are pinned by tests.
//

#include "include/SpatialCore.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Table rows are { x, y } with rising x.
typedef const float row[2];
#define ROWS(t) (int)(sizeof(t) / sizeof(t[0]))

// Gain by how far a sound is panned: 0 centre, 1 fully to one side.
static row centreGain[] = { { 0, 0.99f }, { 0.105f, 0.939f }, { 0.22f, 0.86f }, { 0.342f, 0.766f }, { 0.47f, 0.671f },
                            { 0.6f, 0.492f }, { 0.724f, 0.35f }, { 0.835f, 0.246f }, { 0.923f, 0.126f }, { 0.98f, 0.045f }, { 1, 0 } };
static row frontGain[] = { { 0, 0.063f }, { 0.105f, 0.239f }, { 0.22f, 0.405f }, { 0.342f, 0.541f }, { 0.47f, 0.651f },
                           { 0.6f, 0.803f }, { 0.724f, 0.891f }, { 0.835f, 0.938f }, { 0.923f, 0.977f }, { 0.98f, 0.989f }, { 1, 1 } };
// Crossover between the front speakers and the LFE channel: dB by frequency.
static row frontCut[] = { { 30, -17.9f }, { 50, -11 }, { 70, -7.5f }, { 90, -5 }, { 110, -3.8f }, { 130, -2.9f },
                          { 160, -2 }, { 200, -1.4f }, { 300, -0.7f }, { 500, -0.3f }, { 900, 0 } };
static row lfeLevel[] = { { 30, 1.8f }, { 50, 1.3f }, { 70, 0.8f }, { 90, 0.6f }, { 110, 0 }, { 160, -0.3f }, { 200, -0.6f }, { 500, -1 } };
static const float surroundDelay = 0.00496f; // seconds after the front

struct ssa_upmixer {
    uint32_t n, hop, bins, fill;
    vDSP_Length log2n;
    FFTSetup fft;
    float covAlpha;
    float *window, *frame, *inL, *inR;      // n long; the last n input frames
    float *ola[SSA_BED_CHANNELS];           // overlap-add accumulators, n long
    float *ready[SSA_BED_CHANNELS];         // finished output of the current hop
    DSPSplitComplex XL, XR, Y;
    float *pll, *prr, *plrRe, *plrIm;       // smoothed covariance per bin
    float *cut, *lfe;                       // crossover gains per bin
    float *front, *centre, *ambient;        // gains per bin of the current frame
    float *late[2];                         // surround delay lines
    uint32_t lateLen, latePos;
};

static float lookup(row *t, int n, float x) {
    if (x <= t[0][0]) return t[0][1];
    for (int i = 1; i < n; i++)
        if (x < t[i][0]) return t[i - 1][1] + (t[i][1] - t[i - 1][1]) * (x - t[i - 1][0]) / (t[i][0] - t[i - 1][0]);
    return t[n - 1][1];
}

// The FFT rounds the last bit differently if its memory does not start at a multiple of 64 bytes.
// calloc only promises 16, so the same music could give two slightly different results.
static float *zeros(size_t count) {
    void *p = NULL;
    if (posix_memalign(&p, 64, count * sizeof(float))) return NULL;
    return memset(p, 0, count * sizeof(float));
}

ssa_upmixer *ssa_upmixer_create(double fs, bool crossover) {
    if (!(fs >= 8000 && fs <= 384000)) return NULL;
    ssa_upmixer *u = calloc(1, sizeof *u);
    if (!u) return NULL;
    // About 43 ms of context at any sample rate, as in macOS.
    u->log2n = (vDSP_Length)lround(log2(2048.0 * fs / 48000.0));
    u->n = 1u << u->log2n;
    u->hop = u->n / 4;
    u->bins = u->n / 2;
    u->lateLen = (uint32_t)lround(surroundDelay * fs);
    u->covAlpha = 1.0f - expf(-(float)u->hop / (0.09f * (float)fs));
    u->fft = vDSP_create_fftsetup(u->log2n, kFFTRadix2);

    bool ok = u->fft != NULL;
#define NEW(p, count) ok &= ((p) = zeros(count)) != NULL
    NEW(u->window, u->n); NEW(u->frame, u->n); NEW(u->inL, u->n); NEW(u->inR, u->n);
    for (int c = 0; c < SSA_BED_CHANNELS; c++) { NEW(u->ola[c], u->n); NEW(u->ready[c], u->hop); }
    DSPSplitComplex *spectra[] = { &u->XL, &u->XR, &u->Y };
    for (int i = 0; i < 3; i++) { NEW(spectra[i]->realp, u->bins); NEW(spectra[i]->imagp, u->bins); }
    float **perBin[] = { &u->pll, &u->prr, &u->plrRe, &u->plrIm, &u->cut, &u->lfe, &u->front, &u->centre, &u->ambient };
    for (size_t i = 0; i < sizeof perBin / sizeof *perBin; i++) NEW(*perBin[i], u->bins);
    for (int c = 0; c < 2; c++) NEW(u->late[c], u->lateLen);
#undef NEW
    if (!ok) { ssa_upmixer_destroy(u); return NULL; }

    // Square root of a periodic Hann window, for analysis and synthesis. At 75 % overlap the
    // products add up to 2.
    for (uint32_t i = 0; i < u->n; i++) u->window[i] = (float)sin(M_PI * i / u->n);
    for (uint32_t k = 0; k < u->bins; k++) {
        const float f = (float)(k * fs / u->n);
        u->cut[k] = crossover ? powf(10, lookup(frontCut, ROWS(frontCut), f) / 20) : 1;
        u->lfe[k] = crossover ? 0.5f * powf(10, lookup(lfeLevel, ROWS(lfeLevel), f) / 20) : 0;
    }
    return u;
}

void ssa_upmixer_destroy(ssa_upmixer *u) {
    if (!u) return;
    if (u->fft) vDSP_destroy_fftsetup(u->fft);
    float *all[] = { u->window, u->frame, u->inL, u->inR, u->XL.realp, u->XL.imagp, u->XR.realp, u->XR.imagp,
                     u->Y.realp, u->Y.imagp, u->pll, u->prr, u->plrRe, u->plrIm, u->cut, u->lfe,
                     u->front, u->centre, u->ambient, u->late[0], u->late[1] };
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) free(all[i]);
    for (int c = 0; c < SSA_BED_CHANNELS; c++) { free(u->ola[c]); free(u->ready[c]); }
    free(u);
}

uint32_t ssa_upmixer_latency(const ssa_upmixer *u) { return u->n; }

static void analyse(ssa_upmixer *u, const float *in, DSPSplitComplex *X) {
    vDSP_vmul(in, 1, u->window, 1, u->frame, 1, u->n);
    vDSP_ctoz((const DSPComplex *)u->frame, 2, X, 1, u->bins);
    vDSP_fft_zrip(u->fft, X, 1, u->log2n, kFFTDirection_Forward);
}

static void synthesise(ssa_upmixer *u, int channel) {
    vDSP_fft_zrip(u->fft, &u->Y, 1, u->log2n, kFFTDirection_Inverse);
    vDSP_ztoc(&u->Y, 1, (DSPComplex *)u->frame, 2, u->bins);
    const float scale = 1.0f / (4.0f * (float)u->n); // 2n from the FFT, 2 from the overlap
    vDSP_vsmul(u->frame, 1, &scale, u->frame, 1, u->n);
    float *ola = u->ola[channel];
    vDSP_vma(u->frame, 1, u->window, 1, ola, 1, ola, 1, u->n);
    memcpy(u->ready[channel], ola, u->hop * sizeof(float));
    memmove(ola, ola + u->hop, (u->n - u->hop) * sizeof(float));
    memset(ola + u->n - u->hop, 0, u->hop * sizeof(float));
}

static void decide(ssa_upmixer *u, float surround) {
    const float *lr = u->XL.realp, *li = u->XL.imagp, *rr = u->XR.realp, *ri = u->XR.imagp;
    const float a = u->covAlpha;
    for (uint32_t k = 1; k < u->bins; k++) {
        const float pl = u->pll[k] += a * (lr[k] * lr[k] + li[k] * li[k] - u->pll[k]);
        const float pr = u->prr[k] += a * (rr[k] * rr[k] + ri[k] * ri[k] - u->prr[k]);
        const float re = u->plrRe[k] += a * (lr[k] * rr[k] + li[k] * ri[k] - u->plrRe[k]);
        const float im = u->plrIm[k] += a * (li[k] * rr[k] - lr[k] * ri[k] - u->plrIm[k]);

        // d is the power of the strongest single source in the covariance matrix. What is
        // left of the sum belongs to neither side: reverb, pads, room.
        const float diff = pl - pr, d = sqrtf(diff * diff + 4 * (re * re + im * im)) + 1e-12f;
        const float unrelated = fminf(1, fmaxf(0, pl + pr - d) / (pl + pr + 1e-12f));
        const float panned = fminf(1, fabsf(diff) / d);
        // Fitted, because averaging over a short time underestimates ambience.
        const float related = fmaxf(0, 1 - unrelated / 1.065f);
        // Opposite phase has no place in the middle.
        const float g = re > 0 ? lookup(frontGain, ROWS(frontGain), panned) : 1;
        u->centre[k] = re > 0 ? sqrtf(related) * lookup(centreGain, ROWS(centreGain), panned) : 0;
        u->front[k] = sqrtf(g * g + (0.713f - g * g) * (1 - powf(related, 0.91f)));
        u->ambient[k] = 0.586f * surround * powf(fminf(1, unrelated / 0.835f), 0.61f);
    }
    // Bin 0 packs DC and Nyquist together. Neither is audible.
    u->centre[0] = u->front[0] = u->ambient[0] = 0;
}

static void transform(ssa_upmixer *u, float surround) {
    analyse(u, u->inL, &u->XL);
    analyse(u, u->inR, &u->XR);
    decide(u, surround);
    const float *lr = u->XL.realp, *li = u->XL.imagp, *rr = u->XR.realp, *ri = u->XR.imagp;
    for (int c = 0; c < SSA_BED_CHANNELS; c++) {
        float *yr = u->Y.realp, *yi = u->Y.imagp;
        for (uint32_t k = 0; k < u->bins; k++) {
            float gl = 0, gr = 0;
            switch (c) {
                case SSA_L: gl = u->cut[k] * u->front[k]; break;
                case SSA_R: gr = u->cut[k] * u->front[k]; break;
                case SSA_C: gl = gr = u->cut[k] * (float)M_SQRT1_2 * u->centre[k]; break;
                case SSA_LFE: gl = gr = u->lfe[k]; break;
                case SSA_LS: gl = u->cut[k] * u->ambient[k]; break;
                case SSA_RS: gr = u->cut[k] * u->ambient[k]; break;
            }
            yr[k] = gl * lr[k] + gr * rr[k];
            yi[k] = gl * li[k] + gr * ri[k];
        }
        synthesise(u, c);
    }
}

void ssa_upmixer_process(ssa_upmixer *u, const float *left, const float *right,
                         float *const *bed, uint32_t frames, float surround) {
    const uint32_t tail = u->n - u->hop;
    for (uint32_t done = 0; done < frames;) {
        const uint32_t f = u->fill;
        uint32_t m = u->hop - f;
        if (m > frames - done) m = frames - done;

        for (int c = SSA_L; c <= SSA_LFE; c++) memcpy(bed[c] + done, u->ready[c] + f, m * sizeof(float));
        for (uint32_t i = 0; i < m; i++) {
            for (int c = 0; c < 2; c++) {
                bed[SSA_LS + c][done + i] = u->late[c][u->latePos];
                u->late[c][u->latePos] = u->ready[SSA_LS + c][f + i];
            }
            if (++u->latePos == u->lateLen) u->latePos = 0;
        }
        memcpy(u->inL + tail + f, left + done, m * sizeof(float));
        memcpy(u->inR + tail + f, right + done, m * sizeof(float));
        u->fill += m;
        done += m;

        if (u->fill == u->hop) {
            transform(u, surround);
            memmove(u->inL, u->inL + u->hop, tail * sizeof(float));
            memmove(u->inR, u->inR + u->hop, tail * sizeof(float));
            u->fill = 0;
        }
    }
}

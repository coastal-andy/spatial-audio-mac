//
//  Night.c
//
//  Night mode. The ear loses the lows, and a little of the highs, faster than the middle when
//  music gets quieter. This puts back what is missing, lifts quiet passages, and turns
//  everything down just enough that the added bass does not run into the limiter.
//
//  It works on the finished sound, so every speaker and both ears get the same treatment: the
//  room and the directions stay, and no part of the bass can lag behind another.
//

#include "include/SpatialCore.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

enum { POLES = 4 };

// The tone is sound + low * LP(32 Hz) + body * LP(160 Hz) + high * HP(6300 Hz, twice). Only the
// three gains ever move, so a change cannot click.
typedef struct { float low, body, high; } tone;
static const float corner[POLES] = { 32, 160, 6300, 6300 };
// Where a digital filter is exactly like its analogue model. Placed high for the highs, so that
// they come out the same at every sample rate.
static const float exact[POLES] = { 32, 160, 9000, 9000 };

// Fitted to ISO 226:2003 for music heard at 75 phon at normal volume. Follows the curves within
// 0.6 dB from 31.5 Hz to 10 kHz.
static tone tone_for(float quiet) {
    const float q = quiet, q2 = q * q;
    return (tone){ -0.013063f * q + 0.005314f * q2, 0.058388f * q - 0.000779f * q2, 0.022972f * q - 0.0000215f * q2 };
}

// Dynamics: passages below `loud` come up by a third of what they are missing.
static const float loud = -20;      // dBFS, about the average of a song on a streaming service
static const float mostLift = 6;    // dB
static const float fullLiftAt = 16; // dB below normal volume

// The spatial sound peaks up to 3 dB above the original, so peaks below this never need room.
static const float safePeak = 0.7f;

struct ssa_night {
    float fs, k[POLES], hp;
    bool primed;
    float quiet;                    // what is applied now, gliding to the wanted value
    tone tone;
    float gain;                     // lift and room together, linear
    float early[2][POLES], late[2][POLES]; // filter states of the look-ahead and the sound
    float low[2], energy, lift;     // loudness of the music, dB of lift
    float peak, room;               // recent peak of the music, dB that make room for the bass
};

ssa_night *ssa_night_create(double fs) {
    if (!(fs >= 8000 && fs <= 384000)) return NULL;
    ssa_night *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->fs = (float)fs;
    s->gain = 1;
    s->hp = 1.0f - expf(-2.0f * (float)M_PI * 150.0f / s->fs);
    for (int p = 0; p < POLES; p++) {
        const float f = fminf(exact[p], 0.45f * s->fs);
        const float g = tanf((float)M_PI * f / s->fs) * corner[p] / f;
        s->k[p] = g / (1 + g);
    }
    return s;
}

void ssa_night_destroy(ssa_night *s) { free(s); }

static inline float one_pole(float *state, float k, float x) {
    const float v = k * (x - *state), y = *state + v;
    *state = y + v;
    return y;
}

static inline float shape(float *state, const float *k, tone t, float x) {
    const float low = one_pole(&state[0], k[0], x), body = one_pole(&state[1], k[1], x);
    float high = x - one_pole(&state[2], k[2], x);
    high -= one_pole(&state[3], k[3], high);
    return x + t.low * low + t.body * body + t.high * high;
}

static float db_to_gain(float db) { return powf(10, db / 20); }
static float gain_to_db(float g) { return 20 * log10f(fmaxf(g, 1e-6f)); }

/// Share of the way to go in this block when gliding with a time constant.
static float glide(float seconds, float constant) { return 1 - expf(-seconds / constant); }

// Follows how loud the music is, leaving out the lows so that a kick drum does not move the rest.
// Comes down fast, before the loud part is heard, and goes up over seconds, so it does not pump.
static void update_lift(ssa_night *s, const float *l, const float *r, uint32_t n, float seconds) {
    const float *in[2] = { l, r };
    float sum = 0;
    for (int c = 0; c < 2; c++)
        for (uint32_t i = 0; i < n; i++) {
            s->low[c] += s->hp * (in[c][i] - s->low[c]);
            const float x = in[c][i] - s->low[c];
            sum += x * x;
        }
    s->energy += glide(seconds, 0.05f) * (sum / (2 * n) - s->energy);
    if (s->energy < 1e-7f) return; // hold through silence
    const float wanted = fminf(mostLift, fmaxf(0, (loud - 10 * log10f(s->energy)) / 3));
    s->lift += glide(seconds, wanted < s->lift ? 0.01f : 3.0f) * (wanted - s->lift);
}

// The added bass needs room below full scale. Uses only as much as keeps the new peaks at the
// height the song had before, so the limiter gets hardly more work than without night mode.
static void update_room(ssa_night *s, float plain, float shaped, float most, float seconds) {
    s->peak = fmaxf(plain, s->peak * db_to_gain(-0.5f * seconds));
    const float wanted = fminf(0, gain_to_db(fmaxf(s->peak, safePeak)) - gain_to_db(shaped));
    if (wanted < s->room) s->room += glide(seconds, 0.008f) * (wanted - s->room);
    else s->room = fminf(wanted, s->room + 0.3f * seconds);
    s->room = fmaxf(s->room, -most); // also lets go of the room when night mode fades out
}

void ssa_night_process(ssa_night *s, const float *earlyL, const float *earlyR,
                       float *left, float *right, uint32_t n, float quiet) {
    quiet = fminf(SSA_NIGHT_MOST, fmaxf(0, quiet));
    if (n == 0) return;
    if (!s->primed) { // nothing was heard yet, so there is nothing to glide from
        s->primed = true;
        s->quiet = quiet;
        s->tone = tone_for(quiet);
    }
    if (quiet == 0 && s->quiet == 0) return; // not one sample changes

    const float seconds = (float)n / s->fs;
    s->quiet += glide(seconds, 0.15f) * (quiet - s->quiet);
    if (fabsf(quiet - s->quiet) < 0.005f) s->quiet = quiet;
    const tone from = s->tone, to = tone_for(s->quiet);
    const tone step = { (to.low - from.low) / n, (to.body - from.body) / n, (to.high - from.high) / n };

    update_lift(s, earlyL, earlyR, n, seconds);
    const float lift = s->lift * fminf(1, s->quiet / fullLiftAt);
    float plain = 0, shaped = 0;
    for (uint32_t i = 0; i < n; i++) {
        plain = fmaxf(plain, fmaxf(fabsf(earlyL[i]), fabsf(earlyR[i])));
        shaped = fmaxf(shaped, fmaxf(fabsf(shape(s->early[0], s->k, to, earlyL[i])),
                                     fabsf(shape(s->early[1], s->k, to, earlyR[i]))));
    }
    const float most = gain_to_db(1 + fabsf(to.low) + fabsf(to.body) + fabsf(to.high)) + lift;
    update_room(s, plain, shaped * db_to_gain(lift), most, seconds);

    const float gainTo = s->quiet == 0 ? 1 : db_to_gain(lift + s->room);
    const float gainStep = (gainTo - s->gain) / n;
    tone t = from;
    float gain = s->gain;
    for (uint32_t i = 0; i < n; i++) {
        t.low += step.low;
        t.body += step.body;
        t.high += step.high;
        gain += gainStep;
        left[i] = gain * shape(s->late[0], s->k, t, left[i]);
        right[i] = gain * shape(s->late[1], s->k, t, right[i]);
    }
    s->tone = to;
    s->gain = gainTo;

    if (s->quiet == 0) { // faded out: start afresh next time
        memset(s->early, 0, sizeof s->early);
        memset(s->late, 0, sizeof s->late);
        memset(s->low, 0, sizeof s->low);
        s->energy = s->lift = s->peak = s->room = 0;
    }
}

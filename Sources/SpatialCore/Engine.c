//
//  Engine.c
//
//  Runs the upmixer, renders its speakers with AUSpatialMixer and the tuning macOS uses for
//  its own spatial audio, matches the loudness to the original, applies night mode and
//  limits peaks.
//

#include "include/SpatialCore.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { CHUNK = 256, LOOKAHEAD = 64 };

typedef _Atomic float afloat;

struct ssa_engine {
    double fs;
    ssa_upmixer *up;
    ssa_night *night;
    AudioUnit mixer;
    bool mixerReady, personalized, appleTuning;
    Float64 sampleTime;
    uint32_t latency;

    float *bed[SSA_BED_CHANNELS];
    float inL[CHUNK], inR[CHUNK], wetL[CHUNK], wetR[CHUNK], dryL[CHUNK], dryR[CHUNK];
    float *dryRingL, *dryRingR;       // the original, delayed to line up with the spatial path
    uint32_t dryPos;

    // control thread -> audio thread
    afloat surround, warmth, quiet, headYaw, headPitch, headRoll;
    atomic_bool bypass, muted;
    _Atomic uint32_t outLeft, outRight;

    // audio thread state
    bool primed;
    float curSurround, curWarmth, shelf[2];
    float yaw, pitch, roll;
    float mix;                        // 1 spatial, 0 original
    float fade;                       // 0 while muted
    float hpDry[2], hpWet[2], eDry, eWet, measured, match;
    float headroom, headroomUsed;
    float limL[LOOKAHEAD], limR[LOOKAHEAD], limNeed[LOOKAHEAD], limGain, limSmooth[LOOKAHEAD], limSum;
    uint32_t limPos;
    float outTmpL[CHUNK], outTmpR[CHUNK], inTmpL[CHUNK], inTmpR[CHUNK];

    // audio thread -> control thread
    afloat inPeak, outPeak, bedPeak[SSA_BED_CHANNELS], matchOut, limitOut, headroomOut;
    _Atomic uint64_t calls, errors, silentFrames;
    atomic_bool heard;
};

static OSStatus feed_bed(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                         UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)flags; (void)ts; (void)bus;
    const ssa_engine *e = ref;
    for (UInt32 c = 0; c < io->mNumberBuffers && c < SSA_BED_CHANNELS; c++)
        memcpy(io->mBuffers[c].mData, e->bed[c], frames * sizeof(float));
    return noErr;
}

static OSStatus set_property(AudioUnit u, AudioUnitPropertyID id, AudioUnitScope scope, const void *v, UInt32 size) {
    return AudioUnitSetProperty(u, id, scope, 0, v, size);
}

// macOS renders its own spatial audio with this same mixer plus a tuning file: the angles of
// the virtual speakers, a measured room and tone shaping. The file is read from the system at
// run time. Its place is not documented, so everything has to work without it.
static bool load_apple_tuning(AudioUnit unit) {
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL,
        CFSTR("/System/Library/Audio/Tunings/Generic/AU/aumx-3dem-appl-headphone-general-stereo.aupreset"),
        kCFURLPOSIXPathStyle, false);
    CFReadStreamRef stream = url ? CFReadStreamCreateWithFile(NULL, url) : NULL;
    bool ok = false;
    if (stream && CFReadStreamOpen(stream)) {
        CFPropertyListRef preset = CFPropertyListCreateWithStream(NULL, stream, 0, kCFPropertyListImmutable, NULL, NULL);
        if (preset) {
            ok = CFGetTypeID(preset) == CFDictionaryGetTypeID()
                && set_property(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, &preset, sizeof preset) == noErr;
            CFRelease(preset);
        }
        CFReadStreamClose(stream);
    }
    if (stream) CFRelease(stream);
    if (url) CFRelease(url);
    return ok;
}

static OSStatus make_mixer(ssa_engine *e, ssa_output_type output) {
    AudioComponentDescription d = { kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer,
                                    kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent comp = AudioComponentFindNext(NULL, &d);
    if (!comp) return kAudioUnitErr_FailedInitialization;
    OSStatus s = AudioComponentInstanceNew(comp, &e->mixer);
    if (s) return s;

    AudioStreamBasicDescription f = {
        .mSampleRate = e->fs, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = SSA_BED_CHANNELS, .mBitsPerChannel = 32,
    };
    const UInt32 one = 1, zero = 0, chunk = CHUNK;
    const UInt32 algorithm = kSpatializationAlgorithm_UseOutputType;
    const UInt32 mode = kSpatialMixerSourceMode_AmbienceBed;
    const UInt32 type = output;
    const UInt32 hrtf = kSpatialMixerPersonalizedHRTFMode_Auto;
    AudioChannelLayout layout = { .mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A };
    AURenderCallbackStruct cb = { feed_bed, e };

#define SET(id, scope, v) if ((s = set_property(e->mixer, id, scope, &(v), sizeof(v)))) return s
    SET(kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, one);
    SET(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, f);
    SET(kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, layout);
    f.mChannelsPerFrame = 2;
    SET(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, f);
    SET(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, chunk);
    e->appleTuning = output == SSA_OUTPUT_HEADPHONES && load_apple_tuning(e->mixer);
    SET(kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, algorithm);
    SET(kAudioUnitProperty_SpatialMixerSourceMode, kAudioUnitScope_Input, mode);
    SET(kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, type);
    if (!e->appleTuning) SET(kAudioUnitProperty_UsesInternalReverb, kAudioUnitScope_Global, zero);
    SET(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, cb);
#undef SET
    // Optional: silently falls back to the generic profile.
    set_property(e->mixer, kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global, &hrtf, sizeof hrtf);

    if ((s = AudioUnitInitialize(e->mixer))) return s;
    e->mixerReady = true;

    UInt32 used = 0, size = sizeof used;
    if (!AudioUnitGetProperty(e->mixer, kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF,
                              kAudioUnitScope_Global, 0, &used, &size))
        e->personalized = used != 0;
    Float64 seconds = 0;
    size = sizeof seconds;
    AudioUnitGetProperty(e->mixer, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &seconds, &size);
    e->latency = (uint32_t)lround(seconds * e->fs);
    return noErr;
}

ssa_engine *ssa_engine_create(double fs, ssa_output_type output, OSStatus *error) {
    OSStatus s = kAudio_MemFullError;
    ssa_engine *e = calloc(1, sizeof *e);
    if (!e) goto fail;
    e->fs = fs;
    for (int c = 0; c < SSA_BED_CHANNELS; c++)
        if (!(e->bed[c] = calloc(CHUNK, sizeof(float)))) goto fail;
    if ((s = make_mixer(e, output))) goto fail;
    // Without Apple's tuning the mixer plays the LFE channel faintly or not at all.
    if (!(e->up = ssa_upmixer_create(fs, e->appleTuning))) { s = kAudio_ParamError; goto fail; }
    e->latency += ssa_upmixer_latency(e->up);
    s = kAudio_MemFullError;
    if (!(e->night = ssa_night_create(fs))) goto fail;
    e->dryRingL = calloc(e->latency, sizeof(float));
    e->dryRingR = calloc(e->latency, sizeof(float));
    if (!e->dryRingL || !e->dryRingR) goto fail;

    e->mix = e->match = e->limGain = e->headroom = e->headroomUsed = 1;
    for (int i = 0; i < LOOKAHEAD; i++) e->limNeed[i] = e->limSmooth[i] = 1;
    e->limSum = LOOKAHEAD;
    atomic_store(&e->surround, 1);
    atomic_store(&e->outRight, 1);
    atomic_store(&e->matchOut, 1);
    atomic_store(&e->limitOut, 1);
    atomic_store(&e->headroomOut, 1);
    if (error) *error = noErr;
    return e;
fail:
    ssa_engine_destroy(e);
    if (error) *error = s;
    return NULL;
}

void ssa_engine_destroy(ssa_engine *e) {
    if (!e) return;
    if (e->mixerReady) AudioUnitUninitialize(e->mixer);
    if (e->mixer) AudioComponentInstanceDispose(e->mixer);
    ssa_upmixer_destroy(e->up);
    ssa_night_destroy(e->night);
    for (int c = 0; c < SSA_BED_CHANNELS; c++) free(e->bed[c]);
    free(e->dryRingL);
    free(e->dryRingR);
    free(e);
}

// MARK: - Control thread

void ssa_engine_set_params(ssa_engine *e, ssa_params p) {
    atomic_store_explicit(&e->surround, p.surround, memory_order_relaxed);
    atomic_store_explicit(&e->warmth, p.warmth, memory_order_relaxed);
}
void ssa_engine_set_night(ssa_engine *e, float quiet) { atomic_store_explicit(&e->quiet, quiet, memory_order_relaxed); }
void ssa_engine_set_bypass(ssa_engine *e, bool v) { atomic_store(&e->bypass, v); }
void ssa_engine_set_muted(ssa_engine *e, bool v) { atomic_store(&e->muted, v); }
void ssa_engine_set_head(ssa_engine *e, float yaw, float pitch, float roll) {
    atomic_store_explicit(&e->headYaw, yaw, memory_order_relaxed);
    atomic_store_explicit(&e->headPitch, pitch, memory_order_relaxed);
    atomic_store_explicit(&e->headRoll, roll, memory_order_relaxed);
}
void ssa_engine_set_output_channels(ssa_engine *e, uint32_t l, uint32_t r) {
    atomic_store(&e->outLeft, l);
    atomic_store(&e->outRight, r);
}
bool ssa_engine_has_apple_tuning(const ssa_engine *e) { return e->appleTuning; }
bool ssa_engine_uses_personalized_hrtf(const ssa_engine *e) { return e->personalized; }
uint32_t ssa_engine_latency(const ssa_engine *e) { return e->latency + LOOKAHEAD - 1; }

ssa_meters ssa_engine_read_meters(ssa_engine *e) {
    ssa_meters m = {
        .inputPeak = atomic_exchange(&e->inPeak, 0),
        .outputPeak = atomic_exchange(&e->outPeak, 0),
        .levelMatch = atomic_load(&e->matchOut),
        .limiter = atomic_exchange(&e->limitOut, 1),
        .headroom = atomic_load(&e->headroomOut),
        .renderCalls = atomic_load(&e->calls),
        .renderErrors = atomic_load(&e->errors),
        .heardSignal = atomic_load(&e->heard),
    };
    for (int c = 0; c < SSA_BED_CHANNELS; c++) m.bed[c] = atomic_exchange(&e->bedPeak[c], 0);
    return m;
}
uint64_t ssa_engine_render_calls(const ssa_engine *e) { return atomic_load(&e->calls); }
bool ssa_engine_heard_signal(const ssa_engine *e) { return atomic_load(&e->heard); }
double ssa_engine_silence(const ssa_engine *e) { return (double)atomic_load(&e->silentFrames) / e->fs; }

// MARK: - Audio thread

static void raise_peak(afloat *peak, const float *x, uint32_t n) {
    float v = 0;
    vDSP_maxmgv(x, 1, &v, n);
    if (v > atomic_load_explicit(peak, memory_order_relaxed))
        atomic_store_explicit(peak, v, memory_order_relaxed);
}

static float approach_angle(float from, float to, float k) {
    float d = fmodf(to - from + 540.0f, 360.0f);
    if (d < 0) d += 360.0f;
    from += k * (d - 180.0f);
    if (from > 180) from -= 360;
    if (from < -180) from += 360;
    return from;
}

static void update_controls(ssa_engine *e, uint32_t n) {
    const float k = e->primed ? 1.0f - expf(-(float)n / (0.08f * (float)e->fs)) : 1.0f;
    e->curSurround += k * (atomic_load_explicit(&e->surround, memory_order_relaxed) - e->curSurround);
    e->curWarmth += k * (atomic_load_explicit(&e->warmth, memory_order_relaxed) - e->curWarmth);
    e->primed = true;

    // Head data arrives at 25-100 Hz; glide between updates.
    const float h = 1.0f - expf(-(float)n / (0.025f * (float)e->fs));
    e->yaw = approach_angle(e->yaw, atomic_load_explicit(&e->headYaw, memory_order_relaxed), h);
    e->pitch += h * (atomic_load_explicit(&e->headPitch, memory_order_relaxed) - e->pitch);
    e->roll = approach_angle(e->roll, atomic_load_explicit(&e->headRoll, memory_order_relaxed), h);
    AudioUnitSetParameter(e->mixer, kSpatialMixerParam_HeadYaw, kAudioUnitScope_Global, 0, e->yaw, 0);
    AudioUnitSetParameter(e->mixer, kSpatialMixerParam_HeadPitch, kAudioUnitScope_Global, 0, e->pitch, 0);
    AudioUnitSetParameter(e->mixer, kSpatialMixerParam_HeadRoll, kAudioUnitScope_Global, 0, e->roll, 0);
}

// Follows the loudness ratio between original and spatial signal, so switching between
// them compares the sound and not the volume.
static void update_level_match(ssa_engine *e, uint32_t n) {
    const float hp = 1.0f - expf(-2.0f * (float)M_PI * 150.0f / (float)e->fs);
    const float *signal[4] = { e->dryL, e->dryR, e->wetL, e->wetR };
    float *state[4] = { &e->hpDry[0], &e->hpDry[1], &e->hpWet[0], &e->hpWet[1] }, energy[4] = { 0 };
    for (int c = 0; c < 4; c++)
        for (uint32_t i = 0; i < n; i++) {
            *state[c] += hp * (signal[c][i] - *state[c]);
            const float x = signal[c][i] - *state[c];
            energy[c] += x * x;
        }
    const float d = energy[0] + energy[1], w = energy[2] + energy[3];
    if (d < 1e-7f * n) return; // hold through quiet passages
    // Average over everything heard so far, up to 1.5 s, so that the sound does not start
    // too loud and settle only later.
    const float seconds = (float)n / (float)e->fs;
    e->measured += seconds;
    const float a = fmaxf(1.0f - expf(-seconds / 1.5f), seconds / e->measured);
    e->eDry += a * (d - e->eDry);
    e->eWet += a * (w - e->eWet);
    const float g = fminf(2.5f, fmaxf(0.3f, sqrtf(e->eDry / (e->eWet + 1e-12f))));
    e->match += (1.0f - expf(-seconds / fminf(0.3f, fmaxf(0.01f, 0.5f * e->measured)))) * (g - e->match);
}

// Look-ahead limiter: the gain is the running average of the running minimum, which always
// reaches the needed reduction by the time the peak leaves the delay line.
static float limit(ssa_engine *e, float *l, float *r, uint32_t n) {
    float strongest = 1;
    const float ceiling = 0.98f;
    const float release = 1.0f - expf(-1.0f / (0.08f * (float)e->fs));
    for (uint32_t i = 0; i < n; i++) {
        const uint32_t p = e->limPos;
        const float outL = e->limL[(p + 1) % LOOKAHEAD], outR = e->limR[(p + 1) % LOOKAHEAD];
        const float peak = fmaxf(fabsf(l[i]), fabsf(r[i]));
        e->limL[p] = l[i];
        e->limR[p] = r[i];
        e->limNeed[p] = peak > ceiling ? ceiling / peak : 1.0f;
        float low = 1.0f;
        if (e->limGain < 1.0f || e->limNeed[p] < 1.0f)
            for (int j = 0; j < LOOKAHEAD; j++) low = fminf(low, e->limNeed[j]);
        float g = e->limGain + release * (1.0f - e->limGain);
        e->limGain = g > 0.99999f ? fminf(low, 1.0f) : fminf(low, g);
        e->limSum += e->limGain - e->limSmooth[p];
        e->limSmooth[p] = e->limGain;
        e->limPos = (p + 1) % LOOKAHEAD;
        if (e->limPos == 0) { // drop accumulated rounding error
            e->limSum = 0;
            for (int j = 0; j < LOOKAHEAD; j++) e->limSum += e->limSmooth[j];
        }
        const float gain = e->limSum / LOOKAHEAD;
        strongest = fminf(strongest, gain);
        l[i] = fmaxf(-1, fminf(1, outL * gain));
        r[i] = fmaxf(-1, fminf(1, outR * gain));
    }
    return strongest;
}

// Several speakers and a room add up to higher peaks than the original had. A loud master has no room for
// them, and a limiter that works all the time squashes the music. So turn the volume down
// slowly until only rare peaks are left for it, and back up more slowly still.
static void update_headroom(ssa_engine *e, float limited, uint32_t n) {
    const float seconds = (float)n / (float)e->fs;
    const float inaudible = 0.89f; // a look-ahead limiter may take 1 dB off a peak unnoticed
    if (limited < inaudible)
        e->headroom *= 1.0f + (limited - inaudible) * fminf(1, seconds / 0.4f);
    else
        e->headroom *= 1.0f + 0.012f * seconds; // about 0.1 dB a second
    e->headroom = fminf(1.0f, fmaxf(0.5f, e->headroom));
}

// The warmth control: a low shelf in front of everything.
static void apply_warmth(ssa_engine *e, const float *inL, const float *inR, uint32_t n) {
    const float *in[2] = { inL, inR };
    float *out[2] = { e->inL, e->inR };
    const float k = 1.0f - expf(-2.0f * (float)M_PI * 180.0f / (float)e->fs);
    const float lift = powf(10.0f, e->curWarmth / 20.0f) - 1.0f;
    for (int c = 0; c < 2; c++)
        for (uint32_t i = 0; i < n; i++) {
            e->shelf[c] += k * (in[c][i] - e->shelf[c]);
            out[c][i] = in[c][i] + lift * e->shelf[c];
        }
}

static void process_chunk(ssa_engine *e, const float *inL, const float *inR, float *outL, float *outR, uint32_t n) {
    raise_peak(&e->inPeak, inL, n);
    raise_peak(&e->inPeak, inR, n);
    update_controls(e, n);
    apply_warmth(e, inL, inR, n);
    ssa_upmixer_process(e->up, e->inL, e->inR, e->bed, n, e->curSurround);
    for (int c = 0; c < SSA_BED_CHANNELS; c++) raise_peak(&e->bedPeak[c], e->bed[c], n);

    for (uint32_t i = 0; i < n; i++) {
        e->dryL[i] = e->dryRingL[e->dryPos];
        e->dryR[i] = e->dryRingR[e->dryPos];
        e->dryRingL[e->dryPos] = inL[i];
        e->dryRingR[e->dryPos] = inR[i];
        if (++e->dryPos == e->latency) e->dryPos = 0;
    }

    struct { AudioBufferList list; AudioBuffer second; } out;
    out.list.mNumberBuffers = 2;
    out.list.mBuffers[0] = (AudioBuffer){ 1, n * (UInt32)sizeof(float), e->wetL };
    out.list.mBuffers[1] = (AudioBuffer){ 1, n * (UInt32)sizeof(float), e->wetR };
    AudioTimeStamp ts = { .mSampleTime = e->sampleTime, .mFlags = kAudioTimeStampSampleTimeValid };
    AudioUnitRenderActionFlags flags = 0;
    e->sampleTime += n;
    if (AudioUnitRender(e->mixer, &flags, &ts, 0, n, &out.list) != noErr) {
        atomic_fetch_add_explicit(&e->errors, 1, memory_order_relaxed);
        memcpy(e->wetL, e->dryL, n * sizeof(float));
        memcpy(e->wetR, e->dryR, n * sizeof(float));
    } else {
        // The mixer may hand back its own buffers.
        if (out.list.mBuffers[0].mData != e->wetL) memcpy(e->wetL, out.list.mBuffers[0].mData, n * sizeof(float));
        if (out.list.mBuffers[1].mData != e->wetR) memcpy(e->wetR, out.list.mBuffers[1].mData, n * sizeof(float));
    }
    const float matchFrom = e->match;
    update_level_match(e, n);
    // After the measurement, which would otherwise take the added lows for loudness and undo
    // them. The input is ahead of the rendered sound by the delay of the upmixer.
    ssa_night_process(e->night, e->inL, e->inR, e->wetL, e->wetR, n,
                      atomic_load_explicit(&e->quiet, memory_order_relaxed));

    const float mixTo = atomic_load_explicit(&e->bypass, memory_order_relaxed) ? 0 : 1;
    const float fadeTo = atomic_load_explicit(&e->muted, memory_order_relaxed) ? 0 : 1;
    const float step = 1.0f / (0.03f * (float)e->fs);
    const float roomFrom = e->headroomUsed, roomTo = e->headroom;
    for (uint32_t i = 0; i < n; i++) {
        e->mix += fmaxf(-step, fminf(step, mixTo - e->mix));
        e->fade += fmaxf(-step, fminf(step, fadeTo - e->fade));
        const float t = (float)i / n, volume = e->fade * (roomFrom + (roomTo - roomFrom) * t);
        const float wet = sinf(e->mix * (float)M_PI_2) * (matchFrom + (e->match - matchFrom) * t) * volume;
        const float dry = e->mix < 1 ? cosf(e->mix * (float)M_PI_2) * volume : 0;
        outL[i] = wet * e->wetL[i] + dry * e->dryL[i];
        outR[i] = wet * e->wetR[i] + dry * e->dryR[i];
    }
    e->headroomUsed = roomTo;
    const float limited = limit(e, outL, outR, n);
    update_headroom(e, limited, n);
    if (limited < atomic_load_explicit(&e->limitOut, memory_order_relaxed))
        atomic_store_explicit(&e->limitOut, limited, memory_order_relaxed);
    atomic_store_explicit(&e->headroomOut, e->headroom, memory_order_relaxed);
    atomic_store_explicit(&e->matchOut, e->match, memory_order_relaxed);
    raise_peak(&e->outPeak, outL, n);
    raise_peak(&e->outPeak, outR, n);
}

void ssa_engine_process(ssa_engine *e, const float *inL, const float *inR, float *outL, float *outR, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i += CHUNK) {
        uint32_t n = frames - i < CHUNK ? frames - i : CHUNK;
        process_chunk(e, inL + i, inR + i, outL + i, outR + i, n);
    }
}

// Finds one channel in a buffer list that may be interleaved, split, or a mix of both.
static float *find_channel(const AudioBufferList *l, uint32_t index, uint32_t *stride, uint32_t *frames) {
    for (UInt32 b = 0; b < l->mNumberBuffers; b++) {
        const AudioBuffer *buf = &l->mBuffers[b];
        if (index < buf->mNumberChannels) {
            if (!buf->mData) return NULL;
            *stride = buf->mNumberChannels;
            *frames = buf->mDataByteSize / (UInt32)sizeof(float) / buf->mNumberChannels;
            return (float *)buf->mData + index;
        }
        index -= buf->mNumberChannels;
    }
    return NULL;
}

OSStatus ssa_engine_ioproc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                           const AudioTimeStamp *inputTime, AudioBufferList *output,
                           const AudioTimeStamp *outputTime, void *client) {
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    ssa_engine *e = client;
    for (UInt32 b = 0; b < output->mNumberBuffers; b++)
        if (output->mBuffers[b].mData) memset(output->mBuffers[b].mData, 0, output->mBuffers[b].mDataByteSize);
    atomic_fetch_add_explicit(&e->calls, 1, memory_order_relaxed);

    uint32_t so = 1, sr = 1, frames = 0, framesR = 0;
    float *outL = find_channel(output, atomic_load(&e->outLeft), &so, &frames);
    float *outR = find_channel(output, atomic_load(&e->outRight), &sr, &framesR);
    if (!outL || !outR) return noErr;
    if (framesR < frames) frames = framesR;

    // Taps come after the hardware's own input streams.
    const float *inL = NULL, *inR = NULL;
    uint32_t si = 1, available = 0;
    if (input && input->mNumberBuffers > 0) {
        const AudioBuffer *last = &input->mBuffers[input->mNumberBuffers - 1];
        if (last->mData && last->mNumberChannels > 0) {
            si = last->mNumberChannels;
            available = last->mDataByteSize / (UInt32)sizeof(float) / si;
            inL = last->mData;
            inR = inL + (si > 1 ? 1 : 0);
        }
    }

    for (uint32_t i = 0; i < frames; i += CHUNK) {
        const uint32_t n = frames - i < CHUNK ? frames - i : CHUNK;
        for (uint32_t j = 0; j < n; j++) {
            const bool have = inL && i + j < available;
            e->inTmpL[j] = have ? inL[(i + j) * si] : 0;
            e->inTmpR[j] = have ? inR[(i + j) * si] : 0;
        }
        float peak = 0;
        vDSP_maxmgv(e->inTmpL, 1, &peak, n);
        if (peak == 0) vDSP_maxmgv(e->inTmpR, 1, &peak, n);
        if (peak > 0) {
            atomic_store_explicit(&e->heard, true, memory_order_relaxed);
            atomic_store_explicit(&e->silentFrames, 0, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&e->silentFrames, n, memory_order_relaxed);
        }
        process_chunk(e, e->inTmpL, e->inTmpR, e->outTmpL, e->outTmpR, n);
        for (uint32_t j = 0; j < n; j++) {
            outL[(i + j) * so] = e->outTmpL[j];
            outR[(i + j) * sr] = e->outTmpR[j];
        }
    }
    return noErr;
}

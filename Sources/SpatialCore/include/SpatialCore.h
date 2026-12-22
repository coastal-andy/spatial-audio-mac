//
//  SpatialCore.h
//
//  Stereo in -> 5.1 upmix -> Apple AUSpatialMixer (binaural / speakers) -> night mode -> stereo out.
//
//  Threading: *_process and ssa_engine_ioproc run on the audio thread. Every other
//  function may be called from any one control thread; values cross over through atomics.
//

#ifndef SPATIAL_CORE_H
#define SPATIAL_CORE_H

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Channel order of kAudioChannelLayoutTag_MPEG_5_1_A.
enum { SSA_L, SSA_R, SSA_C, SSA_LFE, SSA_LS, SSA_RS, SSA_BED_CHANNELS };

typedef struct {
    float surround;  ///< level of the ambience behind the listener. 1 is what macOS uses
    float warmth;    ///< dB added to the lows, 0 leaves the tone as it is
} ssa_params;

// MARK: - Upmixer

/// Spreads stereo over 5.1 the way macOS does before it renders stereo as spatial audio:
/// centred sound goes to a real centre speaker, panned sound stays in the front pair, and
/// part of the ambience moves to the surrounds.
typedef struct ssa_upmixer ssa_upmixer;

/// - Parameter crossover: move the lows of the front speakers to the LFE channel. Only right
///   if the renderer plays that channel at full level.
ssa_upmixer *_Nullable ssa_upmixer_create(double sampleRate, bool crossover);
void ssa_upmixer_destroy(ssa_upmixer *_Nullable u);
/// Fixed delay, in frames, between input and the front channels.
uint32_t ssa_upmixer_latency(const ssa_upmixer *_Nonnull u);
void ssa_upmixer_process(ssa_upmixer *_Nonnull u,
                         const float *_Nonnull left, const float *_Nonnull right,
                         float *_Nonnull const *_Nonnull bed, uint32_t frames, float surround);

// MARK: - Night mode

/// Makes music at low volume sound as full as at normal volume: more lows and slightly more
/// highs, following the equal-loudness curves of ISO 226, and less distance between quiet and
/// loud passages. Works on the finished stereo sound and adds no delay.
typedef struct ssa_night ssa_night;

/// Below this many dB under normal volume the correction stops growing.
#define SSA_NIGHT_MOST 24.0f

ssa_night *_Nullable ssa_night_create(double sampleRate);
void ssa_night_destroy(ssa_night *_Nullable s);
/// - Parameters:
///   - earlyL, earlyR: the same music some 40 ms ahead, to see loud passages and peaks coming.
///   - left, right: changed in place.
///   - quiet: dB the volume is below normal. Changes glide. Once it is and stays 0, the sound
///     passes through without a single changed bit.
void ssa_night_process(ssa_night *_Nonnull s, const float *_Nonnull earlyL, const float *_Nonnull earlyR,
                       float *_Nonnull left, float *_Nonnull right, uint32_t frames, float quiet);

// MARK: - Engine

typedef struct ssa_engine ssa_engine;

typedef enum {
    SSA_OUTPUT_HEADPHONES = 1,
    SSA_OUTPUT_BUILTIN_SPEAKERS = 2,
    SSA_OUTPUT_EXTERNAL_SPEAKERS = 3,
} ssa_output_type;

typedef struct {
    float inputPeak;
    float outputPeak;
    float bed[SSA_BED_CHANNELS];
    float levelMatch;         ///< linear gain currently applied to match the original loudness
    float limiter;            ///< strongest limiter reduction, as a linear gain (1 = none)
    float headroom;           ///< linear gain that keeps loud masters clear of the limiter
    uint64_t renderCalls;     ///< total audio callbacks
    uint64_t renderErrors;    ///< spatial mixer failures (output falls back to plain stereo)
    bool heardSignal;         ///< true once any non-zero sample has been captured
} ssa_meters;

ssa_engine *_Nullable ssa_engine_create(double sampleRate, ssa_output_type output, OSStatus *_Nullable error);
void ssa_engine_destroy(ssa_engine *_Nullable e);

void ssa_engine_set_params(ssa_engine *_Nonnull e, ssa_params p);
/// Night mode for a volume that is this many dB below normal. 0 switches it off.
void ssa_engine_set_night(ssa_engine *_Nonnull e, float quiet);
/// Fades between spatial and the untouched (time-aligned) stereo signal.
void ssa_engine_set_bypass(ssa_engine *_Nonnull e, bool bypass);
/// While muted the engine only listens: it writes silence but still updates the meters.
void ssa_engine_set_muted(ssa_engine *_Nonnull e, bool muted);
/// Degrees. yaw + = right, pitch + = up, roll + = tilt right.
void ssa_engine_set_head(ssa_engine *_Nonnull e, float yaw, float pitch, float roll);
/// Which device channels carry left and right (0-based).
void ssa_engine_set_output_channels(ssa_engine *_Nonnull e, uint32_t left, uint32_t right);

/// Returns peaks since the previous call and resets them.
ssa_meters ssa_engine_read_meters(ssa_engine *_Nonnull e);
/// Same counters as in ssa_meters, without resetting any peak.
uint64_t ssa_engine_render_calls(const ssa_engine *_Nonnull e);
bool ssa_engine_heard_signal(const ssa_engine *_Nonnull e);
/// Seconds of digital silence captured since the last sound.
double ssa_engine_silence(const ssa_engine *_Nonnull e);
/// True if the tuning that macOS uses for its own spatial audio is in use.
bool ssa_engine_has_apple_tuning(const ssa_engine *_Nonnull e);
bool ssa_engine_uses_personalized_hrtf(const ssa_engine *_Nonnull e);
uint32_t ssa_engine_latency(const ssa_engine *_Nonnull e);

void ssa_engine_process(ssa_engine *_Nonnull e,
                        const float *_Nonnull inL, const float *_Nonnull inR,
                        float *_Nonnull outL, float *_Nonnull outR, uint32_t frames);

/// AudioDeviceIOProc for an aggregate device whose last input stream is the process tap.
/// Pass the engine as client data.
OSStatus ssa_engine_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                           const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull inputTime,
                           AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull outputTime,
                           void *_Nullable client);

#ifdef __cplusplus
}
#endif
#endif

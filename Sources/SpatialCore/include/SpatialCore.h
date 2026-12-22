//
//  SpatialCore.h
//
//  Stereo in -> 7.1.4 upmix -> Apple AUSpatialMixer (binaural / speaker) -> stereo out.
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

/// Channel order of kAudioChannelLayoutTag_Atmos_7_1_4.
enum {
    SSA_L, SSA_R, SSA_C, SSA_LFE,
    SSA_LS, SSA_RS, SSA_LRS, SSA_RRS,
    SSA_LTF, SSA_RTF, SSA_LTR, SSA_RTR,
    SSA_BED_CHANNELS
};

typedef struct {
    float center;    ///< 0...1  share of the phantom centre moved to the centre speaker
    float wide;      ///< 0...1  share of hard-panned sound moved to the side speakers
    float surround;  ///< 0...2  ambience level in side and rear speakers
    float height;    ///< 0...2  ambience level in the four ceiling speakers
    float reflect;   ///< 0...1  direct sound added as delayed wall/ceiling reflections
    float lfe;       ///< 0...2  low end sent to the LFE channel
    float room;      ///< 0...1  room reverb level, played by the side, rear and ceiling speakers
    float decay;     ///< seconds until the reverb has fallen by 60 dB
    float warmth;    ///< dB added to the lows, fading out towards 700 Hz. 0 keeps the original tone
} ssa_params;

// MARK: - Upmixer

typedef struct ssa_upmixer ssa_upmixer;

ssa_upmixer *_Nullable ssa_upmixer_create(double sampleRate);
void ssa_upmixer_destroy(ssa_upmixer *_Nullable u);
/// Fixed delay, in frames, between input and every bed channel.
uint32_t ssa_upmixer_latency(const ssa_upmixer *_Nonnull u);
void ssa_upmixer_process(ssa_upmixer *_Nonnull u,
                         const float *_Nonnull left, const float *_Nonnull right,
                         float *_Nonnull const *_Nonnull bed,
                         uint32_t frames, const ssa_params *_Nonnull p);

enum { SSA_TONE_BANDS = 19 };
/// Centre frequency of a tone band: half-octave steps from 31 Hz to 16 kHz.
float ssa_tone_frequency(uint32_t band);
/// Equalises the whole bed without shifting phase. Gains in dB, flat by default.
void ssa_upmixer_set_tone(ssa_upmixer *_Nonnull u, const float *_Nonnull gains);

/// Upmixes to 5.1 (the first six bed channels) the way macOS does before it renders stereo as
/// spatial audio: centred sound to a real centre speaker, panned sound untouched in the front
/// pair, part of the ambience to the surrounds. `surround` 1 gives the proportions of macOS.
void ssa_upmixer_set_wide(ssa_upmixer *_Nonnull u, bool wide, float surround);
/// Forgets all sound. Safe on the audio thread.
void ssa_upmixer_reset(ssa_upmixer *_Nonnull u);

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
typedef enum {
    /// 7.1.4 upmix with the settings of ssa_params.
    SSA_MODE_BED,
    /// The plain stereo signal on two virtual speakers in Apple's room, with almost no delay.
    SSA_MODE_DIRECT,
    /// 5.1 upmix in Apple's room, the way macOS spatializes stereo.
    SSA_MODE_WIDE,
} ssa_mode;

/// Switching fades briefly and needs no new engine.
void ssa_engine_set_mode(ssa_engine *_Nonnull e, ssa_mode mode);
/// True if the tuning that macOS uses for its own spatial audio could be loaded for direct and wide.
bool ssa_engine_has_apple_tuning(const ssa_engine *_Nonnull e);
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
bool ssa_engine_uses_personalized_hrtf(const ssa_engine *_Nonnull e);
/// Delay of the selected mode, in frames.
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

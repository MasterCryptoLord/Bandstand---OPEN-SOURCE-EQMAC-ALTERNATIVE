#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

#define BS_MAX_BANDS 64
#define BS_MAX_SOURCES 24

typedef enum : int32_t {
    BS_BELL = 0,
    BS_LOW_SHELF,
    BS_HIGH_SHELF,
    BS_LOW_PASS,
    BS_HIGH_PASS,
    BS_NOTCH,
    BS_BAND_PASS,
} bs_filter_type;

typedef struct {
    bs_filter_type type;
    bool enabled;
    double freq;
    double gain_db;
    double q;
} bs_band;

typedef enum : int32_t {
    BS_ROOM_NONE = 0,
    BS_ROOM_STUDIO,
    BS_ROOM_LIVING,
    BS_ROOM_LARGE,
    BS_ROOM_HALL,
    BS_ROOM_CATHEDRAL,
} bs_room;

typedef struct {
    bool eq_enabled;
    double preamp_db;   // applied only while the EQ is enabled
    double output_db;   // master gain, may be positive (boost)
    double balance;     // -1 left ... +1 right
    double width;       // 0 mono ... 1 unchanged ... 2 wide
    double crossfeed;   // 0 off ... 1 strong
    bool limiter;
    double ceiling_db;
    bs_room room;
    double room_mix;    // 0 dry ... 1 mostly room
    double reverb_mix;  // the echo tail, independent of the room
    double reverb_decay;  // seconds
    double surround_mix;  // 3D: 0 off ... 1 full
    double speed;       // 1 normal, lower = deeper pitch for live sound. Files are slowed by their reader.
    double bass_db;     // bass boost effect, independent of the EQ: 0 off ... 12 strongest
} bs_globals;

typedef struct bs_engine bs_engine;

bs_engine *bs_engine_create(double sample_rate);
void bs_engine_destroy(bs_engine *e);

/// Clears all history and changes the rate. Only call while no audio is running.
void bs_engine_reset(bs_engine *e, double sample_rate);

/// Hands new settings to the audio thread without locking. Call from one thread only.
void bs_engine_set_params(bs_engine *e, const bs_band *_Nullable bands, int32_t count, const bs_globals *globals);
void bs_engine_set_source(bs_engine *e, int32_t index, float gain, bool bypass_eq);
/// Fades the whole output in or out over about 20 ms.
void bs_engine_set_audible(bs_engine *e, bool audible);

/// Mixes interleaved float sources and writes stereo. Real-time safe.
void bs_engine_process(bs_engine *e, const float *_Nullable const *_Nonnull sources, const int32_t *channels, int32_t source_count,
                       float *out_l, float *out_r, int32_t frames);

/// The deck plays a file through the engine. One feeder thread writes; the audio thread reads.
/// Returns how many interleaved stereo frames were accepted.
int32_t bs_engine_deck_write(bs_engine *e, const float *frames, int32_t count);
int32_t bs_engine_deck_buffered(const bs_engine *e);
void bs_engine_deck_set_playing(bs_engine *e, bool playing);
/// Drops everything written so far, with a short fade. Call from the feeder thread.
void bs_engine_deck_flush(bs_engine *e);

/// Seconds for a room to die away by 60 dB. Rooms are short; the long tail is the reverb.
double bs_room_decay(bs_room room);

/// Tells the IO proc where the tap streams start and which output channels to use (zero based).
void bs_engine_configure_io(bs_engine *e, int32_t first_tap_stream, int32_t tap_count, int32_t left, int32_t right);
/// An AudioDeviceIOProc. Client data must be the bs_engine.
OSStatus bs_engine_io_proc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                           const AudioTimeStamp *input_time, AudioBufferList *output,
                           const AudioTimeStamp *output_time, void *_Nullable client);

int32_t bs_engine_latency_frames(const bs_engine *e);
uint64_t bs_engine_rendered_frames(const bs_engine *e);
/// Peak since the last call, linear.
float bs_engine_take_source_peak(bs_engine *e, int32_t index);
float bs_engine_take_output_peak(bs_engine *e);
/// Smallest limiter gain since the last call (1 = not limiting).
float bs_engine_take_limiter_gain(bs_engine *e);
/// Copies the newest `count` mono samples, before or after processing.
void bs_engine_copy_recent(const bs_engine *e, bool processed, float *out, int32_t count);

/// Exact magnitude of one filter, in dB, as the engine realises it.
double bs_band_response_db(const bs_band *band, double sample_rate, double freq);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

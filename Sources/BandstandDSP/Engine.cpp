#include "BandstandDSP.h"
#include "Effects.hpp"
#include "RoomModel.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cfenv>
#include <cmath>
#include <cstring>
#include <memory>
#include <new>

namespace {

using bs::vec2;

constexpr int kMaxChunk = 1024;     // largest slice handled in one pass
constexpr int kRing = 1 << 15;      // recent audio kept for the spectrum
constexpr int kMaxLookahead = 1024;

constexpr bs_globals kNeutral{false, 0, 0, 0, 1, 0, true, -0.3, BS_ROOM_NONE, 0, 0, 2.5, 0, 1, 0};

inline double db_to_gain(double db) { return std::pow(10.0, db / 20.0); }

// State variable filter, after Andrew Simper's trapezoidal design. Unlike a plain biquad it stays
// stable while its coefficients move, so dragging a band never pops.
struct Coeffs {
    double g = 0.1, k = 1, m0 = 1, m1 = 0, m2 = 0;
    bool is_identity() const { return m0 == 1 && m1 == 0 && m2 == 0; }
};

Coeffs design(const bs_band &b, double fs) {
    const double freq = std::clamp(b.freq, 5.0, fs * 0.49);
    const double q = std::clamp(b.q, 0.05, 40.0);
    const double A = std::pow(10.0, std::clamp(b.gain_db, -48.0, 48.0) / 40.0);
    Coeffs c;
    c.g = std::tan(M_PI * freq / fs);
    c.k = 1.0 / q;
    switch (b.type) {
    case BS_BELL:
        c.k = 1.0 / (q * A);
        c.m0 = 1, c.m1 = c.k * (A * A - 1), c.m2 = 0;
        break;
    case BS_LOW_SHELF:
        c.g /= std::sqrt(A);
        c.m0 = 1, c.m1 = c.k * (A - 1), c.m2 = A * A - 1;
        break;
    case BS_HIGH_SHELF:
        c.g *= std::sqrt(A);
        c.m0 = A * A, c.m1 = c.k * (1 - A) * A, c.m2 = 1 - A * A;
        break;
    case BS_LOW_PASS:  c.m0 = 0, c.m1 = 0, c.m2 = 1; break;
    case BS_HIGH_PASS: c.m0 = 1, c.m1 = -c.k, c.m2 = -1; break;
    case BS_NOTCH:     c.m0 = 1, c.m1 = -c.k, c.m2 = 0; break;
    case BS_BAND_PASS: c.m0 = 0, c.m1 = c.k, c.m2 = 0; break;
    }
    return c;
}

struct Filter {
    Coeffs cur, target, step;
    int glide_left = 0;
    vec2 ic1 = 0, ic2 = 0;

    bool idle() const { return glide_left == 0 && cur.is_identity(); }

    void aim(Coeffs next, bool on, int samples) {
        if (!on) {
            // Glide to "pass through" in place, then the filter is skipped entirely.
            next = target;
            next.m0 = 1, next.m1 = 0, next.m2 = 0;
        } else if (idle()) {
            cur.g = next.g, cur.k = next.k;
            ic1 = 0, ic2 = 0;
        }
        target = next;
        glide_left = samples;
        const double r = 1.0 / samples;
        step = {(target.g - cur.g) * r, (target.k - cur.k) * r, (target.m0 - cur.m0) * r,
                (target.m1 - cur.m1) * r, (target.m2 - cur.m2) * r};
    }

    void run(vec2 *x, int n) {
        int i = 0;
        // While settings move, every sample gets its own coefficients, so there is no zipper noise.
        for (; i < n && glide_left > 0; ++i) {
            if (--glide_left == 0) {
                cur = target;
            } else {
                cur.g += step.g, cur.k += step.k;
                cur.m0 += step.m0, cur.m1 += step.m1, cur.m2 += step.m2;
            }
            tick(x[i], 1.0 / (1.0 + cur.g * (cur.g + cur.k)));
        }
        const double a1 = 1.0 / (1.0 + cur.g * (cur.g + cur.k));
        for (; i < n; ++i) tick(x[i], a1);
    }

    inline void tick(vec2 &x, double a1) {
        const double a2 = cur.g * a1, a3 = cur.g * a2;
        const vec2 v3 = x - ic2;
        const vec2 v1 = a1 * ic1 + a2 * v3;
        const vec2 v2 = ic2 + a2 * ic1 + a3 * v3;
        ic1 = 2.0 * v1 - ic1;
        ic2 = 2.0 * v2 - ic2;
        x = cur.m0 * x + cur.m1 * v1 + cur.m2 * v2;
    }
};

struct Glide {
    double value = 0, target = 0;
    double next(double coeff) { return value += (target - value) * coeff; }
    void snap(double v) { value = target = v; }
};

/// Lifts the low end and keeps lifted bass from pushing everything else down. Full-scale music has no room
/// for more bass, and a plain limiter answers by ducking the whole song on every kick. Here only the bass is held,
/// and never below the level it had before it was lifted.
struct Bass {
    Filter shelf;
    Glide lift, blend, harmonics;
    vec2 low1 = 0, low2 = 0;
    double env = 0, hp1 = 0, hp2 = 0, lp = 0;
    double split = 0.02, attack = 0.005, release = 0.0001, hp = 0.01, lpc = 0.04;

    void reset(double fs) {
        auto pole = [fs](double hz) { return 1 - std::exp(-2 * M_PI * hz / fs); };
        shelf = Filter{};
        lift.snap(1), blend.snap(0), harmonics.snap(0);
        low1 = low2 = 0, env = hp1 = hp2 = lp = 0;
        split = pole(240), hp = pole(70), lpc = pole(400);
        attack = 1 - std::exp(-1 / (0.006 * fs)), release = 1 - std::exp(-1 / (0.16 * fs));
    }
    static bs_band band(double db) { return {BS_LOW_SHELF, true, 100, db, 0.7}; }

    void aim(double strength, double db, double lift_db, bool guard, double fs, int samples) {
        if (db > 0 || !shelf.idle()) shelf.aim(design(band(db), fs), db > 0, samples);
        harmonics.target = 0.55 * std::clamp(strength, 0.0, 12.0) / 12;
        lift.target = db_to_gain(std::max(0.0, lift_db));
        blend.target = guard ? std::clamp(lift_db / 3, 0.0, 1.0) : 0;
    }
    void snap() { lift.snap(lift.target), blend.snap(blend.target), harmonics.snap(harmonics.target); }

    void run(vec2 *x, int n, double out_gain, double glide) {
        if (!shelf.idle()) shelf.run(x, n);
        if (blend.target == 0 && harmonics.target == 0 && blend.value < 1e-4 && harmonics.value < 1e-4) {
            blend.snap(0), harmonics.snap(0), lift.snap(lift.target);
            low1 = low2 = 0, env = hp1 = hp2 = lp = 0;
            return;
        }
        const double top = 0.72 / std::max(1.0, out_gain), knee = 0.3 * top;
        auto soften = [top, knee](double v) {
            const double a = std::fabs(v);
            return a <= top ? v : std::copysign(top + knee * std::tanh((a - top) / knee), v);
        };
        for (int i = 0; i < n; ++i) {
            low1 += (x[i] - low1) * split, low2 += (low1 - low2) * split;
            const double level = std::max(std::fabs(low2.x), std::fabs(low2.y));
            env += (level - env) * (level > env ? attack : release);
            const double hold = std::max(std::min(1.0, top / std::max(env, 1e-9)), 1 / std::max(1.0, lift.next(glide)));
            const vec2 held = vec2{soften(low2.x * hold), soften(low2.y * hold)};
            const vec2 low = low2 + (held - low2) * blend.next(glide);
            // Overtones of the bass: ears infer the deep note from them, even where a small speaker cannot play it.
            const double folded = std::fabs(low.x + low.y) * 0.5;
            hp1 += (folded - hp1) * hp;
            hp2 += (folded - hp1 - hp2) * hp;
            lp += (folded - hp1 - hp2 - lp) * lpc;
            x[i] += low - low2 + lp * harmonics.next(glide);
        }
    }
};

// Look-ahead peak limiter. The gain curve is a moving average of a sliding minimum, which
// guarantees the ceiling is respected without any hard clipping.
struct Limiter {
    int length = 96;
    double release = 0.001;
    std::array<vec2, kMaxLookahead> delay{};
    std::array<double, kMaxLookahead> average{};
    std::array<double, kMaxLookahead> min_value{};
    std::array<int64_t, kMaxLookahead> min_index{};
    int head = 0, count = 0, pos = 0;
    int64_t now = 0;
    double env = 1, sum = 0;

    void reset(double fs) {
        length = std::clamp(int(fs * 0.002), 16, kMaxLookahead - 1);
        release = 1.0 - std::exp(-1.0 / (0.12 * fs));
        delay.fill(vec2(0));
        average.fill(1.0);
        head = count = pos = 0;
        now = 0;
        env = 1;
        sum = length;
    }

    vec2 tick(vec2 x, bool on, double ceiling, double &gain_out) {
        const double peak = std::max(std::fabs(x.x), std::fabs(x.y));
        const double want = on && peak > ceiling ? ceiling / peak : 1.0;
        while (count > 0 && min_value[(head + count - 1) % kMaxLookahead] >= want) --count;
        const int slot = (head + count) % kMaxLookahead;
        min_value[slot] = want, min_index[slot] = now;
        ++count;
        while (min_index[head] <= now - length) head = (head + 1) % kMaxLookahead, --count;
        ++now;

        env = std::min(min_value[head], env + (1.0 - env) * release);
        sum += env - average[pos];
        average[pos] = env;
        delay[pos] = x;
        pos = pos + 1 == length ? 0 : pos + 1;  // now points at the oldest sample: length - 1 ago
        const double gain = std::min(1.0, sum / length);
        gain_out = gain;
        vec2 y = delay[pos] * gain;
        if (on) {  // rounding guard only
            y.x = std::clamp(y.x, -ceiling, ceiling);
            y.y = std::clamp(y.y, -ceiling, ceiling);
        }
        return y;
    }
};

struct Params {
    std::array<bs_band, BS_MAX_BANDS> bands{};
    int count = 0;
    bs_globals globals = kNeutral;
    double lift_db = 0;  // how far EQ, preamp and bass boost together raise the low end
    double shelf_db = 0;  // the bass boost's share
};

// Single writer, single reader, never blocks, always yields the newest value.
struct Mailbox {
    std::array<Params, 3> slots;
    std::atomic<int> middle{1};
    int back = 0, front = 2;
    static constexpr int kFresh = 4;

    void post(const Params &p) {
        slots[back] = p;
        back = middle.exchange(back | kFresh, std::memory_order_acq_rel) & 3;
    }
    const Params *take() {
        if (!(middle.load(std::memory_order_relaxed) & kFresh)) return nullptr;
        front = middle.exchange(front, std::memory_order_acq_rel) & 3;
        return &slots[front];
    }
};

struct Ring {
    std::array<std::atomic<float>, kRing> data{};
    std::atomic<uint64_t> written{0};

    void write(const vec2 *x, int n) {
        const uint64_t at = written.load(std::memory_order_relaxed);
        for (int i = 0; i < n; ++i)
            data[(at + i) & (kRing - 1)].store(float((x[i].x + x[i].y) * 0.5), std::memory_order_relaxed);
        written.store(at + n, std::memory_order_release);
    }
};

inline void raise_peak(std::atomic<float> &slot, float value) {
    float old = slot.load(std::memory_order_relaxed);
    while (value > old && !slot.compare_exchange_weak(old, value, std::memory_order_relaxed)) {}
}

inline void lower_floor(std::atomic<float> &slot, float value) {
    float old = slot.load(std::memory_order_relaxed);
    while (value < old && !slot.compare_exchange_weak(old, value, std::memory_order_relaxed)) {}
}

struct Source {
    std::atomic<float> gain{1};
    std::atomic<bool> bypass{false};
    std::atomic<float> peak{0};
    double level = 1, direct = 0;  // audio thread only
};

}  // namespace

struct bs_engine {
    double fs = 48000;
    double glide = 0.002;
    int ramp_samples = 960;

    Mailbox mailbox;
    bs_globals globals = kNeutral;
    std::array<Filter, BS_MAX_BANDS> filters;
    Glide preamp, gain_l, gain_r, width, cross, fade;
    Limiter limiter;
    Bass bass;

    bs::RoomEffect room;
    bs::Space tail;
    bs::Surround surround;
    bs::Deepener deepener;
    bs::Deck deck;
    Glide deep, speed;
    bool deepener_on = false;

    double cross_coeff = 0.09, cross_low = 0;

    std::array<Source, BS_MAX_SOURCES> sources;
    std::array<vec2, kMaxChunk> main_bus, direct_bus;
    std::array<float, kMaxChunk> scratch_l, scratch_r;

    std::atomic<bool> audible{true};
    std::atomic<uint64_t> rendered{0};
    std::atomic<float> output_peak{0}, limiter_gain{1};
    Ring before, after;

    int first_tap = 0, tap_count = 1, left = 0, right = 1;

    void adopt(const Params &p, bool instantly) {
        globals = p.globals;
        const int samples = instantly ? 1 : ramp_samples;
        for (int i = 0; i < BS_MAX_BANDS; ++i) {
            const bool on = globals.eq_enabled && i < p.count && p.bands[i].enabled;
            if (!on && filters[i].idle()) continue;
            filters[i].aim(on ? design(p.bands[i], fs) : Coeffs{}, on, samples);
        }
        preamp.target = globals.eq_enabled ? db_to_gain(globals.preamp_db) : 1.0;
        bass.aim(globals.bass_db, p.shelf_db, p.lift_db, globals.limiter, fs, samples);
        const double out = db_to_gain(globals.output_db);
        const double bal = std::clamp(globals.balance, -1.0, 1.0);
        gain_l.target = out * (bal > 0 ? 1 - bal : 1);
        gain_r.target = out * (bal < 0 ? 1 + bal : 1);
        width.target = std::clamp(globals.width, 0.0, 2.0);
        cross.target = std::clamp(globals.crossfeed, 0.0, 1.0) * 0.7;
        const double s = std::clamp(globals.speed, 0.5, 1.0);
        deep.target = s < 0.999 ? 1 : 0;
        if (deep.target > 0) speed.target = s;
    }

    void reset(double rate) {
        fs = rate;
        glide = 1.0 - std::exp(-1.0 / (0.006 * fs));
        ramp_samples = std::max(1, int(0.02 * fs));
        cross_coeff = 1.0 - std::exp(-2 * M_PI * 700.0 / fs);
        cross_low = 0;
        for (auto &f : filters) f = Filter{};
        preamp.snap(1), gain_l.snap(1), gain_r.snap(1), width.snap(1), cross.snap(0), fade.snap(0);
        deep.snap(0), speed.snap(1);
        deepener_on = false;
        room.prepare(fs), tail.reset(), surround.reset(fs);
        deepener.configure(fs);
        limiter.reset(fs), bass.reset(fs);
        for (auto &s : sources) s.level = s.gain.load(), s.direct = s.bypass.load() ? 1 : 0, s.peak = 0;
        output_peak = 0, limiter_gain = 1;
        for (auto &v : before.data) v.store(0, std::memory_order_relaxed);
        for (auto &v : after.data) v.store(0, std::memory_order_relaxed);
    }

    void deepen(int n) {
        if (deep.target > 0 && !deepener_on) {
            deepener_on = true;
            deepener.engage();
            speed.value = speed.target;
        }
        for (int i = 0; i < n; ++i) {
            deepener.feed(main_bus[i]);
            if (!deepener_on) continue;
            const double d = deep.next(glide);
            main_bus[i] = main_bus[i] * (1 - d) + deepener.tick(speed.next(glide)) * d;
        }
        if (deepener_on && deep.target == 0 && deep.value < 1e-4) deepener_on = false, deep.snap(0);
    }

    void add_spaces(int n) {
        const double room_mix = std::clamp(globals.room_mix, 0.0, 1.0), tail_mix = std::clamp(globals.reverb_mix, 0.0, 1.0);
        room.run(main_bus.data(), n, room_mix > 0 ? int(globals.room) : 0, room_mix, glide);
        tail.run(main_bus.data(), n, tail_mix > 0 ? 1 : 0, bs::tail_shape(std::clamp(globals.reverb_decay, 0.2, 12.0)), tail_mix, fs, glide);
        surround.run(main_bus.data(), n, std::clamp(globals.surround_mix, 0.0, 1.0), glide);
    }

    void process(const float *const *src, const int32_t *channels, int n_src, float *out_l, float *out_r, int n) {
        if (const Params *p = mailbox.take()) adopt(*p, false);
        fade.target = audible.load(std::memory_order_relaxed) ? 1 : 0;

        std::fill_n(main_bus.begin(), n, vec2(0));
        std::fill_n(direct_bus.begin(), n, vec2(0));
        for (int s = 0; s < std::min(n_src, BS_MAX_SOURCES); ++s) {
            if (!src[s] || channels[s] < 1) continue;
            Source &source = sources[s];
            const double want = source.gain.load(std::memory_order_relaxed);
            const double route = source.bypass.load(std::memory_order_relaxed) ? 1 : 0;
            const int ch = channels[s], r = ch > 1 ? 1 : 0;
            float peak = 0;
            for (int i = 0; i < n; ++i) {
                source.level += (want - source.level) * glide;
                source.direct += (route - source.direct) * glide;
                const vec2 x = vec2{src[s][i * ch], src[s][i * ch + r]} * source.level;
                peak = std::max(peak, float(std::max(std::fabs(x.x), std::fabs(x.y))));
                main_bus[i] += x * (1 - source.direct);
                direct_bus[i] += x * source.direct;
            }
            raise_peak(source.peak, peak);
        }

        deepen(n);
        deck.add(main_bus.data(), n, glide);
        // What the listener would have heard, for the "before" spectrum.
        before.write(main_bus.data(), n);

        for (int i = 0; i < n; ++i) main_bus[i] *= preamp.next(glide);
        for (auto &f : filters)
            if (!f.idle()) f.run(main_bus.data(), n);

        add_spaces(n);
        bass.run(main_bus.data(), n, std::max(gain_l.target, gain_r.target), glide);

        const double ceiling = db_to_gain(std::min(0.0, globals.ceiling_db));
        double least = 1;
        float peak = 0;
        for (int i = 0; i < n; ++i) {
            vec2 x = main_bus[i] + direct_bus[i];

            // Crossfeed lets each ear hear some of the other's low end, as speakers do. It works on the
            // difference between channels only, so centred voices are untouched.
            const double mid = (x.x + x.y) * 0.5;
            double side = (x.x - x.y) * 0.5;
            cross_low += (side - cross_low) * cross_coeff;
            side = (side - cross_low * cross.next(glide)) * width.next(glide);
            x = vec2{(mid + side) * gain_l.next(glide), (mid - side) * gain_r.next(glide)};

            double g;
            x = limiter.tick(x, globals.limiter, ceiling, g) * fade.next(glide);
            least = std::min(least, g);
            peak = std::max(peak, float(std::max(std::fabs(x.x), std::fabs(x.y))));
            main_bus[i] = x;
            out_l[i] = float(x.x);
            out_r[i] = float(x.y);
        }
        after.write(main_bus.data(), n);
        raise_peak(output_peak, peak);
        lower_floor(limiter_gain, float(least));
        rendered.fetch_add(uint64_t(n), std::memory_order_relaxed);
    }
};

bs_engine *bs_engine_create(double sample_rate) {
    auto *e = new (std::nothrow) bs_engine;
    if (e) e->reset(sample_rate);
    return e;
}

void bs_engine_destroy(bs_engine *e) { delete e; }

void bs_engine_reset(bs_engine *e, double sample_rate) {
    // Coefficients depend on the rate, so re-derive them from the last settings received.
    (void)e->mailbox.take();
    e->reset(sample_rate);
    e->adopt(e->mailbox.slots[e->mailbox.front], true);
    e->preamp.snap(e->preamp.target), e->gain_l.snap(e->gain_l.target), e->gain_r.snap(e->gain_r.target);
    e->width.snap(e->width.target), e->cross.snap(e->cross.target), e->bass.snap();
}

void bs_engine_set_params(bs_engine *e, const bs_band *bands, int32_t count, const bs_globals *globals) {
    Params p;
    p.count = std::clamp(count, 0, BS_MAX_BANDS);
    if (bands) std::copy_n(bands, p.count, p.bands.begin());
    p.globals = *globals;
    if (globals->eq_enabled)
        for (double f : {30.0, 45.0, 65.0, 90.0, 125.0}) {
            double db = globals->preamp_db;
            for (int i = 0; i < p.count; ++i) db += bs_band_response_db(&p.bands[i], e->fs, f);
            p.lift_db = std::max(p.lift_db, db);
        }
    // On top of a big EQ boost, the last few decibels would only be paid for by everything else.
    p.shelf_db = std::clamp(globals->bass_db, 0.0, 12.0);
    if (globals->limiter) p.shelf_db = std::min(p.shelf_db, std::max(3.0, 17 - p.lift_db));
    p.lift_db += p.shelf_db;
    e->mailbox.post(p);
}

void bs_engine_set_source(bs_engine *e, int32_t index, float gain, bool bypass_eq) {
    if (index < 0 || index >= BS_MAX_SOURCES) return;
    e->sources[index].gain.store(gain, std::memory_order_relaxed);
    e->sources[index].bypass.store(bypass_eq, std::memory_order_relaxed);
}

void bs_engine_set_audible(bs_engine *e, bool audible) { e->audible.store(audible, std::memory_order_relaxed); }

void bs_engine_process(bs_engine *e, const float *const *sources, const int32_t *channels, int32_t source_count,
                       float *out_l, float *out_r, int32_t frames) {
    const int n_src = std::min(source_count, BS_MAX_SOURCES);
    const float *cursor[BS_MAX_SOURCES];
    for (int done = 0; done < frames;) {
        const int n = std::min(frames - done, kMaxChunk);
        for (int s = 0; s < n_src; ++s) cursor[s] = sources[s] ? sources[s] + size_t(done) * channels[s] : nullptr;
        e->process(cursor, channels, n_src, out_l + done, out_r + done, n);
        done += n;
    }
}

void bs_engine_configure_io(bs_engine *e, int32_t first_tap_stream, int32_t tap_count, int32_t left, int32_t right) {
    e->first_tap = first_tap_stream, e->tap_count = tap_count, e->left = left, e->right = right;
}

OSStatus bs_engine_io_proc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *input, const AudioTimeStamp *,
                           AudioBufferList *output, const AudioTimeStamp *, void *client) {
    auto *e = static_cast<bs_engine *>(client);
    if (!e || !output || output->mNumberBuffers == 0) return noErr;

    fenv_t saved;
    fegetenv(&saved);
#if defined(__arm64__)
    fesetenv(FE_DFL_DISABLE_DENORMS_ENV);
#elif defined(__x86_64__)
    fesetenv(FE_DFL_DISABLE_SSE_DENORMS_ENV);
#endif

    int frames = 0, total_channels = 0;
    for (UInt32 b = 0; b < output->mNumberBuffers; ++b) {
        AudioBuffer &buf = output->mBuffers[b];
        if (!buf.mData || buf.mNumberChannels == 0) continue;
        std::memset(buf.mData, 0, buf.mDataByteSize);
        const int f = int(buf.mDataByteSize / (sizeof(float) * buf.mNumberChannels));
        frames = frames == 0 ? f : std::min(frames, f);
        total_channels += int(buf.mNumberChannels);
    }

    const float *src[BS_MAX_SOURCES] = {};
    int32_t ch[BS_MAX_SOURCES] = {};
    const int n_src = std::min(e->tap_count, BS_MAX_SOURCES);
    for (int s = 0; s < n_src; ++s) {
        const int b = e->first_tap + s;
        if (!input || b >= int(input->mNumberBuffers)) continue;
        const AudioBuffer &buf = input->mBuffers[b];
        if (!buf.mData || buf.mNumberChannels == 0) continue;
        if (int(buf.mDataByteSize / (sizeof(float) * buf.mNumberChannels)) < frames) continue;
        src[s] = static_cast<const float *>(buf.mData);
        ch[s] = int32_t(buf.mNumberChannels);
    }

    for (int done = 0; done < frames;) {
        const int n = std::min(frames - done, kMaxChunk);
        const float *cursor[BS_MAX_SOURCES];
        for (int s = 0; s < n_src; ++s) cursor[s] = src[s] ? src[s] + size_t(done) * ch[s] : nullptr;
        float *l = e->scratch_l.data(), *r = e->scratch_r.data();
        e->process(cursor, ch, n_src, l, r, n);

        int base = 0;
        for (UInt32 b = 0; b < output->mNumberBuffers; ++b) {
            AudioBuffer &buf = output->mBuffers[b];
            if (!buf.mData || buf.mNumberChannels == 0) continue;
            const int c = int(buf.mNumberChannels);
            float *out = static_cast<float *>(buf.mData) + size_t(done) * c;
            if (total_channels == 1) {
                for (int i = 0; i < n; ++i) out[i] = (l[i] + r[i]) * 0.5f;
            } else {
                if (e->left >= base && e->left < base + c)
                    for (int i = 0; i < n; ++i) out[i * c + e->left - base] = l[i];
                if (e->right >= base && e->right < base + c)
                    for (int i = 0; i < n; ++i) out[i * c + e->right - base] = r[i];
            }
            base += c;
        }
        done += n;
    }
    fesetenv(&saved);
    return noErr;
}

int32_t bs_engine_deck_write(bs_engine *e, const float *frames, int32_t count) { return e->deck.write(frames, count); }
int32_t bs_engine_deck_buffered(const bs_engine *e) { return e->deck.buffered(); }
void bs_engine_deck_set_playing(bs_engine *e, bool playing) { e->deck.set_playing(playing); }
void bs_engine_deck_flush(bs_engine *e) { e->deck.flush(); }
double bs_room_decay(bs_room room) { return room == BS_ROOM_NONE ? 0 : bs::hall_shape(int(room)).decay; }

int32_t bs_engine_latency_frames(const bs_engine *e) { return e->limiter.length - 1; }
uint64_t bs_engine_rendered_frames(const bs_engine *e) { return e->rendered.load(std::memory_order_relaxed); }

float bs_engine_take_source_peak(bs_engine *e, int32_t index) {
    if (index < 0 || index >= BS_MAX_SOURCES) return 0;
    return e->sources[index].peak.exchange(0, std::memory_order_relaxed);
}
float bs_engine_take_output_peak(bs_engine *e) { return e->output_peak.exchange(0, std::memory_order_relaxed); }
float bs_engine_take_limiter_gain(bs_engine *e) { return e->limiter_gain.exchange(1, std::memory_order_relaxed); }

void bs_engine_copy_recent(const bs_engine *e, bool processed, float *out, int32_t count) {
    const Ring &ring = processed ? e->after : e->before;
    const uint64_t end = ring.written.load(std::memory_order_acquire);
    count = std::min(count, kRing);
    for (int i = 0; i < count; ++i)
        out[i] = ring.data[(end - uint64_t(count) + uint64_t(i)) & (kRing - 1)].load(std::memory_order_relaxed);
}

double bs_band_response_db(const bs_band *band, double sample_rate, double freq) {
    if (!band->enabled) return 0;
    const Coeffs c = design(*band, sample_rate);
    // Evaluate m0 + m1*s/(s^2+ks+1) + m2/(s^2+ks+1) on the bilinear-warped frequency axis.
    const double w = std::tan(M_PI * std::min(freq, sample_rate * 0.4999) / sample_rate) / c.g;
    const double dr = 1 - w * w, di = c.k * w;
    const double nr = c.m0 * dr + c.m2, ni = c.m0 * di + c.m1 * w;
    const double mag2 = (nr * nr + ni * ni) / (dr * dr + di * di);
    return 10 * std::log10(std::max(mag2, 1e-16));
}

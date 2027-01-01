#pragma once
#include "BandstandDSP.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>

namespace bs {

typedef double vec2 __attribute__((ext_vector_type(2)));

struct Room {
    double size, decay, predelay, damping;
};

/// The reverb effect: one large, bright, neutral space whose length is up to the listener.
inline Room tail_shape(double decay) { return {1.1, decay, 0.012, 7000}; }

/// Feedback delay network: eight delay lines that keep feeding one another, so echoes multiply into a smooth tail.
class Reverb {
    static constexpr int kLines = 8, kSize = 1 << 15, kPre = 1 << 13, kDiffuse = 1 << 12, kStages = 4, kSlice = 32;
    std::array<std::array<float, kSize>, kLines> line{};
    std::array<vec2, kPre> pre{};
    std::array<std::array<vec2, kDiffuse>, kStages> diffuse{};
    std::array<double, kLines> length{}, gain{}, gain_goal{}, gain_step{}, low{}, offset{}, drift{};
    std::array<int, kStages> diffuse_len{};
    uint32_t at = 0;
    int pre_len = 1, slice = 0;
    double damp = 0.5, cut = 0.02, level = 0.3, level_goal = 0.3, level_step = 0, rate = 48000, phase = 0, phase_step = 0, depth = 4;
    vec2 rumble = 0;

public:
    void configure(const Room &r, double fs) {
        static constexpr double ms[kLines] = {29.7, 37.1, 41.1, 43.7, 53.3, 61.9, 67.3, 73.1};
        static constexpr double dms[kStages] = {1.9, 3.1, 4.7, 7.3};
        rate = fs;
        depth = 0.00018 * fs;
        for (int i = 0; i < kLines; ++i) {
            length[i] = std::min(ms[i] * 0.001 * r.size * fs, kSize - 4.0 * depth - 8);
        }
        for (int i = 0; i < kStages; ++i)
            diffuse_len[i] = std::clamp(int(dms[i] * 0.001 * std::sqrt(r.size) * fs), 1, kDiffuse - 1);
        pre_len = std::clamp(int(r.predelay * fs), 1, kPre - 1);
        damp = 1 - std::exp(-2 * M_PI * std::min(r.damping, fs * 0.4) / fs);
        cut = 1 - std::exp(-2 * M_PI * 160 / fs);
        set_decay(r.decay);
        gain = gain_goal, level = level_goal;
        gain_step.fill(0), level_step = 0;
        phase_step = 2 * M_PI * 0.37 * kSlice / fs;
        clear();
    }

    /// Safe to call while sounding; the change glides in.
    void set_decay(double seconds) {
        double energy = 0;
        for (int i = 0; i < kLines; ++i) {
            gain_goal[i] = std::pow(10.0, -3.0 * length[i] / rate / seconds);
            energy += 1.0 / (1.0 - gain_goal[i] * gain_goal[i]) / kLines;
        }
        level_goal = 1 / std::sqrt(energy);  // long or short, about equally loud
    }

    void clear() {
        for (auto &l : line) l.fill(0);
        pre.fill(vec2(0));
        for (auto &d : diffuse) d.fill(vec2(0));
        low.fill(0), offset.fill(0), drift.fill(0);
        rumble = 0, slice = 0;
    }

    vec2 tick(vec2 x) {
        if (slice-- <= 0) {  // the walls sway a hair, which keeps the tail from ringing
            slice = kSlice - 1;
            for (int i = 0; i < kLines; ++i) gain_step[i] = (gain_goal[i] - gain[i]) * (0.05 / kSlice);
            level_step = (level_goal - level) * (0.05 / kSlice);
            phase = std::fmod(phase + phase_step, 2 * M_PI);
            for (int i = 0; i < kLines; ++i)
                drift[i] = ((1 + std::sin(phase * (1 + i % 3) + i * 0.785)) * depth - offset[i]) / kSlice;
        }
        pre[at & (kPre - 1)] = x;
        vec2 v = pre[(at - uint32_t(pre_len)) & (kPre - 1)];
        for (int s = 0; s < kStages; ++s) {
            const vec2 old = diffuse[s][(at - uint32_t(diffuse_len[s])) & (kDiffuse - 1)];
            const vec2 in = v - 0.6 * old;
            diffuse[s][at & (kDiffuse - 1)] = in;
            v = old + 0.6 * in;
        }
        double y[kLines], sum = 0;
        for (int i = 0; i < kLines; ++i) {
            offset[i] += drift[i];
            gain[i] += gain_step[i];
            const double back = length[i] + offset[i];
            const int whole = int(back);
            const double t = back - whole;
            const double raw = line[i][(at - uint32_t(whole)) & (kSize - 1)] * (1 - t) +
                               line[i][(at - uint32_t(whole) - 1) & (kSize - 1)] * t;
            low[i] += (raw - low[i]) * damp;
            y[i] = low[i] * gain[i];
            sum += y[i];
        }
        vec2 out = 0;
        for (int i = 0; i < kLines; ++i) {
            const double in = i & 1 ? v.y : v.x;
            line[i][at & (kSize - 1)] = float(y[i] - sum * (2.0 / kLines) + (i & 2 ? -in : in));
            const double heard = i & 4 ? -y[i] : y[i];
            out += i & 1 ? vec2{0, heard} : vec2{heard, 0};
        }
        ++at;
        rumble += (out - rumble) * cut;
        level += level_step;
        return (out - rumble) * level;
    }
};

/// A reverb with its own fades, so it can come, go and change without a click.
class Space {
    Reverb reverb;
    double wet = 0, send = 0;
    int id = 0;  // which shape is loaded; 0 = none

public:
    void reset() { wet = send = 0, id = 0, reverb.clear(); }

    /// `want` is 0 for off. A different shape is loaded once the old one has faded out.
    void run(vec2 *x, int n, int want, const Room &shape, double mix, double fs, double glide) {
        double target = want == id && want != 0 ? mix : 0;
        if (want != id && wet < 1e-3) {
            wet = send = 0, id = want;
            if (id != 0) reverb.configure(shape, fs), target = mix;
        }
        if (id == 0) return;
        if (want == id) reverb.set_decay(shape.decay);
        for (int i = 0; i < n; ++i) {
            wet += (target - wet) * glide;
            send += (1 - send) * glide * 0.3;  // sound walks into a new space, it does not slam in
            x[i] = x[i] * (1 - 0.5 * wet) + reverb.tick(x[i] * send) * wet;
        }
    }
};

/// 3D: places the two channels on wide virtual speakers and adds a few early reflections from the sides and
/// behind, each shaped by a spherical-head model (after Brown and Duda): the far ear hears sound later and duller.
/// What is common to both channels keeps its tone, so voices stay solid.
class Surround {
    static constexpr int kSize = 1 << 13, kEchoes = 6;
    static constexpr double kHead = 0.0875 / 343.0;  // seconds for sound to cross the head's radius

    struct Shelf {  // one pole, one zero
        double b0 = 1, b1 = 0, a1 = 0, x1 = 0, y1 = 0;
        void set(double top, double bottom, double fs) {
            const double beta = 2 / kHead, k = 2 * fs, d = bottom * k + beta;
            b0 = (top * k + beta) / d, b1 = (beta - top * k) / d, a1 = (beta - bottom * k) / d;
            x1 = y1 = 0;
        }
        double tick(double x) { return y1 = b0 * x + b1 * x1 - a1 * y1, x1 = x, y1; }
    };
    struct Echo {
        bool right = false;  // which channel it repeats
        double gain = 0;
        int delay[2] = {1, 1};
        Shelf ear[2];
    };
    std::array<vec2, kSize> ring{};
    std::array<Echo, kEchoes> echoes;
    Shelf far_ear;
    uint32_t at = 0;
    int cross = 1;
    double wet = 0, low_l = 0, low_r = 0, cut = 0.02;
    bool on = false;

    /// Brightness and lateness at an ear when sound arrives `angle` radians away from it.
    static double bright(double angle) { return 1.05 + 0.95 * std::cos(angle * 1.2); }
    static double late(double angle) {
        return kHead * (angle < M_PI_2 ? 1 - std::cos(angle) : 1 + angle - M_PI_2);
    }

public:
    void reset(double fs) {
        const double speaker = 75 * M_PI / 180, near = M_PI_2 - speaker, far = M_PI_2 + speaker;
        far_ear.set(bright(far), bright(near), fs);
        cross = std::max(1, int(std::lround((late(far) - late(near)) * fs)));
        static constexpr struct { bool right; double degrees, ms, gain; } layout[kEchoes] = {
            {false, 80, 7.1, 0.36}, {true, -80, 8.3, 0.36},   {false, 130, 13.7, 0.30},
            {true, -130, 15.1, 0.30}, {true, 105, 19.3, 0.22}, {false, -105, 21.7, 0.22},
        };  // positive degrees are to the left; past 90 is behind
        for (int i = 0; i < kEchoes; ++i) {
            const double azimuth = layout[i].degrees * M_PI / 180;
            echoes[i].right = layout[i].right;
            echoes[i].gain = layout[i].gain;
            for (int e = 0; e < 2; ++e) {
                // Angle between the sound and this ear's axis, folded to 0...180 degrees.
                const double angle = std::fabs(std::remainder(azimuth - (e == 0 ? M_PI_2 : -M_PI_2), 2 * M_PI));
                echoes[i].ear[e].set(bright(angle) * 0.5, 1, fs);  // the wall soaks up half the treble
                echoes[i].delay[e] = std::min(kSize - 1, int((layout[i].ms * 0.001 + late(angle)) * fs));
            }
        }
        cut = 1 - std::exp(-2 * M_PI * 220 / fs);
        ring.fill(vec2(0));
        wet = low_l = low_r = 0, on = false;
    }

    void run(vec2 *x, int n, double mix, double glide) {
        if (mix > 0) on = true;
        for (int i = 0; i < n; ++i) {
            const vec2 v = x[i];
            ring[++at & (kSize - 1)] = v;
            if (!on) continue;
            wet += (mix - wet) * glide;
            const vec2 past = ring[(at - uint32_t(cross)) & (kSize - 1)];
            const double leak = 0.8 * far_ear.tick((past.x - past.y) * 0.5);
            double l = 0, r = 0;
            for (Echo &e : echoes) {
                const vec2 a = ring[(at - uint32_t(e.delay[0])) & (kSize - 1)], b = ring[(at - uint32_t(e.delay[1])) & (kSize - 1)];
                l += e.gain * e.ear[0].tick(e.right ? a.y : a.x);
                r += e.gain * e.ear[1].tick(e.right ? b.y : b.x);
            }
            low_l += (l - low_l) * cut, low_r += (r - low_r) * cut;  // keep bass out of the echoes, so it stays tight
            const vec2 placed = vec2{v.x - leak + l - low_l, v.y + leak + r - low_r} * 0.86;
            x[i] = v + (placed - v) * wet;
        }
        if (on && mix == 0 && wet < 1e-5) wet = 0, on = false;
    }
};

/// Lowers pitch without changing tempo, for sound that cannot wait. It reads slightly too slowly and, before
/// falling too far behind, skips ahead to a spot where the waveform lines up.
class Deepener {
    static constexpr int kSize = 1 << 15;
    std::array<vec2, kSize> ring{};
    uint32_t at = 0;
    double back = 0, old_back = 0;
    int fade = 0, fade_len = 480, window = 576, reach = 1200, near = 624, far = 3120, step = 4;

    vec2 read(double d) const {
        const int w = int(d);
        const double t = d - w;
        auto g = [&](int k) { return ring[(at - uint32_t(w) - uint32_t(k)) & (kSize - 1)]; };
        const vec2 a = g(-1), b = g(0), c = g(1), e = g(2);
        return b + 0.5 * t * (c - a + t * (2.0 * a - 5.0 * b + 4.0 * c - e + t * (3.0 * (b - c) + e - a)));
    }
    double mono(int d) const {
        const vec2 v = ring[(at - uint32_t(d)) & (kSize - 1)];
        return v.x + v.y;
    }
    double match(int from, int to, int stride) const {
        double cross = 0, power = 1e-9;
        for (int k = 0; k < window; k += stride) {
            const double a = mono(from - k), b = mono(to - k);
            cross += a * b, power += b * b;
        }
        return cross / std::sqrt(power);
    }

public:
    void configure(double fs) {
        fade_len = int(0.010 * fs), window = int(0.012 * fs), reach = int(0.025 * fs);
        near = int(0.013 * fs), far = int(0.065 * fs), step = std::max(1, int(fs / 12000));
        ring.fill(vec2(0));
        back = old_back = near, fade = 0;
    }
    void engage() { back = near, fade = 0; }
    void feed(vec2 x) { ring[++at & (kSize - 1)] = x; }

    vec2 tick(double speed) {
        back += 1 - speed;
        old_back += 1 - speed;
        if (fade == 0 && back >= far) {
            const int here = int(back);
            int best = near;
            double score = -1e30;
            for (int d = near; d < near + reach; d += step)
                if (const double m = match(here, d, step); m > score) score = m, best = d;
            const int centre = best;
            score = -1e30;
            for (int d = std::max(near, centre - step); d <= centre + step; ++d)
                if (const double m = match(here, d, step); m > score) score = m, best = d;
            old_back = back;
            back = best + (back - here);
            fade = fade_len;
        }
        vec2 y = read(back);
        if (fade > 0) {
            const double t = double(fade) / fade_len;
            y = y * (1 - t) + read(old_back) * t;
            --fade;
        }
        return y;
    }
};

/// Hands decoded file audio from the feeder thread to the audio thread.
class Deck {
    static constexpr uint64_t kFrames = 1 << 16;
    std::array<vec2, kFrames> ring{};
    std::atomic<uint64_t> written{0}, taken{0}, discard{0};
    std::atomic<bool> playing{false};
    double level = 0;

public:
    int write(const float *x, int n) {
        const uint64_t w = written.load(std::memory_order_relaxed);
        n = std::min(n, int(kFrames - (w - taken.load(std::memory_order_acquire))));
        for (int i = 0; i < n; ++i) ring[(w + i) & (kFrames - 1)] = vec2{x[2 * i], x[2 * i + 1]};
        written.store(w + n, std::memory_order_release);
        return n;
    }
    int buffered() const {
        const uint64_t from = std::max(taken.load(std::memory_order_acquire), discard.load(std::memory_order_relaxed));
        return int(written.load(std::memory_order_acquire) - from);
    }
    void set_playing(bool on) { playing.store(on, std::memory_order_relaxed); }
    void flush() { discard.store(written.load(std::memory_order_relaxed), std::memory_order_release); }

    void add(vec2 *out, int n, double glide) {
        uint64_t r = taken.load(std::memory_order_relaxed);
        const uint64_t skip = discard.load(std::memory_order_acquire), w = written.load(std::memory_order_acquire);
        const bool on = playing.load(std::memory_order_relaxed);
        for (int i = 0; i < n; ++i) {
            const bool stale = r < skip;
            level += ((on && !stale ? 1.0 : 0.0) - level) * glide;
            if (level < 1e-3 && stale) r = skip;
            if (level < 1e-3 && !on) continue;
            if (r >= w) break;  // ran dry: silence until the feeder catches up
            out[i] += ring[r++ & (kFrames - 1)] * level;
        }
        taken.store(r, std::memory_order_release);
    }
};

}  // namespace bs

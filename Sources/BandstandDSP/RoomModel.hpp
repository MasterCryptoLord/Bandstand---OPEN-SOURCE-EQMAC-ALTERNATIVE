#pragma once
#include "BandstandDSP.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace bs {

typedef double vec2 __attribute__((ext_vector_type(2)));

struct Hall {
    double w, d, h;          // metres
    double decay;            // seconds for the middle of the spectrum to fall 60 dB
    double treble;           // how long 8 kHz lasts, relative to that
    double reflect;          // what a wall gives back
    double early, late;      // balance of distinct reflections and the tail that follows
};

inline const Hall &hall_shape(int r) {
    static constexpr Hall halls[] = {
        {6.0, 4.6, 2.8, 0.40, 0.75, 0.74, 0.90, 0.42},     // none (never heard)
        {6.0, 4.6, 2.8, 0.40, 0.75, 0.74, 0.90, 0.42},     // studio
        {8.0, 5.5, 2.8, 0.65, 0.68, 0.80, 0.80, 0.60},     // living room
        {15.0, 11.0, 5.5, 1.90, 0.58, 0.86, 0.76, 0.88},   // large room
        {17.0, 34.0, 14.0, 3.20, 0.55, 0.90, 0.74, 1.12},  // concert hall
        {13.0, 62.0, 25.0, 8.50, 0.34, 0.93, 0.66, 1.30},  // cathedral, down the nave
    };
    return halls[std::clamp(r, 0, 5)];
}

/// The Room effect. Two loudspeakers stand in a box of real dimensions. Every strong reflection off the walls,
/// floor and ceiling is worked out by mirroring the speakers in those surfaces, and reaches each ear from its
/// true direction. A sixteen-line tail grows out of them. It shares nothing with the Reverb effect.
class RoomModel {
    static constexpr int kSize = 1 << 15, kLines = 16, kSwaying = 4, kTaps = 30, kStages = 5, kDiffuse = 1 << 12, kSlice = 32;

    struct Tap {
        int delay[2];     // to the left and right ear, in samples
        float gain[2];
        bool dull[2];     // after several bounces, or round the far side of the head, treble is lost
    };
    struct Plan {         // everything that takes thought, prepared before audio starts
        std::array<std::array<Tap, kTaps>, 2> taps{};
        std::array<int, 2> count{};
        std::array<int, kLines> length{};
        std::array<double, kLines> gain{}, pole{};
        std::array<int, kStages> diffuse{};
        int late_delay = 1;
        double early = 1, late = 1;
    };
    std::array<Plan, 6> plans;
    const Plan *plan = &plans[1];

    std::array<std::array<float, kSize>, kLines> line{};
    std::array<vec2, kSize> bright{}, dull{};
    std::array<std::array<vec2, kDiffuse>, kStages> diffuse{};
    std::array<double, kLines> low{};
    std::array<double, kSwaying> offset{}, drift{};
    vec2 soft = 0, rumble = 0;
    uint32_t at = 0;
    int slice = 0;
    double soften = 0.4, cut = 0.01, phase = 0, phase_step = 0, depth = 8;

    static void draw(Plan &p, const Hall &r, double fs) {
        const double c = 343, ear[3] = {r.w * 0.47, r.d * 0.36, 1.3};
        const double reach = std::min(r.d * 0.22, 7.0), spread = reach * 0.577;  // speakers at 30 degrees each side
        const double window = std::min(0.11, 0.022 + r.decay * 0.03);
        double energy = 0;
        for (int side = 0; side < 2; ++side) {
            const double src[3] = {ear[0] + (side ? spread : -spread), ear[1] + reach, 1.4};
            const double direct = std::hypot(src[0] - ear[0], src[1] - ear[1], src[2] - ear[2]);
            auto &out = p.taps[side];
            int n = 0;
            auto strength = [](const Tap &t) { return std::max(t.gain[0], t.gain[1]); };
            for (int code = 0; code < 1000; ++code) {
                const int nx = code % 5 - 2, ny = code / 5 % 5 - 2, nz = code / 25 % 5 - 2, m = code / 125;
                const int px = m & 1, py = m >> 1 & 1, pz = m >> 2 & 1;
                const int bounces = std::abs(nx - px) + std::abs(nx) + std::abs(ny - py) + std::abs(ny) + std::abs(nz - pz) + std::abs(nz);
                if (bounces == 0 || bounces > 5) continue;
                const double x = (1 - 2 * px) * src[0] + 2 * nx * r.w - ear[0];
                const double y = (1 - 2 * py) * src[1] + 2 * ny * r.d - ear[1];
                const double z = (1 - 2 * pz) * src[2] + 2 * nz * r.h - ear[2];
                const double dist = std::hypot(x, y, z), late = (dist - direct) / c;
                // Bounces under 5 ms do not sound like space, they only hollow out voices. Carpet takes care of those.
                if (late > window || late < 0.005) continue;
                const double toward = x / dist;  // -1 hard left ... 1 hard right
                // Spherical spreading alone would leave big rooms with nothing but the floor; ease it a little.
                const double g = std::pow(direct / dist, 0.75) * std::pow(r.reflect, bounces);
                Tap t;
                for (int e = 0; e < 2; ++e) {
                    const double away = e ? -toward : toward;  // positive when this ear is on the far side
                    t.delay[e] = std::clamp(int(std::lround((late + 0.0003 * (1 + away)) * fs)), 1, kSize - 1);
                    t.gain[e] = float(g * (1 - 0.45 * std::max(0.0, away)));
                    t.dull[e] = bounces > 2 || away > 0.45;
                }
                int at = n < kTaps ? n++ : kTaps;
                if (at == kTaps) {
                    int weakest = 0;
                    for (int i = 1; i < kTaps; ++i) if (strength(out[i]) < strength(out[weakest])) weakest = i;
                    if (strength(out[weakest]) >= strength(t)) continue;
                    at = weakest;
                }
                out[at] = t;
            }
            p.count[side] = n;
            for (int i = 0; i < n; ++i) energy += (out[i].gain[0] * out[i].gain[0] + out[i].gain[1] * out[i].gain[1]) / 2;
        }
        p.early = r.early / std::sqrt(std::max(energy, 1e-9));

        // Line lengths spread between the room's shorter and longer crossing times, all mutually awkward.
        const double lo = std::clamp(r.h / c * 1.6, 0.011, 0.029), hi = std::clamp(r.d / c * 1.15, 0.031, 0.098);
        double kept = 0;
        for (int i = 0; i < kLines; ++i) {
            const double wobble = 0.013 * ((i * 7) % 16 - 7.5) / 7.5;
            int len = int(lo * std::pow(hi / lo, i / 15.0) * (1 + wobble) * fs) | 1;
            while (len % 3 == 0 || len % 5 == 0 || len % 7 == 0) len += 2;
            p.length[i] = std::min(len, kSize - 1024);
            const double t = p.length[i] / fs;
            p.gain[i] = std::pow(10.0, -3 * t / r.decay);
            // One-pole filter that loses exactly enough at 8 kHz for the treble decay wanted.
            const double ratio = std::pow(10.0, -3 * t / r.decay * (1 / r.treble - 1)), r2 = ratio * ratio;
            const double cosw = std::cos(2 * M_PI * 8000 / fs), b = (1 - r2 * cosw) / std::max(1e-9, 1 - r2);
            p.pole[i] = std::clamp(b - std::sqrt(std::max(0.0, b * b - 1)), 0.0, 0.95);
            kept += 1 / (1 - p.gain[i] * p.gain[i]) / kLines;
        }
        p.late = r.late / std::sqrt(kept);
        static constexpr double ms[kStages] = {1.7, 2.9, 4.7, 7.9, 12.1};
        const double grow = std::clamp(std::cbrt(r.w * r.d * r.h) / 14, 0.5, 1.6);
        for (int i = 0; i < kStages; ++i) p.diffuse[i] = std::clamp(int(ms[i] * grow * 0.001 * fs), 1, kDiffuse - 1);
        p.late_delay = std::max(1, int(std::min(0.012, lo * 0.4) * fs));
    }

public:
    /// Does all the arithmetic for every room. Not for the audio thread.
    void prepare(double fs) {
        for (int i = 0; i < 6; ++i) draw(plans[i], hall_shape(i), fs);
        soften = 1 - std::exp(-2 * M_PI * std::min(5200.0, fs * 0.4) / fs);
        cut = 1 - std::exp(-2 * M_PI * 55 / fs);
        depth = 0.00016 * fs;
        phase_step = 2 * M_PI * 0.31 * kSlice / fs;
        clear();
    }
    void choose(int room) {
        plan = &plans[std::clamp(room, 1, 5)];
        clear();
    }
    void clear() {
        for (auto &l : line) l.fill(0);
        for (auto &d : diffuse) d.fill(vec2(0));
        bright.fill(vec2(0)), dull.fill(vec2(0));
        low.fill(0), offset.fill(0), drift.fill(0);
        soft = rumble = 0, slice = 0;
    }

    vec2 tick(vec2 x) {
        const Plan &p = *plan;
        constexpr uint32_t mask = kSize - 1;
        soft += (x - soft) * soften;
        bright[at & mask] = x, dull[at & mask] = soft;

        double l = 0, r = 0;
        for (int side = 0; side < 2; ++side)
            for (int i = 0; i < p.count[side]; ++i) {
                const Tap &t = p.taps[side][i];
                const vec2 a = (t.dull[0] ? dull : bright)[(at - uint32_t(t.delay[0])) & mask];
                const vec2 b = (t.dull[1] ? dull : bright)[(at - uint32_t(t.delay[1])) & mask];
                l += t.gain[0] * (side ? a.y : a.x);
                r += t.gain[1] * (side ? b.y : b.x);
            }
        const vec2 early = vec2{l, r} * p.early;

        // The tail is fed by the reflections themselves, so there is no gap between the two.
        vec2 v = bright[(at - uint32_t(p.late_delay)) & mask] * 0.75 + early * 0.65;
        for (int s = 0; s < kStages; ++s) {
            const vec2 old = diffuse[s][(at - uint32_t(p.diffuse[s])) & (kDiffuse - 1)];
            const vec2 in = v - 0.62 * old;
            diffuse[s][at & (kDiffuse - 1)] = in;
            v = old + 0.62 * in;
        }

        if (slice-- <= 0) {
            slice = kSlice - 1;
            phase = std::fmod(phase + phase_step, 2 * M_PI);
            for (int i = 0; i < kSwaying; ++i)
                drift[i] = ((1 + std::sin(phase * (1 + i % 2) + i * 1.7)) * depth - offset[i]) / kSlice;
        }
        double y[kLines];
        vec2 out = 0;
        for (int i = 0; i < kLines; ++i) {
            double raw;
            if (i % 4 == 1) {  // a few lines sway, read with a curve so treble survives thousands of passes
                const int k = i / 4;
                offset[k] += drift[k];
                const int whole = int(offset[k]);
                const double t = offset[k] - whole;
                const uint32_t base = at - uint32_t(p.length[i] + whole);
                const double a = line[i][(base + 1) & mask], b = line[i][base & mask], c = line[i][(base - 1) & mask], d = line[i][(base - 2) & mask];
                raw = b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
            } else {
                raw = line[i][(at - uint32_t(p.length[i])) & mask];
            }
            low[i] = raw + (low[i] - raw) * p.pole[i];
            y[i] = low[i] * p.gain[i];
            const double heard = i & 4 ? -y[i] : y[i];
            out += i & 1 ? vec2{0, heard} : vec2{heard, 0};
        }
        for (int span = 1; span < kLines; span *= 2)  // Hadamard mix: every line feeds every other
            for (int i = 0; i < kLines; i += 2 * span)
                for (int j = i; j < i + span; ++j) {
                    const double a = y[j], b = y[j + span];
                    y[j] = a + b, y[j + span] = a - b;
                }
        for (int i = 0; i < kLines; ++i) {
            const double in = (i & 1 ? v.y : v.x) * (i & 2 ? -0.5 : 0.5);
            line[i][at & mask] = float(y[i] * 0.25 + in);
        }
        ++at;
        out = out * (p.late * 0.707) + early;
        rumble += (out - rumble) * cut;
        return out - rumble;
    }
};

/// Fades a RoomModel in and out, and changes rooms while silent.
class RoomEffect {
    RoomModel model;
    double wet = 0, send = 0;
    int id = 0;

public:
    void prepare(double fs) { model.prepare(fs), wet = send = 0, id = 0; }
    void run(vec2 *x, int n, int want, double mix, double glide) {
        double target = want == id && want != 0 ? mix : 0;
        if (want != id && wet < 1e-3) {
            wet = send = 0, id = want;
            if (id != 0) model.choose(id), target = mix;
        }
        if (id == 0) return;
        for (int i = 0; i < n; ++i) {
            wet += (target - wet) * glide;
            send += (1 - send) * glide * 0.3;
            x[i] = x[i] * (1 - 0.5 * wet) + model.tick(x[i] * send) * wet;
        }
    }
};

}  // namespace bs

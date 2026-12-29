// Simulated rooms for the pole-zero comparison.
//
// Image-source model of a shoebox room: every reflection of a loudspeaker,
// arriving at each microphone at its own delay and level.  Room modes, comb
// filtering and their seat-to-seat variation all follow from the geometry, so
// no fixture is shaped by the kind of filter that will be asked to correct it.
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "dspi_rc/analysis.hpp"
#include "dspi_rc/types.hpp"

namespace room_sim {

// Fixed generator, so a room is the same room on every platform.
struct Random {
    std::uint64_t state;
    explicit Random(std::uint64_t seed) : state(seed * 0x9E3779B97F4A7C15ull + 0x1234567ull) {}
    double unit() {
        state ^= state >> 12; state ^= state << 25; state ^= state >> 27;
        return static_cast<double>((state * 0x2545F4914F6CDD1Dull) >> 11) / 9007199254740992.0;
    }
    double range(double lo, double hi) { return lo + (hi - lo) * unit(); }
};

struct Point { double v[3]; };

struct Room {
    double size[3];
    double reflect[6];
    Point speaker;
    std::vector<Point> design;    // microphones the correction is fitted to
    std::vector<Point> heldOut;   // microphones it never sees
    double speakerLowHz, speakerQ, baffleHz, baffleDb, rippleHz[3], rippleDb[3];
};

inline Room makeRoom(std::uint64_t seed) {
    Random r(seed);
    Room room{};
    room.size[0] = r.range(3.8, 7.0);
    room.size[1] = r.range(2.9, 5.2);
    room.size[2] = r.range(2.3, 2.9);
    for (double& b : room.reflect) b = r.range(0.78, 0.93);
    room.speaker = {{r.range(0.35, 0.9), room.size[1] * r.range(0.22, 0.34), r.range(0.85, 1.1)}};
    const Point seat = {{room.size[0] * r.range(0.55, 0.72), room.size[1] * r.range(0.45, 0.55),
                         r.range(1.0, 1.2)}};
    room.design.push_back(seat);
    auto near = [&](double reach) {
        Point p = seat;
        p.v[0] += r.range(-reach, reach);
        p.v[1] += r.range(-reach, reach);
        p.v[2] += r.range(-0.15, 0.15);
        return p;
    };
    for (int i = 0; i < 8; ++i) room.design.push_back(near(0.35));
    for (int i = 0; i < 12; ++i) room.heldOut.push_back(near(0.35));
    room.speakerLowHz = r.range(32.0, 58.0);
    room.speakerQ = r.range(0.6, 0.95);
    room.baffleHz = r.range(350.0, 700.0);
    room.baffleDb = r.range(1.0, 4.0);
    for (int i = 0; i < 3; ++i) {
        room.rippleHz[i] = 1200.0 * std::pow(2.0, r.range(0.0, 3.3));
        room.rippleDb[i] = r.range(-2.0, 2.0);
    }
    return room;
}

inline double speakerDb(const Room& room, double f) {
    const double x = f / room.speakerLowHz;
    const double re = 1.0 - x * x, im = x / room.speakerQ;
    double db = 20.0 * std::log10(x * x / std::sqrt(re * re + im * im));
    db += room.baffleDb / (1.0 + std::pow(room.baffleHz / f, 2.0)) - room.baffleDb;
    for (int i = 0; i < 3; ++i) {
        const double o = std::log2(f / room.rippleHz[i]) / 0.35;
        db += room.rippleDb[i] * std::exp(-0.5 * o * o);
    }
    return db;
}

inline std::vector<double> impulse(const Room& room, const Point& mic, double fs,
                                   std::size_t length, std::size_t lead) {
    constexpr double c = 343.0;
    std::vector<double> h(length, 0.0);
    const double reach = c * static_cast<double>(length - lead - 16) / fs;
    int order[3];
    for (int d = 0; d < 3; ++d) order[d] = static_cast<int>(reach / (2.0 * room.size[d])) + 1;

    for (int nx = -order[0]; nx <= order[0]; ++nx)
    for (int ny = -order[1]; ny <= order[1]; ++ny)
    for (int nz = -order[2]; nz <= order[2]; ++nz)
    for (int flip = 0; flip < 8; ++flip) {
        const int n[3] = {nx, ny, nz};
        double distance2 = 0.0, gain = 1.0;
        for (int d = 0; d < 3; ++d) {
            const int q = (flip >> d) & 1;
            const double x = (1 - 2 * q) * room.speaker.v[d] + 2.0 * n[d] * room.size[d] - mic.v[d];
            distance2 += x * x;
            gain *= std::pow(room.reflect[2 * d], std::abs(n[d] - q)) *
                    std::pow(room.reflect[2 * d + 1], std::abs(n[d]));
        }
        const double distance = std::sqrt(distance2);
        if (distance >= reach) continue;
        const double at = static_cast<double>(lead) + distance / c * fs;
        const auto base = static_cast<std::ptrdiff_t>(std::floor(at));
        const double amplitude = gain / distance;
        for (std::ptrdiff_t k = base - 7; k <= base + 8; ++k) {
            if (k < 0 || k >= static_cast<std::ptrdiff_t>(length)) continue;
            const double t = static_cast<double>(k) - at;
            const double s = std::fabs(t) < 1e-9 ? 1.0
                                                 : std::sin(dspi_rc::kPi * t) / (dspi_rc::kPi * t);
            h[static_cast<std::size_t>(k)] +=
                amplitude * s * 0.5 * (1.0 + std::cos(dspi_rc::kPi * t / 8.5));
        }
    }
    return h;
}

// What the app would have measured: windowed exactly as a real capture is.
inline std::vector<double> measure(const Room& room, const Point& mic,
                                   const dspi_rc::FrequencyGrid& grid, double fs) {
    const std::vector<double> h = impulse(room, mic, fs, 19200, 256);
    std::size_t peak = 0;
    for (std::size_t i = 0; i < h.size(); ++i) {
        if (std::fabs(h[i]) > std::fabs(h[peak])) peak = i;
    }
    std::vector<double> db =
        dspi_rc::frequencyDependentWindowedResponse(h, fs, peak, grid, {});
    for (std::size_t i = 0; i < db.size(); ++i) db[i] += speakerDb(room, grid.hz[i]) + 80.0;
    return db;
}

}  // namespace room_sim

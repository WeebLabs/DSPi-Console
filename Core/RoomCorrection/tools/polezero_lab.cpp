// Pole-zero designer against the shipping filter-based fit.
//
//   dspi_rc_lab [--json out.json] [--rooms N] [--first-seed S] [--boost dB]
//               [--boost-q Q] [--ceiling dB] [--rp2040] [--no-corpus]
//               [--bands N] [--new-only] [--exchange N] [--steps N]
//               [--ir name lowHz highHz file.f32]...
//
// Three sources, none of them derived from either designer: the acceptance
// corpus, simulated rooms scored at microphones the fit never saw, and
// measured impulse responses (int32 rate, int32 peak index, float64 unused,
// then float32 samples).
//
// All designs are scored by `evaluateCorrection`.  The floor is the lowest
// worst-position error *any* curve could reach, so a gap between two designs
// can be read against the part of the error no filter can remove.
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <atomic>
#include <string>
#include <thread>
#include <vector>

#include "corpus.hpp"
#include "dspi_rc/biquad.hpp"
#include "dspi_rc/optimizer.hpp"
#include "dspi_rc/parallel.hpp"
#include "dspi_rc/polezero.hpp"
#include "room_sim.hpp"

using namespace dspi_rc;

namespace {

struct Case {
    std::string name, kind;
    FitProblem problem;
    std::vector<PositionMeasurement> heldOut;
    // Measured cases keep the impulse response so the bank can be played.
    std::vector<double> impulse;
    std::size_t peak = 0;
};

struct Outcome {
    std::string name;
    FilterBank filters;
    std::vector<double> correctionDb;
    FitMetrics metrics;
    // Error of the average over seats, at the fitted and the unseen microphones.
    double averageRmse = 0.0, unseenAverageRmse = 0.0;
    double heldOutRmse = 0.0, trimDb = 0.0, levelDb = 0.0, peakInside = 0.0, decayMs = 0.0;
    double seconds = 0.0;
    double playedRmse = 0.0;   // after running the filters over the impulse
};

FitProblem makeProblem(const FrequencyGrid& grid, std::vector<PositionMeasurement> positions,
                       const FitConfig& config, double lowHz, double highHz, bool subwoofer) {
    FitProblem p;
    p.grid = grid;
    p.positions = std::move(positions);
    p.platform = Platform::RP2350;
    p.native = estimateNativeBandwidth(grid, p.positions.front().magnitudesDb);
    if (subwoofer) { p.native.lowHz = lowHz; p.native.highHz = highHz; }
    TargetSpec spec = presetNatural();
    spec.lowCurtainHz = lowHz;
    spec.highCurtainHz = highHz;
    const SpatialStatistics first = computeSpatialStatistics(grid, p.positions, {});
    spec.levelDb = chooseAutoLevel(grid, first.powerAverageDb, spec, p.native);
    p.targetDb = buildTarget(grid, spec);
    p.statistics = computeSpatialStatistics(grid, p.positions, p.targetDb);
    p.lowCurtainHz = lowHz;
    p.highCurtainHz = highHz;
    MaskConfig mask;
    mask.maxBoostDb = config.boostLimitDb;
    p.mask = buildCorrectionMask(grid, spec, p.native, p.statistics.reliability, mask);
    return p;
}

std::vector<PositionMeasurement> asPositions(const std::vector<std::vector<double>>& curves) {
    std::vector<PositionMeasurement> out;
    for (std::size_t i = 0; i < curves.size(); ++i) {
        PositionMeasurement m;
        m.magnitudesDb = curves[i];
        m.weight = i == 0 ? 2.0 : 1.0;
        out.push_back(std::move(m));
    }
    return out;
}

// Lower bound on worst-position RMSE over every possible correction curve.
//
// For any weights on the positions, the best single curve is their weighted
// mean and its weighted mean error bounds the worst position from below.  The
// weights are pushed toward the worst-served position until the bound stops
// rising; it is valid at every step, converged or not.
double errorFloor(const FitProblem& p) {
    const std::size_t count = p.positions.size(), n = p.grid.size();
    std::vector<double> lambda(count, 1.0 / static_cast<double>(count));
    double total = 0.0, best = 0.0;
    for (double w : p.mask.weight) total += w;
    for (int pass = 0; pass < 4000; ++pass) {
        std::vector<double> error(count, 0.0);
        for (std::size_t i = 0; i < n; ++i) {
            double mean = 0.0;
            for (std::size_t k = 0; k < count; ++k) {
                mean += lambda[k] * p.positions[k].magnitudesDb[i];
            }
            for (std::size_t k = 0; k < count; ++k) {
                const double d = p.positions[k].magnitudesDb[i] - mean;
                error[k] += p.mask.weight[i] * d * d / total;
            }
        }
        double bound = 0.0, sum = 0.0, top = 1e-12;
        for (std::size_t k = 0; k < count; ++k) {
            bound += lambda[k] * error[k];
            top = std::max(top, error[k]);
        }
        best = std::max(best, bound);
        for (std::size_t k = 0; k < count; ++k) {
            lambda[k] *= std::exp(0.05 * (error[k] - bound) / top);
            sum += lambda[k];
        }
        for (double& l : lambda) l /= sum;
    }
    return std::sqrt(best);
}

// Mask-weighted, level-normalized error of the power average over positions:
// the tonal balance of the listening area rather than its worst seat.
double averageError(const FitProblem& p, const std::vector<PositionMeasurement>& seats,
                    const std::vector<double>& correction) {
    const std::vector<double> mean =
        computeSpatialStatistics(p.grid, seats, p.targetDb).powerAverageDb;
    double sum = 0.0, square = 0.0, total = 0.0;
    for (std::size_t i = 0; i < mean.size(); ++i) {
        const double e = mean[i] + correction[i] - p.targetDb[i], w = p.mask.weight[i];
        sum += w * e;
        square += w * e * e;
        total += w;
    }
    return std::sqrt(std::max(0.0, square / total - sum * sum / (total * total)));
}

// Run a bank over samples the way RP2350 does: single precision, one section
// after another, trapezoidal SVF below Fs/7.5 and TDF2 above.
std::vector<double> play(const FilterBank& bank, const std::vector<double>& in) {
    std::vector<float> x(in.begin(), in.end());
    for (const RealizedSection& s : realizeBank(bank, 48000.0, Platform::RP2350)) {
        if (s.kind == RealizedSection::Kind::Svf) {
            const float g = static_cast<float>(s.g), k = static_cast<float>(s.k);
            const float a1 = 1.0f / (1.0f + g * (g + k)), a2 = g * a1;
            const float m0 = static_cast<float>(s.m0), m1 = static_cast<float>(s.m1),
                        m2 = static_cast<float>(s.m2);
            float ic1 = 0.0f, ic2 = 0.0f;
            for (float& v : x) {
                const float v3 = v - ic2;
                const float v1 = a1 * ic1 + a2 * v3;
                const float v2 = ic2 + g * v1;
                ic1 = 2.0f * v1 - ic1;
                ic2 = 2.0f * v2 - ic2;
                v = m0 * v + m1 * v1 + m2 * v2;
            }
        } else if (s.kind == RealizedSection::Kind::Biquad) {
            const float b0 = static_cast<float>(s.b0), b1 = static_cast<float>(s.b1),
                        b2 = static_cast<float>(s.b2), a1 = static_cast<float>(s.a1),
                        a2 = static_cast<float>(s.a2);
            float s1 = 0.0f, s2 = 0.0f;
            for (float& v : x) {
                const float y = b0 * v + s1;
                s1 = b1 * v - a1 * y + s2;
                s2 = b2 * v - a2 * y;
                v = y;
            }
        }
    }
    return std::vector<double>(x.begin(), x.end());
}

Outcome score(const Case& c, const std::string& name, const FilterBank& filters,
              const std::vector<double>& correction, double trim, double seconds) {
    Outcome o;
    o.name = name;
    o.filters = filters;
    o.correctionDb = correction;
    o.metrics = evaluateCorrection(c.problem, correction);
    o.trimDb = trim;
    o.seconds = seconds;
    double sum = 0.0, total = 0.0;
    for (std::size_t i = 0; i < correction.size(); ++i) {
        sum += c.problem.mask.weight[i] * correction[i];
        total += c.problem.mask.weight[i];
    }
    o.levelDb = total > 0.0 ? sum / total : 0.0;
    o.averageRmse = averageError(c.problem, c.problem.positions, correction);
    if (!c.heldOut.empty()) {
        o.unseenAverageRmse = averageError(c.problem, c.heldOut, correction);
        FitProblem unseen = c.problem;
        unseen.positions = c.heldOut;
        o.heldOutRmse = evaluateCorrection(unseen, correction).reliableWorstPositionRmseDb;
    }
    if (!c.impulse.empty() && (!filters.empty() || name == "none")) {
        const std::vector<double> before = frequencyDependentWindowedResponse(
            c.impulse, 48000.0, c.peak, c.problem.grid, {});
        std::vector<double> after = frequencyDependentWindowedResponse(
            play(filters, c.impulse), 48000.0, c.peak, c.problem.grid, {});
        for (std::size_t i = 0; i < after.size(); ++i) after[i] -= before[i];
        o.playedRmse = evaluateCorrection(c.problem, after).reliableWorstPositionRmseDb;
    }
    if (!filters.empty()) {
        o.peakInside = maxInternalGainDb(filters, c.problem.sampleRateHz, c.problem.platform);
        o.decayMs = longestDecayMs(filters, c.problem.sampleRateHz, c.problem.platform);
    }
    return o;
}

std::vector<Outcome> compare(const Case& c, const FitConfig& config, PoleZeroConfig pz,
                             bool newOnly) {
    using Clock = std::chrono::steady_clock;
    std::vector<Outcome> out;
    out.push_back(score(c, "none", {}, std::vector<double>(c.problem.grid.size(), 0.0), 0, 0));

    auto timed = [](const std::function<void()>& body) {
        const auto start = Clock::now();
        body();
        return std::chrono::duration<double>(Clock::now() - start).count();
    };
    FitResult r;
    double t = 0.0;
    if (newOnly) {
        t = timed([&] { r = designPoleZero(c.problem, config, pz); });
        out.push_back(score(c, "polezero", r.filters, r.correctionDb, r.trimDb, t));
        return out;
    }
    t = timed([&] { r = fitCorrection(c.problem, config); });
    out.push_back(score(c, "filters", r.filters, r.correctionDb, r.trimDb, t));

    for (int k : {10, 24}) {
        ParallelConfig parallel;
        parallel.sections = k;
        ParallelDesign d;
        t = timed([&] { d = designParallel(c.problem, config, parallel); });
        out.push_back(score(c, "old" + std::to_string(k), {}, d.correctionDb, d.trimDb, t));
    }

    pz.allowPoleZero = false;
    t = timed([&] { r = designPoleZero(c.problem, config, pz); });
    out.push_back(score(c, "filters_new_solver", r.filters, r.correctionDb, r.trimDb, t));
    pz.allowPoleZero = true;
    t = timed([&] { r = designPoleZero(c.problem, config, pz); });
    out.push_back(score(c, "polezero", r.filters, r.correctionDb, r.trimDb, t));
    return out;
}

void writeArray(std::FILE* f, const std::vector<double>& v) {
    std::fputc('[', f);
    for (std::size_t i = 0; i < v.size(); ++i) std::fprintf(f, i ? ",%.4g" : "%.4g", v[i]);
    std::fputc(']', f);
}

void writeCase(std::FILE* f, const Case& c, double floor, const std::vector<Outcome>& outcomes) {
    std::fprintf(f, "{\"name\":\"%s\",\"kind\":\"%s\",\"floor\":%.4f,\"hz\":", c.name.c_str(),
                 c.kind.c_str(), floor);
    std::vector<double> hz;
    for (double v : c.problem.grid.hz) hz.push_back(v);
    writeArray(f, hz);
    std::fprintf(f, ",\"target\":");
    writeArray(f, c.problem.targetDb);
    std::fprintf(f, ",\"mask\":");
    writeArray(f, c.problem.mask.weight);
    std::fprintf(f, ",\"positions\":[");
    for (std::size_t i = 0; i < c.problem.positions.size(); ++i) {
        if (i) std::fputc(',', f);
        writeArray(f, c.problem.positions[i].magnitudesDb);
    }
    std::fprintf(f, "],\"designs\":[");
    for (std::size_t i = 0; i < outcomes.size(); ++i) {
        const Outcome& o = outcomes[i];
        std::fprintf(f, "%s{\"name\":\"%s\",\"rmse\":%.4f,\"heldOut\":%.4f,\"avg\":%.4f,\"unseenAvg\":%.4f,\"trim\":%.3f,"
                        "\"level\":%.3f,\"median\":%.4f,\"p95over\":%.4f,\"decayMs\":%.1f,"
                        "\"inside\":%.2f,\"played\":%.4f,\"seconds\":%.4f,\"filters\":[",
                     i ? "," : "", o.name.c_str(), o.metrics.reliableWorstPositionRmseDb,
                     o.heldOutRmse, o.averageRmse, o.unseenAverageRmse, o.trimDb, o.levelDb, o.metrics.reliableMedianAbsErrorDb,
                     o.metrics.p95PositiveOvershootDb, o.decayMs, o.peakInside, o.playedRmse, o.seconds);
        for (std::size_t k = 0; k < o.filters.size(); ++k) {
            const FilterParams& p = o.filters[k];
            std::fprintf(f, "%s[%d,%.2f,%.4f,%.4f,%.4f]", k ? "," : "", static_cast<int>(p.type),
                         p.freq, p.q, p.gainDb, p.qp);
        }
        std::fprintf(f, "],\"correction\":");
        writeArray(f, o.correctionDb);
        std::fputc('}', f);
    }
    std::fprintf(f, "]}");
}

// Cases are independent, so they share out over half the cores.
void inParallel(std::size_t count, const std::function<void(std::size_t)>& body) {
    std::atomic<std::size_t> next{0};
    std::vector<std::thread> workers;
    const unsigned threads = std::max(1u, std::thread::hardware_concurrency() / 2);
    for (unsigned t = 0; t < threads; ++t) {
        workers.emplace_back([&] {
            for (std::size_t i = next++; i < count; i = next++) body(i);
        });
    }
    for (std::thread& w : workers) w.join();
}

bool readImpulse(const std::string& path, std::vector<double>& samples, int& rate, int& peak) {
    std::ifstream file(path, std::ios::binary);
    double unused = 0.0;
    if (!file.read(reinterpret_cast<char*>(&rate), 4) ||
        !file.read(reinterpret_cast<char*>(&peak), 4) ||
        !file.read(reinterpret_cast<char*>(&unused), 8)) return false;
    float v = 0.0f;
    while (file.read(reinterpret_cast<char*>(&v), 4)) samples.push_back(v);
    // Room for the filters' own decay.  A subwoofer export can be 170 ms long,
    // and cutting a correction's tail there misreports what it does.
    if (samples.size() < 65536) samples.resize(65536, 0.0);
    return peak >= 0 && static_cast<std::size_t>(peak) < samples.size();
}

}  // namespace

int main(int argc, char** argv) {
    std::string jsonPath;
    int rooms = 12;
    std::uint64_t firstSeed = 1;
    FitConfig config;
    PoleZeroConfig pz;
    pz.threads = 1;   // cases already run side by side
    bool newOnly = false;
    Platform platform = Platform::RP2350;
    std::vector<Case> cases;
    const FrequencyGrid fine = FrequencyGrid::logSpaced(20.0, 20000.0, 96);
    const FrequencyGrid coarse = FrequencyGrid::logSpaced(20.0, 20000.0, 24);
    bool corpusToo = true;

    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        if (a == "--json" && i + 1 < argc) jsonPath = argv[++i];
        else if (a == "--rooms" && i + 1 < argc) rooms = std::atoi(argv[++i]);
        else if (a == "--first-seed" && i + 1 < argc) firstSeed = std::strtoull(argv[++i], nullptr, 10);
        else if (a == "--no-corpus") corpusToo = false;
        else if (a == "--bands" && i + 1 < argc) {
            config.maxFilters = pz.sections = std::atoi(argv[++i]);
        }
        else if (a == "--new-only") newOnly = true;
        else if (a == "--exchange" && i + 1 < argc) pz.exchangeRounds = std::atoi(argv[++i]);
        else if (a == "--steps" && i + 1 < argc) pz.finalSteps = std::atoi(argv[++i]);
        else if (a == "--overshoot" && i + 1 < argc) config.overshootWeight = std::atof(argv[++i]);
        else if (a == "--created" && i + 1 < argc) pz.createdPeakWeight = std::atof(argv[++i]);
        else if (a == "--lift" && i + 1 < argc) pz.maxLiftDb = std::atof(argv[++i]);
        else if (a == "--smooth" && i + 1 < argc) pz.smoothingFraction = std::atof(argv[++i]);
        else if (a == "--cut-q" && i + 1 < argc) {
            config.maxCutQBelowTransition = config.maxCutQAtTop = std::atof(argv[++i]);
        }
        else if (a == "--boost-q" && i + 1 < argc) config.maxBoostQ = std::atof(argv[++i]);
        else if (a == "--ceiling" && i + 1 < argc) config.combinedCeilingDb = std::atof(argv[++i]);
        else if (a == "--rp2040") platform = Platform::RP2040;
        else if (a == "--boost" && i + 1 < argc) {
            config.boostLimitDb = std::atof(argv[++i]);
        } else if (a == "--ir" && i + 4 < argc) {
            Case c;
            c.name = argv[i + 1];
            c.kind = "measured";
            const double lo = std::atof(argv[i + 2]), hi = std::atof(argv[i + 3]);
            std::vector<double> h;
            int rate = 0, peak = 0;
            if (!readImpulse(argv[i + 4], h, rate, peak) || rate != 48000) {
                std::fprintf(stderr, "cannot use %s\n", argv[i + 4]);
                return 1;
            }
            i += 4;
            std::vector<double> db = frequencyDependentWindowedResponse(
                h, rate, static_cast<std::size_t>(peak), fine, {});
            // A subwoofer is corrected behind its crossover, so give it one:
            // 24 dB/oct Linkwitz-Riley at the top of its range.
            const bool sub = hi < 500.0;
            for (std::size_t k = 0; sub && k < db.size(); ++k) {
                db[k] -= 20.0 * std::log10(1.0 + std::pow(fine.hz[k] / hi, 4.0));
            }
            c.problem = makeProblem(fine, asPositions({db}), config, lo, hi, sub);
            c.impulse = std::move(h);
            c.peak = static_cast<std::size_t>(peak);
            cases.push_back(std::move(c));
        } else {
            std::fprintf(stderr, "unknown argument %s\n", a.c_str());
            return 2;
        }
    }

    if (corpusToo) {
        for (const corpus::Scenario& s : corpus::build(coarse.hz)) {
            Case c;
            c.name = s.name;
            c.kind = "corpus";
            c.problem = makeProblem(coarse, asPositions(s.positions), config, 20.0, 20000.0, false);
            cases.push_back(std::move(c));
        }
    }
    const std::size_t firstRoom = cases.size();
    cases.resize(firstRoom + static_cast<std::size_t>(std::max(0, rooms)));
    inParallel(static_cast<std::size_t>(std::max(0, rooms)), [&](std::size_t r) {
        const std::uint64_t seed = firstSeed + static_cast<std::uint64_t>(r);
        const room_sim::Room room = room_sim::makeRoom(seed);
        std::vector<std::vector<double>> design, unseen;
        for (const auto& mic : room.design) {
            design.push_back(room_sim::measure(room, mic, fine, 48000.0));
        }
        for (const auto& mic : room.heldOut) {
            unseen.push_back(room_sim::measure(room, mic, fine, 48000.0));
        }
        Case c;
        c.name = "room_" + std::to_string(seed);
        c.kind = "room";
        c.problem = makeProblem(fine, asPositions(design), config, 20.0, 20000.0, false);
        c.heldOut = asPositions(unseen);
        for (PositionMeasurement& m : c.heldOut) m.weight = 1.0;
        cases[firstRoom + r] = std::move(c);
    });

    for (Case& c : cases) c.problem.platform = platform;
    std::vector<double> floors(cases.size());
    std::vector<std::vector<Outcome>> results(cases.size());
    inParallel(cases.size(), [&](std::size_t i) {
        floors[i] = errorFloor(cases[i].problem);
        results[i] = compare(cases[i], config, pz, newOnly);
    });

    std::FILE* json = jsonPath.empty() ? nullptr : std::fopen(jsonPath.c_str(), "w");
    if (json) std::fputs("[\n", json);
    std::printf("%-28s %-19s %7s %7s %7s %7s %7s %7s %7s %6s\n", "case (floor)", "design", "rmse",
                "unseen", "trim", "level", "p95over", "decay", "inside", "sec");
    for (std::size_t i = 0; i < cases.size(); ++i) {
        const double floor = floors[i];
        const std::vector<Outcome>& outcomes = results[i];
        std::printf("%s (%.3f)\n", cases[i].name.c_str(), floor);
        for (const Outcome& o : outcomes) {
            std::printf("%-28s %-19s %7.3f %7.3f %7.2f %7.2f %7.3f %7.0f %7.2f %6.2f\n", "",
                        o.name.c_str(), o.metrics.reliableWorstPositionRmseDb, o.heldOutRmse,
                        o.trimDb, o.levelDb, o.metrics.p95PositiveOvershootDb, o.decayMs,
                        o.peakInside, o.seconds);
        }
        std::fflush(stdout);
        if (json) {
            if (i) std::fputs(",\n", json);
            writeCase(json, cases[i], floor, outcomes);
        }
    }
    if (json) { std::fputs("\n]\n", json); std::fclose(json); }
    return 0;
}

// The pole-zero designer.
//
// It writes ordinary recipes to a real device, so beyond accuracy these pin the
// limits it must keep: ceiling, boost rules outside the measured band, corner
// limits of the wire type, and the level it may spend.
#include "dspi_rc/polezero.hpp"

#include <algorithm>
#include <cmath>
#include <vector>

#include "../tools/corpus.hpp"
#include "dspi_rc/biquad.hpp"
#include "testing.hpp"

using namespace dspi_rc;

namespace {

FitProblem makeProblem(const std::vector<std::vector<double>>& curves, double maxBoostDb = 0.0,
                       double lowHz = 20.0, double highHz = 20000.0, int pointsPerOctave = 24) {
    FitProblem p;
    p.grid = FrequencyGrid::logSpaced(20.0, 20000.0, pointsPerOctave);
    for (std::size_t i = 0; i < curves.size(); ++i) {
        PositionMeasurement m;
        m.magnitudesDb = curves[i];
        m.weight = i == 0 ? 2.0 : 1.0;
        p.positions.push_back(m);
    }
    p.native = estimateNativeBandwidth(p.grid, curves.front());
    TargetSpec spec = presetNatural();
    spec.lowCurtainHz = p.lowCurtainHz = lowHz;
    spec.highCurtainHz = p.highCurtainHz = highHz;
    const SpatialStatistics first = computeSpatialStatistics(p.grid, p.positions, {});
    spec.levelDb = chooseAutoLevel(p.grid, first.powerAverageDb, spec, p.native);
    p.targetDb = buildTarget(p.grid, spec);
    p.statistics = computeSpatialStatistics(p.grid, p.positions, p.targetDb);
    MaskConfig mask;
    mask.maxBoostDb = maxBoostDb;
    p.mask = buildCorrectionMask(p.grid, spec, p.native, p.statistics.reliability, mask);
    return p;
}

std::vector<corpus::Scenario> scenarios() {
    return corpus::build(FrequencyGrid::logSpaced(20.0, 20000.0, 24).hz);
}

// Trimmed response from 5 Hz to just under Nyquist, well past the fitted band.
double peakAnywhere(const FitResult& r, Platform platform) {
    double peak = -1e300;
    const std::vector<RealizedSection> bank = realizeBank(r.filters, 48000.0, platform);
    for (double f = 5.0; f < 23500.0; f *= 1.01) {
        peak = std::max(peak, magnitudeDb(bank, f, 48000.0) + r.trimDb);
    }
    return peak;
}

}  // namespace

TEST_CASE(polezero_beats_the_shipping_fit_on_correctable_error) {
    for (const corpus::Scenario& s : scenarios()) {
        if (s.name != "shared_room_modes" && s.name != "single_position_rolloff") continue;
        const FitProblem p = makeProblem(s.positions);
        // The shipping fit has no lift limit and spends 18 dB flattening the
        // roll-off, so the limit is off here to compare like with like.
        PoleZeroConfig pz;
        pz.maxLiftDb = 1000.0;
        const double shipping = fitCorrection(p).metrics.reliableWorstPositionRmseDb;
        const double poleZero = designPoleZero(p, {}, pz).metrics.reliableWorstPositionRmseDb;
        CHECK(poleZero < 0.5 * shipping);
    }
}

// Every peaking bank is also a pole-zero bank, and the design starts one of its
// fits from the peaking answer, so losing to it would be a solver defect.
TEST_CASE(polezero_objective_never_loses_to_peaking_bands_alone) {
    PoleZeroConfig bells;
    bells.allowPoleZero = false;
    for (const corpus::Scenario& s : scenarios()) {
        const FitProblem p = makeProblem(s.positions);
        CHECK(designPoleZero(p).objective <= designPoleZero(p, {}, bells).objective + 1e-9);
    }
}

TEST_CASE(polezero_respects_the_ceiling_beyond_the_measured_band) {
    for (Platform platform : {Platform::RP2350, Platform::RP2040}) {
        for (const corpus::Scenario& s : scenarios()) {
            FitProblem p = makeProblem(s.positions);
            p.platform = platform;
            CHECK(peakAnywhere(designPoleZero(p), platform) <= FitConfig{}.combinedCeilingDb + 0.02);
        }
    }
}

// The parallel bank this replaces spent up to 59 dB of trim here.
TEST_CASE(polezero_does_not_buy_accuracy_with_trim) {
    for (const corpus::Scenario& s : scenarios()) {
        CHECK(designPoleZero(makeProblem(s.positions)).trimDb > -2.0);
    }
}

TEST_CASE(polezero_never_boosts_where_boost_is_forbidden) {
    FitConfig config;
    config.boostLimitDb = 6.0;
    config.combinedCeilingDb = 6.0;
    for (const corpus::Scenario& s : scenarios()) {
        const FitProblem p = makeProblem(s.positions, 6.0);
        const FitResult r = designPoleZero(p, config);
        for (std::size_t i = 0; i < r.correctionDb.size(); ++i) {
            if (p.mask.boostCeilingDb[i] <= 0.0) CHECK(r.correctionDb[i] <= 1e-6);
        }
    }
}

TEST_CASE(polezero_recipes_fit_the_wire) {
    for (const corpus::Scenario& s : scenarios()) {
        const FitProblem p = makeProblem(s.positions, 0.0, 60.0, 12000.0);
        const FitResult r = designPoleZero(p);
        CHECK(r.filters.size() <= 10);
        for (const FilterParams& f : r.filters) {
            const FilterParams clamped = clampToFirmware(f, 48000.0);
            CHECK(clamped.freq == f.freq && clamped.q == f.q);
            CHECK(clamped.gainDb == f.gainDb && clamped.qp == f.qp);
            CHECK(f.freq >= 59.9 && f.freq <= 12001.0);
            if (f.type == FilterType::LinkwitzTransform) {
                CHECK(f.gainDb >= 59.9 && f.gainDb <= 7200.0);
                CHECK_NEAR(f.qp * 512.0, std::round(f.qp * 512.0), 1e-3);
            }
        }
    }
}

TEST_CASE(polezero_is_deterministic) {
    const FitProblem p = makeProblem(scenarios()[2].positions);
    const FitResult a = designPoleZero(p), b = designPoleZero(p);
    CHECK(a.filters.size() == b.filters.size());
    CHECK(a.correctionDb == b.correctionDb);
}

TEST_CASE(polezero_answer_does_not_depend_on_the_thread_count) {
    const FitProblem p = makeProblem(scenarios()[2].positions);
    PoleZeroConfig one, many;
    one.threads = 1;
    many.threads = 8;
    CHECK(designPoleZero(p, {}, one).correctionDb == designPoleZero(p, {}, many).correctionDb);
}

// Two dips with near-level ground between them.  Lifting both turns the ground
// into a peak; with a second band to spend, the design should avoid most of it.
TEST_CASE(polezero_avoids_making_peaks) {
    const FrequencyGrid grid = FrequencyGrid::logSpaced(20.0, 20000.0, 24);
    std::vector<double> curve(grid.size());
    for (std::size_t i = 0; i < curve.size(); ++i) {
        const auto dip = [&](double hz) {
            const double d = std::log2(grid.hz[i] / hz) / 0.12;
            return -5.0 * std::exp(-0.5 * d * d);
        };
        curve[i] = dip(75.0) + dip(105.0);
    }
    const FitProblem p = makeProblem({curve}, 6.0);
    FitConfig config;
    config.boostLimitDb = 6.0;
    PoleZeroConfig careful, careless;
    careful.sections = careless.sections = 2;
    careless.createdPeakWeight = 0.0;
    const auto peakMade = [&](const PoleZeroConfig& pz) {
        const FitResult r = designPoleZero(p, config, pz);
        const auto at = [&](double hz) {
            std::size_t best = 0;
            for (std::size_t i = 0; i < grid.size(); ++i) {
                if (std::fabs(std::log(grid.hz[i] / hz)) < std::fabs(std::log(grid.hz[best] / hz))) {
                    best = i;
                }
            }
            return curve[best] + r.correctionDb[best];
        };
        return at(88.7) - at(1000.0);
    };
    CHECK(peakMade(careless) > 1.0);
    CHECK(peakMade(careful) < 0.75 * peakMade(careless));
}

// Most the correction raises any bin above its own average level.
double liftOf(const FitProblem& p, const FitResult& r) {
    double sum = 0.0, total = 0.0, most = -1e300;
    for (std::size_t i = 0; i < r.correctionDb.size(); ++i) {
        sum += p.mask.weight[i] * r.correctionDb[i];
        total += p.mask.weight[i];
        const double f = p.grid.hz[i];
        if (f >= p.lowCurtainHz && f <= p.highCurtainHz) most = std::max(most, r.correctionDb[i]);
    }
    return most - sum / total;
}

TEST_CASE(polezero_keeps_the_lift_limit) {
    const FrequencyGrid grid = FrequencyGrid::logSpaced(20.0, 20000.0, 24);
    std::vector<double> curve(grid.size());
    for (std::size_t i = 0; i < curve.size(); ++i) {
        const double d = std::log2(grid.hz[i] / 90.0) / 0.4;
        curve[i] = -20.0 * std::exp(-0.5 * d * d);
    }
    const FitProblem p = makeProblem({curve}, 6.0);
    FitConfig config;
    config.boostLimitDb = 6.0;
    PoleZeroConfig pz;
    pz.sections = 4;
    pz.maxLiftDb = 1000.0;
    CHECK(liftOf(p, designPoleZero(p, config, pz)) > 13.0);
    for (double limit : {12.0, 6.0}) {
        pz.maxLiftDb = limit;
        const double lift = liftOf(p, designPoleZero(p, config, pz));
        CHECK(lift <= limit + 1e-3);
        // Used in full where it is needed, not backed away from.
        CHECK(lift > limit - 0.5);
    }
    CHECK(PoleZeroConfig{}.maxLiftDb == 12.0);
}

// A channel turned down inside its band returns to unity beyond it.
TEST_CASE(polezero_lift_limit_stops_at_the_curtains) {
    std::vector<double> curve;
    for (double f : FrequencyGrid::logSpaced(20.0, 20000.0, 24).hz) {
        curve.push_back(-20.0 * std::log10(1.0 + std::pow(f / 120.0, 4.0)));
    }
    const FitProblem p = makeProblem({curve}, 0.0, 20.0, 120.0);
    PoleZeroConfig pz;
    pz.sections = 4;
    const FitResult r = designPoleZero(p, {}, pz);
    CHECK(liftOf(p, r) <= 12.0 + 1e-3);
}

TEST_CASE(polezero_smooths_what_it_fits_but_not_what_it_reports) {
    const FrequencyGrid grid = FrequencyGrid::logSpaced(20.0, 20000.0, 96);
    std::vector<double> plain(grid.size()), rough(grid.size());
    for (std::size_t i = 0; i < plain.size(); ++i) {
        const double d = std::log2(grid.hz[i] / 120.0) / 0.2;
        plain[i] = 8.0 * std::exp(-0.5 * d * d);
        rough[i] = plain[i] + (i % 2 ? 2.0 : -2.0);
    }
    const FitProblem a = makeProblem({plain}, 0.0, 20.0, 20000.0, 96);
    // Same target and mask, so only the ripple differs.
    FitProblem b = a;
    b.positions[0].magnitudesDb = rough;
    PoleZeroConfig pz;
    pz.sections = 2;
    const FitResult clean = designPoleZero(a, {}, pz), noisy = designPoleZero(b, {}, pz);
    for (std::size_t i = 0; i < grid.size(); ++i) {
        CHECK_NEAR(noisy.correctionDb[i], clean.correctionDb[i], 0.2);
    }
    CHECK(noisy.metrics.reliableWorstPositionRmseDb > 1.8);
    CHECK_NEAR(noisy.predictedDb[0][300], rough[300] + noisy.correctionDb[300], 1e-9);
}

TEST_CASE(polezero_rejects_bad_limits) {
    const FitProblem p = makeProblem(scenarios()[2].positions);
    PoleZeroConfig lift, smoothing;
    lift.maxLiftDb = 0.0;
    smoothing.smoothingFraction = -1.0;
    CHECK(designPoleZero(p, {}, lift).filters.empty());
    CHECK(designPoleZero(p, {}, smoothing).filters.empty());
}

TEST_CASE(polezero_rejects_a_malformed_problem) {
    CHECK(!designPoleZero(FitProblem{}).message.empty());
    CHECK(designPoleZero(FitProblem{}).filters.empty());
}

TEST_CASE(polezero_decay_matches_the_pole_definition) {
    // T60 of a pole pair is ln(1000) Q / (pi f).
    FilterParams p;
    p.type = FilterType::LinkwitzTransform;
    p.freq = 60.0f; p.q = 1.0f; p.gainDb = 40.0f; p.qp = 5.0f;
    const double expected = std::log(1000.0) * 5.0 / (kPi * 40.0) * 1000.0;
    CHECK_NEAR(longestDecayMs({p}, 48000.0, Platform::RP2350), expected, expected * 0.01);
    CHECK_NEAR(longestDecayMs({p}, 48000.0, Platform::RP2040), expected, expected * 0.01);
}

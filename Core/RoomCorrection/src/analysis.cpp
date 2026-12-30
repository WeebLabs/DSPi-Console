#include "dspi_rc/analysis.hpp"

#include <algorithm>
#include <cmath>
#include <complex>

namespace dspi_rc {
namespace {

double clampd(double v, double lo, double hi) { return std::max(lo, std::min(hi, v)); }

// Interpolate a value that is piecewise-linear in log frequency between three
// breakpoints.  Used for both the smoothing schedule and the window schedule,
// which want the same shape: constant below, constant above, ramp between.
double scheduleAt(double freqHz, double lowHz, double lowValue,
                  double midHz, double midValue,
                  double highHz, double highValue) {
    if (freqHz <= lowHz) return lowValue;
    if (freqHz >= highHz) return highValue;
    if (freqHz <= midHz) {
        const double span = std::log(midHz / lowHz);
        if (span <= 0.0) return midValue;
        const double t = std::log(freqHz / lowHz) / span;
        return lowValue + t * (midValue - lowValue);
    }
    const double span = std::log(highHz / midHz);
    if (span <= 0.0) return highValue;
    const double t = std::log(freqHz / midHz) / span;
    return midValue + t * (highValue - midValue);
}

std::vector<double> enabledWeights(const std::vector<PositionMeasurement>& positions) {
    std::vector<double> weights;
    weights.reserve(positions.size());
    double total = 0.0;
    for (const PositionMeasurement& p : positions) {
        const double w = (p.enabled && p.weight > 0.0) ? p.weight : 0.0;
        weights.push_back(w);
        total += w;
    }
    if (total > 0.0) {
        for (double& w : weights) w /= total;
    }
    return weights;
}

double weightedMedianAt(const std::vector<PositionMeasurement>& positions,
                        const std::vector<double>& weights,
                        std::size_t bin) {
    std::vector<std::pair<double, double>> pairs;  // value, weight
    pairs.reserve(positions.size());
    double total = 0.0;
    for (std::size_t i = 0; i < positions.size(); ++i) {
        if (weights[i] <= 0.0) continue;
        if (bin >= positions[i].magnitudesDb.size()) continue;
        pairs.emplace_back(positions[i].magnitudesDb[bin], weights[i]);
        total += weights[i];
    }
    if (pairs.empty()) return 0.0;
    std::sort(pairs.begin(), pairs.end());
    double running = 0.0;
    for (const auto& pair : pairs) {
        running += pair.second;
        if (running >= 0.5 * total) return pair.first;
    }
    return pairs.back().first;
}

double weightedMedianOf(std::vector<std::pair<double, double>> pairs) {
    if (pairs.empty()) return 0.0;
    std::sort(pairs.begin(), pairs.end());
    double total = 0.0;
    for (const auto& p : pairs) total += p.second;
    double running = 0.0;
    for (const auto& p : pairs) {
        running += p.second;
        if (running >= 0.5 * total) return p.first;
    }
    return pairs.back().first;
}

}  // namespace

// ---------------------------------------------------------------------------
// Windowing
// ---------------------------------------------------------------------------

namespace {

// The window one frequency is read through, as half-lengths either side of the
// peak.  Shared, so the noise is estimated for exactly the window used.
struct ResponseWindow {
    std::size_t before = 0;
    std::size_t after = 0;
    double flat = 0.0;  // Fraction of `after` left untapered.

    double weight(std::size_t index, std::size_t peakIndex) const {
        const bool early = index < peakIndex;
        const double normalized = early
            ? static_cast<double>(peakIndex - index) / static_cast<double>(before)
            : static_cast<double>(index - peakIndex) / static_cast<double>(after);
        if (normalized >= 1.0) return 0.0;
        const double level = early ? 0.0 : flat;
        // Half-Hann, so truncation does not ring.  A rectangular cut would leak
        // the discontinuity across the spectrum and look like response detail.
        return normalized <= level
            ? 1.0
            : 0.5 * (1.0 + std::cos(kPi * (normalized - level) / (1.0 - level)));
    }

    // Sum of the squared weights: 3/8 of a half-Hann, all of the flat part.
    double energy() const {
        return 0.375 * static_cast<double>(before)
             + (flat + 0.375 * (1.0 - flat)) * static_cast<double>(after);
    }
};

ResponseWindow windowFor(double f, double sampleRateHz, const WindowingConfig& config) {
    const auto toSamples = [&](double seconds) {
        return static_cast<std::size_t>(std::llround(seconds * sampleRateHz));
    };
    // Below the transition the far side opens to the room's whole decay,
    // because modal decay and room gain are what the listener experiences.
    const bool modal = f <= config.transitionHz;
    const double cycles = std::max(config.minimumWindowSeconds, config.cycles / f);

    ResponseWindow window;
    window.before = toSamples(std::min(cycles, config.maximumPreSeconds));
    window.after = toSamples(modal ? config.decaySeconds : cycles);
    // Kept level over most of a long decay, so the taper does not take the end
    // off a mode.
    window.flat = modal ? 2.0 / 3.0 : 0.0;
    return window;
}

}  // namespace

std::vector<double> frequencyDependentWindowedResponse(const std::vector<double>& impulse,
                                                       double sampleRateHz,
                                                       std::size_t peakIndex,
                                                       const FrequencyGrid& grid,
                                                       const WindowingConfig& config) {
    std::vector<double> out(grid.size(), 0.0);
    if (impulse.empty() || grid.empty() || sampleRateHz <= 0.0) return out;

    // The window length varies continuously with frequency and the number of
    // output points is small, so a direct evaluation beats an FFT per window.
    for (std::size_t i = 0; i < grid.size(); ++i) {
        const double f = grid.hz[i];
        if (f <= 0.0) continue;
        const ResponseWindow window = windowFor(f, sampleRateHz, config);
        if (window.before == 0 || window.after == 0) continue;

        const std::size_t start = peakIndex > window.before ? peakIndex - window.before : 0;
        const std::size_t end = std::min(impulse.size(), peakIndex + window.after);

        double realPart = 0.0;
        double imagPart = 0.0;
        const double omega = 2.0 * kPi * f / sampleRateHz;
        for (std::size_t index = start; index < end; ++index) {
            const double sample = impulse[index] * window.weight(index, peakIndex);
            const double phase = omega * static_cast<double>(index);
            realPart += sample * std::cos(phase);
            imagPart -= sample * std::sin(phase);
        }
        const double magnitude = std::sqrt(realPart * realPart + imagPart * imagPart);
        out[i] = 20.0 * std::log10(std::max(magnitude, 1e-30));
    }
    return out;
}

std::vector<double> windowedResponseNoise(const ImpulseResponse& ir,
                                          const SweepSpec& sweep,
                                          std::size_t recordingSamples,
                                          const FrequencyGrid& grid,
                                          const WindowingConfig& config) {
    // Where nothing was recorded to measure it by, assume the worst.
    std::vector<double> out(grid.size(), 600.0);
    const double fs = ir.sampleRateHz;
    if (ir.samples.empty() || grid.empty() || fs <= 0.0) return out;

    const double sweepSeconds = static_cast<double>(sweep.sweepSamples()) / fs;
    const double sweptFrom =
        (static_cast<double>(ir.peakIndex) + 1.0) / fs - sweepSeconds;
    const double recordedSeconds = static_cast<double>(recordingSamples) / fs;
    const double span = std::log(sweep.endHz / sweep.startHz);

    // The result is averaged over a third of an octave, so a finer grid than
    // this only repeats the work.
    const double spacing = std::exp2(1.0 / 25.0);
    double previous = 0.0;

    std::vector<double> power(grid.size(), -1.0);
    for (std::size_t i = 0; i < grid.size(); ++i) {
        const double f = grid.hz[i];
        if (f <= 0.0 || f < previous * spacing) continue;
        previous = f;

        // What lies `lag` after the peak at this frequency was recorded `lag`
        // after the sweep passed it, so the recording's end bounds the lag.
        const double position =
            std::clamp(std::log(f / sweep.startHz) / span, 0.0, 1.0);
        const double last = recordedSeconds - sweptFrom - position * sweepSeconds - 0.05;
        double first = f <= config.transitionHz ? config.decaySeconds : 0.6;
        first = std::min(first, std::max(0.3, last - 0.3));
        if (last - first < 0.1) continue;

        const double seconds = std::min(last - first, f <= config.transitionHz ? 1.0 : 0.3);
        const auto length = static_cast<std::size_t>(seconds * fs);
        const auto begin = ir.peakIndex + static_cast<std::size_t>(first * fs);
        const auto end = std::min(ir.samples.size(),
                                  ir.peakIndex + static_cast<std::size_t>(
                                      std::min(last, first + 4.0) * fs));

        const double omega = 2.0 * kPi * f / fs;
        const std::complex<double> turn(std::cos(omega), -std::sin(omega));
        const std::complex<double> hannTurn(std::cos(2.0 * kPi / static_cast<double>(length)),
                                            std::sin(2.0 * kPi / static_cast<double>(length)));
        double sum = 0.0;
        int count = 0;
        for (std::size_t from = begin; from + length <= end; from += length / 2) {
            std::complex<double> phasor(1.0, 0.0), hann(1.0, 0.0), total(0.0, 0.0);
            for (std::size_t n = 0; n < length; ++n) {
                total += ir.samples[from + n] * 0.5 * (1.0 - hann.real()) * phasor;
                phasor *= turn;
                hann *= hannTurn;
            }
            sum += std::norm(total) / (0.375 * static_cast<double>(length));
            ++count;
        }
        if (count > 0) {
            power[i] = sum / count * windowFor(f, fs, config).energy();
        }
    }

    // One estimate is as random as the noise itself, so average over a third of
    // an octave.
    for (std::size_t i = 0; i < grid.size(); ++i) {
        double sum = 0.0;
        int count = 0;
        for (std::size_t k = 0; k < grid.size(); ++k) {
            if (std::fabs(std::log2(grid.hz[k] / grid.hz[i])) > 1.0 / 6.0) continue;
            if (power[k] < 0.0) continue;
            sum += power[k];
            ++count;
        }
        if (count > 0) out[i] = 10.0 * std::log10(std::max(sum / count, 1e-60));
    }
    return out;
}

// ---------------------------------------------------------------------------
// Smoothing
// ---------------------------------------------------------------------------

SmoothingConfig SmoothingConfig::forTransition(double transitionHz) {
    SmoothingConfig config;
    const double safe = clampd(transitionHz, 40.0, 600.0);
    // Anchor the schedule to the room's own transition rather than to fixed
    // absolutes: the point of estimating it is to use it.
    config.lowBreakHz = safe * 0.5;
    config.midBreakHz = safe * 5.0;
    config.highBreakHz = safe * 50.0;
    return config;
}

std::vector<double> smoothFractionalOctave(const FrequencyGrid& grid,
                                           const std::vector<double>& magnitudesDb,
                                           double fractionDenominator) {
    const std::size_t n = std::min(grid.size(), magnitudesDb.size());
    std::vector<double> out(n, 0.0);
    if (n == 0 || fractionDenominator <= 0.0) return out;

    const double pointsPerOctave = grid.pointsPerOctave();
    if (pointsPerOctave <= 0.0) return magnitudesDb;

    // Full width of the smoothing window in grid points.
    const double widthPoints = pointsPerOctave / fractionDenominator;
    const auto halfWidth = static_cast<std::ptrdiff_t>(std::max(0.0, std::round(widthPoints / 2.0)));

    for (std::size_t i = 0; i < n; ++i) {
        if (halfWidth == 0) { out[i] = magnitudesDb[i]; continue; }
        const auto centre = static_cast<std::ptrdiff_t>(i);
        const std::ptrdiff_t first = std::max<std::ptrdiff_t>(0, centre - halfWidth);
        const std::ptrdiff_t last =
            std::min<std::ptrdiff_t>(static_cast<std::ptrdiff_t>(n) - 1, centre + halfWidth);

        // Hann-weighted mean.  A rectangular mean produces visible plateaus at
        // sharp features, which then seed filters at the wrong frequency.
        double sum = 0.0;
        double weightSum = 0.0;
        for (std::ptrdiff_t j = first; j <= last; ++j) {
            const double offset = static_cast<double>(j - centre) / static_cast<double>(halfWidth);
            const double weight = 0.5 * (1.0 + std::cos(kPi * clampd(offset, -1.0, 1.0)));
            sum += magnitudesDb[static_cast<std::size_t>(j)] * weight;
            weightSum += weight;
        }
        out[i] = weightSum > 0.0 ? sum / weightSum : magnitudesDb[i];
    }
    return out;
}

std::vector<double> smoothVariable(const FrequencyGrid& grid,
                                   const std::vector<double>& magnitudesDb,
                                   const SmoothingConfig& config) {
    const std::size_t n = std::min(grid.size(), magnitudesDb.size());
    std::vector<double> out(n, 0.0);
    if (n == 0) return out;

    const double pointsPerOctave = grid.pointsPerOctave();
    if (pointsPerOctave <= 0.0) return magnitudesDb;

    for (std::size_t i = 0; i < n; ++i) {
        // Interpolate the *denominator* in log space: 1/48 to 1/6 to 1/3.
        const double denominator = scheduleAt(grid.hz[i],
                                              config.lowBreakHz, config.lowFractionDenominator,
                                              config.midBreakHz, config.midFractionDenominator,
                                              config.highBreakHz, config.highFractionDenominator);
        const double widthPoints = pointsPerOctave / std::max(0.5, denominator);
        const auto halfWidth =
            static_cast<std::ptrdiff_t>(std::max(0.0, std::round(widthPoints / 2.0)));
        if (halfWidth == 0) { out[i] = magnitudesDb[i]; continue; }

        const auto centre = static_cast<std::ptrdiff_t>(i);
        const std::ptrdiff_t first = std::max<std::ptrdiff_t>(0, centre - halfWidth);
        const std::ptrdiff_t last =
            std::min<std::ptrdiff_t>(static_cast<std::ptrdiff_t>(n) - 1, centre + halfWidth);

        double sum = 0.0;
        double weightSum = 0.0;
        for (std::ptrdiff_t j = first; j <= last; ++j) {
            const double offset = static_cast<double>(j - centre) / static_cast<double>(halfWidth);
            const double weight = 0.5 * (1.0 + std::cos(kPi * clampd(offset, -1.0, 1.0)));
            sum += magnitudesDb[static_cast<std::size_t>(j)] * weight;
            weightSum += weight;
        }
        out[i] = weightSum > 0.0 ? sum / weightSum : magnitudesDb[i];
    }
    return out;
}

// ---------------------------------------------------------------------------
// Transition frequency
// ---------------------------------------------------------------------------

double estimateTransitionFrequency(const FrequencyGrid& grid,
                                   const std::vector<PositionMeasurement>& positions,
                                   const StatisticsConfig& config,
                                   bool& estimated) {
    estimated = false;

    const std::vector<double> weights = enabledWeights(positions);
    std::size_t active = 0;
    for (double w : weights) if (w > 0.0) ++active;
    // One position cannot distinguish a room mode from a cancellation, so
    // there is nothing to estimate from.
    if (active < 2 || grid.size() < 8) return config.transitionFallbackHz;

    // Weighted spread across positions, per bin.
    std::vector<double> spread(grid.size(), 0.0);
    for (std::size_t bin = 0; bin < grid.size(); ++bin) {
        double mean = 0.0;
        for (std::size_t p = 0; p < positions.size(); ++p) {
            if (weights[p] <= 0.0 || bin >= positions[p].magnitudesDb.size()) continue;
            mean += weights[p] * positions[p].magnitudesDb[bin];
        }
        double variance = 0.0;
        for (std::size_t p = 0; p < positions.size(); ++p) {
            if (weights[p] <= 0.0 || bin >= positions[p].magnitudesDb.size()) continue;
            const double delta = positions[p].magnitudesDb[bin] - mean;
            variance += weights[p] * delta * delta;
        }
        spread[bin] = std::sqrt(std::max(0.0, variance));
    }

    // Smooth the spread so a single noisy bin cannot define the transition.
    const double pointsPerOctave = grid.pointsPerOctave();
    const auto smoothWidth =
        static_cast<std::ptrdiff_t>(std::max(2.0, std::round(pointsPerOctave / 6.0)));
    std::vector<double> smoothSpread(grid.size(), 0.0);
    for (std::size_t i = 0; i < grid.size(); ++i) {
        const auto centre = static_cast<std::ptrdiff_t>(i);
        const std::ptrdiff_t first = std::max<std::ptrdiff_t>(0, centre - smoothWidth);
        const std::ptrdiff_t last = std::min<std::ptrdiff_t>(
            static_cast<std::ptrdiff_t>(grid.size()) - 1, centre + smoothWidth);
        double sum = 0.0;
        for (std::ptrdiff_t j = first; j <= last; ++j) sum += spread[static_cast<std::size_t>(j)];
        smoothSpread[i] = sum / static_cast<double>(last - first + 1);
    }

    // Search the candidate band for the steepest rise in spread against log
    // frequency.  Below the transition spread is low and slowly varying;
    // above it, it climbs.
    std::vector<std::size_t> candidates;
    for (std::size_t i = 0; i < grid.size(); ++i) {
        if (grid.hz[i] >= config.transitionSearchLowHz &&
            grid.hz[i] <= config.transitionSearchHighHz) {
            candidates.push_back(i);
        }
    }
    if (candidates.size() < 7) return config.transitionFallbackHz;

    double minSpread = smoothSpread[candidates.front()];
    double maxSpread = minSpread;
    for (std::size_t i : candidates) {
        minSpread = std::min(minSpread, smoothSpread[i]);
        maxSpread = std::max(maxSpread, smoothSpread[i]);
    }
    // A room whose spread barely moves across the candidate band has no
    // detectable transition; say so rather than inventing one from noise.
    if (maxSpread - minSpread < 0.75) return config.transitionFallbackHz;

    double bestGradient = -1e30;
    std::size_t bestIndex = candidates[candidates.size() / 2];
    // Skip the first and last couple of candidates so the gradient has support
    // on both sides.
    for (std::size_t k = 2; k + 2 < candidates.size(); ++k) {
        const std::size_t i = candidates[k];
        const std::size_t before = candidates[k - 2];
        const std::size_t after = candidates[k + 2];
        const double deltaOctaves = std::log2(grid.hz[after] / grid.hz[before]);
        if (deltaOctaves <= 0.0) continue;
        const double gradient = (smoothSpread[after] - smoothSpread[before]) / deltaOctaves;
        if (gradient > bestGradient) {
            bestGradient = gradient;
            bestIndex = i;
        }
    }

    estimated = true;
    return clampd(grid.hz[bestIndex], 100.0, 400.0);
}

// ---------------------------------------------------------------------------
// Spatial statistics
// ---------------------------------------------------------------------------

SpatialStatistics computeSpatialStatistics(const FrequencyGrid& grid,
                                           const std::vector<PositionMeasurement>& positions,
                                           const std::vector<double>& targetDb,
                                           const StatisticsConfig& config) {
    SpatialStatistics stats;
    const std::size_t n = grid.size();
    stats.powerAverageDb.assign(n, 0.0);
    stats.medianDb.assign(n, 0.0);
    stats.madDb.assign(n, 0.0);
    stats.signAgreement.assign(n, 0.0);
    stats.reliability.assign(n, 1.0);
    stats.transitionHz = config.transitionFallbackHz;
    if (n == 0 || positions.empty()) return stats;

    const std::vector<double> weights = enabledWeights(positions);
    double totalWeight = 0.0;
    for (double w : weights) totalWeight += w;
    if (totalWeight <= 0.0) return stats;

    for (std::size_t bin = 0; bin < n; ++bin) {
        // Power-domain average.  See the header for why this is not a dB mean.
        double power = 0.0;
        for (std::size_t p = 0; p < positions.size(); ++p) {
            if (weights[p] <= 0.0 || bin >= positions[p].magnitudesDb.size()) continue;
            power += weights[p] * std::pow(10.0, positions[p].magnitudesDb[bin] / 10.0);
        }
        stats.powerAverageDb[bin] = 10.0 * std::log10(std::max(power, 1e-30));

        stats.medianDb[bin] = weightedMedianAt(positions, weights, bin);

        std::vector<std::pair<double, double>> deviations;
        deviations.reserve(positions.size());
        for (std::size_t p = 0; p < positions.size(); ++p) {
            if (weights[p] <= 0.0 || bin >= positions[p].magnitudesDb.size()) continue;
            deviations.emplace_back(
                std::fabs(positions[p].magnitudesDb[bin] - stats.medianDb[bin]), weights[p]);
        }
        stats.madDb[bin] = weightedMedianOf(std::move(deviations));
    }

    // Sign agreement needs a target to define which way the error points.  A
    // flat pseudo-target is a reasonable stand-in when none is supplied, since
    // only the *direction* matters here.
    const bool haveTarget = targetDb.size() >= n;
    for (std::size_t bin = 0; bin < n; ++bin) {
        const double target = haveTarget ? targetDb[bin] : stats.powerAverageDb[bin];
        const double desired = target - stats.powerAverageDb[bin];

        // Deadband, in dB, below which there is no correction worth disputing.
        constexpr double kDeadbandDb = 0.25;

        if (std::fabs(desired) <= kDeadbandDb) {
            // The average already meets the target here, so no filter will be
            // placed and there is nothing for the positions to disagree about.
            // Scoring this as zero agreement would be perverse: it would mark
            // the regions that are already correct as the least trustworthy,
            // and then de-weight them in the optimizer, licensing it to
            // overshoot through a part of the band that was fine.
            stats.signAgreement[bin] = 1.0;
        } else {
            const double direction = (desired > 0.0) ? 1.0 : -1.0;
            double agreeing = 0.0;
            for (std::size_t p = 0; p < positions.size(); ++p) {
                if (weights[p] <= 0.0 || bin >= positions[p].magnitudesDb.size()) continue;
                const double individual = target - positions[p].magnitudesDb[bin];
                // A position already at target is not "agreeing": correcting
                // in the average's direction would actively move it away.
                if (individual * direction > kDeadbandDb) agreeing += weights[p];
            }
            stats.signAgreement[bin] = clampd(agreeing, 0.0, 1.0);
        }

        const double spreadPenalty = std::exp(-stats.madDb[bin] / config.spreadToleranceDb);
        stats.reliability[bin] = clampd(stats.signAgreement[bin] * spreadPenalty, 0.05, 1.0);
    }

    stats.transitionHz =
        estimateTransitionFrequency(grid, positions, config, stats.transitionEstimated);
    return stats;
}

}  // namespace dspi_rc

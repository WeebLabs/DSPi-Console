#include "dspi_rc/polezero.hpp"

#include "dspi_rc/analysis.hpp"
#include "dspi_rc/biquad.hpp"
#include "dspi_rc/lstsq.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <limits>
#include <memory>
#include <thread>

namespace dspi_rc {
namespace {

double clampd(double v, double lo, double hi) { return std::max(lo, std::min(hi, v)); }

constexpr int kMaxParams = 4;

// Stiff enough that a design overruns the lift limit by hundredths of a dB,
// which `Designer::bank` then takes off exactly.
constexpr double kLiftWeight = 40.0;

// One section, in the coordinates the solver steps in.  Frequencies and Qs are
// natural logs so a step means the same thing across the band.
//   LinkwitzTransform: {ln f0, ln Q0, ln fp, ln Qp}
//   Peaking, shelves:  {ln f, ln Q, gain dB, unused}
struct Section {
    FilterType type = FilterType::Peaking;
    double x[kMaxParams] = {0.0, 0.0, 0.0, 0.0};
    int params() const { return type == FilterType::LinkwitzTransform ? 4 : 3; }
};

double cutQLimit(double freqHz, double transitionHz, const FitConfig& config) {
    if (freqHz <= transitionHz) return config.maxCutQBelowTransition;
    constexpr double kTopHz = 10000.0;
    if (transitionHz <= 0.0 || kTopHz <= transitionHz) return config.maxCutQAtTop;
    const double t = clampd(std::log(freqHz / transitionHz) / std::log(kTopHz / transitionHz),
                            0.0, 1.0);
    return config.maxCutQBelowTransition +
           t * (config.maxCutQAtTop - config.maxCutQBelowTransition);
}

FilterParams toParams(const Section& s) {
    FilterParams p;
    p.type = s.type;
    p.freq = static_cast<float>(std::exp(s.x[0]));
    p.q = static_cast<float>(std::exp(s.x[1]));
    if (s.type == FilterType::LinkwitzTransform) {
        p.gainDb = static_cast<float>(std::exp(s.x[2]));
        p.qp = static_cast<float>(std::exp(s.x[3]));
    } else {
        p.gainDb = static_cast<float>(s.x[2]);
    }
    return p;
}

// A way to lay out the first draft.
struct Start {
    bool viaBells;       // fit bells and shelves first, then free their zeros
    double overshoot;    // scale on the overshoot penalties while growing
    double delta;        // scale on the Huber width while growing
    int spare;           // sections grown beyond the budget and pruned
};
// Sixteen were tried on simulated rooms.  No single one wins more than a few of
// them, and these eight between them find all but 0.01% of what sixteen do.
constexpr Start kStarts[] = {
    {true, 1.0, 1.0, 0},  {true, 1.0, 1.0, 4},  {true, 1.0, 2.0, 0},  {true, 0.4, 1.0, 4},
    {false, 0.4, 1.0, 4}, {false, 0.0, 1.0, 0}, {false, 1.0, 1.0, 8}, {false, 1.0, 2.0, 4},
};

class Designer {
public:
    Designer(const FitProblem& problem, const FitConfig& config, const PoleZeroConfig& pz)
        : problem_(&problem), config_(&config), pz_(&pz), n_(problem.grid.size()) {
        const double fs = problem.sampleRateHz;

        // The error lives on the measurement grid.  The ceiling is enforced on
        // that grid extended to both ends of what the device can output: a
        // pole-zero section can have gain at DC, and boost at 8 Hz is excursion
        // whether or not the measurement covered it.
        const double ppo = std::max(6.0, problem.grid.pointsPerOctave());
        const double ratio = std::pow(2.0, 1.0 / ppo);
        extended_.hz = problem.grid.hz;
        for (double f = extended_.hz.back() * ratio; f < 0.49 * fs; f *= ratio) {
            extended_.hz.push_back(f);
        }
        for (double f = problem.grid.hz.front() / ratio; f > 4.0; f /= ratio) {
            extended_.hz.push_back(f);
        }
        cache_ = ResponseCache::forGrid(extended_, fs);

        ceiling_.assign(extended_.size(), 0.0);
        const double top = std::max(0.0, config.combinedCeilingDb);
        for (std::size_t i = 0; i < n_ && i < problem.mask.boostCeilingDb.size(); ++i) {
            ceiling_[i] = std::min(top, std::max(0.0, problem.mask.boostCeilingDb[i]));
        }

        mask_.assign(n_, 1.0);
        for (std::size_t i = 0; i < n_ && i < problem.mask.weight.size(); ++i) {
            mask_[i] = std::max(0.0, problem.mask.weight[i]);
        }
        for (const PositionMeasurement& p : problem.positions) {
            if (!p.enabled || p.weight <= 0.0) continue;
            positionWeight_ += p.weight;
            for (std::size_t i = 0; i < n_; ++i) totalWeight_ += p.weight * mask_[i];
        }
        for (double m : mask_) maskSum_ += m;

        // The average over positions, and where it already stands above the
        // target.  A peak beyond that is one the correction made.  Judged on
        // the average because lifting any band lifts some peak at some seat.
        average_.assign(n_, 0.0);
        for (const PositionMeasurement& p : problem.positions) {
            if (!p.enabled || p.weight <= 0.0) continue;
            for (std::size_t i = 0; i < n_ && i < p.magnitudesDb.size(); ++i) {
                average_[i] += p.weight * std::pow(10.0, p.magnitudesDb[i] / 10.0);
            }
        }
        const double level = positionWeight_ > 0.0 ? levelOffset(std::vector<double>(n_, 0.0)) : 0.0;
        existing_.assign(n_, 0.0);
        for (std::size_t i = 0; i < n_ && positionWeight_ > 0.0; ++i) {
            average_[i] = 10.0 * std::log10(std::max(1e-30, average_[i] / positionWeight_));
            existing_[i] = std::max(config.overshootToleranceDb,
                                    average_[i] - problem.targetDb[i] - level);
        }

        lowHz_ = std::max({static_cast<double>(FirmwareLimits::minFreqHz), config.minFreqHz,
                           problem.lowCurtainHz});
        highHz_ = std::min({config.maxFreqHz, fs * FirmwareLimits::freqNyquistFraction,
                            problem.highCurtainHz});
        highHz_ = std::max(highHz_, lowHz_ * 1.01);
        poleZeroHighHz_ = std::min(highHz_, 0.98 * fs * FirmwareLimits::linkwitzNyquistFraction);
        if (usable()) prepareCandidates();
    }

    bool usable() const { return totalWeight_ > 0.0 && maskSum_ > 0.0; }

    // One draft from one starting layout.
    //
    // The start grows under a bent version of the loss, which leads the greedy
    // placement somewhere else, and is then polished under the real one.  All
    // drafts are therefore scored alike.
    void run(const Start& start) {
        overshootScale_ = start.overshoot;
        deltaScale_ = start.delta;
        freeZeros_ = !start.viaBells;
        grow(start.spare);
        overshootScale_ = deltaScale_ = 1.0;
        value_ = model(response(sections_), sections_).value;
        polish();
    }

    // Set finished bells' zeros free.  The rewrite is exact and refinement only
    // accepts improvements.
    void freeZeros() {
        freeZeros_ = true;
        for (Section& s : sections_) s = asPoleZero(s);
        value_ = model(response(sections_), sections_).value;
        polish();
    }

    // Take `low`'s sections below its `count`-th and `high`'s above that
    // frequency, and re-fit.  Sections mostly act near their own frequency, so
    // two drafts good in different places make one good in both.
    void combine(const Designer& low, const Designer& high, std::size_t count) {
        steps_ = evaluations_ = 0;
        std::vector<Section> a = low.byFrequency(), b = high.byFrequency();
        count = std::min(count, a.size());
        const double cut = count < a.size() ? 0.5 * (centre(a[count - 1]) + centre(a[count]))
                                            : centre(a.back());
        sections_.assign(a.begin(), a.begin() + static_cast<std::ptrdiff_t>(count));
        for (const Section& s : b) {
            if (centre(s) > cut) sections_.push_back(s);
        }
        prune();
        grow(0);
        converged_ = refine(pz_->finalSteps);
    }

    // The recipes, within the lift limit exactly.
    FilterBank bank() const {
        FilterBank out = recipes(sections_);
        if (largestLift(out) <= pz_->maxLiftDb) return out;
        double keep = 0.0, drop = 1.0;
        for (int i = 0; i < 24; ++i) {
            const double t = 0.5 * (keep + drop);
            (largestLift(recipes(scaled(t))) <= pz_->maxLiftDb ? keep : drop) = t;
        }
        return recipes(scaled(keep));
    }

    FilterBank recipes(const std::vector<Section>& sections) const {
        FilterBank out;
        for (const Section& s : sections) {
            FilterParams p = clampToFirmware(toParams(s), problem_->sampleRateHz);
            // Qp reaches the device as a 16-bit count of 1/512.
            if (p.type == FilterType::LinkwitzTransform) {
                p.qp = static_cast<float>(p.qpEncoded()) / 512.0f;
            }
            double largest = 0.0;
            for (double v : sectionDb(s)) largest = std::max(largest, std::fabs(v));
            if (largest >= 0.1) out.push_back(p);
        }
        return out;
    }

    double largestLift(const FilterBank& bank) const {
        std::vector<double> response;
        magnitudeDbInto(realizeBank(bank, problem_->sampleRateHz, problem_->platform), cache_,
                        response);
        const double level = meanLevel(response);
        double most = 0.0;
        for (std::size_t i = 0; i < n_; ++i) {
            if (inBand(i)) most = std::max(most, response[i] - level);
        }
        return most;
    }

    // Trim against the extended grid.  `requiredTrimDb` sees only the
    // measurement grid, which is enough for bands that can only cut.
    double trimFor(const FilterBank& bank) const {
        std::vector<double> response;
        magnitudeDbInto(realizeBank(bank, problem_->sampleRateHz, problem_->platform), cache_,
                        response);
        double trim = requiredTrimDb(
            *problem_, *config_,
            std::vector<double>(response.begin(),
                                response.begin() + static_cast<std::ptrdiff_t>(n_)));
        for (std::size_t i = n_; i < response.size(); ++i) {
            trim = std::min(trim, std::min(0.0, config_->combinedCeilingDb) - response[i]);
        }
        return std::min(0.0, trim);
    }

    double objective() const { return value_; }
    std::size_t size() const { return sections_.size(); }
    int steps() const { return steps_; }
    int evaluations() const { return evaluations_; }
    bool converged() const { return converged_; }

private:
    // `spare` sections beyond the budget are placed and then taken out again,
    // least useful first.  Pruning can undo an early placement that growing
    // alone is stuck with.
    void grow(int spare) {
        while (sections_.size() < budget() + static_cast<std::size_t>(spare)) {
            if (!addSection()) break;
            refine(pz_->stepsPerSection);
        }
        prune();
    }

    // The same shape at a fraction of its size: gains shrink and zeros move
    // toward their poles.
    std::vector<Section> scaled(double t) const {
        std::vector<Section> out = sections_;
        for (Section& s : out) {
            if (s.type == FilterType::LinkwitzTransform) {
                s.x[0] = s.x[2] + t * (s.x[0] - s.x[2]);
                s.x[1] = s.x[3] + t * (s.x[1] - s.x[3]);
            } else {
                s.x[2] *= t;
            }
        }
        return out;
    }

    // Bins the lift limit applies to: everything between the curtains, including
    // where the speaker has given up and the mask is zero.  Past them the
    // correction returns to unity however far down the band sits, and on a
    // crossed-over subwoofer that is not lift.
    bool inBand(std::size_t i) const {
        const double f = problem_->grid.hz[i];
        return f >= problem_->lowCurtainHz && f <= problem_->highCurtainHz;
    }

    void prune() {
        while (sections_.size() > budget()) {
            sections_.erase(sections_.begin() +
                            static_cast<std::ptrdiff_t>(leastUseful().front().second));
            refine(pz_->stepsPerSection);
        }
    }

    std::size_t budget() const {
        return static_cast<std::size_t>(std::max(1, std::min(pz_->sections, config_->maxFilters)));
    }

    static double centre(const Section& s) {
        return s.type == FilterType::LinkwitzTransform ? 0.5 * (s.x[0] + s.x[2]) : s.x[0];
    }

    std::vector<Section> byFrequency() const {
        std::vector<Section> out = sections_;
        std::stable_sort(out.begin(), out.end(), [](const Section& a, const Section& b) {
            return centre(a) < centre(b);
        });
        return out;
    }

    void polish() {
        refine(pz_->finalSteps);
        for (int round = 0; round < pz_->exchangeRounds; ++round) {
            if (!exchange()) break;
        }
        converged_ = refine(pz_->finalSteps);
    }

    std::vector<double> sectionDb(const Section& s) const {
        ++evaluations_;
        std::vector<double> out;
        magnitudeDbInto({realize(toParams(s), problem_->sampleRateHz, problem_->platform)},
                        cache_, out);
        return out;
    }

    std::vector<double> response(const std::vector<Section>& sections) const {
        std::vector<double> total(extended_.size(), 0.0);
        for (const Section& s : sections) {
            const std::vector<double> one = sectionDb(s);
            for (std::size_t i = 0; i < total.size(); ++i) total[i] += one[i];
        }
        return total;
    }

    // Limits on a section's own coordinates.
    //
    // The pole Q carries the narrowness limit because the pole is what rings.
    // A peaking cut's pole is always broader than its nominal Q, so this admits
    // nothing narrower than the peaking designer is already allowed.
    void project(Section& s) const {
        const double transition = problem_->statistics.transitionHz;
        const double firmwareQ = FirmwareLimits::maxQ;
        if (s.type == FilterType::LinkwitzTransform) {
            const double lo = std::log(lowHz_);
            const double hi = std::log(std::max(lowHz_ * 1.01, poleZeroHighHz_));
            s.x[0] = clampd(s.x[0], lo, hi);
            s.x[2] = clampd(s.x[2], lo, hi);
            const double split = pz_->maxPairSplitOctaves * std::log(2.0);
            const double apart = s.x[0] - s.x[2];
            if (std::fabs(apart) > split) {
                const double excess = 0.5 * (std::fabs(apart) - split) * (apart > 0 ? 1.0 : -1.0);
                s.x[0] -= excess;
                s.x[2] += excess;
            }
            s.x[1] = clampd(s.x[1], std::log(config_->minQ), std::log(firmwareQ));

            // Poles may be narrow only underneath zeros at least as deep.
            // A pole pair that stands above its surroundings is a boost, and a
            // narrow boost is almost always fighting a null, so there it takes
            // the peaking designer's boost limit.  `flush` is the pole Q at
            // which the section is level at its own pole frequency.
            const double r = std::exp(s.x[0] - s.x[2]);
            const double zeros =
                std::hypot(1.0 - r * r, r / std::exp(s.x[1]));
            const double flush = r / std::max(1e-9, zeros);
            const double poleQ = std::min(cutQLimit(std::exp(s.x[2]), transition, *config_),
                                          std::max(config_->maxBoostQ, flush));
            s.x[3] = clampd(s.x[3], std::log(config_->minQ), std::log(std::min(poleQ, firmwareQ)));
            return;
        }
        s.x[0] = clampd(s.x[0], std::log(lowHz_), std::log(highHz_));
        s.x[2] = clampd(s.x[2], config_->cutLimitDb, std::max(0.0, config_->boostLimitDb));
        double q = s.type == FilterType::Peaking
                       ? cutQLimit(std::exp(s.x[0]), transition, *config_)
                       : config_->maxShelfQ;
        if (s.type == FilterType::Peaking && s.x[2] > 0.0) q = std::min(q, config_->maxBoostQ);
        s.x[1] = clampd(s.x[1], std::log(config_->minQ), std::log(std::min(q, firmwareQ)));
    }

    // Per-bin quadratic model of the loss at the current response, plus its
    // true value.  The loss is the shipping designer's: pseudo-Huber on every
    // position's level-normalized residual, and a penalty on overshoot at any
    // one of them.
    struct Model {
        double value = 0.0;
        double error = 0.0;           // the response-error part of `value`
        std::vector<double> weight;   // curvature per measurement bin
        std::vector<double> residual; // mean residual per bin under that weight
    };

    // The level that minimizes the robust loss itself, so a uniform shift is
    // exactly free and cannot be used to buy score.
    double levelOffset(const std::vector<double>& response) const {
        const double delta = config_->huberDeltaDb * deltaScale_;
        double offset = 0.0;
        for (int pass = 0; pass < 6; ++pass) {
            double sum = 0.0, total = 0.0;
            for (const PositionMeasurement& p : problem_->positions) {
                if (!p.enabled || p.weight <= 0.0) continue;
                for (std::size_t i = 0; i < n_; ++i) {
                    const double e = p.magnitudesDb[i] + response[i] - problem_->targetDb[i];
                    const double r = (e - offset) / delta;
                    const double w =
                        p.weight * mask_[i] * (pass == 0 ? 1.0 : 1.0 / std::sqrt(1.0 + r * r));
                    sum += w * e;
                    total += w;
                }
            }
            if (total > 0.0) offset = sum / total;
        }
        return offset;
    }

    Model model(const std::vector<double>& response, const std::vector<Section>& sections) const {
        const double delta = config_->huberDeltaDb * deltaScale_;
        const double hygiene = 2.0 * config_->hygieneWeight / static_cast<double>(n_);
        const double overshootWeight = hygiene * config_->overshootWeight * overshootScale_;
        const double createdWeight = hygiene * pz_->createdPeakWeight * overshootScale_;
        const double offset = levelOffset(response);

        Model m;
        m.weight.assign(n_, 0.0);
        m.residual.assign(n_, 0.0);
        for (const PositionMeasurement& p : problem_->positions) {
            if (!p.enabled || p.weight <= 0.0) continue;
            for (std::size_t i = 0; i < n_; ++i) {
                const double r =
                    p.magnitudesDb[i] + response[i] - problem_->targetDb[i] - offset;
                const double root = std::sqrt(1.0 + (r / delta) * (r / delta));
                const double w = p.weight * mask_[i] / totalWeight_;
                m.value += w * delta * delta * (root - 1.0);
                m.weight[i] += w / root;
                m.residual[i] += w / root * r;

                const double over = r - config_->overshootToleranceDb;
                if (over > 0.0) {
                    const double o = overshootWeight * p.weight / positionWeight_;
                    m.value += 0.5 * o * over * over;
                    m.weight[i] += o;
                    m.residual[i] += o * over;
                }
            }
        }
        for (std::size_t i = 0; i < n_; ++i) {
            const double made =
                average_[i] + response[i] - problem_->targetDb[i] - offset - existing_[i];
            if (made > 0.0 && mask_[i] > 0.0) {
                const double o = createdWeight * mask_[i];
                m.value += 0.5 * o * made * made;
                m.weight[i] += o;
                m.residual[i] += o * made;
            }
            if (m.weight[i] > 0.0) m.residual[i] /= m.weight[i];
        }

        // Attenuation is charged in proportion to the error it is buying down.
        // The error itself cannot see level, and a fixed price would be
        // negligible in a difficult room and overwhelming in an easy one.
        m.error = m.value;
        const double loss = std::max(0.0, -meanLevel(response));
        m.value *= 1.0 + pz_->levelWeight * loss;
        for (double& w : m.weight) w *= 1.0 + pz_->levelWeight * loss;

        const double ceilingScale = pz_->ceilingWeight / static_cast<double>(extended_.size());
        for (std::size_t i = 0; i < response.size(); ++i) {
            const double v = response[i] - ceiling_[i];
            if (v > 0.0) m.value += 0.5 * ceilingScale * v * v;
        }
        const double level = meanLevel(response), liftScale = kLiftWeight / static_cast<double>(n_);
        for (std::size_t i = 0; i < n_; ++i) {
            const double v = response[i] - level - pz_->maxLiftDb;
            if (v > 0.0 && inBand(i)) m.value += 0.5 * liftScale * v * v;
        }
        for (const Section& s : sections) m.value += 0.5 * pz_->effortWeight * effort(s);
        return m;
    }

    double meanLevel(const std::vector<double>& response) const {
        double sum = 0.0;
        for (std::size_t i = 0; i < n_; ++i) sum += mask_[i] * response[i];
        return sum / maskSum_;
    }

    // Squared distance from doing nothing, in roughly dB.
    static double effort(const Section& s) {
        if (s.type != FilterType::LinkwitzTransform) return s.x[2] * s.x[2];
        constexpr double kDbPerNeper = 8.685889638;
        const double f = 2.0 * kDbPerNeper * (s.x[0] - s.x[2]);
        const double q = kDbPerNeper * (s.x[1] - s.x[3]);
        return f * f + q * q;
    }

    // Levenberg-Marquardt over every coordinate of every section.  Returns true
    // when it stopped because there was nothing left to gain.
    bool refine(int maxSteps) {
        if (sections_.empty()) return true;
        std::vector<double> current = response(sections_);
        Model m = model(current, sections_);
        value_ = m.value;
        double damping = 1e-3;
        int stalled = 0;

        for (int step = 0; step < maxSteps; ++step) {
            ++steps_;
            std::size_t columns = 1;   // the level offset
            for (const Section& s : sections_) columns += static_cast<std::size_t>(s.params());

            // Only bins over the ceiling pull, so only they get a row.
            const std::size_t bins = extended_.size();
            std::vector<std::size_t> over;
            for (std::size_t i = 0; i < bins; ++i) {
                if (current[i] > ceiling_[i]) over.push_back(i);
            }
            // Likewise the lift limit.
            const double level = meanLevel(current);
            std::vector<std::size_t> lifted;
            for (std::size_t i = 0; i < n_; ++i) {
                if (inBand(i) && current[i] - level > pz_->maxLiftDb) lifted.push_back(i);
            }
            const std::size_t liftAt = n_ + over.size();
            const std::size_t levelAt = liftAt + lifted.size();
            const std::size_t rows = levelAt + 1 + 2 * sections_.size();
            DenseMatrix a(rows, columns);
            std::vector<double> b(rows, 0.0), w(rows, 0.0), lower(columns), upper(columns);

            std::vector<double> levelRow(columns, 0.0);
            std::size_t c = 0;
            for (std::size_t k = 0; k < sections_.size(); ++k) {
                const Section& s = sections_[k];
                const bool lt = s.type == FilterType::LinkwitzTransform;
                for (int j = 0; j < s.params(); ++j, ++c) {
                    const bool isGain = !lt && j == 2;
                    const double h = isGain ? 0.02 : 2e-3;
                    Section hi = s, lo = s;
                    hi.x[j] += h;
                    lo.x[j] -= h;
                    const std::vector<double> up = sectionDb(hi), down = sectionDb(lo);
                    for (std::size_t i = 0; i < n_; ++i) {
                        const double d = (up[i] - down[i]) / (2.0 * h);
                        a.at(i, c) = d;
                        levelRow[c] += mask_[i] * d / maskSum_;
                    }
                    for (std::size_t i = 0; i < over.size(); ++i) {
                        a.at(n_ + i, c) = (up[over[i]] - down[over[i]]) / (2.0 * h);
                    }
                    for (std::size_t i = 0; i < lifted.size(); ++i) {
                        a.at(liftAt + i, c) = a.at(lifted[i], c) - levelRow[c];
                    }
                    const double reach = isGain ? 3.0 : (j % 2 == 0 ? 0.12 : 0.35);
                    lower[c] = -reach;
                    upper[c] = reach;
                }
                // Effort rows.
                const std::size_t r = levelAt + 1 + 2 * k;
                const std::size_t first = c - static_cast<std::size_t>(s.params());
                w[r] = w[r + 1] = pz_->effortWeight;
                if (lt) {
                    constexpr double kDbPerNeper = 8.685889638;
                    a.at(r, first) = 2.0 * kDbPerNeper;
                    a.at(r, first + 2) = -2.0 * kDbPerNeper;
                    b[r] = -2.0 * kDbPerNeper * (s.x[0] - s.x[2]);
                    a.at(r + 1, first + 1) = kDbPerNeper;
                    a.at(r + 1, first + 3) = -kDbPerNeper;
                    b[r + 1] = -kDbPerNeper * (s.x[1] - s.x[3]);
                } else {
                    a.at(r, first + 2) = 1.0;
                    b[r] = -s.x[2];
                }
            }
            lower[c] = -std::numeric_limits<double>::infinity();
            upper[c] = std::numeric_limits<double>::infinity();
            for (std::size_t i = 0; i < n_; ++i) {
                a.at(i, c) = -1.0;
                b[i] = -m.residual[i];
                w[i] = m.weight[i];
            }
            const double ceilingScale = pz_->ceilingWeight / static_cast<double>(bins);
            for (std::size_t i = 0; i < over.size(); ++i) {
                b[n_ + i] = ceiling_[over[i]] - current[over[i]];
                w[n_ + i] = ceilingScale;
            }
            for (std::size_t i = 0; i < lifted.size(); ++i) {
                b[liftAt + i] = pz_->maxLiftDb - (current[lifted[i]] - level);
                w[liftAt + i] = kLiftWeight / static_cast<double>(n_);
            }
            for (std::size_t j = 0; j < columns; ++j) a.at(levelAt, j) = levelRow[j];
            const double loss = std::max(0.0, -level);
            b[levelAt] = loss;
            w[levelAt] = pz_->levelWeight * m.error / std::max(1.0, loss);

            bool accepted = false;
            for (int attempt = 0; attempt < 6 && !accepted; ++attempt) {
                const LeastSquaresResult solved = solveBounded(a, b, w, lower, upper, damping);
                if (solved.ok) {
                    std::vector<Section> trial = sections_;
                    std::size_t index = 0;
                    for (Section& s : trial) {
                        for (int j = 0; j < s.params(); ++j) s.x[j] += solved.x[index++];
                        project(s);
                    }
                    const std::vector<double> next = response(trial);
                    const Model candidate = model(next, trial);
                    if (candidate.value < value_) {
                        const double gain = value_ - candidate.value;
                        stalled = gain < 1e-4 * (value_ + 1e-6) ? stalled + 1 : 0;
                        sections_ = std::move(trial);
                        current = next;
                        m = candidate;
                        value_ = candidate.value;
                        damping = std::max(1e-7, damping * 0.3);
                        accepted = true;
                        break;
                    }
                }
                damping = std::min(1e3, damping * 6.0);
            }
            if (!accepted || stalled >= 3) return true;
        }
        return false;
    }

    // Place one section on the largest remaining feature.
    //
    // Every candidate is a bell of a few widths at each bin; the winner is the
    // one whose best gain removes most of the quadratic model's error.  That is
    // matching pursuit, and unlike picking the deepest or largest-area dip it
    // already accounts for what a section can and cannot do.
    bool addSection() {
        const std::vector<double> current = response(sections_);
        const Model m = model(current, sections_);

        double best = 0.0;
        Section winner;
        for (const Candidate& candidate : *candidates_) {
            consider(m, current, candidate, best, winner);
        }
        if (best <= 1e-9) return false;
        sections_.push_back(asPoleZero(winner));
        return true;
    }

    // Somewhere a new section could go, and its response at -3 dB.
    struct Candidate {
        Section section;
        double q = 0.0;
        std::vector<double> shape;
    };

    // The same few thousand are tried at every placement in every draft, so
    // their responses are worked out once and shared by all copies.
    void prepareCandidates() {
        auto list = std::make_shared<std::vector<Candidate>>();
        const auto add = [&](FilterType type, double f, double q) {
            Candidate c;
            c.section.type = type;
            c.section.x[0] = std::log(f);
            c.section.x[1] = std::log(q);
            c.section.x[2] = -3.0;
            c.q = q;
            c.shape = sectionDb(c.section);
            list->push_back(std::move(c));
        };
        const double transition = problem_->statistics.transitionHz;
        for (std::size_t i = 0; i < n_; i += 2) {
            const double f = problem_->grid.hz[i];
            if (f < lowHz_ || f > highHz_ || mask_[i] <= 0.01) continue;
            for (double q : {0.6, 1.2, 2.5, 5.0, 9.0}) {
                if (q <= cutQLimit(f, transition, *config_)) add(FilterType::Peaking, f, q);
            }
        }
        if (config_->allowShelves) {
            for (double f = std::max(lowHz_, 40.0); f < highHz_; f *= 1.6) {
                add(FilterType::LowShelf, f, 0.7);
                add(FilterType::HighShelf, f, 0.7);
            }
        }
        candidates_ = std::move(list);
    }

    void consider(const Model& m, const std::vector<double>& current, const Candidate& candidate,
                  double& best, Section& winner) const {
        const FilterType type = candidate.section.type;
        const double q = candidate.q;
        const std::vector<double>& shape = candidate.shape;

        // Best gain with the level free: project the constant out of both.
        double sw = 0.0, sx = 0.0, sr = 0.0, sxx = 0.0, sxr = 0.0;
        for (std::size_t i = 0; i < n_; ++i) {
            const double w = m.weight[i], x = shape[i] / -3.0, r = m.residual[i];
            sw += w; sx += w * x; sr += w * r; sxx += w * x * x; sxr += w * x * r;
        }
        if (sw <= 0.0) return;
        const double xx = sxx - sx * sx / sw, xr = sxr - sx * sr / sw;
        if (xx <= 1e-12) return;
        double gain = clampd(-xr / xx, config_->cutLimitDb, 6.0);

        // Room under the ceiling, for a candidate that wants to rise.
        if (gain > 0.0) {
            // The limits `project` would impose.  Scoring a boost it then flattens
            // makes the search place the same dead section until it runs out.
            if (type == FilterType::Peaking) {
                if (q > config_->maxBoostQ) return;
                if (freeZeros_) gain = std::min(gain, 40.0 * std::log10(config_->maxBoostQ / q));
            }
            if (!freeZeros_) gain = std::min(gain, std::max(0.0, config_->boostLimitDb));
            for (std::size_t i = 0; i < current.size(); ++i) {
                const double x = shape[i] / -3.0;
                if (x > 0.05) gain = std::min(gain, std::max(0.0, ceiling_[i] - current[i]) / x);
            }
            // And room under the lift limit, which rises as the average does.
            const double level = meanLevel(current), shapeLevel = meanLevel(shape) / -3.0;
            for (std::size_t i = 0; i < n_; ++i) {
                const double x = shape[i] / -3.0 - shapeLevel;
                if (x > 0.05 && inBand(i)) {
                    gain = std::min(gain, std::max(0.0, pz_->maxLiftDb - current[i] + level) / x);
                }
            }
        }
        const double reduction = -(xr * gain + 0.5 * xx * gain * gain);
        if (reduction <= best) return;
        best = reduction;
        winner = candidate.section;
        winner.x[2] = gain;
    }

    // Rewrite a bell or shelf as the identical pole-zero section, which frees
    // its zeros from its poles.  Exact, so it costs nothing at the start.
    Section asPoleZero(const Section& s) const {
        if (!freeZeros_) return s;
        const double lnA = s.x[2] / 40.0 * std::log(10.0);
        Section z;
        z.type = FilterType::LinkwitzTransform;
        if (s.type == FilterType::Peaking) {
            z.x[0] = z.x[2] = s.x[0];
            z.x[1] = s.x[1] - lnA;
            z.x[3] = s.x[1] + lnA;
        } else if (s.type == FilterType::LowShelf) {
            z.x[0] = s.x[0] + 0.5 * lnA;
            z.x[2] = s.x[0] - 0.5 * lnA;
            z.x[1] = z.x[3] = s.x[1];
        } else {
            // A high shelf less its broadband gain, which the trim supplies.
            z.x[0] = s.x[0] - 0.5 * lnA;
            z.x[2] = s.x[0] + 0.5 * lnA;
            z.x[1] = z.x[3] = s.x[1];
        }
        const double limit = std::log(poleZeroHighHz_);
        // A cutting high shelf would become a low-frequency boost here, and the
        // ceiling would have to spend trim on it, so it stays a shelf.
        const bool cutsTop = s.type == FilterType::HighShelf && s.x[2] < 0.0;
        if (cutsTop || std::max(z.x[0], z.x[2]) > limit - 0.1) {
            // Outside what the pole-zero type can reach.  Keep the bell or
            // shelf, within its own gain rule.
            Section kept = s;
            project(kept);
            return kept;
        }
        project(z);
        return z;
    }

    // Sections by what removing each would cost before any re-fit, least first.
    std::vector<std::pair<double, std::size_t>> leastUseful() const {
        std::vector<std::pair<double, std::size_t>> cost;
        for (std::size_t k = 0; k < sections_.size(); ++k) {
            std::vector<Section> without = sections_;
            without.erase(without.begin() + static_cast<std::ptrdiff_t>(k));
            cost.emplace_back(model(response(without), without).value, k);
        }
        std::sort(cost.begin(), cost.end());
        return cost;
    }

    bool exchange() {
        if (sections_.size() < 2) return false;
        const std::vector<Section> before = sections_;
        const double beforeValue = value_;
        const std::vector<std::pair<double, std::size_t>> cost = leastUseful();

        for (std::size_t t = 0; t < std::min<std::size_t>(3, cost.size()); ++t) {
            sections_ = before;
            sections_.erase(sections_.begin() + static_cast<std::ptrdiff_t>(cost[t].second));
            refine(pz_->stepsPerSection);
            if (addSection()) {
                refine(pz_->finalSteps / 2);
                if (value_ < beforeValue * (1.0 - 1e-3)) return true;
            }
        }
        sections_ = before;
        value_ = beforeValue;
        return false;
    }

    const FitProblem* problem_;
    const FitConfig* config_;
    const PoleZeroConfig* pz_;
    std::size_t n_;
    FrequencyGrid extended_;
    ResponseCache cache_;
    std::shared_ptr<const std::vector<Candidate>> candidates_;
    std::vector<double> ceiling_;
    std::vector<double> mask_;
    std::vector<double> average_, existing_;
    double overshootScale_ = 1.0, deltaScale_ = 1.0;
    double totalWeight_ = 0.0;
    double positionWeight_ = 0.0;
    double maskSum_ = 0.0;
    double lowHz_ = 20.0, highHz_ = 20000.0, poleZeroHighHz_ = 7000.0;
    std::vector<Section> sections_;
    double value_ = 0.0;
    int steps_ = 0;
    mutable int evaluations_ = 0;
    bool converged_ = false;
    bool freeZeros_ = false;
};

// Run `job(0..count)` on the configured number of threads.  Jobs must not depend
// on each other, so the result does not depend on the thread count.
template <typename Job>
void inParallel(std::size_t count, int requested, const Job& job) {
    std::atomic<std::size_t> next{0};
    const auto work = [&] {
        for (std::size_t i = next++; i < count; i = next++) job(i);
    };
    const std::size_t threads = std::min<std::size_t>(
        count, requested > 0 ? static_cast<std::size_t>(requested)
                             : std::max(1u, std::thread::hardware_concurrency()));
    std::vector<std::thread> pool;
    for (std::size_t t = 1; t < threads; ++t) pool.emplace_back(work);
    work();
    for (std::thread& t : pool) t.join();
}

void sortByObjective(std::vector<Designer>& drafts) {
    std::stable_sort(drafts.begin(), drafts.end(), [](const Designer& a, const Designer& b) {
        return a.objective() < b.objective();
    });
}

// Cross the best few drafts with each other until that stops helping.  Leaves
// them sorted, best first; nothing is ever replaced by something worse.
void crossbreed(std::vector<Designer>& drafts, const PoleZeroConfig& pz) {
    constexpr std::size_t kParents = 6;
    sortByObjective(drafts);
    const std::size_t keep = drafts.size();
    for (int round = 0; round < pz.crossRounds; ++round) {
        struct Cross { std::size_t low, high, count; };
        std::vector<Cross> crosses;
        const std::size_t parents = std::min(kParents, drafts.size());
        for (std::size_t a = 0; a < parents; ++a) {
            for (std::size_t b = 0; b < parents; ++b) {
                if (a == b) continue;
                for (std::size_t quarter = 1; quarter <= 3; ++quarter) {
                    const std::size_t count = drafts[a].size() * quarter / 4;
                    if (count > 0) crosses.push_back({a, b, count});
                }
            }
        }
        if (crosses.empty()) return;
        std::vector<Designer> children(crosses.size(), drafts.front());
        inParallel(crosses.size(), pz.threads, [&](std::size_t i) {
            children[i].combine(drafts[crosses[i].low], drafts[crosses[i].high], crosses[i].count);
        });
        const double before = drafts.front().objective(), worst = drafts.back().objective();
        // Near-identical answers would leave nothing to cross next round.
        for (Designer& child : children) {
            const bool known = std::any_of(drafts.begin(), drafts.end(), [&](const Designer& d) {
                return std::fabs(d.objective() - child.objective()) < 1e-3 * d.objective();
            });
            if (!known) drafts.push_back(std::move(child));
        }
        sortByObjective(drafts);
        if (drafts.size() > keep) drafts.erase(drafts.begin() + static_cast<std::ptrdiff_t>(keep), drafts.end());
        // A better parent further down the list can still pay off next round.
        const bool settled = drafts.front().objective() > before * (1.0 - 1e-3);
        if (settled && drafts.back().objective() > worst * (1.0 - 1e-3)) return;
    }
}

FrequencyGrid fullBandGrid(double sampleRateHz) {
    FrequencyGrid grid;
    for (double f = 4.0; f < 0.49 * sampleRateHz; f *= std::pow(2.0, 1.0 / 24.0)) {
        grid.hz.push_back(f);
    }
    return grid;
}

// Run order that keeps the running level lowest: always take next whichever
// section leaves the smallest peak so far.
FilterBank orderForHeadroom(FilterBank bank, double sampleRateHz, Platform platform) {
    const FrequencyGrid grid = fullBandGrid(sampleRateHz);
    std::vector<std::vector<double>> curves;
    for (const FilterParams& p : bank) {
        curves.push_back(bankMagnitudeDb({p}, grid, sampleRateHz, platform));
    }
    FilterBank ordered;
    std::vector<double> running(grid.size(), 0.0);
    while (!bank.empty()) {
        std::size_t pick = 0;
        double lowest = 1e300;
        for (std::size_t k = 0; k < bank.size(); ++k) {
            double peak = -1e300;
            for (std::size_t i = 0; i < running.size(); ++i) {
                peak = std::max(peak, running[i] + curves[k][i]);
            }
            if (peak < lowest) { lowest = peak; pick = k; }
        }
        for (std::size_t i = 0; i < running.size(); ++i) running[i] += curves[pick][i];
        ordered.push_back(bank[pick]);
        bank.erase(bank.begin() + static_cast<std::ptrdiff_t>(pick));
        curves.erase(curves.begin() + static_cast<std::ptrdiff_t>(pick));
    }
    return ordered;
}

}  // namespace

double maxInternalGainDb(const FilterBank& bank, double sampleRateHz, Platform platform) {
    const FrequencyGrid grid = fullBandGrid(sampleRateHz);
    std::vector<double> running(grid.size(), 0.0);
    double peak = 0.0;
    for (const FilterParams& p : bank) {
        const std::vector<double> one = bankMagnitudeDb({p}, grid, sampleRateHz, platform);
        for (std::size_t i = 0; i < running.size(); ++i) {
            running[i] += one[i];
            peak = std::max(peak, running[i]);
        }
    }
    return peak;
}

double longestDecayMs(const FilterBank& bank, double sampleRateHz, Platform platform) {
    double longest = 0.0;
    for (const RealizedSection& s : realizeBank(bank, sampleRateHz, platform)) {
        double a1 = s.a1, a2 = s.a2;
        if (s.kind == RealizedSection::Kind::Svf) {
            const double a0 = 1.0 + s.k * s.g + s.g * s.g;
            a1 = 2.0 * (s.g * s.g - 1.0) / a0;
            a2 = (1.0 - s.k * s.g + s.g * s.g) / a0;
        } else if (s.kind != RealizedSection::Kind::Biquad) {
            continue;
        }
        const double disc = a1 * a1 - 4.0 * a2;
        const double radius = disc < 0.0 ? std::sqrt(std::max(0.0, a2))
                                         : 0.5 * (std::fabs(a1) + std::sqrt(disc));
        if (radius <= 0.0 || radius >= 1.0) continue;
        longest = std::max(longest,
                           std::log(1e-3) / std::log(radius) / sampleRateHz * 1000.0);
    }
    return longest;
}

FitResult designPoleZero(const FitProblem& problem, const FitConfig& config,
                         const PoleZeroConfig& poleZeroConfig) {
    FitResult result;
    const std::string problemError = problem.validate();
    if (!problemError.empty()) { result.message = problemError; return result; }
    const std::string configError = config.validate();
    if (!configError.empty()) { result.message = configError; return result; }
    if (poleZeroConfig.sections < 1) {
        result.message = "at least one section is required";
        return result;
    }

    if (!(poleZeroConfig.maxLiftDb > 0.0) || !(poleZeroConfig.smoothingFraction >= 0.0)) {
        result.message = "lift limit must be positive and smoothing not negative";
        return result;
    }

    FitProblem smoothed = problem;
    if (poleZeroConfig.smoothingFraction > 0.0) {
        for (PositionMeasurement& p : smoothed.positions) {
            p.magnitudesDb = smoothFractionalOctave(problem.grid, p.magnitudesDb,
                                                    poleZeroConfig.smoothingFraction);
        }
    }

    const Designer blank(smoothed, config, poleZeroConfig);
    if (!blank.usable()) { result.message = "no correctable band"; return result; }
    // All starts together, to keep every core busy.
    std::vector<Start> starts;
    for (const Start& start : kStarts) {
        if (start.viaBells || poleZeroConfig.allowPoleZero) starts.push_back(start);
    }
    std::vector<Designer> fitted(starts.size(), blank);
    inParallel(starts.size(), poleZeroConfig.threads,
               [&](std::size_t i) { fitted[i].run(starts[i]); });
    std::vector<Designer> drafts, direct;
    for (std::size_t i = 0; i < starts.size(); ++i) {
        (starts[i].viaBells ? drafts : direct).push_back(std::move(fitted[i]));
    }

    // Bells and shelves first.  Freeing their zeros gives half the pole-zero
    // drafts, and the best of them stays in the running as it is, which is why
    // the design can never lose to a peaking bank.
    crossbreed(drafts, poleZeroConfig);
    if (poleZeroConfig.allowPoleZero) {
        const Designer bells = drafts.front();
        inParallel(drafts.size(), poleZeroConfig.threads,
                   [&](std::size_t i) { drafts[i].freeZeros(); });
        for (Designer& d : direct) drafts.push_back(std::move(d));
        crossbreed(drafts, poleZeroConfig);
        if (bells.objective() < drafts.front().objective()) drafts.insert(drafts.begin(), bells);
    }
    const Designer& designer = drafts.front();

    result.filters =
        orderForHeadroom(designer.bank(), problem.sampleRateHz, problem.platform);
    result.trimDb = designer.trimFor(result.filters);
    result.correctionDb =
        bankMagnitudeDb(result.filters, problem.grid, problem.sampleRateHz, problem.platform);
    for (double& v : result.correctionDb) v += result.trimDb;

    result.objective = designer.objective();
    for (const Designer& draft : drafts) {
        result.iterations += draft.steps();
        result.evaluations += draft.evaluations();
    }
    result.converged = designer.converged();
    result.message = result.converged ? "converged" : "step limit reached";

    // `evaluateBank` reads gainDb as dB, which it is not for a pole-zero band,
    // so the band counts are redone here.
    result.metrics = evaluateCorrection(problem, result.correctionDb);
    for (const FilterParams& p : result.filters) {
        ++result.metrics.activeFilterCount;
        if (p.type == FilterType::LowShelf || p.type == FilterType::HighShelf) {
            ++result.metrics.shelfFilterCount;
        }
        if (p.type == FilterType::Peaking && p.gainDb > 0.05) {
            result.metrics.maxBoostFilterQ =
                std::max(result.metrics.maxBoostFilterQ, static_cast<double>(p.q));
        }
    }

    for (const PositionMeasurement& position : problem.positions) {
        std::vector<double> predicted(problem.grid.size(), 0.0);
        for (std::size_t i = 0; i < predicted.size() && i < position.magnitudesDb.size(); ++i) {
            predicted[i] = position.magnitudesDb[i] + result.correctionDb[i];
        }
        result.predictedDb.push_back(std::move(predicted));
    }
    return result;
}

}  // namespace dspi_rc

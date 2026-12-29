// Pole-zero correction design.
//
// Every section is a full second-order pole-zero biquad: a zero pair (f0, Q0)
// and a pole pair (fp, Qp), all four free.  A peaking filter is the special
// case f0 == fp, so a bank of K of these contains every K-band peaking design
// and a great deal more: skewed resonances, shelves, and the shared slopes
// between neighbouring modes that a symmetric bell needs two bands for.
//
// It replaces `parallel.hpp` as the pole-zero designer worth using, and differs
// from it in three ways that matter:
//
//   * **It runs on shipping firmware.**  The Linkwitz Transform band type
//     already carries f0, Q0, fp and Qp over the wire, and is nothing more than
//     this biquad.  Above the 0.15 Fs corner limit of that type the design
//     falls back to ordinary peaking bands and a high shelf.
//   * **It is fitted in dB, to magnitude only.**  The parallel bank solves for a
//     complex minimum-phase target, spending freedom on phase nobody scores.
//   * **The boost rules are inside the fit**, on a grid that runs past both ends
//     of the audible band.  The parallel bank meets them afterwards by
//     attenuating the whole channel, by up to 59 dB on the acceptance corpus.
//
// A bank factors the same transfer function a K-section parallel form would
// have, so nothing here is lost if the firmware ever gains one.
#pragma once

#include <vector>

#include "dspi_rc/optimizer.hpp"
#include "dspi_rc/types.hpp"

namespace dspi_rc {

struct PoleZeroConfig {
    int sections = 10;

    // Off restricts every section to a peaking band or shelf, fitted by the
    // same solver.  Exists to separate what the structure is worth from what
    // the solver is worth; not a mode anyone should ship.
    bool allowPoleZero = true;

    // Refinement steps after each section is added, and at the end.
    int stepsPerSection = 12;
    int finalSteps = 80;
    // Rounds of taking out the least useful section and re-placing it where the
    // remaining error is largest.  Kept only when it lowers the objective.
    int exchangeRounds = 6;

    // Rounds of combining the low end of one draft with the top of another.
    // Stops early once a round finds nothing better.
    int crossRounds = 12;

    // Several starting layouts are fitted and the best kept.  They run on this
    // many threads, 0 for as many as the machine has; the answer is the same.
    int threads = 0;

    // Furthest a pole pair may sit from its zero pair.  Bounds the DC gain of
    // any one section to 12 dB per octave of separation, and so the level
    // inside the cascade.
    double maxPairSplitOctaves = 1.0;

    // Most any frequency between the curtains may be raised above the average
    // level of the correction, in dB.  `FitConfig::boostLimitDb` binds bells
    // only, and the ceiling is absolute, so neither stops a design that turns the
    // channel down and then lifts one deep dip most of the way back.  Infinity
    // turns it off.
    double maxLiftDb = 12.0;

    // Measurements are smoothed to 1/N octave before fitting, so bands are not
    // spent on detail that changes with the microphone.  Metrics are still taken
    // against the unsmoothed curves.  0 turns it off.
    double smoothingFraction = 12.0;

    // Weight on correction above the boost ceiling, relative to response error.
    double ceilingWeight = 4.0;
    // What a decibel of average in-band attenuation costs, as a fraction of the
    // squared error.  Without it the fit wins by turning the channel down.
    double levelWeight = 0.01;
    // Extra penalty on a peak the correction itself makes in the average over
    // positions, in the units of `FitConfig::overshootWeight`.  Lifting two dips
    // lifts whatever stood level between them, and a peak is far easier to hear
    // than the dips were.
    double createdPeakWeight = 10.0;
    // Weak preference for sections that do little.
    double effortWeight = 2e-5;
};

// Fit a pole-zero correction.  Same problem, limits and scoring as
// `fitCorrection`, and the same result type: the bank is ordinary filter
// recipes and can be written to a device as is.
FitResult designPoleZero(const FitProblem& problem,
                         const FitConfig& config = {},
                         const PoleZeroConfig& poleZeroConfig = {});

// Highest level reached between sections when the bank runs in order, in dB
// relative to its input.  The final response being under the ceiling does not
// bound this, and RP2040 has finite headroom.
double maxInternalGainDb(const FilterBank& bank, double sampleRateHz, Platform platform);

// Time for the slowest pole in the bank to decay by 60 dB, in milliseconds.
double longestDecayMs(const FilterBank& bank, double sampleRateHz, Platform platform);

}  // namespace dspi_rc

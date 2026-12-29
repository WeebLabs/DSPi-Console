// The acceptance corpus, shared by the CLI and the pole-zero comparison.
#pragma once

#include <algorithm>
#include <cmath>
#include <string>
#include <vector>

#include "dspi_rc/types.hpp"

namespace corpus {

struct Scenario {
    std::string name;
    std::vector<std::vector<double>> positions;
};

inline void addBump(const std::vector<double>& hz, std::vector<double>& curve,
             double centreHz, double widthOctaves, double gainDb) {
    for (size_t i = 0; i < curve.size(); ++i) {
        const double octaves = std::log2(hz[i] / centreHz);
        curve[i] += gainDb * std::exp(-0.5 * (octaves / widthOctaves) * (octaves / widthOctaves));
    }
}

inline void addRolloff(const std::vector<double>& hz, std::vector<double>& curve,
                double cornerHz, double order, bool low) {
    for (size_t i = 0; i < curve.size(); ++i) {
        const double ratio = low ? (cornerHz / hz[i]) : (hz[i] / cornerHz);
        if (ratio > 1.0) curve[i] -= 6.0 * order * std::log2(ratio);
    }
}

inline void addReflection(const std::vector<double>& hz, std::vector<double>& curve,
                   double delayMs, double amplitude) {
    for (size_t i = 0; i < curve.size(); ++i) {
        const double phase = -2.0 * dspi_rc::kPi * hz[i] * delayMs / 1000.0;
        const double real = 1.0 + amplitude * std::cos(phase);
        const double imag = amplitude * std::sin(phase);
        const double magnitude = std::sqrt(real * real + imag * imag);
        curve[i] += 20.0 * std::log10(std::max(1e-6, magnitude / (1.0 + amplitude)));
    }
}

inline std::vector<Scenario> build(const std::vector<double>& hz) {
    const size_t n = hz.size();
    std::vector<Scenario> corpus;

    {
        Scenario scenario{"shared_room_modes", {}};
        for (int i = 0; i < 5; ++i) {
            std::vector<double> curve(n, 75.0);
            addBump(hz, curve, 48.0, 0.22, 8.0);
            addBump(hz, curve, 118.0, 0.28, 5.0);
            addBump(hz, curve, 620.0, 0.5, 2.5);
            scenario.positions.push_back(curve);
        }
        corpus.push_back(scenario);
    }
    {
        Scenario scenario{"single_seat_local_null", {}};
        for (int i = 0; i < 5; ++i) {
            std::vector<double> curve(n, 75.0);
            addBump(hz, curve, 46.0, 0.25, 5.0);
            addBump(hz, curve, 155.0, 0.3, 3.0);
            if (i == 4) addBump(hz, curve, 73.0, 0.05, -30.0);
            scenario.positions.push_back(curve);
        }
        corpus.push_back(scenario);
    }
    {
        Scenario scenario{"moving_spatial_nulls", {}};
        const double centres[] = {76.0, 88.0, 101.0, 118.0, 136.0};
        for (double centre : centres) {
            std::vector<double> curve(n, 75.0);
            addBump(hz, curve, 58.0, 0.22, 6.0);
            addBump(hz, curve, centre, 0.05, -18.0);
            scenario.positions.push_back(curve);
        }
        corpus.push_back(scenario);
    }
    {
        Scenario scenario{"single_position_rolloff", {}};
        std::vector<double> curve(n, 75.0);
        addRolloff(hz, curve, 62.0, 4.0, true);
        addRolloff(hz, curve, 17000.0, 3.0, false);
        addBump(hz, curve, 140.0, 0.3, 4.0);
        scenario.positions.push_back(curve);
        corpus.push_back(scenario);
    }
    {
        Scenario scenario{"nine_position_cancellation", {}};
        for (int p = 0; p < 9; ++p) {
            std::vector<double> curve(n, 75.0);
            addBump(hz, curve, 55.0, 0.25, 6.0);
            addReflection(hz, curve, 4.0 + 0.9 * p, 0.75);
            scenario.positions.push_back(curve);
        }
        corpus.push_back(scenario);
    }
    {
        Scenario scenario{"twentyone_position_diffuse", {}};
        for (int p = 0; p < 21; ++p) {
            std::vector<double> curve(n, 75.0);
            for (size_t i = 0; i < n; ++i) curve[i] -= 1.2 * std::log2(hz[i] / 1000.0);
            addRolloff(hz, curve, 45.0, 4.0, true);
            addBump(hz, curve, 52.0, 0.2, 7.0);
            addReflection(hz, curve, 3.0 + 0.55 * p, 0.6);
            scenario.positions.push_back(curve);
        }
        corpus.push_back(scenario);
    }
    return corpus;
}

}  // namespace corpus

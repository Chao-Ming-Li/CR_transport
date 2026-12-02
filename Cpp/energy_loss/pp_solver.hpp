#pragma once

#include "field.hpp"
#include <filesystem>
#include <vector>

namespace cr_pp {

class Solver {
public:
    Solver(const RgGrid &rigidity, const Field2D &gas, double dt); // Continuous loss
    Solver(const RgGrid &rigidity, const Field2D &gas, double dt,
           const std::filesystem::path &table);
    // One backward-Euler step of length dt for the proton density.
    void advance(Field3D &density) const;
    // Maximum collision optical depth (discrete) or unreconstructed drift number (continuous).
    double max_loss() const;

    // Plain copies of everything advance() uses, for other backends (CUDA).
    // gas is [i*nz + j]. Incoming transfers into bin j are entries
    // offsets[j] .. offsets[j+1]-1, in the order advance() adds them.
    // Discrete: per row, j from top down: q_j += gas*coefficient*q_parent, then
    //   q_j /= 1 + gas*removal[j]. Continuous (log_width nonempty): see
    //   advance_continuous(); bin j has at most one incoming entry, from j+1.
    struct Tables {
        bool continuous;
        int nR, nz, n;
        std::vector<double> gas, log_width, removal, loss;
        std::vector<int> offsets, parent;
        std::vector<double> coefficient;
    };
    Tables tables() const;

private:
    struct Transfer {
        int parent;
        double coefficient;
    };
    void advance_continuous(Field3D &density) const;

    const Field2D &gas_;
    std::vector<double> log_width_; // Nonempty for continuous losses.
    std::vector<double> removal_;
    std::vector<double> loss_; // Total inelastic rate * dt per unit gas density.
    std::vector<std::vector<Transfer>> incoming_;
};

}

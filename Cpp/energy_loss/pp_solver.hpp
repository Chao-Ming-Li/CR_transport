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

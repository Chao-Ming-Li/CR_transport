#include "cross_section.hpp"
#include "initialization.hpp"
#include <algorithm>
#include <cmath>
#include <numbers>

void initialize_CR_source(Field3D &q, const SpatialGrid &grid, const RgGrid &Rg, double source_R, double source_z, double source_width, double source_index, bool thin_disk) {
    for (int k = 0; k < q.nrigidity(); ++k) {
        // Evaluate the example power-law source spectrum dn/dRg ~ Rg^-source_index at bin centers.
        const double dN_dRg = std::pow(Rg.center(k), -source_index);
        for (int i = 0; i < grid.nR(); ++i) {
            const double R1 = grid.radial_centroid(i) - source_R;
            for (int j = 0; j < grid.nz(); ++j) {
                const double Z1 = grid.z().center(j) - source_z;
                if (thin_disk) {
                    // Average the top-hat source over the intersected annular cell.
                    const double inner = grid.R().face(i);
                    const double outer = grid.R().face(i + 1);
                    const double edge = std::clamp(source_R, inner, outer);
                    const double height = std::clamp(source_z - grid.z().face(j), 0.0, grid.z().width(j));
                    q(k, i, j) = ((edge - inner) / (outer - inner)) * ((edge + inner) / (outer + inner)) *
                                 (height / grid.z().width(j)) * dN_dRg;
                    continue;
                }
                q(k, i, j) = std::exp(-R1 * R1 / (source_width * source_width) - Z1 * Z1 / (source_width * source_width)) * dN_dRg;
            }
        }
    }
}

void initialize_wind_velocity(Field2D &vR, Field2D &vZ, const SpatialGrid &grid,
                              double wind_km_per_s, const std::string &profile,
                              double reference_kpc, double half_angle_deg) {
    const double speed = wind_km_per_s * physical_constants::km_s_to_kpc_yr;
    const bool constant_z = profile == "z_constant";
    const bool radial = profile == "radial_constant" || profile == "radial_linear";
    const bool linear = profile == "radial_linear";
    const double half_angle = half_angle_deg * std::numbers::pi / 180.0;
    const double core_angle = 0.8 * half_angle;
    const auto radial_factor = [&](double R, double z) {
        const double angle = std::atan2(R, z);
        if (half_angle_deg < 90.0 && angle >= half_angle) return 0.0;
        const double window = half_angle_deg == 90.0 || angle <= core_angle ? 1.0 :
            0.5 * (1.0 + std::cos(std::numbers::pi * (angle - core_angle) / (half_angle - core_angle)));
        return speed * window / (linear ? reference_kpc : std::hypot(R, z));
    };

    for (int i = 0; i < vR.nR(); ++i) {
        const double R = grid.R().face(i);
        for (int j = 0; j < vR.nz(); ++j)
            vR(i, j) = radial && i != 0 ? R * radial_factor(R, grid.z().center(j)) : 0.0;
    }
    for (int j = 0; j < vZ.nz(); ++j) {
        const double z = grid.z().face(j);
        for (int i = 0; i < vZ.nR(); ++i) {
            if (j == 0)
                vZ(i, j) = 0.0;
            else if (radial)
                vZ(i, j) = z * radial_factor(grid.radial_centroid(i), z);
            else
                vZ(i, j) = constant_z ? speed : z * (speed / reference_kpc);
        }
    }
}

void initialize_gas(Field2D &ndis_H, const double nH, const SpatialGrid &grid) {
    // Uniform cell-centered gas density, independent of position.
    for (int i = 0; i < grid.nR(); ++i) {
        for (int j = 0; j < grid.nz(); ++j) {
            ndis_H(i, j) = nH;
        }
    }
}

namespace cr_diffusion {

    DiffusionModel::DiffusionModel(double D0, double delta, double vA) : D0_(D0), delta_(delta) {
        const double speed = vA * physical_constants::km_s_to_kpc_yr;
        reacceleration_ = 4.0 * speed * speed / (3.0 * delta * (4.0 - delta * delta) * (4.0 - delta));
    }

    double DiffusionModel::spatial_coefficient(double Rg) const {
        return D0_ * std::pow(Rg, delta_);
    }

    double DiffusionModel::rigidity_coefficient(double Rg) const {
        return reacceleration_ * Rg * Rg / spatial_coefficient(Rg);
    }

    std::vector<double> DiffusionModel::rigidity_face_coefficients(const RgGrid &Rg) const {
        std::vector<double> coefficients(Rg.size() + 1);
        for (int k = 0; k <= Rg.size(); ++k) {
            coefficients[k] = rigidity_coefficient(Rg.face(k));
        }
        return coefficients;
    }

} // namespace cr_diffusion

#include "cross_section.hpp"
#include "initialization.hpp"
#include <algorithm>
#include <cmath>
#include <numbers>

namespace {
double annulus_fraction(double inner, double outer, double lower, double upper) {
    const double start = std::clamp(lower, inner, outer);
    const double end = std::clamp(upper, inner, outer);
    return (end - start) / (outer - inner) * (end + start) / (outer + inner);
}

double gaussian_vertical(double z, double half_height) {
    if (half_height == 0.0) return z == 0.0 ? 1.0 : 0.0;
    const double scaled = z / half_height;
    return std::exp(-std::numbers::ln2 * scaled * scaled);
}
}

void initialize_CR_source(Field3D &q, const SpatialGrid &grid, const RgGrid &Rg,
                          double source_R, double source_z, double source_width,
                          double source_index, const std::string &profile, double source_cutoff_GV) {
    Field2D spatial(grid);
    constexpr double solar_radius = 8.5;
    constexpr double disk_cutoff = 15.0;
    constexpr double scale_height = 0.2;
    constexpr double z_cut = 2.0; // kpc, for the SNR and pulsar profiles
    const bool snr = profile == "snr";
    for (int i = 0; i < grid.nR(); ++i) {
        const double R = grid.radial_centroid(i);
        const double inner = grid.R().face(i);
        const double outer = grid.R().face(i + 1);
        const double radial_overlap = annulus_fraction(inner, outer, 0.0, disk_cutoff);
        const double clipped_outer = std::min(outer, disk_cutoff);
        const double radius = radial_overlap > 0.0 && clipped_outer < outer
            ? (2.0 / 3.0) * (inner * inner + inner * clipped_outer + clipped_outer * clipped_outer) /
                (inner + clipped_outer)
            : R;
        // DRAGON2 CaseBhattacharya (SNR) and Lorimer (pulsar) profiles.
        const double radial_source = radial_overlap * std::pow(radius / solar_radius, snr ? 1.69 : 1.9) *
            std::exp(-(snr ? 3.33 : 5.0) * (radius - solar_radius) / solar_radius);
        for (int j = 0; j < grid.nz(); ++j) {
            const double lower = grid.z().face(j);
            const double width = grid.z().width(j);
            if (profile == "thin_disk") {
                spatial(i, j) = annulus_fraction(inner, outer, 0.0, source_R) *
                    std::clamp(source_z - lower, 0.0, width) / width;
            } else if (profile == "gaussian") {
                const double dR = R - source_R;
                const double dz = grid.z().center(j) - source_z;
                spatial(i, j) = std::exp(-dR * dR / (source_width * source_width) -
                    dz * dz / (source_width * source_width));
            } else {
                // Integrate only the portion below the cutoff and average over the full cell.
                const double active_width = std::clamp(z_cut - lower, 0.0, width);
                spatial(i, j) = radial_source * std::exp(-lower / scale_height) *
                    (-std::expm1(-active_width / scale_height)) * scale_height / width;
            }
        }
    }

    for (int k = 0; k < q.nrigidity(); ++k) {
        const double rigidity = Rg.center(k);
        double spectrum = std::pow(rigidity, -source_index);
        if (source_cutoff_GV > 0.0)
            spectrum *= std::exp(-rigidity / source_cutoff_GV);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                q(k, i, j) = spatial(i, j) * spectrum;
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

void initialize_gas(Field2D &ndis_H, const double nH, const SpatialGrid &grid,
                    const std::string &profile, bool cgm, bool local_bubble) {
    const bool uniform = profile == "uniform";
    const bool bronfferr = profile == "Bronfferr";
    const bool ns = profile == "Nakanishi";
    for (int i = 0; i < grid.nR(); ++i) {
        const double R = grid.radial_centroid(i);
        const double bubble_radial = local_bubble
            ? annulus_fraction(grid.R().face(i), grid.R().face(i + 1), 7.8, 8.2)
            : 0.0;
        for (int j = 0; j < grid.nz(); ++j) {
            const double z = grid.z().center(j);
            double density = nH;
            if (bronfferr || ns) {
                const double xco = 0.9 * std::exp(R / 7.1) + 0.5 * std::exp(-R / 3.0);
                double h2_midplane, hi_midplane, h2_height, hi_height;
                if (bronfferr) {
                    h2_midplane = 150.0 * std::exp(-std::pow((R - 0.05) / 0.2, 2)) +
                        0.49 * std::exp(-std::pow((R - 5.3) / 2.2, 2)) +
                        0.24 * std::exp(-std::pow((R - 8.1) / 1.5, 2));
                    h2_height = R > 2.5 ? 0.059 : 0.015;
                    hi_height = R < 2.5 ? 0.045 : 0.115 * std::exp(std::max(0.0, R - 8.5) / 6.7);
                    hi_midplane = R < 3.0
                        ? 0.57 * std::exp((R - 3.0) / 0.4) + 8.0 * std::exp(-std::pow(R / 0.2, 2))
                        : 0.57 * std::exp(-std::max(0.0, R - 13.0) / 4.0);
                } else {
                    h2_midplane = 0.94 * (11.2 * std::exp(-R * R / 0.874) +
                        0.83 * std::exp(-std::pow((R - 4.0) / 3.2, 2)));
                    h2_height = 0.00106 * (10.8 * std::exp(0.28 * R) + 42.78);
                    hi_midplane = 0.94 * (0.6 * std::exp(-R / 2.4) +
                        0.24 * std::exp(-std::pow((R - 9.5) / 4.8, 2)));
                    hi_height = 0.00106 * (116.3 + 19.3 * R + 4.1 * R * R - 0.05 * R * R * R);
                }
                // Preserve CN_ADI's squared height convention. At zero height the
                // profile has its limiting value for z > 0.
                density = 2.0 * (h2_midplane / xco) * gaussian_vertical(z, h2_height) +
                    hi_midplane * gaussian_vertical(z, hi_height);
            } else if (!uniform) {
                constexpr double normalization = 40.46285;
                const double h2_scale = std::cosh(z / 0.090);
                const double hi_scale = std::cosh(z / 0.170);
                const double h2 = normalization * 2200.0 / (4.0 * 45.0) *
                    std::exp(-12.0 / R - R / 1.5) / (h2_scale * h2_scale);
                const double hi = normalization * 53.0 / (4.0 * 85.0) *
                    std::exp(-4.0 / R - R / 7.0) / (hi_scale * hi_scale);
                density = 2.0 * h2 + hi;
            }
            if (cgm) {
                const double x = std::hypot(R, z) / 20.0;
                const double log_ratio = x == 0.0 ? 1.0 : std::log1p(x) / x;
                density += 0.00015 * std::max(0.0, 3.7 * log_ratio - 0.0277);
            }
            const double width = grid.z().width(j);
            const double bubble_fraction = bubble_radial *
                std::clamp(0.2 - grid.z().face(j), 0.0, width) / width;
            ndis_H(i, j) = std::lerp(density, 0.05, bubble_fraction);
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

#include "cross_section.hpp"
#include "initialization.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>
#include <vector>

namespace {
double annulus_fraction(double inner, double outer, double lower, double upper) {
    const double start = std::clamp(lower, inner, outer);
    const double end = std::clamp(upper, inner, outer);
    return (end - start) / (outer - inner) * (end + start) / (outer + inner);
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
    const bool linear = profile == "radial_linear";
    const bool saturating = profile == "radial_saturating";
    const bool radial = profile == "radial_constant" || linear || saturating;
    const double half_angle = half_angle_deg * std::numbers::pi / 180.0;
    const double core_angle = 0.8 * half_angle;
    const auto radial_factor = [&](double R, double z) {
        const double angle = std::atan2(R, z);
        if (half_angle_deg < 90.0 && angle >= half_angle) return 0.0;
        const double window = half_angle_deg == 90.0 || angle <= core_angle ? 1.0 :
            0.5 * (1.0 + std::cos(std::numbers::pi * (angle - core_angle) / (half_angle - core_angle)));
        const double radius = std::hypot(R, z);
        const double scale = saturating ? std::hypot(radius, reference_kpc) : radius;
        return speed * window / (linear ? reference_kpc : scale);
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

namespace {
// One vertical term amplitude * shape(z / height) of the disk gas at a fixed radius.
struct VerticalTerm {
    double amplitude = 0.0;
    double height = 1.0;
    bool sech2 = false; // false: exp(-ln2 (z/height)^2), height is the half width at half maximum.
};

// Disk gas at a fixed radius, integrated over z in closed form.
struct DiskColumn {
    double uniform = 0.0;
    std::array<VerticalTerm, 2> terms{};

    // Integral of the density over [a, b] with 0 <= a <= b, in cm^-3 kpc.
    // erfc and sinh/cosh keep full relative precision far above the disk.
    double operator()(double a, double b) const {
        double column = uniform * (b - a);
        for (const VerticalTerm &term : terms) {
            if (term.amplitude == 0.0 || b <= a) continue;
            if (term.sech2) {
                column += term.amplitude * term.height * std::sinh((b - a) / term.height) /
                    (std::cosh(a / term.height) * std::cosh(b / term.height));
            } else {
                const double scale = std::sqrt(std::numbers::ln2) / term.height;
                column += term.amplitude * 0.5 * std::sqrt(std::numbers::pi) / scale *
                    (std::erfc(scale * a) - std::erfc(scale * b));
            }
        }
        return column;
    }
};

DiskColumn disk_column(const std::string &profile, double nH, double R) {
    DiskColumn disk;
    if (profile == "uniform") {
        disk.uniform = nH;
    } else if (profile == "Bronfferr" || profile == "Nakanishi") {
        const double xco = 0.9 * std::exp(R / 7.1) + 0.5 * std::exp(-R / 3.0);
        double h2_midplane, hi_midplane, h2_height, hi_height;
        if (profile == "Bronfferr") {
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
        // CN_ADI convention: exp(-ln2 (z/h)^2), h is the half width at half maximum.
        disk.terms = {VerticalTerm{2.0 * h2_midplane / xco, h2_height, false},
                      VerticalTerm{hi_midplane, hi_height, false}};
    } else { // McMillan
        constexpr double normalization = 40.46285;
        disk.terms = {VerticalTerm{2.0 * normalization * 2200.0 / (4.0 * 45.0) * std::exp(-12.0 / R - R / 1.5), 0.090, true},
                      VerticalTerm{normalization * 53.0 / (4.0 * 85.0) * std::exp(-4.0 / R - R / 7.0), 0.170, true}};
    }
    return disk;
}

double cgm_density(double R, double z) {
    const double x = std::hypot(R, z) / 20.0;
    const double log_ratio = x == 0.0 ? 1.0 : std::log1p(x) / x;
    return 0.00015 * std::max(0.0, 3.7 * log_ratio - 0.0277);
}

// Four-point Gauss-Legendre nodes and weights on [-1, 1].
constexpr std::array<double, 4> gl_nodes{-0.8611363115940526, -0.3399810435848563,
                                         0.3399810435848563, 0.8611363115940526};
constexpr std::array<double, 4> gl_weights{0.3478548451374538, 0.6521451548625461,
                                           0.6521451548625461, 0.3478548451374538};
}

void initialize_gas(Field2D &ndis_H, const double nH, const SpatialGrid &grid,
                    const std::string &profile, bool cgm, bool local_bubble) {
    // Every cell holds the volume average of the profile, so the total gas is
    // independent of the grid and thin layers (the 15 pc CMZ) are not lost.
    if (profile == "uniform" && !cgm && !local_bubble) {
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                ndis_H(i, j) = nH;
        return;
    }
    // z: closed form for the disk, Gauss-Legendre per cell for the smooth CGM.
    // R: composite Gauss-Legendre, split at profile kinks and bubble edges, with
    // sub-intervals much shorter than the radial scales (0.2 kpc in the CMZ).
    constexpr double bubble_inner = 7.8, bubble_outer = 8.2, bubble_top = 0.2, bubble_density = 0.05;
    // Bronfferr: height jumps at 2.5 kpc, kinks at 3, 8.5 and 13 kpc.
    const std::array<double, 6> breaks{2.5, 3.0, bubble_inner, bubble_outer, 8.5, 13.0};
    const auto max_step = [](double R) { return std::min(0.01 + 0.02 * R, 0.5); };
    std::vector<double> integral(grid.nz());
    for (int i = 0; i < grid.nR(); ++i) {
        const double inner = grid.R().face(i);
        const double outer = grid.R().face(i + 1);
        std::fill(integral.begin(), integral.end(), 0.0);
        std::vector<double> edges{inner};
        for (double b : breaks)
            if (b > inner && b < outer) edges.push_back(b);
        edges.push_back(outer);
        for (std::size_t e = 0; e + 1 < edges.size(); ++e) {
            for (double start = edges[e]; start < edges[e + 1];) {
                const double end = std::min(edges[e + 1], start + max_step(start));
                for (int n = 0; n < 4; ++n) {
                    const double R = 0.5 * (start + end) + 0.5 * (end - start) * gl_nodes[n];
                    const double weight = 0.5 * (end - start) * gl_weights[n] * R;
                    const DiskColumn disk = disk_column(profile, nH, R);
                    const bool bubble = local_bubble && R > bubble_inner && R < bubble_outer;
                    for (int j = 0; j < grid.nz(); ++j) {
                        const double lower = grid.z().face(j);
                        const double upper = grid.z().face(j + 1);
                        // Inside the bubble the gas below bubble_top is replaced by bubble_density.
                        const double split = bubble ? std::clamp(bubble_top, lower, upper) : lower;
                        double column = bubble_density * (split - lower) + disk(split, upper);
                        if (cgm && upper > split) {
                            for (int m = 0; m < 4; ++m) {
                                const double z = 0.5 * (split + upper) + 0.5 * (upper - split) * gl_nodes[m];
                                column += 0.5 * (upper - split) * gl_weights[m] * cgm_density(R, z);
                            }
                        }
                        integral[j] += weight * column;
                    }
                }
                start = end;
            }
        }
        const double radial_area = 0.5 * (outer - inner) * (outer + inner); // ∫ R dR
        for (int j = 0; j < grid.nz(); ++j)
            ndis_H(i, j) = integral[j] / (radial_area * grid.z().width(j));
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

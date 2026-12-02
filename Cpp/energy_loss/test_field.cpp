#include "cross_section.hpp"
#include "field.hpp"
#include "initialization.hpp"
#include <algorithm>
#include <cmath>
#include <iostream>
#include <numbers>
#include <stdexcept>
#include <utility>

namespace {
    void check(bool condition) {
        if (!condition)
            throw std::runtime_error("Grid/field check failed");
    }

    bool close(double a, double b) {
        return std::abs(a - b) <= 1e-12 * std::max({1.0, std::abs(a), std::abs(b)});
    }
}

int main() {
    const SpatialGrid grid(AxisGrid::geometric_capped(0.0, 200.0, 0.25, 1.0, 1.03),
                      AxisGrid::linear(3, 0.0, 6.0));
    check(grid.R().face(grid.nR()) == 200.0);
    check(grid.R().width(grid.nR() - 1) <= 1.0);
    check(close(grid.radial_centroid(0), 1.0 / 6.0));
    check(close(grid.radial_centroid(-1), -grid.radial_centroid(0)));
    check(close(grid.z().center(-1), -grid.z().center(0)));
    double volume = 0.0;
    for (int i = 0; i < grid.nR(); ++i) {
        for (int j = 0; j < grid.nz(); ++j) {
            volume += grid.volume(i, j);
        }
    }
    check(close(volume, std::numbers::pi * 200.0 * 200.0 * 6.0));

    // Snapped grids keep unclipped geometric/capped widths, an even cell count,
    // and a boundary within one local cell width of the requested value.
    for (const auto &[target, cap] : {std::pair{100.0, 1e300}, std::pair{100.0, 1.0},
                                      std::pair{250.0, 1.0}, std::pair{7.3, 1e300}}) {
        const AxisGrid snapped = AxisGrid::geometric_snapped(0.0, target, 0.05, cap, 1.03);
        const int n = snapped.size();
        check(n % 2 == 0);
        const double boundary = snapped.face(n);
        check(std::abs(boundary - target) <= std::max(snapped.width(n - 1), snapped.width(n - 2)));
        for (int i = 1; i < n; ++i) {
            const double expected = std::min(cap, snapped.width(i - 1) * 1.03);
            check(close(snapped.width(i), expected) || close(snapped.width(i), cap));
        }
        // Snapping the recorded boundary again reproduces the grid.
        const AxisGrid again = AxisGrid::geometric_snapped(0.0, boundary, 0.05, cap, 1.03);
        check(again.size() == n && again.face(n) == boundary);
        // The clipped grid shares every face below the boundary.
        const AxisGrid clipped = AxisGrid::geometric_capped(0.0, target, 0.05, cap, 1.03);
        for (int i = 0; i < std::min(n, clipped.size()); ++i)
            check(snapped.face(i) == clipped.face(i));
    }

    const auto rigidity = RgGrid::logarithmic(61, 1.0, 1e6);
    check(rigidity.size() == 60);
    check(rigidity.face(0) == 1.0 && rigidity.face(60) == 1e6);
    double total_width = 0.0;
    for (int k = 0; k < rigidity.size(); ++k) {
        check(rigidity.face(k) < rigidity.center(k));
        check(close(rigidity.center(k), std::sqrt(rigidity.face(k) * rigidity.face(k + 1))));
        check(rigidity.center(k) < rigidity.face(k + 1));
        check(close(rigidity.log_width(k), std::log(10.0) / 10.0));
        total_width += rigidity.width(k);
    }
    check(close(total_width, rigidity.face(60) - rigidity.face(0)));

    Field3D density(grid, rigidity);
    check(density.data().size() == 60 * density.spatial_size());
    for (int k = 0; k < density.nrigidity(); ++k) {
        for (int i = -2; i < grid.nR() + 2; ++i) {
            for (int j = -2; j < grid.nz() + 2; ++j) {
                density(k, i, j) = k * 1000000.0 + (i + 2) * 100.0 + j + 2;
            }
        }
    }
    const Field3D &read_only = density;
    for (int k = 0; k < density.nrigidity(); ++k) {
        check(&density(k, -2, -2) == density.spatial_plane(k).data());
        check(close(read_only(k, grid.nR() + 1, grid.nz() + 1),
                    k * 1000000.0 + (grid.nR() + 3) * 100.0 + grid.nz() + 3));
        check(read_only.spatial_plane(k).size() == density.spatial_size());
    }
    check(&density(0, 0, 1) == &density(0, 0, 0) + 1);
    density.spatial_plane(1)[0] = -5.0;
    check(density(1, -2, -2) == -5.0);
    Field2D radial_velocity(grid, Field2D::Location::RadialFace);
    check(radial_velocity.nR() == grid.nR() + 1);
    // Reinitialization must reset the lower physical faces as well.
    Field2D vertical_velocity(grid, Field2D::Location::VerticalFace);
    std::fill(radial_velocity.data.begin(), radial_velocity.data.end(), -1.0);
    std::fill(vertical_velocity.data.begin(), vertical_velocity.data.end(), -1.0);
    initialize_wind_velocity(radial_velocity, vertical_velocity, grid, 300.0, "z_constant", 0.5, 5.0);
    for (int i = 0; i < radial_velocity.nR(); ++i) {
        for (int j = 0; j < radial_velocity.nz(); ++j) {
            check(radial_velocity(i, j) == 0.0);
        }
    }
    constexpr double wind_speed = 300.0 * physical_constants::km_s_to_kpc_yr;
    for (int i = 0; i < vertical_velocity.nR(); ++i) {
        for (int j = 0; j < vertical_velocity.nz(); ++j) {
            check(vertical_velocity(i, j) == (j == 0 ? 0.0 : wind_speed));
        }
    }
    std::cout << "Spatial geometry, rigidity bins, Field3D layout and wind initialization passed.\n";
}

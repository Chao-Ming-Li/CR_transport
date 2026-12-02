#include "initialization.hpp"
#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
void check(bool ok, const std::string &what) {
    if (!ok) throw std::runtime_error("Gas test failed: " + what);
}

// Point densities written independently of initialization.cpp (no bubble, no CGM).
double bronfferr(double R, double z) {
    const double xco = 0.9 * std::exp(R / 7.1) + 0.5 * std::exp(-R / 3.0);
    const double h2 = 150.0 * std::exp(-std::pow((R - 0.05) / 0.2, 2)) +
        0.49 * std::exp(-std::pow((R - 5.3) / 2.2, 2)) + 0.24 * std::exp(-std::pow((R - 8.1) / 1.5, 2));
    const double h2_h = R > 2.5 ? 0.059 : 0.015;
    const double hi_h = R < 2.5 ? 0.045 : 0.115 * std::exp(std::max(0.0, R - 8.5) / 6.7);
    const double hi = R < 3.0 ? 0.57 * std::exp((R - 3.0) / 0.4) + 8.0 * std::exp(-std::pow(R / 0.2, 2))
                              : 0.57 * std::exp(-std::max(0.0, R - 13.0) / 4.0);
    const auto g = [](double x, double h) { return std::exp(-std::log(2.0) * x * x / (h * h)); };
    return 2.0 * h2 / xco * g(z, h2_h) + hi * g(z, hi_h);
}

double mcmillan(double R, double z) {
    const double c2 = std::cosh(z / 0.090), c1 = std::cosh(z / 0.170);
    return 2.0 * 40.46285 * 2200.0 / 180.0 * std::exp(-12.0 / R - R / 1.5) / (c2 * c2) +
        40.46285 * 53.0 / 340.0 * std::exp(-4.0 / R - R / 7.0) / (c1 * c1);
}

// Brute-force volume average by the midpoint rule, split at R = 2.5 kpc where
// the Bronfferr scale heights jump.
template <class F>
double brute_average(F f, double R0, double R1, double z0, double z1, int n = 1500) {
    double sum = 0.0, volume = 0.0;
    std::vector<double> edges{R0};
    if (R0 < 2.5 && R1 > 2.5) edges.push_back(2.5);
    edges.push_back(R1);
    for (std::size_t e = 0; e + 1 < edges.size(); ++e) {
        const double dR = (edges[e + 1] - edges[e]) / n;
        for (int a = 0; a < n; ++a) {
            const double R = edges[e] + (a + 0.5) * dR;
            for (int b = 0; b < n; ++b) {
                const double z = z0 + (b + 0.5) * (z1 - z0) / n;
                sum += R * dR * f(R, z);
                volume += R * dR;
            }
        }
    }
    return sum / volume;
}

std::vector<double> refine(const AxisGrid &axis) {
    std::vector<double> faces;
    for (int i = 0; i < axis.size(); ++i) {
        faces.push_back(axis.face(i));
        faces.push_back(0.5 * (axis.face(i) + axis.face(i + 1)));
    }
    faces.push_back(axis.face(axis.size()));
    return faces;
}
}

int main() {
    const AxisGrid R = AxisGrid::geometric_capped(0.0, 12.0, 0.10, 1.0, 1.05);
    const AxisGrid z = AxisGrid::geometric_capped(0.0, 4.0, 0.04, 1.0, 1.05);
    const SpatialGrid coarse(R, z);
    const SpatialGrid fine(AxisGrid::from_faces(refine(R)), AxisGrid::from_faces(refine(z)));

    // Uniform gas without corrections stays exactly nH.
    {
        Field2D gas(coarse);
        initialize_gas(gas, 0.37, coarse, "uniform");
        for (int i = 0; i < coarse.nR(); ++i)
            for (int j = 0; j < coarse.nz(); ++j)
                check(gas(i, j) == 0.37, "uniform value");
    }

    // Cell averages are additive: every coarse cell holds the volume-weighted
    // mean of its four children, so the total gas does not depend on the grid.
    for (const std::string profile : {"uniform", "McMillan", "Bronfferr", "Nakanishi"}) {
        for (bool cgm : {false, true}) {
            for (bool bubble : {false, true}) {
                Field2D gc(coarse), gf(fine);
                initialize_gas(gc, 0.2, coarse, profile, cgm, bubble);
                initialize_gas(gf, 0.2, fine, profile, cgm, bubble);
                double peak = 0.0;
                for (int i = 0; i < coarse.nR(); ++i)
                    for (int j = 0; j < coarse.nz(); ++j)
                        peak = std::max(peak, gc(i, j));
                for (int i = 0; i < coarse.nR(); ++i) {
                    for (int j = 0; j < coarse.nz(); ++j) {
                        check(std::isfinite(gc(i, j)) && gc(i, j) >= 0.0, "finite and nonnegative");
                        double mass = 0.0;
                        for (int a = 2 * i; a < 2 * i + 2; ++a)
                            for (int b = 2 * j; b < 2 * j + 2; ++b)
                                mass += gf(a, b) * fine.volume(a, b);
                        const double expected = gc(i, j) * coarse.volume(i, j);
                        // Far tails (1e-100 and below) need only absolute accuracy.
                        check(std::abs(mass - expected) <= 1e-10 * expected + 1e-14 * peak * coarse.volume(i, j),
                              "nested mass " + profile);
                    }
                }
            }
        }
    }

    // Independent brute-force averages, including the 15 pc CMZ layer, a cell
    // crossing the R = 2.5 kpc height jump, and cells near the solar circle.
    {
        Field2D gb(coarse), gm(coarse);
        initialize_gas(gb, 0.0, coarse, "Bronfferr");
        initialize_gas(gm, 0.0, coarse, "McMillan");
        for (double Rprobe : {0.05, 2.5, 8.1}) {
            int i = 0;
            while (R.face(i + 1) <= Rprobe) ++i;
            for (int j : {0, 1, 4}) {
                const double R0 = R.face(i), R1 = R.face(i + 1), z0 = z.face(j), z1 = z.face(j + 1);
                const double b = brute_average(bronfferr, R0, R1, z0, z1);
                const double m = brute_average(mcmillan, R0, R1, z0, z1);
                check(std::abs(gb(i, j) / b - 1.0) < 2e-6, "Bronfferr brute force");
                // McMillan's exp(-12/R) leaves only 1e-18 cm^-3 in the innermost cell: absolute check there.
                check(std::abs(gm(i, j) - m) < 2e-6 * m + 1e-12, "McMillan brute force");
            }
        }
        // Centre sampling at z = 20 pc misses about a quarter of the 15 pc CMZ layer
        // in a 40 pc cell; the cell average keeps it.
        const double centre = bronfferr(coarse.radial_centroid(0), z.center(0));
        check(gb(0, 0) > 1.2 * centre, "CMZ cell average exceeds the centre value");
    }

    // The local bubble replaces gas below 0.2 kpc between 7.8 and 8.2 kpc.
    {
        const SpatialGrid box(AxisGrid::from_faces({7.0, 7.8, 8.2, 9.0}),
                              AxisGrid::from_faces({0.0, 0.2, 0.5}));
        Field2D gas(box);
        initialize_gas(gas, 3.0, box, "uniform", false, true);
        check(std::abs(gas(1, 0) - 0.05) < 1e-14, "bubble inside");
        check(std::abs(gas(0, 0) - 3.0) < 1e-14 && std::abs(gas(1, 1) - 3.0) < 1e-14, "bubble outside");
    }
    std::cout << "Gas: uniform identity, nested additivity, brute-force averages and local bubble passed.\n";
}

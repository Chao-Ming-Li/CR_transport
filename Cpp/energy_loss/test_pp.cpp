#include "cross_section.hpp"
#include "pp_solver.hpp"
#include <algorithm>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
void check(bool ok, const std::string &what) {
    if (!ok) throw std::runtime_error("pp test failed: " + what);
}

using Yield = std::function<double(int k, int j)>;

std::filesystem::path write_kernel(const std::string &name, const RgGrid &rg, const Yield &yield) {
    const auto path = std::filesystem::temp_directory_path() / name;
    std::ofstream out(path);
    out << "k,j,R_in_low_GV,R_in_high_GV,sigma_inel_mb,p_yield,n_yield\n" << std::setprecision(17);
    for (int k = 0; k < rg.size(); ++k)
        for (int j = 0; j <= k; ++j)
            out << k << ',' << j << ',' << rg.face(k) << ',' << rg.face(k + 1) << ',' << 30.0 + k << ','
                << 0.7 * yield(k, j) << ',' << 0.3 * yield(k, j) << '\n';
    return path;
}

double rate(const RgGrid &rg, int k, double dt) {
    const double beta = rg.center(k) / std::hypot(rg.center(k), 0.93827);
    return dt * beta * physical_constants::speed_of_light_cm_s * physical_constants::seconds_per_year *
        1e-27 * (30.0 + k);
}
}

int main() {
    const RgGrid rg = RgGrid::logarithmic(7, 1.0, 1e3);
    const SpatialGrid grid(AxisGrid::linear(3, 0.0, 1.0), AxisGrid::linear(4, 0.0, 1.0));
    Field2D gas(grid);
    for (int i = 0; i < grid.nR(); ++i)
        for (int j = 0; j < grid.nz(); ++j)
            gas(i, j) = 0.5 + i + 10.0 * j; // cm^-3, includes dense cells
    Field3D q(grid, rg);
    for (int k = 0; k < rg.size(); ++k)
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                q(k, i, j) = std::pow(rg.center(k), -2.7) * (1.0 + 0.1 * i + 0.01 * j);
    const double dt = 2e5; // yr: loss numbers of order one in the densest cells

    // Pure removal: each bin decays by exactly 1 / (1 + n * rate).
    {
        const auto path = write_kernel("pp_test_loss.csv", rg, [](int, int) { return 0.0; });
        const cr_pp::Solver pp(rg, gas, dt, path);
        Field3D x = q;
        pp.advance(x);
        double max_loss = 0.0;
        for (int k = 0; k < rg.size(); ++k) {
            max_loss = std::max(max_loss, 32.5 * rate(rg, k, dt)); // largest gas: 0.5 + 2 + 30
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j)
                    check(std::abs(x(k, i, j) * (1.0 + gas(i, j) * rate(rg, k, dt)) / q(k, i, j) - 1.0) < 1e-14,
                          "pure removal");
        }
        check(std::abs(pp.max_loss() / max_loss - 1.0) < 1e-14, "max_loss");
    }

    // A kernel whose yields sum to one per collision conserves the particle
    // number sum_k width_k q_k in every cell, and keeps densities positive.
    {
        const auto path = write_kernel("pp_test_conserve.csv", rg, [](int k, int j) {
            if (k == 0) return 1.0;
            return j == k ? 0.4 : 0.6 / k;
        });
        const cr_pp::Solver pp(rg, gas, dt, path);
        Field3D x = q;
        for (int step = 0; step < 5; ++step) pp.advance(x);
        for (int i = 0; i < grid.nR(); ++i) {
            for (int j = 0; j < grid.nz(); ++j) {
                double before = 0.0, after = 0.0;
                for (int k = 0; k < rg.size(); ++k) {
                    before += rg.width(k) * q(k, i, j);
                    after += rg.width(k) * x(k, i, j);
                    check(x(k, i, j) > 0.0, "positivity");
                }
                check(std::abs(after / before - 1.0) < 1e-13, "particle conservation");
            }
        }
        // Subcycling: m steps of dt/m approach one exact solution; the error of
        // one long step is first order, so halving the step halves the difference.
        const auto run = [&](int m) {
            const cr_pp::Solver sub(rg, gas, dt / m, path);
            Field3D y = q;
            for (int s = 0; s < m; ++s) sub.advance(y);
            return y;
        };
        const Field3D a = run(1), b = run(2), c = run(4), d = run(8);
        const auto diff = [&](const Field3D &u, const Field3D &v) {
            double e = 0.0;
            for (int k = 0; k < rg.size(); ++k)
                for (int i = 0; i < grid.nR(); ++i)
                    for (int j = 0; j < grid.nz(); ++j)
                        e += rg.width(k) * std::abs(u(k, i, j) - v(k, i, j));
            return e;
        };
        const double ratio = diff(c, d) / diff(b, c);
        check(ratio > 0.4 && ratio < 0.6, "first-order convergence in the pp step");
        (void)a;
    }

    // Header and grid mismatches are rejected.
    {
        const auto path = write_kernel("pp_test_grid.csv", rg, [](int, int) { return 0.0; });
        bool threw = false;
        try { cr_pp::Solver(RgGrid::logarithmic(7, 1.0, 2e3), gas, dt, path); } catch (const std::runtime_error &) { threw = true; }
        check(threw, "grid mismatch");
        std::ofstream(std::filesystem::temp_directory_path() / "pp_test_header.csv") << "k,j\n";
        threw = false;
        try { cr_pp::Solver(rg, gas, dt, std::filesystem::temp_directory_path() / "pp_test_header.csv"); }
        catch (const std::runtime_error &) { threw = true; }
        check(threw, "bad header");
    }

    // On exact power-law cell averages, the frozen reconstruction recovers
    // the analytic face/average ratio, including the one-sided endpoint slopes.
    {
        const cr_pp::Solver pp(rg, gas, dt);
        Field3D x(grid, rg);
        Field3D expected(grid, rg);
        for (double index : {1.0, 2.7}) {
            const auto face_drift = [&](double R) {
                const double T = std::hypot(R, 0.93827) - 0.93827;
                const double L = std::log(T / 0.2797);
                const double sigma = (30.7 - 0.96 * L + 0.18 * L * L) *
                    std::pow(1.0 - std::pow(0.2797 / T, 1.9), 3);
                return dt * 0.5 * physical_constants::speed_of_light_cm_s *
                    physical_constants::seconds_per_year * 1e-27 * sigma * T;
            };
            for (int i = 0; i < grid.nR(); ++i) {
                for (int z = 0; z < grid.nz(); ++z) {
                    double inflow = 0.0;
                    for (int k = rg.size() - 1; k >= 0; --k) {
                        const double lo = rg.face(k), hi = rg.face(k + 1);
                        const double integral = index == 1.0 ? std::log(hi / lo) :
                            (std::pow(lo, 1.0 - index) - std::pow(hi, 1.0 - index)) / (index - 1.0);
                        x(k, i, z) = integral / rg.width(k);
                        const double coefficient = gas(i, z) * face_drift(lo) *
                            std::pow(lo, -index) / x(k, i, z);
                        expected(k, i, z) = (integral + inflow) / (rg.width(k) + coefficient);
                        inflow = coefficient * expected(k, i, z);
                    }
                }
            }
            pp.advance(x);
            for (int k = 0; k < rg.size(); ++k)
                for (int i = 0; i < grid.nR(); ++i)
                    for (int z = 0; z < grid.nz(); ++z)
                        check(std::abs(x(k, i, z) / expected(k, i, z) - 1.0) < 2e-14,
                              "continuous power-law face flux");
        }
        x(rg.size() - 1, 0, 0) = 0.0;
        pp.advance(x);
        for (int k = 0; k < rg.size(); ++k)
            check(std::isfinite(x(k, 0, 0)) && x(k, 0, 0) >= 0.0, "continuous cutoff positivity");
    }

    // The bundled Pythia table loads on its 50-bin grid.
    if (std::filesystem::exists("pp_pythia8318.csv")) {
        const RgGrid pythia = RgGrid::logarithmic(51, 10.0, 1e6);
        const cr_pp::Solver pp(pythia, gas, 7200.0, "pp_pythia8318.csv");
        check(pp.max_loss() > 0.0 && std::isfinite(pp.max_loss()), "Pythia table");
    }
    std::cout << "pp: pure removal, conservation, positivity, first-order subcycling, input checks and Pythia table passed.\n";
}

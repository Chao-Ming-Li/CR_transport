// Rebuilds every operator from the exported Solver::Tables alone, using flat
// arrays and the per-line / per-cell loop structure planned for the CUDA
// kernels (CUDA_PORT_CODEX.md). Each reference must reproduce the CPU solver
// bit for bit, ghosts included: the CUDA kernels repeat the same arithmetic.
#include "spatial_solver.hpp"
#include "momentum_solver.hpp"
#include "nuclear_solver.hpp"
#include "pp_solver.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

    constexpr int NG = Field3D::NG;

    void check(bool ok, const std::string &what) {
        if (!ok) throw std::runtime_error("Table test failed: " + what);
    }

    // Number of stored values (ghosts included) whose bit patterns differ.
    std::size_t differing(const Field3D &a, const Field3D &b) {
        const auto x = a.data(), y = b.data();
        if (x.size() != y.size()) return x.size() + y.size();
        std::size_t count = 0;
        for (std::size_t n = 0; n < x.size(); ++n) {
            std::uint64_t u, v;
            std::memcpy(&u, &x[n], sizeof u);
            std::memcpy(&v, &y[n], sizeof v);
            count += u != v;
        }
        return count;
    }

    void check_equal(const Field3D &a, const Field3D &b, const std::string &what) {
        const std::size_t count = differing(a, b);
        check(count == 0, what + " (" + std::to_string(count) + " values differ)");
    }

    // Flat view of one Field3D plane with ghosts, as a CUDA kernel would see it.
    struct Plane {
        double *p;
        int stride; // nz + 2*NG
        double &operator()(int i, int j) const { return p[(i + NG) * stride + (j + NG)]; }
    };

    // Same ghost rules as apply_boundary_conditions in spatial_solver.cpp.
    void boundary(Plane n, int nR, int nz) {
        for (int i = -NG; i < nR + NG; ++i) {
            n(i, nz) = 0.0;
            n(i, nz + 1) = 0.0;
            n(i, -1) = n(i, 0);
            n(i, -2) = n(i, 1);
        }
        for (int j = -NG; j < nz + NG; ++j) {
            n(nR, j) = 0.0;
            n(nR + 1, j) = 0.0;
            n(-1, j) = n(0, j);
            n(-2, j) = n(1, j);
        }
    }

    void thomas(double *line, int n, const double *a, const double *cp, const double *ip) {
        line[0] *= ip[0];
        for (int k = 1; k < n; ++k)
            line[k] = (line[k] - a[k] * line[k - 1]) * ip[k];
        for (int k = n - 2; k >= 0; --k)
            line[k] -= cp[k] * line[k + 1];
    }

    // ---------------- diffusion: one "thread" per line ----------------
    void diffusion_reference(const cr_diffusion::Solver::Tables &t, Field3D &q) {
        if (!t.active)
            return;
        const int nR = t.nR, nz = t.nz, stride = nz + 2 * NG;
        std::vector<double> intermediate(q.spatial_size()), line(std::max(nR, nz));
        for (int k = 0; k < q.nrigidity(); ++k) {
            const int c = t.uniform ? 0 : k;
            const double *rl = &t.radial_lower[c * nR], *ru = &t.radial_upper[c * nR];
            const double *vl = &t.vertical_lower[c * nz], *vu = &t.vertical_upper[c * nz];
            Plane n{q.spatial_plane(k).data(), stride}, mid{intermediate.data(), stride};
            boundary(n, nR, nz);
            for (int j = 0; j < nz; ++j) { // R sweep: thread (k, j)
                for (int i = 0; i < nR; ++i)
                    line[i] = n(i, j) + t.half_dt * (vl[j] * (n(i, j - 1) - n(i, j)) + vu[j] * (n(i, j + 1) - n(i, j)));
                thomas(line.data(), nR, &t.radial_a[c * nR], &t.radial_cp[c * nR], &t.radial_inverse_pivot[c * nR]);
                for (int i = 0; i < nR; ++i)
                    mid(i, j) = line[i];
            }
            boundary(mid, nR, nz);
            for (int i = 0; i < nR; ++i) { // z sweep: thread (k, i)
                for (int j = 0; j < nz; ++j)
                    line[j] = mid(i, j) + t.half_dt * (rl[i] * (mid(i - 1, j) - mid(i, j)) + ru[i] * (mid(i + 1, j) - mid(i, j)));
                thomas(line.data(), nz, &t.vertical_a[c * nz], &t.vertical_cp[c * nz], &t.vertical_inverse_pivot[c * nz]);
                for (int j = 0; j < nz; ++j)
                    n(i, j) = line[j];
            }
            boundary(n, nR, nz);
        }
    }

    // ---------------- advection: flux kernel per face, update kernel per cell ----------------
    double slope(cr_advection::Limiter limiter, double left, double center, double right) {
        if (!((left > 0 && right > 0) || (left < 0 && right < 0)))
            return 0.0;
        const double small = std::min(std::abs(left), std::abs(right));
        const double large = std::max(std::abs(left), std::abs(right));
        switch (limiter) {
            case cr_advection::Limiter::Minmod: return std::copysign(small, left);
            case cr_advection::Limiter::VanLeer: return std::copysign(small * (2.0 / (1.0 + small / large)), left);
            case cr_advection::Limiter::MC: return std::copysign(std::min(2.0 * small, std::abs(center)), left);
        }
        return 0.0;
    }

    double face_state(const cr_advection::Solver::Tables &t, const cr_advection::Solver::Tables::Side &s, int f, double l, double c, double r, bool positive) {
        if (t.options.reconstruction == cr_advection::Reconstruction::Constant)
            return c;
        const double dl = s.left_spacing[f], dr = s.right_spacing[f];
        const double sl = (c - l) / dl;
        const double sr = (r - c) / dr;
        const double sc = (r - l) / (dl + dr);
        const double reconstructed = c + slope(t.options.limiter, sl, sc, sr) * s.offset[f];
        const double neighbor = positive ? r : l;
        return std::clamp(reconstructed, std::min(c, neighbor), std::max(c, neighbor));
    }

    // fr[i*nz + j] for faces i = 0..nR; fz[i*(nz+1) + j] for faces j = 0..nz.
    // Face 0 stays zero, like the CPU flux fields. Both persist between stages.
    void euler_reference(const cr_advection::Solver::Tables &t, Plane n, bool radial, bool vertical, std::vector<double> &fr, std::vector<double> &fz) {
        const int nR = t.nR, nz = t.nz;
        boundary(n, nR, nz);
        if (radial)
            for (int i = 1; i <= nR; ++i)
                for (int j = 0; j < nz; ++j) {
                    const double v = t.vR[(i + NG) * t.vR_stride + (j + NG)];
                    const bool positive = v >= 0;
                    const int cell = positive ? i - 1 : i;
                    const auto &side = positive ? t.radial_positive : t.radial_negative;
                    fr[i * nz + j] = t.radial_face[i] * v * face_state(t, side, i, n(cell - 1, j), n(cell, j), n(cell + 1, j), positive);
                }
        if (vertical)
            for (int i = 0; i < nR; ++i)
                for (int j = 1; j <= nz; ++j) {
                    const double v = t.vZ[(i + NG) * t.vZ_stride + (j + NG)];
                    const bool positive = v >= 0;
                    const int cell = positive ? j - 1 : j;
                    const auto &side = positive ? t.vertical_positive : t.vertical_negative;
                    fz[i * (nz + 1) + j] = v * face_state(t, side, j, n(i, cell - 1), n(i, cell), n(i, cell + 1), positive);
                }
        for (int i = 0; i < nR; ++i)
            for (int j = 0; j < nz; ++j) {
                double rhs = 0.0;
                if (radial)
                    rhs -= (fr[(i + 1) * nz + j] - fr[i * nz + j]) / t.radial_volume[i];
                if (vertical)
                    rhs -= (fz[i * (nz + 1) + j + 1] - fz[i * (nz + 1) + j]) / t.vertical_width[j];
                n(i, j) += t.dt * rhs;
            }
    }

    void advection_reference(const cr_advection::Solver::Tables &t, Field3D &q) {
        using namespace cr_advection;
        if (t.dt == 0.0)
            return;
        const int nR = t.nR, nz = t.nz, stride = nz + 2 * NG;
        std::vector<double> stage(q.spatial_size()), fr((nR + 1) * nz, 0.0), fz(nR * (nz + 1), 0.0);
        for (int k = 0; k < q.nrigidity(); ++k) {
            auto plane = q.spatial_plane(k);
            std::copy(plane.begin(), plane.end(), stage.begin());
            Plane s{stage.data(), stride}, d{plane.data(), stride};
            if (t.options.splitting == Splitting::RadialThenVertical) {
                euler_reference(t, s, true, false, fr, fz);
                euler_reference(t, s, false, true, fr, fz);
            } else {
                euler_reference(t, s, true, true, fr, fz);
                if (t.options.integrator == TimeIntegrator::SSPRK2) {
                    euler_reference(t, s, true, true, fr, fz);
                    for (int i = 0; i < nR; ++i)
                        for (int j = 0; j < nz; ++j)
                            s(i, j) = 0.5 * d(i, j) + 0.5 * s(i, j);
                }
            }
            boundary(s, nR, nz);
            std::copy(stage.begin(), stage.end(), plane.begin());
        }
    }

    // ---------------- momentum: one "thread" per spatial cell ----------------
    // line[k] = q(k, i, j); stride between bins is a whole spatial plane on the GPU.
    void remap(const cr_momentum::Solver::Tables &t, double *line, double shift, double *mass) {
        using cr_momentum::Boundary;
        const int n = t.n;
        if (shift == 0.0) return;
        shift = std::clamp(shift, -double(n), double(n));
        const int offset = static_cast<int>(std::floor(shift));
        const double fraction = shift - offset;
        for (int k = 0; k < n; ++k) mass[k] = line[k] * t.widths[k];
        for (int k = 0; k < n; ++k) line[k] = 0.0;
        auto deposit = [&](long long dest, double amount) {
            if (dest < 0 && t.lower == Boundary::Outflow) return;
            if (dest >= n && t.upper_boundary == Boundary::Outflow) return;
            const int k = static_cast<int>(std::clamp(dest, 0LL, static_cast<long long>(n - 1)));
            line[k] += amount / t.widths[k];
        };
        for (int k = 0; k < n; ++k) {
            double slope = 0.0;
            if (k > 0 && k + 1 < n) {
                const double left = mass[k] - mass[k - 1];
                const double right = mass[k + 1] - mass[k];
                if ((left > 0 && right > 0) || (left < 0 && right < 0))
                    slope = 2.0 * (left / (left + right)) * right;
            }
            const double correction = 0.5 * fraction * (1.0 - fraction) * slope;
            const long long dest = static_cast<long long>(k) + offset;
            deposit(dest, (1.0 - fraction) * mass[k] - correction);
            deposit(dest + 1, fraction * mass[k] + correction);
        }
    }

    void momentum_reference(const cr_momentum::Solver::Tables &t, Field3D &q) {
        const int n = t.n;
        const double half_dt = 0.5 * t.dt;
        std::vector<double> line(n), rhs(n);
        for (int i = 0; i < t.nR; ++i)
            for (int j = 0; j < t.nz; ++j) {
                for (int k = 0; k < n; ++k) line[k] = q(k, i, j);
                const double shift = t.shifts[static_cast<std::size_t>(i) * t.nz + j];
                if (!t.has_diffusion) {
                    remap(t, line.data(), shift, rhs.data());
                } else {
                    remap(t, line.data(), 0.5 * shift, rhs.data());
                    for (int k = 0; k < n; ++k) rhs[k] = line[k];
                    for (int k = 1; k < n; ++k) {
                        const double old_flux = t.left[k] * line[k - 1] + t.right[k] * line[k];
                        rhs[k - 1] -= half_dt * old_flux / t.widths[k - 1];
                        rhs[k] += half_dt * old_flux / t.widths[k];
                    }
                    for (int k = 1; k < n; ++k)
                        rhs[k] -= t.multiplier[k] * rhs[k - 1];
                    rhs[n - 1] *= t.inverse_pivot[n - 1];
                    for (int k = n - 2; k >= 0; --k)
                        rhs[k] = (rhs[k] - t.upper[k] * rhs[k + 1]) * t.inverse_pivot[k];
                    for (int k = 0; k < n; ++k) line[k] = rhs[k];
                    remap(t, line.data(), 0.5 * shift, rhs.data());
                }
                for (int k = 0; k < n; ++k) q(k, i, j) = line[k];
            }
    }

    // ---------------- nuclear: one "thread" per spatial cell, CSR transfers ----------------
    void nuclear_reference(const cr_nuclear::Solver::Tables &t, std::vector<Field3D> &q) {
        if (t.dt == 0.0)
            return;
        for (int i = 0; i < t.nR; ++i)
            for (int j = 0; j < t.nz; ++j) {
                const double gas = t.gas[static_cast<std::size_t>(i) * t.nz + j];
                for (const int s : t.order)
                    for (int k = 0; k < t.nRg; ++k) {
                        double source = 0.0;
                        for (int e = t.offsets[s * t.nRg + k]; e < t.offsets[s * t.nRg + k + 1]; ++e)
                            source += (t.decay[e] ? 1.0 : gas) * t.rate[e] * q[t.parent[e]](t.parent_bin[e], i, j);
                        const double rate = gas * t.destruction[s * t.nRg + k] + t.decay_rate[s * t.nRg + k];
                        q[s](k, i, j) = (q[s](k, i, j) + t.dt * source) / (1.0 + t.dt * rate);
                    }
            }
    }

    // ---------------- pp: one "thread" per spatial cell ----------------
    // Copy of face_factor in pp_solver.cpp (log/expm1: the GPU matches it only to ~1 ulp).
    double face_factor(double below, double center, double above, double log_width, bool has_below, bool has_above) {
        if (center <= 0.0 || (has_below && below <= 0.0) || (has_above && above <= 0.0)) return 1.0;
        const double log_center = std::log(center);
        double left = has_below ? std::log(below) - log_center : 0.0;
        double right = has_above ? log_center - std::log(above) : 0.0;
        if (!has_below) left = right;
        if (!has_above) right = left;
        if (left * right <= 0.0) return 1.0;
        const double slope_width = std::clamp(std::abs(left) < std::abs(right) ? left : right, -10.0, 10.0);
        const double exponent = slope_width - log_width;
        const double normalization = std::abs(exponent) < 1e-8
            ? 1.0 + 0.5 * exponent
            : exponent / -std::expm1(-exponent);
        return (std::expm1(log_width) / log_width) * normalization;
    }

    void pp_reference(const cr_pp::Solver::Tables &t, Field3D &q) {
        const int top = t.n - 1;
        for (int i = 0; i < t.nR; ++i)
            for (int j = 0; j < t.nz; ++j) {
                const double gas = t.gas[static_cast<std::size_t>(i) * t.nz + j];
                if (t.continuous) {
                    if (gas == 0.0) continue;
                    double above_old = 0.0, above_factor = 1.0;
                    for (int k = top; k >= 0; --k) {
                        const double old = q(k, i, j);
                        const double below = k > 0 ? q(k - 1, i, j) : 0.0;
                        const double factor = face_factor(below, old, above_old, t.log_width[k], k > 0, k < top);
                        double value = old;
                        if (t.offsets[k] < t.offsets[k + 1])
                            value += gas * t.coefficient[t.offsets[k]] * above_factor * q(k + 1, i, j);
                        value /= 1.0 + gas * t.removal[k] * factor;
                        q(k, i, j) = value;
                        above_old = old;
                        above_factor = factor;
                    }
                } else {
                    for (int k = top; k >= 0; --k) {
                        double value = q(k, i, j);
                        for (int e = t.offsets[k]; e < t.offsets[k + 1]; ++e)
                            value += gas * t.coefficient[e] * q(t.parent[e], i, j);
                        value /= 1.0 + gas * t.removal[k];
                        q(k, i, j) = value;
                    }
                }
            }
    }

    void fill(Field3D &q, double phase) {
        for (int k = 0; k < q.nrigidity(); ++k)
            for (int i = 0; i < q.nR(); ++i)
                for (int j = 0; j < q.nz(); ++j)
                    q(k, i, j) = (1.0 + 0.5 * std::sin(phase + 0.7 * i + 1.3 * j + 0.4 * k)) * std::exp(-0.1 * k);
    }

    std::filesystem::path write_pp_kernel(const RgGrid &rg) {
        const auto path = std::filesystem::temp_directory_path() / "pp_tables_kernel.csv";
        std::ofstream out(path);
        out << "k,j,R_in_low_GV,R_in_high_GV,sigma_inel_mb,p_yield,n_yield\n" << std::setprecision(17);
        for (int k = 0; k < rg.size(); ++k)
            for (int j = 0; j <= k; ++j) {
                const double yield = j == k ? 0.3 : 0.2 / (1 + k - j);
                out << k << ',' << j << ',' << rg.face(k) << ',' << rg.face(k + 1) << ',' << 30.0 + k << ','
                    << 0.7 * yield << ',' << 0.3 * yield << '\n';
            }
        return path;
    }

} // namespace

int main() {
    // Nonuniform grids, mixed-sign velocities and nonuniform divergence.
    const SpatialGrid grid(AxisGrid::geometric(9, 0.0, 3.0, 1.1), AxisGrid::geometric(12, 0.0, 2.0, 1.12));
    const RgGrid Rg = RgGrid::logarithmic(9, 1.0, 1e3);
    Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
    for (int i = 1; i <= grid.nR(); ++i)
        for (int j = 0; j < grid.nz(); ++j)
            vr(i, j) = 0.1 * std::cos(i + j);
    for (int i = 0; i < grid.nR(); ++i)
        for (int j = 1; j <= grid.nz(); ++j)
            vz(i, j) = 0.1 * std::sin(i - j);
    const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3);

    // Diffusion: rigidity-dependent, uniform, and inactive (D = 0).
    {
        cr_diffusion::Solver solver(grid, Rg, model, 0.01);
        Field3D a(grid, Rg), b(grid, Rg);
        fill(a, 0.0); fill(b, 0.0);
        for (int step = 0; step < 5; ++step) { solver.advance(a); diffusion_reference(solver.tables(), b); }
        check_equal(a, b, "diffusion");
        cr_diffusion::Solver uniform(grid, 0.02, 0.01);
        fill(a, 1.0); fill(b, 1.0);
        for (int step = 0; step < 5; ++step) { uniform.advance(a); diffusion_reference(uniform.tables(), b); }
        check_equal(a, b, "uniform diffusion");
        cr_diffusion::Solver off(grid, 0.0, 0.01);
        check(!off.tables().active, "inactive diffusion flag");
    }

    // Advection, every scheme combination, plus a pure vertical wind.
    {
        using namespace cr_advection;
        Field2D vz_only(grid, Field2D::Location::VerticalFace), vr_zero(grid, Field2D::Location::RadialFace);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j)
                vz_only(i, j) = 0.05;
        int cases = 0;
        for (int wind = 0; wind < 2; ++wind)
            for (auto r : {Reconstruction::Constant, Reconstruction::PLM})
                for (auto l : {Limiter::Minmod, Limiter::VanLeer, Limiter::MC})
                    for (auto ti : {TimeIntegrator::Euler, TimeIntegrator::SSPRK2})
                        for (auto sp : {Splitting::Unsplit, Splitting::RadialThenVertical}) {
                            if (sp == Splitting::RadialThenVertical && ti != TimeIntegrator::Euler)
                                continue;
                            Options o;
                            o.reconstruction = r; o.limiter = l; o.integrator = ti; o.splitting = sp;
                            Solver solver(grid, wind ? vr_zero : vr, wind ? vz_only : vz, 0.01, o);
                            Field3D a(grid, Rg), b(grid, Rg);
                            fill(a, 2.0); fill(b, 2.0);
                            for (int step = 0; step < 10; ++step) { solver.advance(a); advection_reference(solver.tables(), b); }
                            check_equal(a, b, "advection case " + std::to_string(cases));
                            ++cases;
                        }
        check(cases == 36, "advection case count");
    }

    // Momentum: diffusion with both boundary kinds, pure remap, multi-bin shifts.
    {
        using cr_momentum::Boundary;
        const cr_diffusion::DiffusionModel no_dpp(0.02, 0.33, 0.0);
        struct Case { const cr_diffusion::DiffusionModel *model; double dt; Boundary lower, upper; const char *name; };
        const Case cases[] = {
            {&model, 0.01, Boundary::Outflow, Boundary::Outflow, "momentum outflow"},
            {&model, 0.01, Boundary::ZeroFlux, Boundary::ZeroFlux, "momentum zero flux"},
            {&no_dpp, 0.01, Boundary::Outflow, Boundary::ZeroFlux, "momentum remap only"},
            {&model, 30.0, Boundary::ZeroFlux, Boundary::Outflow, "momentum multi-bin shift"},
        };
        for (const Case &c : cases) {
            cr_momentum::Solver solver(grid, Rg, vr, vz, *c.model, c.dt, c.lower, c.upper);
            const auto t = solver.tables();
            if (c.model == &no_dpp) check(!t.has_diffusion, "momentum without Dpp");
            else check(t.has_diffusion, "momentum with Dpp");
            Field3D a(grid, Rg), b(grid, Rg);
            fill(a, 3.0); fill(b, 3.0);
            for (int step = 0; step < 5; ++step) { solver.advance(a); momentum_reference(solver.tables(), b); }
            check_equal(a, b, c.name);
        }
        cr_momentum::Solver large(grid, Rg, vr, vz, model, 30.0);
        double largest = 0.0;
        for (double s : large.tables().shifts) largest = std::max(largest, std::abs(s));
        check(largest > 1.0, "momentum multi-bin shift present");
    }

    // Nuclear: full network with Be10 decay, and a reordered subset with nonuniform gas.
    {
        using cross_section::Isotope;
        Field2D gas(grid);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                gas(i, j) = (i + j) % 5 == 0 ? 0.0 : 1e6 * (1.0 + 0.3 * std::cos(i * j));
        const std::vector<std::vector<Isotope>> sets = {
            {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12, Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7},
            {Isotope::B10, Isotope::B11, Isotope::C12, Isotope::Be10, Isotope::Be7, Isotope::O16},
        };
        for (const auto &isotopes : sets) {
            for (const double dt : {1e-6, 1e5}) { // Collisions, then decay (Gamma*dt ~ 0.05).
                cr_nuclear::Solver solver(grid, Rg, gas, isotopes, dt, 1.0);
                const auto t = solver.tables();
                check(std::count(t.decay.begin(), t.decay.end(), 1) > 0, "nuclear decay transfers");
                std::vector<Field3D> a(isotopes.size(), Field3D(grid, Rg)), b(isotopes.size(), Field3D(grid, Rg));
                for (std::size_t s = 0; s < isotopes.size(); ++s) { fill(a[s], 4.0 + s); fill(b[s], 4.0 + s); }
                for (int step = 0; step < 5; ++step) { solver.advance(a); nuclear_reference(solver.tables(), b); }
                for (std::size_t s = 0; s < isotopes.size(); ++s)
                    check_equal(a[s], b[s], "nuclear species " + std::to_string(s));
            }
        }
    }

    // pp: continuous and discrete, with some gas-free cells.
    {
        Field2D gas(grid);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                gas(i, j) = (i * j) % 7 == 3 ? 0.0 : 1.0 + 0.5 * std::sin(i + 2.0 * j);
        const cr_pp::Solver continuous(Rg, gas, 3e7);
        const auto path = write_pp_kernel(Rg);
        const cr_pp::Solver discrete(Rg, gas, 3e7, path);
        check(continuous.tables().continuous && !discrete.tables().continuous, "pp flags");
        const cr_pp::Solver *solvers[] = {&continuous, &discrete};
        for (const cr_pp::Solver *solver : solvers) {
            Field3D a(grid, Rg), b(grid, Rg);
            fill(a, 5.0); fill(b, 5.0);
            for (int step = 0; step < 5; ++step) { solver->advance(a); pp_reference(solver->tables(), b); }
            check_equal(a, b, solver == &continuous ? "pp continuous" : "pp discrete");
        }
        std::filesystem::remove(path);
    }

    std::cout << "Tables: diffusion, advection (36 scheme/wind cases), momentum (4 cases), nuclear (decay, reordered subset) and pp (continuous, discrete) reproduce the CPU solvers bitwise.\n";
}

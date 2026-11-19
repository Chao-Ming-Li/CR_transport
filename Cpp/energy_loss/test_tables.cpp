// Rebuilds every operator from the exported Solver::Tables alone, using flat
// arrays and the per-line / per-cell loop structure planned for the CUDA
// kernels (CUDA_PORT.md). Each reference must reproduce the CPU solver.
#include "spatial_solver.hpp"
#include "momentum_solver.hpp"
#include "nuclear_solver.hpp"

#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <vector>

namespace {

    constexpr int NG = Field3D::NG;

    void check(bool ok, const char *what) {
        if (!ok) throw std::runtime_error(std::string("Table test failed: ") + what);
    }

    // Max |a-b| / max|a| over physical cells of every rigidity plane.
    double difference(const Field3D &a, const Field3D &b) {
        double diff = 0.0, scale = 0.0;
        for (int k = 0; k < a.nrigidity(); ++k)
            for (int i = 0; i < a.nR(); ++i)
                for (int j = 0; j < a.nz(); ++j) {
                    diff = std::max(diff, std::abs(a(k, i, j) - b(k, i, j)));
                    scale = std::max(scale, std::abs(a(k, i, j)));
                }
        return scale > 0.0 ? diff / scale : diff;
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
        const int nR = t.nR, nz = t.nz, stride = nz + 2 * NG;
        const std::size_t plane_size = q.spatial_size();
        std::vector<double> initial(plane_size), intermediate(plane_size), line(std::max(nR, nz));
        for (int k = 0; k < q.nrigidity(); ++k) {
            const int c = t.uniform ? 0 : k;
            const double *rl = &t.radial_lower[c * nR], *ru = &t.radial_upper[c * nR];
            const double *vl = &t.vertical_lower[c * nz], *vu = &t.vertical_upper[c * nz];
            auto plane = q.spatial_plane(k);
            std::copy(plane.begin(), plane.end(), initial.begin());
            Plane in{initial.data(), stride}, mid{intermediate.data(), stride}, out{plane.data(), stride};
            boundary(in, nR, nz);
            for (int j = 0; j < nz; ++j) { // R sweep: thread (k, j)
                for (int i = 0; i < nR; ++i)
                    line[i] = in(i, j) + t.half_dt * (vl[j] * (in(i, j - 1) - in(i, j)) + vu[j] * (in(i, j + 1) - in(i, j)));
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
                    out(i, j) = line[j];
            }
            boundary(out, nR, nz);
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
        const double sl = (c - l) * s.inverse_left[f];
        const double sr = (r - c) * s.inverse_right[f];
        const double sc = (r - l) * s.inverse_central[f];
        const double reconstructed = c + slope(t.options.limiter, sl, sc, sr) * s.offset[f];
        const double neighbor = positive ? r : l;
        return std::clamp(reconstructed, std::min(c, neighbor), std::max(c, neighbor));
    }

    void euler_reference(const cr_advection::Solver::Tables &t, Plane n, bool radial, bool vertical, std::vector<double> &fr, std::vector<double> &fz) {
        const int nR = t.nR, nz = t.nz;
        radial = radial && t.radial_active;
        vertical = vertical && t.vertical_active;
        boundary(n, nR, nz);
        if (!radial && !vertical)
            return;
        // fr[i*nz + j] for faces i = 0..nR; fz[i*(nz+1) + j] for faces j = 0..nz.
        std::fill(fr.begin(), fr.end(), 0.0);
        std::fill(fz.begin(), fz.end(), 0.0);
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
                double value = 0.0;
                if (radial)
                    value -= (fr[(i + 1) * nz + j] - fr[i * nz + j]) * t.inverse_radial_volume[i];
                if (vertical)
                    value -= (fz[i * (nz + 1) + j + 1] - fz[i * (nz + 1) + j]) * t.inverse_vertical_width[j];
                n(i, j) += t.dt * value;
            }
    }

    void advection_reference(const cr_advection::Solver::Tables &t, Field3D &q) {
        using namespace cr_advection;
        const int nR = t.nR, nz = t.nz, stride = nz + 2 * NG;
        std::vector<double> stage(q.spatial_size()), fr((nR + 1) * nz), fz(nR * (nz + 1));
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
    void momentum_reference(const cr_momentum::Solver::Tables &t, Field3D &q) {
        const int n = t.n;
        std::vector<double> y(n);
        for (int i = 0; i < t.nR; ++i)
            for (int j = 0; j < t.nz; ++j) {
                const int s = t.cell_system[i * t.nz + j];
                const double *lo = &t.lower[s * n], *di = &t.diagonal[s * n], *up = &t.upper[s * n];
                const double *sb = &t.sub[s * n], *cp = &t.cp[s * n], *ip = &t.inverse_pivot[s * n];
                for (int k = 0; k < n; ++k) {
                    double r = di[k] * q(k, i, j);
                    if (k > 0) r += lo[k] * q(k - 1, i, j);
                    if (k + 1 < n) r += up[k] * q(k + 1, i, j);
                    y[k] = r;
                }
                for (int k = 0; k < n; ++k)
                    y[k] = k == 0 ? y[k] * ip[k] : (y[k] - sb[k] * y[k - 1]) * ip[k];
                q(n - 1, i, j) = y[n - 1];
                for (int k = n - 2; k >= 0; --k)
                    q(k, i, j) = y[k] - cp[k] * q(k + 1, i, j);
            }
    }

    // ---------------- nuclear: one "thread" per spatial cell, CSR transfers ----------------
    void nuclear_reference(const cr_nuclear::Solver::Tables &t, std::vector<Field3D> &q) {
        for (int i = 0; i < t.nR; ++i)
            for (int j = 0; j < t.nz; ++j) {
                const double gas = t.gas[i * t.nz + j];
                for (const int s : t.order)
                    for (int k = 0; k < t.nRg; ++k) {
                        double production = 0.0;
                        for (int e = t.offsets[s * t.nRg + k]; e < t.offsets[s * t.nRg + k + 1]; ++e)
                            production += t.rate[e] * q[t.parent[e]](t.parent_bin[e], i, j);
                        const double dt_destruction = t.dt * t.destruction[s * t.nRg + k];
                        q[s](k, i, j) = (q[s](k, i, j) + t.dt * gas * production) / (1.0 + dt_destruction * gas);
                    }
            }
    }

    void fill(Field3D &q, double phase) {
        for (int k = 0; k < q.nrigidity(); ++k)
            for (int i = 0; i < q.nR(); ++i)
                for (int j = 0; j < q.nz(); ++j)
                    q(k, i, j) = (1.0 + 0.5 * std::sin(phase + 0.7 * i + 1.3 * j + 0.4 * k)) * std::exp(-0.1 * k);
    }

} // namespace

int main() {
    const double tolerance = 1e-14;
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

    // Diffusion, rigidity-dependent and uniform.
    {
        cr_diffusion::Solver solver(grid, Rg, model, 0.01);
        Field3D a(grid, Rg), b(grid, Rg);
        fill(a, 0.0); fill(b, 0.0);
        for (int step = 0; step < 5; ++step) { solver.advance(a); diffusion_reference(solver.tables(), b); }
        check(difference(a, b) < tolerance, "diffusion");
        cr_diffusion::Solver uniform(grid, 0.02, 0.01);
        fill(a, 1.0); fill(b, 1.0);
        for (int step = 0; step < 5; ++step) { uniform.advance(a); diffusion_reference(uniform.tables(), b); }
        check(difference(a, b) < tolerance, "uniform diffusion");
    }

    // Advection, every scheme combination, plus a pure vertical wind (radial skipped).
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
                            check(difference(a, b) < tolerance, "advection");
                            ++cases;
                        }
        check(cases == 36, "advection case count");
    }

    // Momentum with nonuniform divergence (many systems) and outflow boundaries.
    {
        cr_momentum::Solver solver(grid, Rg, vr, vz, model, 0.01, cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
        check(solver.tables().nsystems > 1, "momentum system count");
        Field3D a(grid, Rg), b(grid, Rg);
        fill(a, 3.0); fill(b, 3.0);
        for (int step = 0; step < 5; ++step) { solver.advance(a); momentum_reference(solver.tables(), b); }
        check(difference(a, b) < tolerance, "momentum");
    }

    // Nuclear: full network, and a reordered subset with nonuniform gas.
    {
        using cross_section::Isotope;
        Field2D gas(grid);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                gas(i, j) = 1e6 * (1.0 + 0.3 * std::cos(i * j));
        const std::vector<std::vector<Isotope>> sets = {
            {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12, Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7},
            {Isotope::B11, Isotope::C12, Isotope::Be7, Isotope::O16},
        };
        for (const auto &isotopes : sets) {
            cr_nuclear::Solver solver(grid, Rg, gas, isotopes, 1e-6, 1.0); // Gamma*dt ~ 0.3
            std::vector<Field3D> a(isotopes.size(), Field3D(grid, Rg)), b(isotopes.size(), Field3D(grid, Rg));
            for (std::size_t s = 0; s < isotopes.size(); ++s) { fill(a[s], 4.0 + s); fill(b[s], 4.0 + s); }
            for (int step = 0; step < 5; ++step) { solver.advance(a); nuclear_reference(solver.tables(), b); }
            for (std::size_t s = 0; s < isotopes.size(); ++s)
                check(difference(a[s], b[s]) < tolerance, "nuclear");
        }
    }

    std::cout << "Tables: diffusion (rigidity-dependent, uniform), advection (36 scheme/wind cases), momentum (outflow, multiple systems) and nuclear (network, reordered subset) reproduce the CPU solvers.\n";
}

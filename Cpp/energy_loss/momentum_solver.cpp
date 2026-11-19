#include "momentum_solver.hpp"

#include <algorithm>
#include <map>

#ifdef _OPENMP
#include <omp.h>
#endif

namespace cr_momentum {

    Solver::Solver(const SpatialGrid &grid, const RgGrid &Rg, const Field2D &vR, const Field2D &vZ, const cr_diffusion::DiffusionModel &model, double dt, Boundary lower, Boundary upper)
        : nR_(grid.nR()), nz_(grid.nz()), n_(Rg.size()), dt_(dt), lower_boundary_(lower), upper_boundary_(upper),
          divergence_(static_cast<std::size_t>(nR_) * nz_), faces_(n_ + 1), widths_(n_), diff_left_(n_ + 1, 0.0), diff_right_(n_ + 1, 0.0),
          runs_(nR_) {
        for (int k = 0; k <= n_; ++k) {
            faces_[k] = Rg.face(k);
        }
        for (int k = 0; k < n_; ++k) {
            widths_[k] = Rg.width(k);
        }

        // Interior diffusive flux: J_k = diff_left[k]*q[k-1] - diff_right[k]*q[k].
        for (int k = 1; k < n_; ++k) {
            const double conductance = faces_[k] * faces_[k] * model.rigidity_coefficient(faces_[k]) / Rg.center_distance(k - 1);
            diff_left_[k] = conductance / (Rg.center(k - 1) * Rg.center(k - 1));
            diff_right_[k] = conductance / (Rg.center(k) * Rg.center(k));
        }
        // Conservative cylindrical divergence; use annular volume, not the
        // volume-centroid coordinate in the radial denominator.
        for (int i = 0; i < nR_; ++i) {
            for (int j = 0; j < nz_; ++j) {
                const double div = (
                    grid.radial_face_area(i + 1, j) * vR(i + 1, j)
                    - grid.radial_face_area(i, j) * vR(i, j)
                    + grid.vertical_face_area(i) * (vZ(i, j + 1) - vZ(i, j))
                ) / grid.volume(i, j);
                divergence_[static_cast<std::size_t>(i) * nz_ + j] = div;
            }
        }

        // The rigidity coefficients are spatially uniform, so the CN matrix depends
        // only on the local divergence. Factor each distinct matrix once.
        std::map<double, int> system_index;
        for (int i = 0; i < nR_; ++i) {
            for (int j = 0; j < nz_; ++j) {
                const double div = divergence_[static_cast<std::size_t>(i) * nz_ + j];
                auto [it, inserted] = system_index.try_emplace(div, static_cast<int>(systems_.size()));
                if (inserted)
                    systems_.push_back(build_system(div));
                std::vector<Run> &row = runs_[i];
                if (!row.empty() && row.back().system == it->second && row.back().end == j)
                    ++row.back().end;
                else
                    row.push_back({j, j + 1, it->second});
            }
        }
        work_.emplace_back(static_cast<std::size_t>(n_) * nz_);
    }

    // Assemble (I - dt/2 L) and (I + dt/2 L) for one spatial cell, with
    // L q = -(J_right - J_left)/width and shared face fluxes
    // J_k = left*q_(k-1) + right*q_k. Then factor the implicit matrix.
    Solver::System Solver::build_system(double divergence) const {
        const double half_dt = 0.5 * dt_;
        // dRg/dt = adiabatic_rate*Rg: expansion cools, compression heats.
        const double adiabatic_rate = -divergence / 3.0;
        // Rows of half_dt*L: sub-, main and super-diagonal.
        std::vector<double> a(n_, 0.0), b(n_, 0.0), c(n_, 0.0);
        for (int k = 1; k < n_; ++k) {
            const double velocity = adiabatic_rate * faces_[k];
            const double left = std::max(velocity, 0.0) + diff_left_[k];
            const double right = std::min(velocity, 0.0) - diff_right_[k];
            b[k - 1] -= half_dt * left / widths_[k - 1];
            c[k - 1] -= half_dt * right / widths_[k - 1];
            a[k] += half_dt * left / widths_[k];
            b[k] += half_dt * right / widths_[k];
        }
        // Only the outgoing adiabatic velocity leaves through a boundary face;
        // diffusion and incoming flux remain zero.
        if (lower_boundary_ == Boundary::Outflow)
            b[0] -= half_dt * (-std::min(adiabatic_rate * faces_[0], 0.0)) / widths_[0];
        if (upper_boundary_ == Boundary::Outflow)
            b[n_ - 1] -= half_dt * std::max(adiabatic_rate * faces_[n_], 0.0) / widths_[n_ - 1];

        System system;
        system.lower = a;
        system.upper = c;
        system.diagonal.resize(n_);
        for (int k = 0; k < n_; ++k)
            system.diagonal[k] = 1.0 + b[k];

        // Thomas factors of I - half_dt*L: sub = -a, diag = 1 - b, super = -c.
        system.sub.resize(n_);
        system.cp.resize(n_);
        system.inverse_pivot.resize(n_);
        for (int k = 0; k < n_; ++k) {
            system.sub[k] = -a[k];
            const double pivot = (1.0 - b[k]) - (k > 0 ? system.sub[k] * system.cp[k - 1] : 0.0);
            system.inverse_pivot[k] = 1.0 / pivot;
            system.cp[k] = k + 1 < n_ ? -c[k] * system.inverse_pivot[k] : 0.0;
        }
        return system;
    }

    Solver::Tables Solver::tables() const {
        Tables t;
        t.nR = nR_;
        t.nz = nz_;
        t.n = n_;
        t.nsystems = static_cast<int>(systems_.size());
        for (const System &s : systems_) {
            t.lower.insert(t.lower.end(), s.lower.begin(), s.lower.end());
            t.diagonal.insert(t.diagonal.end(), s.diagonal.begin(), s.diagonal.end());
            t.upper.insert(t.upper.end(), s.upper.begin(), s.upper.end());
            t.sub.insert(t.sub.end(), s.sub.begin(), s.sub.end());
            t.cp.insert(t.cp.end(), s.cp.begin(), s.cp.end());
            t.inverse_pivot.insert(t.inverse_pivot.end(), s.inverse_pivot.begin(), s.inverse_pivot.end());
        }
        t.cell_system.assign(static_cast<std::size_t>(nR_) * nz_, 0);
        for (int i = 0; i < nR_; ++i)
            for (const Run &run : runs_[i])
                for (int j = run.begin; j < run.end; ++j)
                    t.cell_system[static_cast<std::size_t>(i) * nz_ + j] = run.system;
        return t;
    }

    void Solver::advance(Field3D &q) {
        // Caller supplies a density matching the construction grids.
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), nR_);
        while (work_.size() < static_cast<std::size_t>(threads)) {
            work_.emplace_back(static_cast<std::size_t>(n_) * nz_);
        }
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int i = 0; i < nR_; ++i) {
#ifdef _OPENMP
            std::vector<double> &work = work_[omp_get_thread_num()];
#else
            std::vector<double> &work = work_.front();
#endif
            // Solve every z cell of a run together: z is contiguous in memory,
            // so the inner loops are unit stride and vectorize.
            for (const Run &run : runs_[i]) {
                const System &sys = systems_[run.system];
                const int j0 = run.begin, j1 = run.end;
                // Explicit half step: rhs = (I + dt/2 L) q_old.
                for (int k = 0; k < n_; ++k) {
                    double *rhs = work.data() + static_cast<std::size_t>(k) * nz_;
                    const double *qc = &q(k, i, 0);
                    const double d = sys.diagonal[k];
                    for (int j = j0; j < j1; ++j)
                        rhs[j] = d * qc[j];
                    if (k > 0) {
                        const double *qm = &q(k - 1, i, 0);
                        const double l = sys.lower[k];
                        for (int j = j0; j < j1; ++j)
                            rhs[j] += l * qm[j];
                    }
                    if (k + 1 < n_) {
                        const double *qp = &q(k + 1, i, 0);
                        const double u = sys.upper[k];
                        for (int j = j0; j < j1; ++j)
                            rhs[j] += u * qp[j];
                    }
                }
                // Forward elimination with cached factors.
                for (int k = 0; k < n_; ++k) {
                    double *y = work.data() + static_cast<std::size_t>(k) * nz_;
                    const double ip = sys.inverse_pivot[k];
                    if (k == 0) {
                        for (int j = j0; j < j1; ++j)
                            y[j] *= ip;
                    } else {
                        const double *ym = y - nz_;
                        const double s = sys.sub[k];
                        for (int j = j0; j < j1; ++j)
                            y[j] = (y[j] - s * ym[j]) * ip;
                    }
                }
                // Back substitution directly into the density.
                {
                    const double *y = work.data() + static_cast<std::size_t>(n_ - 1) * nz_;
                    double *x = &q(n_ - 1, i, 0);
                    for (int j = j0; j < j1; ++j)
                        x[j] = y[j];
                }
                for (int k = n_ - 2; k >= 0; --k) {
                    const double *y = work.data() + static_cast<std::size_t>(k) * nz_;
                    double *x = &q(k, i, 0);
                    const double *xp = &q(k + 1, i, 0);
                    const double cp = sys.cp[k];
                    for (int j = j0; j < j1; ++j)
                        x[j] = y[j] - cp * xp[j];
                }
            }
        }
    }

} // namespace cr_momentum

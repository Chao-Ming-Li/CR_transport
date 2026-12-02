#include "momentum_solver.hpp"

#include <algorithm>
#include <cmath>

#ifdef _OPENMP
#include <omp.h>
#endif

namespace cr_momentum {

    Solver::Solver(const SpatialGrid &grid, const RgGrid &Rg, const Field2D &vR, const Field2D &vZ, const cr_diffusion::DiffusionModel &model, double dt, Boundary lower, Boundary upper)
        : nR_(grid.nR()), nz_(grid.nz()), n_(Rg.size()), dt_(dt), lower_boundary_(lower), upper_boundary_(upper),
          diffusion_(n_), shifts_(static_cast<std::size_t>(nR_) * nz_), faces_(n_ + 1), widths_(n_), diff_left_(n_ + 1, 0.0), diff_right_(n_ + 1, 0.0) {
        work_.emplace_back(n_);
        for (int k = 0; k <= n_; ++k) {
            faces_[k] = Rg.face(k);
        }
        for (int k = 0; k < n_; ++k) {
            widths_[k] = Rg.width(k);
        }

        // Interior diffusive flux: J_k = diff_left[k]*q[k-1] - diff_right[k]*q[k].
        for (int k = 1; k < n_; ++k) {
            const double conductance = faces_[k] * faces_[k] * model.rigidity_coefficient(faces_[k]) / Rg.center_distance(k - 1);
            has_diffusion_ |= conductance != 0.0;
            diff_left_[k] = conductance / (Rg.center(k - 1) * Rg.center(k - 1));
            diff_right_[k] = conductance / (Rg.center(k) * Rg.center(k));
        }
        diffusion_ = build_diffusion();
        // Conservative cylindrical divergence; use annular volume, not the
        // volume-centroid coordinate in the radial denominator.
        for (int i = 0; i < nR_; ++i) {
            for (int j = 0; j < nz_; ++j) {
                const double div = (
                    grid.radial_face_area(i + 1, j) * vR(i + 1, j)
                    - grid.radial_face_area(i, j) * vR(i, j)
                    + grid.vertical_face_area(i) * (vZ(i, j + 1) - vZ(i, j))
                ) / grid.volume(i, j);
                const double rate = -div / 3.0;
                shifts_[static_cast<std::size_t>(i) * nz_ + j] = rate * dt / Rg.log_width(0);
            }
        }
    }

    Solver::System Solver::build_diffusion() const {
        System system(n_);
        const double half_dt = 0.5 * dt_;
        std::vector<double> diagonal(n_, 1.0);
        for (int k = 1; k < n_; ++k) {
            const double left = system.left[k] = diff_left_[k];
            const double right = system.right[k] = -diff_right_[k];
            diagonal[k - 1] += half_dt * left / widths_[k - 1];
            system.upper[k - 1] = half_dt * right / widths_[k - 1];
            system.multiplier[k] = -half_dt * left / widths_[k];
            diagonal[k] -= half_dt * right / widths_[k];
        }
        for (int k = 0; k < n_; ++k) {
            if (k > 0) {
                system.multiplier[k] /= diagonal[k - 1];
                diagonal[k] -= system.multiplier[k] * system.upper[k - 1];
            }
            system.inverse_pivot[k] = 1.0 / diagonal[k];
        }
        return system;
    }

    // On the uniform log grid, bin masses are proportional to dn/dln(R).
    // A translated donor overlaps at most two bins, even for multi-bin shifts.
    void Solver::remap(Field3D &q, int i, int j, double shift, std::vector<double> &mass) const {
        if (shift == 0.0) return;
        shift = std::clamp(shift, -double(n_), double(n_));
        const int offset = static_cast<int>(std::floor(shift));
        const double fraction = shift - offset;
        for (int k = 0; k < n_; ++k) mass[k] = q(k,i,j) * widths_[k];
        for (int k = 0; k < n_; ++k) q(k,i,j) = 0.0;
        auto deposit = [&](long long dest, double amount) {
            if (dest < 0 && lower_boundary_ == Boundary::Outflow) return;
            if (dest >= n_ && upper_boundary_ == Boundary::Outflow) return;
            const int k = static_cast<int>(std::clamp(dest, 0LL, static_cast<long long>(n_-1)));
            q(k,i,j) += amount / widths_[k];
        };
        for (int k = 0; k < n_; ++k) {
            double slope = 0.0;
            if (k > 0 && k+1 < n_) {
                const double left = mass[k] - mass[k-1];
                const double right = mass[k+1] - mass[k];
                if ((left > 0 && right > 0) || (left < 0 && right < 0))
                    slope = 2.0 * (left / (left + right)) * right;
            }
            const double correction = 0.5 * fraction * (1.0 - fraction) * slope;
            const long long dest = static_cast<long long>(k) + offset;
            deposit(dest, (1.0 - fraction) * mass[k] - correction);
            deposit(dest+1, fraction * mass[k] + correction);
        }
    }

    void Solver::advance(Field3D &q) {
        const double half_dt = 0.5 * dt_;
        // Caller supplies a density matching the construction grids.
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), nR_);
        while (work_.size() < static_cast<std::size_t>(threads)) {
            work_.emplace_back(n_);
        }
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int i = 0; i < nR_; ++i) {
#ifdef _OPENMP
            auto &rhs = work_[omp_get_thread_num()];
#else
            auto &rhs = work_.front();
#endif
            for (int j = 0; j < nz_; ++j) {
                const double shift = shifts_[static_cast<std::size_t>(i) * nz_ + j];
                if (!has_diffusion_) {
                    remap(q, i, j, shift, rhs);
                    continue;
                }
                remap(q, i, j, 0.5 * shift, rhs);
                const System &system = diffusion_;
                for (int k = 0; k < n_; ++k) {
                    rhs[k] = q(k, i, j);
                }

                // Shared face flux J_k = left*q_(k-1) + right*q_k.
                // CN: (I - dt*L/2) q_new = (I + dt*L/2) q_old.
                // Use each shared flux with opposite signs in adjoining cells.
                for (int k = 1; k < n_; ++k) {
                    const double old_flux = system.left[k] * q(k - 1, i, j) + system.right[k] * q(k, i, j);
                    rhs[k - 1] -= half_dt * old_flux / widths_[k - 1];
                    rhs[k] += half_dt * old_flux / widths_[k];
                }
                for (int k = 1; k < n_; ++k)
                    rhs[k] -= system.multiplier[k] * rhs[k - 1];
                rhs.back() *= system.inverse_pivot.back();
                for (int k = n_ - 2; k >= 0; --k)
                    rhs[k] = (rhs[k] - system.upper[k] * rhs[k + 1]) * system.inverse_pivot[k];
                for (int k = 0; k < n_; ++k) {
                    q(k, i, j) = rhs[k];
                }
                remap(q, i, j, 0.5 * shift, rhs);
            }
        }
    }

    Solver::Tables Solver::tables() const {
        Tables t;
        t.nR = nR_;
        t.nz = nz_;
        t.n = n_;
        t.dt = dt_;
        t.lower = lower_boundary_;
        t.upper_boundary = upper_boundary_;
        t.has_diffusion = has_diffusion_;
        t.shifts = shifts_;
        t.widths = widths_;
        t.left = diffusion_.left;
        t.right = diffusion_.right;
        t.multiplier = diffusion_.multiplier;
        t.upper = diffusion_.upper;
        t.inverse_pivot = diffusion_.inverse_pivot;
        return t;
    }

} // namespace cr_momentum

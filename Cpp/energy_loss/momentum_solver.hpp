#pragma once

#include "field.hpp"
#include "initialization.hpp"

namespace cr_momentum {

    enum class Boundary {
        ZeroFlux,
        Outflow // Adiabatic outflow only; no inflow, zero diffusive flux.
    };

    // Evolves the cell-average q = dn/dRg at fixed spatial positions:
    // dq/dt = -dJ/dRg,
    // J = -(div(v)/3)*Rg*q - Rg^2*Dpp*d(q/Rg^2)/dRg.
    // Units: kpc, yr, GV; Dpp denotes D_RgRg in GV^2/yr.
    // Upwind adiabatic flux, two-point diffusion, Crank-Nicolson in time.
    // CN does not guarantee nonnegative densities for arbitrary timesteps.
    // Face coefficients are spatially uniform and computed from the model at construction.
    // Set vA=0 in the model to disable rigidity diffusion.
    // Grid, wind, dt and coefficients are fixed snapshots. Reconstruct when
    // they change. Reuses line storage; an instance is for sequential calls.
    class Solver {
    public:
        Solver(const SpatialGrid &grid, const RgGrid &Rg, const Field2D &vR, const Field2D &vZ, const cr_diffusion::DiffusionModel &model, double dt, Boundary lower = Boundary::ZeroFlux, Boundary upper = Boundary::ZeroFlux);
        // Updates physical spatial cells only; spatial ghosts are untouched.
        void advance(Field3D &q);

        // Plain copies of the cached CN systems, for other backends (CUDA).
        // System arrays are [system*n + k]; cell_system is [i*nz + j].
        struct Tables {
            int nR, nz, n, nsystems;
            std::vector<double> lower, diagonal, upper; // Explicit (I + dt/2 L) rows.
            std::vector<double> sub, cp, inverse_pivot; // Thomas factors of (I - dt/2 L).
            std::vector<int> cell_system;
        };
        Tables tables() const;

    private:
        int nR_, nz_, n_;
        double dt_;
        Boundary lower_boundary_, upper_boundary_;
        std::vector<double> divergence_; // [R][z], in yr^-1.
        std::vector<double> faces_, widths_; // Rigidity faces and linear bin widths, GV.
        std::vector<double> diff_left_, diff_right_; // Interior diffusive face-flux coefficients.
        // Cells sharing one divergence share one CN system. Each class caches
        // the explicit (I + dt/2 L) rows and the Thomas factors of (I - dt/2 L).
        struct System {
            std::vector<double> lower, diagonal, upper; // Explicit operator rows.
            std::vector<double> sub, cp, inverse_pivot; // Implicit Thomas factors.
        };
        System build_system(double divergence) const;
        std::vector<System> systems_;
        // Per radial row: maximal runs [begin, end) of z cells sharing a system.
        struct Run {
            int begin, end, system;
        };
        std::vector<std::vector<Run>> runs_;
        std::vector<std::vector<double>> work_; // Per-thread [rigidity][z] line storage.
    };

} // namespace cr_momentum

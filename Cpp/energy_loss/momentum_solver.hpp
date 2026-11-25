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
    // Van Leer PLM translation in log rigidity; Strang split around CN diffusion.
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

    private:
        int nR_, nz_, n_;
        double dt_;
        Boundary lower_boundary_, upper_boundary_;
        struct System {
            explicit System(int n) : left(n), right(n), multiplier(n), upper(n), inverse_pivot(n) {}
            std::vector<double> left, right, multiplier, upper, inverse_pivot;

        };
        System diffusion_;
        bool has_diffusion_ = false;
        std::vector<double> shifts_;
        std::vector<double> faces_, widths_, diff_left_, diff_right_;
        System build_diffusion() const;
        void remap(Field3D &q, int i, int j, double shift, std::vector<double> &mass) const;
        std::vector<std::vector<double>> work_;
    };

} // namespace cr_momentum

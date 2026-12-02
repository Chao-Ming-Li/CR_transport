#pragma once

#include "field.hpp"
#include "initialization.hpp"

// Ported from advection_grid/CR_advection.hpp. Spatial units: kpc, yr.
// Field3D overloads evolve independent rigidity planes in parallel with OpenMP.
// Caller supplies matching grids; instances are sequential.

namespace cr_advection {

    enum class Reconstruction { Constant, PLM };
    enum class Limiter { Minmod, VanLeer, MC };
    enum class TimeIntegrator { Euler, SSPRK2 };
    enum class Splitting { Unsplit, RadialThenVertical };

    struct Options {
        Reconstruction reconstruction = Reconstruction::PLM;
        Limiter limiter = Limiter::VanLeer;
        TimeIntegrator integrator = TimeIntegrator::SSPRK2;
        Splitting splitting = Splitting::Unsplit;
    };

    // Conservative cylindrical transport of a nonnegative cell-average density.
    // Velocities are face fields copied at construction, together with a fixed dt.
    // Lower faces are reflecting (zero flux); outer ghost cells are zero,
    // as in the legacy solver.
    // Caller supplies a stable dt. No density clipping or automatic timestep
    // selection is performed. Input dimensions and timestep are validated.
    // Constant reconstruction ignores limiter. RadialThenVertical supports Euler
    // only and reproduces the legacy sequential directional update.
    // VanLeer uses sign-aware slopes without the legacy absolute 1e-12 offset.
    // Owns grid/velocity snapshots and reusable stage/RHS/flux storage.
    // Construct a new solver when the grid, velocities, timestep or options change.
    // Each instance is intended for sequential use; construct separate instances
    // for concurrent calls.
    class Solver {
    public:
        Solver(const SpatialGrid &grid, const Field2D &vR, const Field2D &vZ, double dt, const Options &options = {});
        void advance(Field2D &density);
        void advance(Field3D &density);

        // Plain copies of every grid quantity advance() uses, for other backends
        // (CUDA). They are the exact doubles advance() forms, so a backend that
        // repeats its arithmetic reproduces it bit for bit:
        //   face value: dl = left_spacing[f], dr = right_spacing[f],
        //     sl = (c-l)/dl, sr = (r-c)/dr, sc = (r-l)/(dl+dr), reconstructed = c + slope*offset[f];
        //   radial flux = radial_face[i]*vR*value; vertical flux = vZ*value;
        //   L(n) = 0 - (fr(i+1)-fr(i))/radial_volume[i] - (fz(j+1)-fz(j))/vertical_width[j].
        // Side arrays are indexed by face f, size n+1 (entry 0 unused); "positive"
        // is the upwind cell f-1 (velocity >= 0), "negative" the cell f.
        // Velocities keep the Field2D storage layout, including ghosts.
        struct Tables {
            int nR, nz;
            double dt;
            Options options;
            struct Side {
                std::vector<double> left_spacing, right_spacing, offset; // xc-xl, xr-xc, xf-xc.
            };
            Side radial_positive, radial_negative, vertical_positive, vertical_negative;
            std::vector<double> radial_face;    // R faces, size nR+1.
            std::vector<double> radial_volume;  // R_center*R_width, size nR.
            std::vector<double> vertical_width; // z widths, size nz.
            std::vector<double> vR, vZ;         // Field2D data with ghosts.
            int vR_stride, vZ_stride;           // Row length (z samples + 2*NG).
        };
        Tables tables() const;

    private:
        struct Workspace {
            explicit Workspace(const SpatialGrid &grid);
            Field2D stage, rhs, fr, fz, plane;
        };
        void advance_plane(Field2D &density, Workspace &work);
        void euler_step(Workspace &work, bool radial, bool vertical);
        SpatialGrid grid_;
        Options options_;
        Field2D vR_, vZ_;
        double dt_;
        std::vector<Workspace> work_;
    };

} // namespace cr_advection

namespace cr_diffusion {

    // Spatially uniform isotropic diffusion: dn/dt = (1/R)d_R(R D d_R n) + d_z(D d_z n).
    // Peaceman–Rachford Crank–Nicolson ADI: implicit R/explicit z, then
    // implicit z/explicit R. Lower faces have zero flux. Absorbing outer
    // boundaries use zero ghost-cell density, matching the advection convention.
    // D is in kpc^2/yr; dt is in yr. Caller supplies finite, nonnegative values.
    // The model overload uses D(Rg) at each rigidity center.
    // Second-order in time for fixed D. CN is not positivity preserving at large
    // timesteps; signed results are retained without clipping. No source/loss terms.
    // Fixed reflecting lower and absorbing outer boundaries.
    // Fixed grids, coefficients and dt. Construct a new solver when these change.
    // Shares cached Thomas factors across threads and reuses separate workspaces.
    class Solver {
    public:
        Solver(const SpatialGrid &grid, double D, double dt);
        // Cache separate ADI factors at each rigidity center. Field3D only.
        Solver(const SpatialGrid &grid, const RgGrid &Rg, const DiffusionModel &model, double dt);
        void advance(Field2D &density);
        void advance(Field3D &density);

        // Plain copies of the cached ADI coefficients, for other backends (CUDA).
        // Per rigidity bin k: radial arrays [k*nR + i], vertical arrays [k*nz + j].
        // A uniform-D solver reports nrigidity = 1 and uniform = true.
        // active is false when advance() returns without touching the density.
        struct Tables {
            int nR, nz, nrigidity;
            bool uniform, active;
            double half_dt;
            std::vector<double> radial_lower, radial_upper, radial_a, radial_cp, radial_inverse_pivot;
            std::vector<double> vertical_lower, vertical_upper, vertical_a, vertical_cp, vertical_inverse_pivot;
        };
        Tables tables() const;

    private:
        struct Axis {
            std::vector<double> lower, upper, a, cp, inverse_pivot;
            explicit Axis(int n);
            void factor(double half_dt);
            void solve(double *line) const; // In place; length = number of cells.
        };
        SpatialGrid grid_;
        double D_, half_dt_;
        Axis radial_, vertical_;
        std::vector<Axis> rigidity_radial_, rigidity_vertical_;
        void initialize_axis(Axis &axis, double D, bool radial);
        // Per-thread ADI intermediate state; planes are advanced in place.
        struct Workspace {
            explicit Workspace(const SpatialGrid &grid);
            Field2D intermediate;
        };
        // plane: first stored value of a ghosted [R][z] plane (Field2D or Field3D layout).
        void advance_plane(double *plane, const Axis &radial, const Axis &vertical, Workspace &work);
        std::vector<Workspace> work_;
    };

} // namespace cr_diffusion

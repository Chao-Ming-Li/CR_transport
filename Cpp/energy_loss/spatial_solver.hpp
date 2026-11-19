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

        // Plain copies of every cached coefficient used by advance(), for other
        // backends (CUDA). Arrays are indexed by face f, size n+1; entry 0 unused.
        // Velocities keep the Field2D storage layout, including ghosts.
        struct Tables {
            int nR, nz;
            double dt;
            Options options;
            bool radial_active, vertical_active;
            struct Side {
                std::vector<double> inverse_left, inverse_right, inverse_central, offset;
            };
            Side radial_positive, radial_negative, vertical_positive, vertical_negative;
            std::vector<double> radial_face;            // R faces, size nR+1.
            std::vector<double> inverse_radial_volume;  // 1/(R_center*width), size nR.
            std::vector<double> inverse_vertical_width; // 1/dz, size nz.
            std::vector<double> vR, vZ;                 // Field2D data with ghosts.
            int vR_stride, vZ_stride;                   // Row length (z samples + 2*NG).
        };
        Tables tables() const;

    private:
        struct Workspace {
            explicit Workspace(const SpatialGrid &grid);
            Field2D stage, rhs, fr, fz, plane;
        };
        // Fixed PLM geometry for one axis, indexed by face. For each upwind
        // direction: inverse left/right/central spacings around the upwind
        // cell and the offset from its reconstruction point to the face.
        struct AxisGeometry {
            struct Side {
                std::vector<double> inverse_left, inverse_right, inverse_central, offset;
            };
            Side positive, negative; // velocity >= 0 and velocity < 0.
        };
        void advance_plane(Field2D &density, Workspace &work);
        void euler_step(Workspace &work, bool radial, bool vertical);
        template <Limiter L>
        void spatial_operator(Field2D &n, Workspace &work, bool radial, bool vertical) const;
        SpatialGrid grid_;
        Options options_;
        Field2D vR_, vZ_;
        double dt_;
        bool radial_active_, vertical_active_; // False when that velocity vanishes everywhere.
        AxisGeometry radial_geometry_, vertical_geometry_;
        std::vector<double> radial_face_, inverse_radial_volume_, inverse_vertical_width_;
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
        struct Tables {
            int nR, nz, nrigidity;
            bool uniform;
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
            void solve(std::vector<double> &line) const;
        };
        SpatialGrid grid_;
        double D_, half_dt_;
        Axis radial_, vertical_;
        std::vector<Axis> rigidity_radial_, rigidity_vertical_;
        void initialize_axis(Axis &axis, double D, bool radial);
        struct Workspace {
            explicit Workspace(const SpatialGrid &grid);
            Field2D initial, intermediate, result, plane;
            std::vector<double> line;
        };
        void advance_plane(Field2D &density, const Axis &radial, const Axis &vertical, Workspace &work);
        std::vector<Workspace> work_;
    };

} // namespace cr_diffusion

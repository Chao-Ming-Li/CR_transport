#include "spatial_solver.hpp"

#include <algorithm>
#include <cmath>
#include <stdexcept>

#ifdef _OPENMP
#include <omp.h>
#endif

namespace {

    void apply_boundary_conditions(Field2D &ndis) {
        for (int i = -Field2D::NG; i < ndis.nR() + Field2D::NG; i++) {
            ndis(i, ndis.nz()) = 0.0;     // ghost cell in upper absorbing boundary in z
            ndis(i, ndis.nz() + 1) = 0.0; // ghost cell in upper absorbing boundary in z
            ndis(i, -1) = ndis(i, 0);     // ghost cell in lower reflecting boundary in z
            ndis(i, -2) = ndis(i, 1);     // ghost cell in lower reflecting boundary in z
        }
        for (int j = -Field2D::NG; j < ndis.nz() + Field2D::NG; j++) {
            ndis(ndis.nR(), j) = 0.0;     // ghost cell in outer absorbing boundary in R
            ndis(ndis.nR() + 1, j) = 0.0; // ghost cell in outer absorbing boundary in R
            ndis(-1, j) = ndis(0, j);     // ghost cell in inner reflecting boundary in R
            ndis(-2, j) = ndis(1, j);     // ghost cell in inner reflecting boundary in R
        }
    }

} // namespace

namespace cr_advection {

    Solver::Workspace::Workspace(const SpatialGrid &grid)
        : stage(grid), rhs(grid), fr(grid, Field2D::Location::RadialFace),
          fz(grid, Field2D::Location::VerticalFace), plane(grid) {}


    Solver::Solver(const SpatialGrid &grid, const Field2D &vR, const Field2D &vZ, double dt, const Options &options)
        : grid_(grid), options_(options), vR_(vR), vZ_(vZ), dt_(dt), radial_active_(false), vertical_active_(false) {
        work_.emplace_back(grid);
        if (!vR.matches(grid, Field2D::Location::RadialFace) || !vZ.matches(grid, Field2D::Location::VerticalFace))
            throw std::invalid_argument("Advection velocities must match the grid");
        if (!std::isfinite(dt) || dt < 0.0)
            throw std::invalid_argument("Advection timestep must be finite and nonnegative");
        for (double v : vR_.data) {
            if (!std::isfinite(v))
                throw std::invalid_argument("Radial velocity must be finite");
        }
        for (double v : vZ_.data) {
            if (!std::isfinite(v))
                throw std::invalid_argument("Vertical velocity must be finite");
        }
        // Faces with zero velocity carry zero flux, so a direction whose
        // velocity vanishes on every physical face can be skipped exactly.
        for (int i = 1; i <= grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                radial_active_ = radial_active_ || vR_(i, j) != 0.0;
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j)
                vertical_active_ = vertical_active_ || vZ_(i, j) != 0.0;

        // Reconstruction coordinates include two ghost layers: radial volume
        // centroids (reflected across boundaries) and z cell centers.
        const auto build = [](AxisGeometry &geometry, int n, auto coordinate, auto face) {
            for (AxisGeometry::Side *side : {&geometry.positive, &geometry.negative}) {
                side->inverse_left.assign(n + 1, 0.0);
                side->inverse_right.assign(n + 1, 0.0);
                side->inverse_central.assign(n + 1, 0.0);
                side->offset.assign(n + 1, 0.0);
            }
            for (int f = 1; f <= n; ++f) {
                for (int positive = 0; positive < 2; ++positive) {
                    AxisGeometry::Side &side = positive ? geometry.positive : geometry.negative;
                    const int cell = positive ? f - 1 : f;
                    const double xc = coordinate(cell), xl = coordinate(cell - 1), xr = coordinate(cell + 1);
                    side.inverse_left[f] = 1.0 / (xc - xl);
                    side.inverse_right[f] = 1.0 / (xr - xc);
                    side.inverse_central[f] = 1.0 / (xr - xl);
                    side.offset[f] = face(f) - xc;
                }
            }
        };
        build(radial_geometry_, grid.nR(), [&](int i) { return grid.radial_centroid(i); }, [&](int f) { return grid.R().face(f); });
        build(vertical_geometry_, grid.nz(), [&](int j) { return grid.z().center(j); }, [&](int f) { return grid.z().face(f); });
        radial_face_.resize(grid.nR() + 1);
        for (int i = 0; i <= grid.nR(); ++i)
            radial_face_[i] = grid.R().face(i);
        inverse_radial_volume_.resize(grid.nR());
        for (int i = 0; i < grid.nR(); ++i)
            inverse_radial_volume_[i] = 1.0 / (grid.R().center(i) * grid.R().width(i));
        inverse_vertical_width_.resize(grid.nz());
        for (int j = 0; j < grid.nz(); ++j)
            inverse_vertical_width_[j] = 1.0 / grid.z().width(j);
    }

    namespace {

        template <Limiter L>
        inline double limited_slope(double left, double center, double right) {
            if (!((left > 0 && right > 0) || (left < 0 && right < 0)))
                return 0.0;
            const double small = std::min(std::abs(left), std::abs(right));
            const double large = std::max(std::abs(left), std::abs(right));
            if constexpr (L == Limiter::Minmod)
                return std::copysign(small, left);
            else if constexpr (L == Limiter::VanLeer)
                return std::copysign(small * (2.0 / (1.0 + small / large)), left);
            else
                return std::copysign(std::min(2.0 * small, std::abs(center)), left);
        }

        // Upwind-cell PLM reconstruction at a face from three neighboring cell
        // averages, limited to the range of the two cells sharing the face.
        template <Limiter L>
        inline double plm_face(double left_value, double center_value, double right_value, double inverse_left, double inverse_right, double inverse_central, double offset, bool positive) {
            const double sl = (center_value - left_value) * inverse_left;
            const double sr = (right_value - center_value) * inverse_right;
            const double sc = (right_value - left_value) * inverse_central;
            const double reconstructed = center_value + limited_slope<L>(sl, sc, sr) * offset;
            const double neighbor = positive ? right_value : left_value;
            return std::clamp(reconstructed, std::min(center_value, neighbor), std::max(center_value, neighbor));
        }

    } // namespace

    // Return L(n) in work.rhs, not a complete Euler update. Compute each shared face once.
    // L is ignored for constant reconstruction.
    template <Limiter L>
    void Solver::spatial_operator(Field2D &n, Workspace &work, bool radial, bool vertical) const {
        const SpatialGrid &g = grid_;
        const bool constant = options_.reconstruction == Reconstruction::Constant;
        Field2D &fr = work.fr, &fz = work.fz, &rhs = work.rhs;
        apply_boundary_conditions(n);
        if (radial) {
            // Radial faces: 1..nR, including the outer face Rf[nR].
            // Exclude Rf[0], where the inner boundary flux is zero.
            // Vertical indexes of radial faces: 0..nz-1.
            const AxisGeometry &geo = radial_geometry_;
            for (int i = 1; i <= g.nR(); ++i) {
                const double face = radial_face_[i];
                for (int j = 0; j < g.nz(); ++j) {
                    const double v = vR_(i, j);
                    const bool positive = v >= 0;
                    const int cell = positive ? i - 1 : i;
                    double value = n(cell, j);
                    if (!constant) {
                        const AxisGeometry::Side &s = positive ? geo.positive : geo.negative;
                        value = plm_face<L>(n(cell - 1, j), value, n(cell + 1, j), s.inverse_left[i], s.inverse_right[i], s.inverse_central[i], s.offset[i], positive);
                    }
                    fr(i, j) = face * v * value;
                }
            }
        }
        if (vertical) {
            const AxisGeometry &geo = vertical_geometry_;
            for (int i = 0; i < g.nR(); ++i) {
                const double *row = &n(i, 0);
                const double *vz = &vZ_(i, 0);
                double *flux = &fz(i, 0);
                for (int j = 1; j <= g.nz(); ++j) {
                    const double v = vz[j];
                    const bool positive = v >= 0;
                    const int cell = positive ? j - 1 : j;
                    double value = row[cell];
                    if (!constant) {
                        const AxisGeometry::Side &s = positive ? geo.positive : geo.negative;
                        value = plm_face<L>(row[cell - 1], value, row[cell + 1], s.inverse_left[j], s.inverse_right[j], s.inverse_central[j], s.offset[j], positive);
                    }
                    flux[j] = v * value;
                }
            }
        }
        for (int i = 0; i < g.nR(); ++i) {
            const double inverse_volume = inverse_radial_volume_[i];
            double *out = &rhs(i, 0);
            const double *fr_lower = &fr(i, 0), *fr_upper = &fr(i + 1, 0), *flux = &fz(i, 0);
            for (int j = 0; j < g.nz(); ++j) {
                double value = 0.0;
                if (radial)
                    value -= (fr_upper[j] - fr_lower[j]) * inverse_volume;
                if (vertical)
                    value -= (flux[j + 1] - flux[j]) * inverse_vertical_width_[j];
                out[j] = value;
            }
        }
    }

    // Euler stage: n <- n + dt * L(n), for the selected directions.
    void Solver::euler_step(Workspace &work, bool radial, bool vertical) {
        radial = radial && radial_active_;
        vertical = vertical && vertical_active_;
        if (!radial && !vertical) {
            apply_boundary_conditions(work.stage);
            return;
        }
        switch (options_.limiter) {
            case Limiter::Minmod: spatial_operator<Limiter::Minmod>(work.stage, work, radial, vertical); break;
            case Limiter::VanLeer: spatial_operator<Limiter::VanLeer>(work.stage, work, radial, vertical); break;
            case Limiter::MC: spatial_operator<Limiter::MC>(work.stage, work, radial, vertical); break;
        }
        for (int i = 0; i < grid_.nR(); ++i) {
            double *stage = &work.stage(i, 0);
            const double *rhs = &work.rhs(i, 0);
            for (int j = 0; j < grid_.nz(); ++j) {
                stage[j] += dt_ * rhs[j];
            }
        }
    }

    Solver::Tables Solver::tables() const {
        Tables t;
        t.nR = grid_.nR();
        t.nz = grid_.nz();
        t.dt = dt_;
        t.options = options_;
        t.radial_active = radial_active_;
        t.vertical_active = vertical_active_;
        const auto copy = [](const AxisGeometry::Side &from, Tables::Side &to) {
            to.inverse_left = from.inverse_left;
            to.inverse_right = from.inverse_right;
            to.inverse_central = from.inverse_central;
            to.offset = from.offset;
        };
        copy(radial_geometry_.positive, t.radial_positive);
        copy(radial_geometry_.negative, t.radial_negative);
        copy(vertical_geometry_.positive, t.vertical_positive);
        copy(vertical_geometry_.negative, t.vertical_negative);
        t.radial_face = radial_face_;
        t.inverse_radial_volume = inverse_radial_volume_;
        t.inverse_vertical_width = inverse_vertical_width_;
        t.vR = vR_.data;
        t.vZ = vZ_.data;
        t.vR_stride = vR_.nz() + 2 * Field2D::NG;
        t.vZ_stride = vZ_.nz() + 2 * Field2D::NG;
        return t;
    }

    void Solver::advance(Field2D &density) {
        if (!density.matches(grid_, Field2D::Location::Centroid))
            throw std::invalid_argument("Advection density must match the grid");
        if (dt_ == 0.0)
            return;
        advance_plane(density, work_.front());
    }

    void Solver::advance_plane(Field2D &density, Workspace &work) {
        const SpatialGrid &grid = grid_;
        const Options &opt = options_;
        Field2D &stage = work.stage;
        stage.data = density.data;
        if (opt.splitting == Splitting::RadialThenVertical) {
            euler_step(work, true, false);
            euler_step(work, false, true);
        } else {
            euler_step(work, true, true);
            if (opt.integrator == TimeIntegrator::SSPRK2) {
                euler_step(work, true, true);
                for (int i = 0; i < grid.nR(); ++i) {
                    for (int j = 0; j < grid.nz(); ++j) {
                        stage(i, j) = 0.5 * density(i, j) + 0.5 * stage(i, j);
                    }
                }
            }
        }
        apply_boundary_conditions(stage);
        density.data.swap(stage.data);
    }

    void Solver::advance(Field3D &density) {
        if (density.nR() != grid_.nR() || density.nz() != grid_.nz())
            throw std::invalid_argument("Advection density must match the grid");
        if (dt_ == 0.0)
            return;
        // Include ghosts in each copy; the 2D solver refreshes them in place.
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), density.nrigidity());
        while (work_.size() < static_cast<std::size_t>(threads)) {
            work_.emplace_back(grid_);
        }
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int k = 0; k < density.nrigidity(); ++k) {
#ifdef _OPENMP
            Workspace &work = work_[omp_get_thread_num()];
#else
            Workspace &work = work_.front();
#endif
            auto values = density.spatial_plane(k);
            std::copy(values.begin(), values.end(), work.plane.data.begin());
            advance_plane(work.plane, work);
            std::copy(work.plane.data.begin(), work.plane.data.end(), values.begin());
        }
    }

} // namespace cr_advection

namespace cr_diffusion {

    Solver::Axis::Axis(int n) : lower(n), upper(n), a(n), cp(n), inverse_pivot(n) {}

    // L(n)_k = lower_k*(n_(k-1)-n_k) + upper_k*(n_(k+1)-n_k).
    // Shared face conductances divided by cell volume ensure conservation.
    void Solver::initialize_axis(Axis &axis, double D, bool radial) {
        if (radial) {
            for (int i = 0; i < grid_.nR(); ++i) {
                // Annular volume divided by 2*pi*dz: (R_right^2-R_left^2)/2.
                const double radial_volume = grid_.R().center(i) * grid_.R().width(i);
                if (i > 0)
                    axis.lower[i] = D * grid_.R().face(i) / (radial_volume * grid_.radial_centroid_distance(i - 1));
                axis.upper[i] = D * grid_.R().face(i + 1) / (radial_volume * grid_.radial_centroid_distance(i));
            }
        } else {
            for (int j = 0; j < grid_.nz(); ++j) {
                if (j > 0)
                    axis.lower[j] = D / (grid_.z().width(j) * grid_.z().center_distance(j - 1));
                axis.upper[j] = D / (grid_.z().width(j) * grid_.z().center_distance(j));
            }
        }
        axis.factor(half_dt_);
    }

    // Thomas algorithm factors the tridiagonal matrix for each axis. The lower and upper
    // coefficients are the same for every timestep, so factor once and reuse. The diagonal
    // is 1 + dt/2 * (lower + upper). Each ADI stage uses dt/2 in its
    // implicit and explicit directional operators. Retain lower and upper
    // separately because they are also needed for the explicit terms.
    void Solver::Axis::factor(double half_dt) {
        for (std::size_t k = 0; k < lower.size(); ++k) {
            a[k] = -half_dt * lower[k];
            const double b = 1.0 + half_dt * (lower[k] + upper[k]);
            const double pivot = b - (k > 0 ? a[k] * cp[k - 1] : 0.0);
            inverse_pivot[k] = 1.0 / pivot;
            cp[k] = k + 1 < lower.size() ? -half_dt * upper[k] * inverse_pivot[k] : 0.0;
        }
    }

    void Solver::Axis::solve(std::vector<double> &line) const {
        // Forward substitution followed by back substitution, entirely in-place.
        line[0] *= inverse_pivot[0];
        for (std::size_t k = 1; k < lower.size(); ++k) {
            line[k] = (line[k] - a[k] * line[k - 1]) * inverse_pivot[k];
        }
        for (int k = static_cast<int>(lower.size()) - 2; k >= 0; --k) {
            line[k] -= cp[k] * line[k + 1];
        }
    }

    Solver::Workspace::Workspace(const SpatialGrid &grid)
        : initial(grid), intermediate(grid), result(grid), plane(grid),
          line(std::max(grid.nR(), grid.nz())) {}

    Solver::Solver(const SpatialGrid &grid, double D, double dt)
        : grid_(grid), D_(D), half_dt_(0.5 * dt), radial_(grid.nR()), vertical_(grid.nz()) {
        work_.emplace_back(grid);
        initialize_axis(radial_, D, true);
        initialize_axis(vertical_, D, false);
    }

    Solver::Solver(const SpatialGrid &grid, const RgGrid &Rg, const DiffusionModel &model, double dt)
        : Solver(grid, 0.0, dt) {
        rigidity_radial_.reserve(Rg.size());
        rigidity_vertical_.reserve(Rg.size());
        for (int k = 0; k < Rg.size(); ++k) {
            const double D = model.spatial_coefficient(Rg.center(k));
            rigidity_radial_.push_back(Axis(grid.nR()));
            rigidity_vertical_.push_back(Axis(grid.nz()));
            initialize_axis(rigidity_radial_[k], D, true);
            initialize_axis(rigidity_vertical_[k], D, false);
        }
    }

    Solver::Tables Solver::tables() const {
        Tables t;
        t.nR = grid_.nR();
        t.nz = grid_.nz();
        t.uniform = rigidity_radial_.empty();
        t.nrigidity = t.uniform ? 1 : static_cast<int>(rigidity_radial_.size());
        t.half_dt = half_dt_;
        for (int k = 0; k < t.nrigidity; ++k) {
            const Axis &r = t.uniform ? radial_ : rigidity_radial_[k];
            const Axis &z = t.uniform ? vertical_ : rigidity_vertical_[k];
            t.radial_lower.insert(t.radial_lower.end(), r.lower.begin(), r.lower.end());
            t.radial_upper.insert(t.radial_upper.end(), r.upper.begin(), r.upper.end());
            t.radial_a.insert(t.radial_a.end(), r.a.begin(), r.a.end());
            t.radial_cp.insert(t.radial_cp.end(), r.cp.begin(), r.cp.end());
            t.radial_inverse_pivot.insert(t.radial_inverse_pivot.end(), r.inverse_pivot.begin(), r.inverse_pivot.end());
            t.vertical_lower.insert(t.vertical_lower.end(), z.lower.begin(), z.lower.end());
            t.vertical_upper.insert(t.vertical_upper.end(), z.upper.begin(), z.upper.end());
            t.vertical_a.insert(t.vertical_a.end(), z.a.begin(), z.a.end());
            t.vertical_cp.insert(t.vertical_cp.end(), z.cp.begin(), z.cp.end());
            t.vertical_inverse_pivot.insert(t.vertical_inverse_pivot.end(), z.inverse_pivot.begin(), z.inverse_pivot.end());
        }
        return t;
    }

    void Solver::advance(Field2D &density) {
        if (!rigidity_radial_.empty())
            throw std::invalid_argument("Rigidity-dependent diffusion requires Field3D");
        if (D_ == 0.0 || half_dt_ == 0.0)
            return;
        advance_plane(density, radial_, vertical_, work_.front());
    }

    void Solver::advance_plane(Field2D &density, const Axis &radial, const Axis &vertical, Workspace &work) {
        const SpatialGrid &grid = grid_;
        const double half_dt = half_dt_;
        Field2D &initial = work.initial;
        Field2D &intermediate = work.intermediate;
        Field2D &result = work.result;
        initial.data = density.data;
        apply_boundary_conditions(initial);
        // Step 1: (I - dt/2 L_R) intermediate = (I + dt/2 L_z) initial.
        for (int j = 0; j < grid.nz(); ++j) {
            for (int i = 0; i < grid.nR(); ++i) {
                const double vertical_diffusion =
                    vertical.lower[j] * (initial(i, j - 1) - initial(i, j))
                    + vertical.upper[j] * (initial(i, j + 1) - initial(i, j));
                work.line[i] = initial(i, j) + half_dt * vertical_diffusion;
            }
            radial.solve(work.line);
            for (int i = 0; i < grid.nR(); ++i) {
                intermediate(i, j) = work.line[i];
            }
        }
        apply_boundary_conditions(intermediate);

        // Step 2: (I - dt/2 L_z) result = (I + dt/2 L_R) intermediate.
        for (int i = 0; i < grid.nR(); ++i) {
            for (int j = 0; j < grid.nz(); ++j) {
                const double radial_diffusion =
                    radial.lower[i] * (intermediate(i - 1, j) - intermediate(i, j))
                    + radial.upper[i] * (intermediate(i + 1, j) - intermediate(i, j));
                work.line[j] = intermediate(i, j) + half_dt * radial_diffusion;
            }
            vertical.solve(work.line);
            for (int j = 0; j < grid.nz(); ++j) {
                result(i, j) = work.line[j];
            }
        }
        apply_boundary_conditions(result);

        density.data.swap(result.data);
    }

    void Solver::advance(Field3D &density) {
        if (density.nR() != grid_.nR() || density.nz() != grid_.nz() ||
            (!rigidity_radial_.empty() && density.nrigidity() != static_cast<int>(rigidity_radial_.size())))
            throw std::invalid_argument("Diffusion density must match construction grids");
        if ((D_ == 0.0 && rigidity_radial_.empty()) || half_dt_ == 0.0)
            return;
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), density.nrigidity());
        while (work_.size() < static_cast<std::size_t>(threads)) {
            work_.emplace_back(grid_);
        }
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int k = 0; k < density.nrigidity(); ++k) {
#ifdef _OPENMP
            Workspace &work = work_[omp_get_thread_num()];
#else
            Workspace &work = work_.front();
#endif
            auto values = density.spatial_plane(k);
            std::copy(values.begin(), values.end(), work.plane.data.begin());
            if (rigidity_radial_.empty())
                advance_plane(work.plane, radial_, vertical_, work);
            else
                advance_plane(work.plane, rigidity_radial_[k], rigidity_vertical_[k], work);
            std::copy(work.plane.data.begin(), work.plane.data.end(), values.begin());
        }
    }

} // namespace cr_diffusion
